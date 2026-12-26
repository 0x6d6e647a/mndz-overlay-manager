{-# LANGUAGE OverloadedStrings #-}

-- | Pure pack plan for a Uv deps tarball.
--
-- The closure authority is what a Linux @uv sync --frozen@ installed, as
-- @uv pip freeze@ lists it.
-- This module does not run @uv lock@ and does not download wheels.
module Update.Uv.Pack
  ( SdistPack (..),
    frozenUvSyncArgs,
    frozenUvSyncEnv,
    FrozenEntry (..),
    parseFreeze,
    packSdists,
    PyprojectBuild (..),
    setuptoolsFallbackRequires,
    classifyPyprojectBuild,
    buildRequiresOf,
    normalizeName,
    requirementName,
    parseDryRunSdists,
  )
where

import Data.Char (isAlphaNum)
import Data.List (find)
import Data.Map.Strict qualified as Map
import Data.Maybe (mapMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import System.FilePath (takeFileName, (</>))
import Update.Uv.Lock
  ( UvFile (..),
    UvLock (..),
    UvPackage (..),
    UvSource (..),
  )

-- | One sdist inside the deps tarball (@sdists/\<file\>@).
data SdistPack = SdistPack
  { spName :: Text,
    spRelativePath :: FilePath,
    spUrl :: Text,
    -- | Hash that the lock records for the file.
    spHash :: Text
  }
  deriving (Eq, Show)

-- | Arguments after the @uv@ executable for the closure sync.
frozenUvSyncArgs :: Text -> [Text]
frozenUvSyncArgs slot =
  [ "sync",
    "--frozen",
    "--all-groups",
    "--no-install-project",
    "--python",
    slot
  ]

-- | Sync must not download a CPython build.
frozenUvSyncEnv :: [(String, String)]
frozenUvSyncEnv = [("UV_PYTHON_DOWNLOADS", "never")]

-- | One line of @uv pip freeze@.
data FrozenEntry
  = -- | @name==version@.
    FrozenPin Text Text
  | -- | @name \@ reference@, for a dependency from outside a package index.
    FrozenDirect Text Text
  | -- | @-e path@. uv prints no name for it.
    FrozenEditable Text
  deriving (Eq, Show)

-- | Every line that is not blank is one entry. A line of any other form is an
-- error: skipping it would leave an installed distribution out of the pack.
parseFreeze :: Text -> Either Text [FrozenEntry]
parseFreeze body =
  mapM entry [line | raw <- T.lines body, let line = T.strip raw, not (T.null line)]
  where
    entry line
      | Just path <- T.stripPrefix "-e " line = Right (FrozenEditable (T.strip path))
      | Just (name, reference) <- splitAtText " @ " line = Right (FrozenDirect name reference)
      | Just (name, version) <- splitAtText "==" line = Right (FrozenPin name version)
      | otherwise = Left ("could not read uv pip freeze line: " <> line)
    splitAtText sep line =
      case T.breakOn sep line of
        (before, rest)
          | not (T.null before), after <- T.drop (T.length sep) rest, not (T.null after) -> Just (before, after)
        _ -> Nothing

-- | The locked sdist of every installed distribution. Wheels are not packed.
--
-- Dependencies from outside a package index are refused first, all in one
-- error. After that, a distribution that the lock does not have at the
-- installed version, or that has no sdist or no hash, is an error too.
packSdists :: UvLock -> [FrozenEntry] -> Either Text [SdistPack]
packSdists lock entries =
  case mapMaybe (outsideIndex lock) entries of
    [] -> traverse (uncurry (packPin lock)) [(name, version) | FrozenPin name version <- entries]
    refused ->
      Left
        ( "uv dependencies from outside a package index cannot be packed: "
            <> T.intercalate ", " refused
        )

-- | Where an entry comes from, when that is not a package index.
outsideIndex :: UvLock -> FrozenEntry -> Maybe Text
outsideIndex lock = \case
  FrozenEditable path -> Just (path <> " is an editable install")
  FrozenDirect name reference ->
    Just (name <> " comes from " <> described name reference)
  FrozenPin name version -> do
    pkg <- lockedAt lock name version
    from <- origin pkg
    Just (name <> " comes from " <> from)
  where
    described name reference =
      case mapMaybe origin (lockedNamed lock name) of
        [from] -> from
        _ -> reference

-- | How the lock describes a source that is not a package index with URLs.
origin :: UvPackage -> Maybe Text
origin pkg =
  case upSource pkg of
    UvGit url -> Just (described "git" url)
    UvDirectory path -> Just (described "a directory" path)
    UvArchive path -> Just (described "an archive" path)
    UvUrl url -> Just (described "a direct URL" url)
    UvEditable path -> Just (described "an editable path" path)
    UvRegistry index
      | Just file <- upSdist pkg, Nothing <- ufUrl file -> Just (described "a local package index" index)
    UvRegistry _ -> Nothing
    UvSourceOther -> Just "an unknown source"
  where
    described kind place = kind <> " (" <> place <> ")"

packPin :: UvLock -> Text -> Text -> Either Text SdistPack
packPin lock name version =
  case lockedAt lock name version of
    Nothing ->
      Left
        ( "uv.lock has no "
            <> name
            <> " "
            <> version
            <> ( case mapMaybe upVersion (lockedNamed lock name) of
                   [] -> ""
                   others -> " (it locks " <> T.intercalate ", " others <> ")"
               )
        )
    Just pkg ->
      case upSdist pkg of
        Just UvFile {ufUrl = Just url, ufHash = mHash} ->
          let file = takeFileName (T.unpack url)
           in case mHash of
                Nothing -> Left ("uv.lock has no hash for " <> T.pack file)
                Just hash ->
                  Right
                    SdistPack
                      { spName = upName pkg,
                        spRelativePath = "sdists" </> file,
                        spUrl = url,
                        spHash = hash
                      }
        _ -> Left ("selected distribution " <> name <> " " <> version <> " has no sdist")

lockedNamed :: UvLock -> Text -> [UvPackage]
lockedNamed lock name =
  [pkg | pkg <- ulPackages lock, normalizeName (upName pkg) == normalizeName name]

lockedAt :: UvLock -> Text -> Text -> Maybe UvPackage
lockedAt lock name version =
  find ((== Just version) . upVersion) (lockedNamed lock name)

-- | The form in which Python packaging compares distribution names: lower
-- case, with every run of @-@, @_@ and @.@ as one @-@.
normalizeName :: Text -> Text
normalizeName =
  T.intercalate "-" . filter (not . T.null) . T.split (`elem` ("-_." :: String)) . T.toLower

-- | How a packed sdist declares its PEP 517 build.
data PyprojectBuild
  = NoBuildSystem
  | BuildRequires [Text]
  deriving (Eq, Show)

-- | Legacy sdists with no @build-system@ table build through setuptools.
setuptoolsFallbackRequires :: [Text]
setuptoolsFallbackRequires = ["setuptools", "wheel"]

-- | Requirements the packer must fetch so this sdist can build offline.
buildRequiresOf :: PyprojectBuild -> [Text]
buildRequiresOf NoBuildSystem = setuptoolsFallbackRequires
buildRequiresOf (BuildRequires reqs) = reqs

-- | Read @[build-system] requires@. A missing table is 'NoBuildSystem'.
classifyPyprojectBuild :: Text -> Either Text PyprojectBuild
classifyPyprojectBuild body =
  case buildSystemSection body of
    Nothing -> Right NoBuildSystem
    Just section ->
      case sectionRequires section of
        Left err -> Left err
        Right reqs -> Right (BuildRequires reqs)

-- | Distribution name at the start of a PEP 508 requirement.
requirementName :: Text -> Text
requirementName = normalizeName . T.takeWhile isReqName . T.strip

-- | Sdists from @uv pip install --dry-run -v@.
-- Verbose logs also print @Selecting:@ for candidates that were rejected.
-- Only the @Would install@ set is kept, and each of those must be a @.tar.gz@.
parseDryRunSdists :: Text -> Either Text [(Text, Text, Text)]
parseDryRunSdists body = do
  files <- selectingTarGz body
  mapM (wantedFile files) (parseWouldInstall body)

parseWouldInstall :: Text -> [(Text, Text)]
parseWouldInstall body =
  [ (normalizeName (T.strip name), version)
  | line <- T.lines body,
    Just rest <- [T.stripPrefix " + " line],
    let (name, rest0) = T.breakOn "==" rest,
    not (T.null rest0),
    let version = T.takeWhile (/= ' ') (T.drop 2 rest0),
    not (T.null version),
    not (T.null (T.strip name))
  ]

selectingTarGz :: Text -> Either Text (Map.Map (Text, Text) Text)
selectingTarGz body = go Map.empty (T.lines body)
  where
    go acc [] = Right acc
    go acc (line : rest) =
      case selectingTarOf line of
        Nothing -> go acc rest
        Just (key, filename) ->
          case Map.lookup key acc of
            Just prev
              | prev /= filename ->
                  Left ("build backend has conflicting sdist names: " <> filename)
            _ -> go (Map.insert key filename acc) rest

-- | The sdist that a @Selecting: name==version [compatible] (file)@ line names.
selectingTarOf :: Text -> Maybe ((Text, Text), Text)
selectingTarOf line = do
  let (name, rest) = T.breakOn "==" (T.drop (T.length marker) (snd (T.breakOn marker line)))
      (version, afterVersion) = T.break (== ' ') (T.drop 2 rest)
      filename = T.takeWhile (/= ')') (T.drop 1 (snd (T.breakOn "(" afterVersion)))
  if ".tar.gz" `T.isSuffixOf` filename
    then Just ((normalizeName name, version), filename)
    else Nothing
  where
    marker = "Selecting: "

wantedFile :: Map.Map (Text, Text) Text -> (Text, Text) -> Either Text (Text, Text, Text)
wantedFile files (name, version) =
  case Map.lookup (name, version) files of
    Just filename -> Right (name, version, filename)
    Nothing ->
      Left ("build backend resolved to a non-sdist: " <> name <> "==" <> version)

buildSystemSection :: Text -> Maybe Text
buildSystemSection body =
  case dropWhile (not . isBuildSystemHeader) (T.lines body) of
    [] -> Nothing
    (_header : rest) ->
      Just (T.unlines (takeWhile (not . isTableHeader) rest))

isBuildSystemHeader :: Text -> Bool
isBuildSystemHeader line = T.strip (stripComment line) == "[build-system]"

isTableHeader :: Text -> Bool
isTableHeader line =
  let stripped = T.strip (stripComment line)
   in T.isPrefixOf "[" stripped && T.isSuffixOf "]" stripped

sectionRequires :: Text -> Either Text [Text]
sectionRequires section =
  let flat = T.unwords (map (T.strip . stripComment) (T.lines section))
   in case T.breakOn "requires" flat of
        (_, rest)
          | T.null rest -> Left "build-system table has no requires"
          | otherwise ->
              let afterKey = T.stripStart (T.drop (T.length "requires") rest)
               in case T.uncons afterKey of
                    Just ('=', value) -> parseStringArray (T.stripStart value)
                    _ -> Left "build-system requires is not an array"

parseStringArray :: Text -> Either Text [Text]
parseStringArray text =
  case T.uncons (T.stripStart text) of
    Just ('[', rest) -> parseItems (T.stripStart rest)
    _ -> Left "build-system requires is not an array"

parseItems :: Text -> Either Text [Text]
parseItems text =
  case T.uncons text of
    Nothing -> Left "build-system requires array is not closed"
    Just (']', _) -> Right []
    Just (',', rest) -> parseItems (T.stripStart rest)
    Just ('"', rest) -> parseOne '"' rest
    Just ('\'', rest) -> parseOne '\'' rest
    _ -> Left "build-system requires array has a non-string"

parseOne :: Char -> Text -> Either Text [Text]
parseOne quote rest =
  case takeString quote rest of
    Left err -> Left err
    Right (item, more) ->
      case parseItems (T.stripStart more) of
        Left err -> Left err
        Right items -> Right (item : items)

takeString :: Char -> Text -> Either Text (Text, Text)
takeString quote = go []
  where
    go acc input =
      case T.uncons input of
        Nothing -> Left "unterminated build requirement string"
        Just ('\\', more) ->
          case T.uncons more of
            Nothing -> Left "unterminated build requirement string"
            Just (ch, rest) -> go (ch : acc) rest
        Just (ch, rest)
          | ch == quote -> Right (T.pack (reverse acc), rest)
          | otherwise -> go (ch : acc) rest

stripComment :: Text -> Text
stripComment = T.pack . go False False . T.unpack
  where
    go _ _ [] = []
    go False False ('#' : _) = []
    go inDouble inSingle ('\\' : ch : rest) = '\\' : ch : go inDouble inSingle rest
    go False inSingle ('"' : rest) = '"' : go True inSingle rest
    go True inSingle ('"' : rest) = '"' : go False inSingle rest
    go inDouble False ('\'' : rest) = '\'' : go inDouble True rest
    go inDouble True ('\'' : rest) = '\'' : go inDouble False rest
    go inDouble inSingle (ch : rest) = ch : go inDouble inSingle rest

isReqName :: Char -> Bool
isReqName ch = isAlphaNum ch || ch == '_' || ch == '-' || ch == '.'
