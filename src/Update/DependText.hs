{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE StrictData #-}

-- | Dependencies in ebuild text: the words of a dependency value, the
-- variables that hold them, and changes to the atoms of one package.
--
-- 'dependTokens' loses nothing, so an unchanged value is written back as it
-- was.
module Update.DependText
  ( -- * Words
    DependToken (..),
    dependTokens,
    renderDependTokens,
    AtomParts (..),
    atomParts,
    renderAtomParts,
    slotParts,

    -- * Groups
    Depend (..),
    dependTree,
    cachedTree,

    -- * Values
    dependVars,
    expandDependFamily,
    packageAtoms,

    -- * Rewrites
    dependsOn,
    dependsOnSlot,
    dependencyAligned,
    alignDependency,
    alignExisting,
    alignDependencySlot,
  )
where

import Control.Monad (guard)
import Data.Bifunctor (first)
import Data.Char (isAlphaNum, isDigit, isSpace)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, isJust, mapMaybe)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Overlay.PortageVersion (parsePortageVersion)
import Update.EbuildText
  ( AssignOp (..),
    Assignment (..),
    Piece (..),
    Scan,
    assignedPieces,
    assignmentsTo,
    insertAfterInherit,
    insertBelow,
    mapRawValue,
    scanAssigned,
    scanAssignments,
    scanEbuild,
  )

------------------------------------------------------------------------
-- Words
------------------------------------------------------------------------

data DependToken
  = -- | An atom, or a word that is none.
    DependWord Text
  | -- | The flag of @flag?@.
    DependUse Text
  | -- | @||@
    DependAny
  | DependOpen
  | DependClose
  | -- | White space, comments, and characters without a meaning here.
    DependGap Text
  deriving (Eq, Show)

dependTokens :: Text -> [DependToken]
dependTokens t = case T.uncons t of
  Nothing -> []
  Just ('(', rest) -> DependOpen : dependTokens rest
  Just (')', rest) -> DependClose : dependTokens rest
  Just ('#', _) -> let (comment, rest) = T.break (== '\n') t in DependGap comment : dependTokens rest
  Just (_, afterFirst)
    | Just rest <- T.stripPrefix "||" t -> DependAny : dependTokens rest
    | size == 0 -> let (gap, rest) = T.span isGap afterFirst in DependGap (T.cons (T.head t) gap) : dependTokens rest
    | Just rest <- T.stripPrefix "?" after -> DependUse w : dependTokens rest
    | otherwise -> DependWord w : dependTokens after
  where
    size = wordSize t
    (w, after) = T.splitAt size t
    isGap c = not (isWordChar c || c `elem` ("()|#$" :: String))

renderDependTokens :: [DependToken] -> Text
renderDependTokens = T.concat . map text
  where
    text = \case
      DependWord w -> w
      DependUse flag -> flag <> "?"
      DependAny -> "||"
      DependOpen -> "("
      DependClose -> ")"
      DependGap gap -> gap

-- | The length of the word that starts here. USE flags in brackets and
-- references to variables belong to it.
wordSize :: Text -> Int
wordSize = go 0
  where
    go n t = case T.uncons t of
      Just ('[', rest)
        | (flags, close) <- T.break (\c -> c == ']' || isSpace c || c == '"' || c == '\'') rest,
          Just more <- T.stripPrefix "]" close ->
            go (n + T.length flags + 2) more
      Just ('$', rest)
        | Just braced <- T.stripPrefix "{" rest,
          (name, close) <- T.break (\c -> c == '}' || isSpace c || c == '"' || c == '\'') braced,
          Just more <- T.stripPrefix "}" close ->
            go (n + T.length name + 3) more
        | (name, more) <- T.span (\c -> isAlphaNum c || c == '_') rest,
          not (T.null name) ->
            go (n + T.length name + 1) more
      Just (c, rest) | isWordChar c -> go (n + 1) rest
      _ -> n

isWordChar :: Char -> Bool
isWordChar c = isAlphaNum c || c `elem` ("_+-./:~!<>=*[]" :: String)

-- | The parts of an atom, as written.
data AtomParts = AtomParts
  { apBlocker :: Text,
    apOperator :: Text,
    -- | Category and name.
    apPackage :: Text,
    -- | With the asterisk of a version pattern.
    apVersion :: Maybe Text,
    -- | With the colon in front.
    apSlot :: Text,
    apFlags :: [Text]
  }
  deriving (Eq, Show)

