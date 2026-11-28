{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}

-- | Focused Cargo.lock reader for registry package name/version/checksum
-- used when packing crates tarballs. Not a full TOML implementation.
module Update.Cargo.Lock
  ( RegistryPackage (..),
    parseRegistryPackages,
    parseGitPackageNames,
    GitCheckout (..),
    parseGitCheckouts,
    isGitCommit,
    gitLockConflict,
    gitLiteralConflict,
    parseV8RegistryPin,
    crateFilename,
    crateDirName,
    cratePackageName,
  )
where

import Data.Char (isHexDigit)
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes, mapMaybe)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Toml (Table, Value, forgetTableAnns, parse)
import Toml.Semantics.Types (Table' (MkTable), pattern Integer, pattern List, pattern Table, pattern Text)
import Update.TextUtil (stripSurroundingQuotes)
import Update.Types (PackageKey (..))

-- | A crates.io (registry) package entry with a package checksum.
data RegistryPackage = RegistryPackage
  { rpName :: Text,
    rpVersion :: Text,
    rpChecksum :: Text
  }
  deriving (Eq, Show)

-- | @{name}-{version}.crate@ basename under the cargo distdir.
crateFilename :: RegistryPackage -> FilePath
crateFilename p = T.unpack (rpName p <> "-" <> rpVersion p <> ".crate")

-- | Top-level directory name inside a .crate and under cargo_home/gentoo/.
crateDirName :: RegistryPackage -> FilePath
crateDirName p = T.unpack (rpName p <> "-" <> rpVersion p)

-- | Parse registry packages that declare a checksum from a Cargo.lock body.
-- Path, git, and workspace-only entries (no registry checksum) are ignored.
parseRegistryPackages :: Text -> Either Text [RegistryPackage]
parseRegistryPackages body =
  Right $ mapMaybe packageFromBlock (packageBlocks body)

-- | Split on @[[package]]@ table headers (Cargo.lock package sections).
packageBlocks :: Text -> [Text]
packageBlocks body =
  case T.splitOn "[[package]]" body of
    [] -> []
    (_pre : rest) -> rest

packageFromBlock :: Text -> Maybe RegistryPackage
packageFromBlock block =
  let fields = parseSimpleFields block
      mName = lookupField "name" fields
      mVersion = lookupField "version" fields
      mChecksum = lookupField "checksum" fields
      mSource = lookupField "source" fields
   in case (mName, mVersion, mChecksum, mSource) of
        (Just name, Just ver, Just sum_, Just src)
          | isRegistrySource src,
            not (T.null name),
            not (T.null ver),
            not (T.null sum_) ->
              Just
                RegistryPackage
                  { rpName = name,
                    rpVersion = ver,
                    rpChecksum = sum_
                  }
        _ -> Nothing

-- | Accept crates.io registry sources (with or without the registry+ prefix form).
isRegistrySource :: Text -> Bool
isRegistrySource src =
  "registry+" `T.isPrefixOf` src
    || src == "registry+https://github.com/rust-lang/crates.io-index"

-- | Package names whose lock @source@ is a git remote.
parseGitPackageNames :: Text -> [Text]
parseGitPackageNames body =
  [ name
  | block <- packageBlocks body,
    let fields = parseSimpleFields block,
    Just name <- [lookupField "name" fields],
    Just src <- [lookupField "source" fields],
    "git+" `T.isPrefixOf` src
  ]

-- | crates.io @v8@ pin from a provenance lock; 'Nothing' when absent.
parseV8RegistryPin :: Text -> Maybe Text
parseV8RegistryPin body =
  case parseRegistryPackages body of
    Left _ -> Nothing
    Right pkgs ->
      case [rpVersion p | p <- pkgs, rpName p == "v8"] of
        (ver : _) -> Just ver
        [] -> Nothing

-- | Collect top-level @key = value@ pairs until a nested table or array-of-tables.
-- Nested multi-line arrays (dependencies = [ ... ]) are skipped as a unit.
parseSimpleFields :: Text -> [(Text, Text)]
parseSimpleFields block = go (T.lines block) []
  where
    go [] acc = reverse acc
    go (ln0 : rest) acc =
      let ln = T.strip ln0
       in if T.null ln || "#" `T.isPrefixOf` ln
            then go rest acc
            else
              if "[" `T.isPrefixOf` ln
                then reverse acc -- nested table / end of package fields
                else case T.breakOn "=" ln of
                  (key0, restEq)
                    | Just ('=', val0) <- T.uncons restEq ->
                        let key = T.strip key0
                            valRaw = T.strip val0
                         in if "[" `T.isPrefixOf` valRaw
                              then go (dropArray rest) acc
                              else
                                let val = stripSurroundingQuotes valRaw
                                 in go rest ((key, val) : acc)
                  _ -> go rest acc

    dropArray = dropWhile (not . arrayEnded)
    arrayEnded ln =
      let s = T.strip ln
       in "]" `T.isSuffixOf` s || s == "]"

lookupField :: Text -> [(Text, Text)] -> Maybe Text
lookupField = lookup

-- | Top-level @[package].name@ from a Cargo.toml body ('Nothing' when absent).
-- Used on published crates.io crates, whose manifest is cargo-generated.
cratePackageName :: Text -> Maybe Text
cratePackageName body =
  case dropWhile (/= "[package]") (T.lines body) of
    (_hdr : rest) -> lookupField "name" (parseSimpleFields (T.unlines rest))
    [] -> Nothing

data GitCheckout = GitCheckout Text Text Text
  deriving (Eq, Ord, Show)

isGitCommit :: Text -> Bool
isGitCommit rev = T.length rev == 40 && T.all isHexDigit rev

-- | Read the resolved commit from the source fragment, independent of selectors.
parseGitCheckouts :: Text -> Either Text [(Text, GitCheckout)]
parseGitCheckouts body = do
  table <- case parse body of
    Left _ -> Left "invalid Cargo.lock TOML"
    Right annotated -> Right (forgetTableAnns annotated)
  case tableLookup "version" table of
    Just (Integer version) | version >= 1 && version <= 4 -> pure ()
    _ -> Left "missing or unsupported Cargo.lock version"
  case tableLookup "package" table of
    Just (List entries) -> catMaybes <$> traverse readPackage entries
    _ -> Left "missing or invalid Cargo.lock package array"
  where
    readPackage (Table fields)
      | Just (Text name) <- tableLookup "name" fields,
        Just (Text _) <- tableLookup "version" fields =
          case tableLookup "source" fields of
            Nothing -> Right Nothing
            Just (Text source)
              | Just git <- T.stripPrefix "git+" source ->
                  let (location, fragment) = T.breakOn "#" git
                      repo = T.takeWhile (/= '?') location
                      rev = T.drop 1 fragment
                   in if T.null repo || not (isGitCommit rev)
                        then Left ("invalid Cargo.lock git source for " <> name)
                        else Right (Just (name, GitCheckout repo rev ""))
              | otherwise -> Right Nothing
            _ -> Left ("invalid Cargo.lock source for " <> name)
    readPackage _ = Left "invalid Cargo.lock package entry"

gitLockConflict :: PackageKey -> Text -> [(Text, GitCheckout)] -> Maybe Text
gitLockConflict key = gitCheckoutConflict key ((> 1) . Set.size . Set.map checkoutRevision)

gitLiteralConflict :: PackageKey -> Text -> [(Text, GitCheckout)] -> Maybe Text
gitLiteralConflict key = gitCheckoutConflict key ((> 1) . Set.size)

checkoutRevision :: GitCheckout -> Text
checkoutRevision (GitCheckout _ rev _) = rev

gitCheckoutConflict :: PackageKey -> (Set.Set GitCheckout -> Bool) -> Text -> [(Text, GitCheckout)] -> Maybe Text
gitCheckoutConflict key@(PackageKey pkg) differs pv rows
  | all snd conflicts = Nothing
  | otherwise =
      Just $
        pkg
          <> "-"
          <> pv
          <> ": GIT_CRATES supports one checkout per crate name; conflicting git pins: "
          <> T.intercalate "; " (map render conflicts)
          <> bugReference
  where
    groups = Map.fromListWith Set.union [(name, Set.singleton checkout) | (name, checkout) <- rows]
    conflicts =
      [ ((name, Set.toAscList values), verifiedWinprint key name values)
      | (name, values) <- Map.toAscList groups,
        differs values
      ]
    render ((name, values), exempt) =
      name
        <> " ["
        <> T.intercalate ", " (map renderCheckout values)
        <> "]"
        <> if exempt then " (exempt)" else ""
    renderCheckout (GitCheckout url rev path) =
      rev <> " (" <> url <> (if T.null path then "" else "; " <> path) <> ")"
    bugReference
      | pkg `elem` ["app-text/pdfcraft", "app-office/deckcraft", "media-video/effectcraft"] =
          ". See computing/projects/mndz-overlay-manager/bugs/storytold/storytold-multi-rev-git-pins.typ"
      | otherwise = ""

verifiedWinprint :: PackageKey -> Text -> Set.Set GitCheckout -> Bool
verifiedWinprint key name values =
  key == PackageKey "app-text/pdfcraft"
    && name == "winprint"
    && Set.size paths == 1
    && Set.size values == 2
    && all (== "https://github.com/storytold/winprint.rs") repos
    && any (\rev -> revisions == Set.fromList [common, rev]) verified
  where
    paths = Set.map (\(GitCheckout _ _ path) -> path) values
    repos = [repo | GitCheckout repo _ _ <- Set.toList values]
    revisions = Set.map checkoutRevision values
    common = "5f80b9baf6b58937c401656634e42d33f00ddf49"
    verified = ["bc06a7c48b768eb27a828c7986f6d2868b245ee0", "72951d7455ebcab569fbd9386c513d3d9f53fb02"]

tableLookup :: Text -> Table -> Maybe Value
tableLookup key (MkTable fields) = snd <$> Map.lookup key fields