-- | 'Nothing' for a word that names no package.
atomParts :: Text -> Maybe AtomParts
atomParts w = do
  let (blocker, afterBlocker) = T.span (== '!') w
      (operator, afterOperator) = T.span (`elem` ("<>=~*" :: String)) afterBlocker
      (named, afterName) = T.break (\c -> c == ':' || c == '[') afterOperator
      (slot, flags) = T.break (== '[') afterName
      (package, version) = splitVersion named
      (category, name) = T.breakOn "/" package
  guard (not (T.null category) && T.length name > 1 && not (T.any (== '$') package))
  Just
    AtomParts
      { apBlocker = blocker,
        apOperator = operator,
        apPackage = package,
        apVersion = version,
        apSlot = slot,
        apFlags = filter (not . T.null) (T.splitOn "," (T.dropAround (`elem` ("[]" :: String)) flags))
      }

renderAtomParts :: AtomParts -> Text
renderAtomParts p =
  T.concat
    [ apBlocker p,
      apOperator p,
      apPackage p,
      maybe "" ("-" <>) (apVersion p),
      apSlot p,
      if null (apFlags p) then "" else "[" <> T.intercalate "," (apFlags p) <> "]"
    ]

-- | The package and its version. The version starts at the first hyphen with a
-- version behind it, so @foo-2fa@ is a name. A version can come from a
-- variable, and nothing is left of it when an eclass assigns that.
splitVersion :: Text -> (Text, Maybe Text)
splitVersion named = go "" plain
  where
    (plain, star) = case mapMaybe (`T.stripSuffix` named) [".*", "*"] of
      rest : _ -> (rest, "*")
      [] -> (named, "")
    go before t = case T.breakOn "-" t of
      (part, rest)
        | T.null rest -> (named, Nothing)
        | T.null version || isVersion (withoutReferences version) -> (before <> part, Just (version <> star))
        | otherwise -> go (before <> part <> "-") version
        where
          version = T.drop 1 rest

-- | The text with a number in place of each reference.
withoutReferences :: Text -> Text
withoutReferences t = case T.breakOn "$" t of
  (before, rest)
    | T.null rest -> before
    | Just braced <- T.stripPrefix "${" rest -> before <> "0" <> withoutReferences (T.drop 1 (T.dropWhile (/= '}') braced))
    | otherwise -> before <> "0" <> withoutReferences (T.dropWhile (\c -> isAlphaNum c || c == '_') (T.drop 1 rest))

-- | The version syntax of the Package Manager Specification.
isVersion :: Text -> Bool
isVersion = isJust . parsePortageVersion

------------------------------------------------------------------------
-- Groups
------------------------------------------------------------------------

-- | A dependency value as Portage reads it.
data Depend
  = -- | An atom, or a word that is none.
    DependsOn Text
  | -- | The flag of @flag?@, with the @!@ of @!flag?@, and its group.
    WhenUse Text [Depend]
  | AnyOf [Depend]
  | AllOf [Depend]
  deriving (Eq, Show)

-- | The groups of a dependency value. A flag without a group is left out.
dependTree :: Text -> Either Text [Depend]
dependTree text = tokenTree [t | t <- dependTokens text, not (isGap t)]
  where
    -- A flag or @||@ and its group have white space between them.
    isGap = \case
      DependGap _ -> True
      _ -> False

-- | The groups of a value from the metadata cache, dependencies or downloads.
-- White space is between all of its words.
cachedTree :: Text -> Either Text [Depend]
cachedTree = tokenTree . map token . T.words
  where
    token = \case
      "(" -> DependOpen
      ")" -> DependClose
      "||" -> DependAny
      w -> maybe (DependWord w) DependUse (T.stripSuffix "?" w)

tokenTree :: [DependToken] -> Either Text [Depend]
tokenTree tokens = do
  (items, rest) <- dependItems tokens
  if null rest then Right items else Left "unparseable DEPEND-family (unbalanced group)"

-- | The items up to the end or an unmatched closing parenthesis.
dependItems :: [DependToken] -> Either Text ([Depend], [DependToken])
dependItems = \case
  DependAny : DependOpen : rest -> group "|| group" AnyOf rest
  DependAny : _ -> Left "unparseable DEPEND-family (|| without group)"
  DependUse flag : DependOpen : rest -> group "USE group" (WhenUse flag) rest
  DependUse _ : rest -> dependItems rest
  DependOpen : rest -> group "group" AllOf rest
  DependWord w : rest -> first (DependsOn w :) <$> dependItems rest
  DependGap _ : rest -> dependItems rest
  rest -> Right ([], rest)
  where
    group what item rest = do
      (inner, after) <- dependItems rest
      case after of
        DependClose : more -> first (item inner :) <$> dependItems more
        _ -> Left ("unparseable DEPEND-family (unterminated " <> what <> ")")

------------------------------------------------------------------------
-- Values
------------------------------------------------------------------------

dependVars :: [Text]
dependVars = ["DEPEND", "RDEPEND", "BDEPEND", "PDEPEND", "IDEPEND"]

-- | The assignments to the dependency variables and to the variables of the
-- same ebuild that they refer to, in file order.
dependAssignments :: (Assignment -> [Text]) -> Scan -> Either Text [Assignment]
dependAssignments references scan = grow (Set.fromList dependVars)
  where
    assigned = scanAssigned scan
    grow names = do
      found <- scanAssignments (`Set.member` names) scan
      let more = names <> Set.intersection assigned (Set.fromList (concatMap references found))
      if Set.size more == Set.size names then Right found else grow more

-- | All dependencies of an ebuild as one value. References are replaced by the
-- value that the variable has at that point. A variable that the ebuild does
-- not assign comes from an eclass and is left out. A value that is set in a
-- condition is added to the one before it, as either can apply.
expandDependFamily :: Text -> Either Text Text
expandDependFamily content = do
  assignments <- dependAssignments (mapMaybe referenced . assignedPieces) (scanEbuild content)
  let env = foldl' apply Map.empty assignments
  pure (T.unwords (mapMaybe (`Map.lookup` env) dependVars))
  where
    referenced = \case
      Plain _ -> Nothing
      Reference _ name -> Just name

apply :: Map Text Text -> Assignment -> Map Text Text
apply env a = Map.insert (asName a) new env
  where
    old = Map.findWithDefault "" (asName a) env
    value = T.concat (map expand (assignedPieces a))
    new = case asOp a of
      AssignAppend -> old <> value
      AssignSet
        | asConditional a, not (T.null old) -> old <> "\n" <> value
        | otherwise -> value
    expand = \case
      Plain t -> t
      Reference _ name -> Map.findWithDefault "" name env

-- | The assignments that can hold whole atoms. A variable that is only a part
-- of a word is not one of them.
atomAssignments :: Text -> Either Text [Assignment]
atomAssignments = dependAssignments wholeWords . scanEbuild
  where
    wholeWords a =
      [ name
      | DependWord w <- dependTokens (asRaw a),
        [Plain "", Reference _ name, Plain ""] <- [assignedPieces a {asRaw = w}]
      ]

-- | The atoms of one package, blockers included.
packageAtoms :: Text -> Text -> Either Text [AtomParts]
packageAtoms package content = concatMap (atomsIn package . asRaw) <$> atomAssignments content

atomsIn :: Text -> Text -> [AtomParts]
atomsIn package value = [p | DependWord w <- dependTokens value, Just p <- [packageAtom package w]]

packageAtom :: Text -> Text -> Maybe AtomParts
packageAtom package w = atomParts w >>= \p -> p <$ guard (apPackage p == package)

------------------------------------------------------------------------
-- Rewrites
------------------------------------------------------------------------

-- | Whether a dependency variable has an atom of the package.
dependsOn :: Text -> Text -> Either Text Bool
dependsOn package content = any (T.null . apBlocker) <$> packageAtoms package content

-- | Whether a dependency variable has an atom of the package with the slot.
dependsOnSlot :: Text -> Text -> Text -> Either Text Bool
dependsOnSlot package slot content = any wanted <$> packageAtoms package content
  where
    wanted p = T.null (apBlocker p) && fst (slotParts p) == slot

-- | The slot without its colon, and the subslot or operator behind it.
slotParts :: AtomParts -> (Text, Text)
slotParts = T.break (`elem` ("/=" :: String)) . T.drop 1 . apSlot

-- | Whether a dependency variable has the wanted atom. Further USE flags do
-- not matter.
dependencyAligned :: Text -> Text -> Either Text Bool
dependencyAligned wanted content = do
  target <- wantedAtom wanted
  any (\p -> isAlignable p && aligned target p == p) <$> packageAtoms (apPackage target) content
  where
    isAlignable p = T.null (apBlocker p) && not (isPattern p)

wantedAtom :: Text -> Either Text AtomParts
wantedAtom wanted = maybe (Left ("not a dependency atom: " <> wanted)) Right (atomParts wanted)

isPattern :: AtomParts -> Bool
isPattern = maybe False ("*" `T.isSuffixOf`) . apVersion

-- | The wanted atom with the further USE flags of an old one behind its own.
aligned :: AtomParts -> AtomParts -> AtomParts
aligned target old = target {apFlags = apFlags target <> filter ((`notElem` map flagName (apFlags target)) . flagName) (apFlags old)}
  where
    flagName = T.takeWhile (`notElem` ("(?=" :: String)) . T.dropWhile (`elem` ("-!" :: String))

-- | Replace every atom of the package with the wanted one, or add the wanted
-- one to @BDEPEND@.
alignDependency :: Text -> Text -> Either Text Text
alignDependency wanted content = alignExisting wanted content >>= maybe (addBuildDependency wanted content) Right

-- | Replace every atom of the package with the wanted one. 'Nothing' when no
-- dependency variable has an atom of the package.
alignExisting :: Text -> Text -> Either Text (Maybe Text)
alignExisting wanted content = do
  target <- wantedAtom wanted
  rewriteAtoms (apPackage target) (aligned target) content

-- | Move the atoms of the package that name a slot like @3.13@ to another one.
alignDependencySlot :: Text -> Text -> Text -> Either Text Text
alignDependencySlot package slot content = fromMaybe content <$> rewriteAtoms package moved content
  where
    moved p
      | [major, minor] <- T.splitOn "." old, isNumber major, isNumber minor = p {apSlot = ":" <> slot <> rest}
      | otherwise = p
      where
        (old, rest) = slotParts p
    isNumber n = not (T.null n) && T.all isDigit n

-- | 'Nothing' when no dependency variable has an atom of the package. An atom
-- that a person has to change is an error.
rewriteAtoms :: Text -> (AtomParts -> AtomParts) -> Text -> Either Text (Maybe Text)
rewriteAtoms package change content = do
  assignments <- filter (not . null . atomsIn package . asRaw) <$> atomAssignments content
  if null assignments
    then Right Nothing
    else -- From the last one, so that the places of the others stay right.
      Just <$> foldr (\a text -> text >>= mapRawValue (rewriteValue a) a) (Right content) assignments
  where
    rewriteValue a = fmap renderDependTokens . traverse (rewriteToken a) . dependTokens
    rewriteToken a token = case token of
      DependWord w | Just p <- packageAtom package w -> DependWord <$> rewriteWord a w p
      _ -> Right token
    rewriteWord a w p
      | not (T.null (apBlocker p)) = refuse a w "it blocks the package"
      | apOperator p `elem` ["<", "<="] = refuse a w "it is an upper bound"
      | isPattern p = refuse a w "it is a version pattern"
      | otherwise = Right (renderAtomParts (change p))
    refuse a w reason = Left (T.pack (show (asLine a)) <> ": cannot align " <> w <> " in " <> asName a <> ": " <> reason)

-- | Add an atom so that the final @BDEPEND@ has it next to everything else.
addBuildDependency :: Text -> Text -> Either Text Text
addBuildDependency atom content =
  assignmentsTo "BDEPEND" content >>= \assignments -> case span asConditional (reverse assignments) of
    ([], []) ->
      insertAfterInherit paragraph content
        >>= maybe (Left "could not insert BDEPEND: no inherit line found in ebuild") Right
    ([], a : _) -> appendBelow a
    (later, a : _) | all ((== AssignAppend) . asOp) later -> appendBelow a
    (a : _, _) -> Left (T.pack (show (asLine a)) <> ": cannot add " <> atom <> " to BDEPEND: it is set in a condition")
  where
    appendBelow a = insertBelow a ("BDEPEND+=\" " <> atom <> "\"" :) content
    -- Between blank lines, with those that are there.
    paragraph blanks = (if null blanks then [""] else blanks) <> ["BDEPEND=\"" <> atom <> "\"", ""]
