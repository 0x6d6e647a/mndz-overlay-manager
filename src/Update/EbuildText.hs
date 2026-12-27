{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE StrictData #-}

-- | Variable assignments in ebuild text: where they are, what they hold, and
-- where a new one can go. Also which text is code, and which is a comment.
--
-- 'scanEbuild' walks the text once, as the shell would split it into words. It
-- knows quotes, escapes, comments, here-documents, substitutions, functions
-- and compound commands, so a line inside any of those is never taken for an
-- assignment. It does not expand anything.
--
-- An assignment that cannot be read is an error only for a caller that asks
-- for its variable. The error starts with the line, and 'inEbuild' puts the
-- file in front.
module Update.EbuildText
  ( -- * Assignments
    AssignOp (..),
    Quoting (..),
    Assignment (..),
    Scan,
    scanEbuild,
    scanAssigned,
    scanAssignments,
    assignmentsTo,
    firstAssignment,
    assignedValue,
    Piece (..),
    assignedPieces,
    readVariable,
    readWords,
    inEbuild,

    -- * Code
    CodeScope (..),
    codeIn,
    mapCode,
    arrayWords,

    -- * Rewrites
    setVariable,
    replaceVariable,
    ensureVariable,
    replaceValue,
    mapRawValue,
    addVariable,
    addLines,
    insertAfterInherit,
    insertAbove,
    insertBelow,
    dropAssignments,

    -- * Variables of the overlay
    ebuildKeywords,
    setKeywords,
    parseEbuildSlot,
    setSlotField,
    ebuildCrates,
    ensureEmptyCrates,
    ebuildRustMinVer,
    ensureRustMinVer,
    ebuildAssetsRev,
    SrcUriBlock (..),
    splitSrcUri,
    joinSrcUri,
    dropCraftLangs,
    hasCraftLangs,
    pythonCompatSlots,
    pythonCompatSlot,
  )
where

import Data.Char (isAlphaNum, isAscii, isDigit)
import Data.Functor ((<&>))
import Data.List (sort)
import Data.Maybe (fromMaybe, isNothing, listToMaybe, mapMaybe)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import System.FilePath (splitDirectories, (</>))
import Update.Cargo.Msrv (normalizeRustVersion)
import Update.TextUtil (stripSurroundingQuotes)

data AssignOp = AssignSet | AssignAppend
  deriving (Eq, Show)

data Quoting = DoubleQuoted | SingleQuoted | Unquoted
  deriving (Bounded, Enum, Eq, Show)

-- | One assignment outside of functions.
data Assignment = Assignment
  { asName :: Text,
    asOp :: AssignOp,
    -- | The value as written, without the surrounding quotes.
    asRaw :: Text,
    asQuoting :: Quoting,
    -- | Lines from 1.
    asLine :: Int,
    asEndLine :: Int,
    -- | Characters before the name, and up to the end of the value.
    asStart :: Int,
    asEnd :: Int,
    -- | Inside an @if@, a loop, a @case@ or a group, or after @&&@ or @||@.
    asConditional :: Bool
  }
  deriving (Eq, Show)

-- | Characters before a part of the text, and up to its end.
type Range = (Int, Int)

data Found
  = Readable Assignment
  | -- | The variable, the line, and what is between the parentheses.
    Array Text Int Range
  | -- | The variable, the line, and why the assignment cannot be read.
    Unreadable Text Int Text

foundName :: Found -> Text
foundName = \case
  Readable a -> asName a
  Array var _ _ -> var
  Unreadable var _ _ -> var

-- | A function that the shell defines, and what is between its braces or
-- parentheses.
data Function = Function
  { fuName :: Text,
    fuBody :: Range
  }

data Scan = Scan
  { scFound :: [Found],
    -- | The last line of the last complete top-level @inherit@.
    scInheritEnd :: Maybe Int,
    -- | The lines after which a new top-level command can start, newest first.
    scBoundaries :: [Int],
    -- | Something that never ends, so that the text after it is unknown.
    scUnclosed :: Maybe Unclosed,
    -- | Without the line ends, in file order. Empty when something never ends.
    scComments :: [Range],
    -- | Empty when something never ends.
    scFunctions :: [Function]
  }

data Unclosed = Unclosed Int Text

------------------------------------------------------------------------
-- Reading
------------------------------------------------------------------------

-- | Every variable that the ebuild assigns outside of functions.
scanAssigned :: Scan -> Set.Set Text
scanAssigned scan = Set.fromList (map foundName (scFound scan))

-- | The assignments to some variables, in file order.
scanAssignments :: (Text -> Bool) -> Scan -> Either Text [Assignment]
scanAssignments wanted scan =
  case scUnclosed scan of
    Just (Unclosed line what) -> Left (unreadable line "the ebuild" (what <> " is never closed"))
    Nothing -> traverse readable [f | f <- scFound scan, wanted (foundName f)]

readable :: Found -> Either Text Assignment
readable = \case
  Readable a -> Right a
  Array var line _ -> Left (unreadable line var "the value is an array")
  Unreadable var line reason -> Left (unreadable line var reason)

-- | Every assignment to one variable, in file order.
assignmentsTo :: Text -> Text -> Either Text [Assignment]
assignmentsTo var content = traverse readable found >>= orUnclosed
  where
    scan = scanEbuild content
    found = foundOf var scan
    orUnclosed as = as <$ missing var scan

-- | The first @VAR=@ of a variable. Later ones do not count, as an ebuild that
-- assigns a variable again does so for another version.
firstAssignment :: Text -> Text -> Either Text (Maybe Assignment)
firstAssignment var content =
  case [f | f <- foundOf var scan, sets f] of
    [] -> Nothing <$ missing var scan
    f : _ -> Just <$> readable f
  where
    scan = scanEbuild content
    sets = \case
      Readable a -> asOp a == AssignSet
      _ -> True

foundOf :: Text -> Scan -> [Found]
foundOf var scan = [f | f <- scFound scan, foundName f == var]

-- | A variable that was not found is only known to be missing when the whole
-- text could be read.
missing :: Text -> Scan -> Either Text ()
missing var scan = case scUnclosed scan of
  Nothing -> Right ()
  Just (Unclosed line what) -> Left (unreadable line var (what <> " is never closed"))

unreadable :: Int -> Text -> Text -> Text
unreadable line var reason = T.pack (show line) <> ": cannot read " <> var <> ": " <> reason

-- | Name the ebuild in an error, as category and file name. A line number
-- follows the name directly.
inEbuild :: FilePath -> Text -> Text
inEbuild path err
  | (digits, rest) <- T.span isDigit err, not (T.null digits), ": " `T.isPrefixOf` rest = name <> ":" <> err
  | otherwise = name <> ": " <> err
  where
    name = T.pack $ case reverse (splitDirectories path) of
      file : _package : category : _ -> category </> file
      _ -> path

-- | A part of a value.
data Piece
  = Plain Text
  | -- | A reference as written, such as @${NAME}@ or @$NAME@, and its variable.
    Reference Text Text
  deriving (Eq, Show)

-- | The value that the shell assigns, with references left as written.
assignedValue :: Assignment -> Text
assignedValue = T.concat . map written . assignedPieces
  where
    written = \case
      Plain t -> t
      Reference t _ -> t

-- | 'assignedValue' in parts. A reference that does more than name a variable,
-- such as @${NAME%-*}@, counts as text.
assignedPieces :: Assignment -> [Piece]
assignedPieces a = case asQuoting a of
  SingleQuoted -> [Plain (asRaw a)]
  DoubleQuoted -> pieces (`elem` ("\"\\$`" :: String)) (asRaw a)
  Unquoted -> pieces (const True) (asRaw a)
  where
    pieces escapable t =
      let (plain, rest) = T.break (\c -> c == '\\' || c == '$') t
       in Plain plain : case T.uncons rest of
            Nothing -> []
            Just ('$', after)
              | Just (written, name, more) <- reference after -> Reference written name : pieces escapable more
              | otherwise -> Plain "$" : pieces escapable after
            Just (_, after) -> case T.uncons after of
              Nothing -> [Plain "\\"]
              Just (c, more) -> Plain (escaped escapable c) : pieces escapable more
    escaped escapable c
      | c == '\n' = ""
      | escapable c = T.singleton c
      | otherwise = T.pack ['\\', c]
    -- From behind the dollar sign.
    reference t = case T.stripPrefix "{" t of
      Just braced
        | (name, rest) <- T.span isNameChar braced, isName name, Just more <- T.stripPrefix "}" rest -> Just ("${" <> name <> "}", name, more)
        | otherwise -> Nothing
      Nothing
        | (name, more) <- T.span isNameChar t, isName name -> Just ("$" <> name, name, more)
        | otherwise -> Nothing
    isName name = maybe False (not . isDigit . fst) (T.uncons name)

readVariable :: Text -> Text -> Either Text (Maybe Text)
readVariable var content = fmap assignedValue <$> firstAssignment var content

-- | The words of a variable. A variable that is not assigned has none.
readWords :: Text -> Text -> Either Text [Text]
readWords var content = maybe [] T.words <$> readVariable var content

------------------------------------------------------------------------
-- Code
------------------------------------------------------------------------

-- | Where to look for code.
data CodeScope
  = WholeEbuild
  | -- | In the functions that the shell defines under these names.
    InFunctions [Text]
  | -- | Between the parentheses of an array variable.
    InArray Text

-- | The code in a scope, without comments. A here-document is code.
codeIn :: CodeScope -> Text -> Either Text Text
codeIn scope content = T.intercalate "\n" . map (T.concat . map part) <$> codeRanges scope content
  where
    part (from, to) = T.take (to - from) (T.drop from content)

-- | Change the code in a scope, and leave its comments and everything else
-- alone. The function gets the text between two comments at a time.
mapCode :: CodeScope -> (Text -> Text) -> Text -> Either Text Text
mapCode scope change content = T.concat . rewrite 0 content . concat <$> codeRanges scope content
  where
    rewrite offset rest = \case
      [] -> [rest]
      (from, to) : more ->
        let (before, here) = T.splitAt (from - offset) rest
            (code, after) = T.splitAt (to - from) here
         in before : change code : rewrite to after more

-- | The elements of an array variable, as written. A variable that is not
-- assigned or not an array has none.
arrayWords :: Text -> Text -> Either Text [Text]
arrayWords var content = T.words . T.replace "\\\n" " " <$> codeIn (InArray var) content

-- | The parts of a scope in file order, each without its comments.
codeRanges :: CodeScope -> Text -> Either Text [[Range]]
codeRanges scope content = case scope of
  WholeEbuild -> [[(0, T.length content)]] `orUnclosed` "the ebuild"
  InFunctions names -> [map fuBody (filter ((`elem` names) . fuName) (scFunctions scan))] `orUnclosed` "the ebuild"
  InArray var -> traverse elements (foundOf var scan) >>= (`orUnclosed` var)
  where
    scan = scanEbuild content
    orUnclosed parts var = map withoutComments (outermost (sort (concat parts))) <$ missing var scan
    elements = \case
      Array _ _ range -> Right [range]
      Readable _ -> Right []
      Unreadable var line reason -> Left (unreadable line var reason)
    -- A function can define another one.
    outermost = \case
      [] -> []
      range : rest -> range : outermost (dropWhile ((< snd range) . fst) rest)
    withoutComments (from, to) =
      [ code
      | code@(start, end) <- zip (from : map snd comments) (map fst comments <> [to]),
        start < end
      ]
      where
        comments = filter (\(start, _) -> start >= from && start < to) (scComments scan)

------------------------------------------------------------------------
-- Writing
------------------------------------------------------------------------

-- | Set the first assignment of a variable, or add one with 'addVariable'. The
-- value goes between double quotes as it is. The function reads the old value.
setVariable :: (Assignment -> Text) -> Text -> Text -> Text -> Either Text Text
setVariable current var value content =
  firstAssignment var content >>= \case
    Just a -> Right (setAssignment current a value content)
    Nothing -> addVariable var value content

-- | Set a variable that has exactly one assignment.
replaceVariable :: Text -> Text -> Text -> Either Text Text
replaceVariable var value content = do
  assignments <- assignmentsTo var content
  case filter ((== AssignSet) . asOp) assignments of
    [a] -> Right (setAssignment assignedValue a value content)
    [] -> Left ("ebuild has no " <> var <> " assignment")
    _ -> Left ("ebuild has multiple " <> var <> " assignments")

-- | Leave exactly one assignment of a variable. A new one goes below the last
-- assignment of the first of the other variables that has one, or to the place
-- of 'addVariable'.
ensureVariable :: Text -> [Text] -> Text -> Text -> Either Text Text
ensureVariable var others value content =
  assignmentsTo var content >>= \as -> case break ((== AssignSet) . asOp) as of
    (_, a : later) -> setAssignment assignedValue a value <$> dropAssignments later content
    _ -> do
      siblings <- traverse (`assignmentsTo` content) others
      case concatMap (take 1 . reverse) siblings of
        sibling : _ -> insertBelow sibling (<> [assignmentLine var value]) content
        [] -> addVariable var value content

-- | Replace the value of an assignment, unless it is what the caller wants.
setAssignment :: (Assignment -> Text) -> Assignment -> Text -> Text -> Text
setAssignment current a value content
  | current a == value = content
  | otherwise = replaceValue a value content

-- | Write one assignment again with another value. Everything around it, such
-- as a comment, stays.
replaceValue :: Assignment -> Text -> Text -> Text
replaceValue a value content =
  T.take (asStart a) content <> assignmentText (asName a) (asOp a) value <> T.drop (asEnd a) content

-- | Change the text of a value as it is written, and keep its quotes. An
-- unquoted value gets quotes, as the new text can need them.
mapRawValue :: (Text -> Either Text Text) -> Assignment -> Text -> Either Text Text
mapRawValue change a content = case asQuoting a of
  Unquoted -> written "\"" (assignedValue a)
  DoubleQuoted -> written "\"" (asRaw a)
  SingleQuoted -> written "'" (asRaw a)
  where
    written quote old =
      change old <&> \new ->
        if new == old
          then content
          else
            T.concat
              [ T.take (asStart a) content,
                asName a <> assignSign (asOp a) <> quote <> new <> quote,
                T.drop (asEnd a) content
              ]

assignmentLine :: Text -> Text -> Text
assignmentLine var = assignmentText var AssignSet

assignmentText :: Text -> AssignOp -> Text -> Text
assignmentText var op value = var <> assignSign op <> "\"" <> value <> "\""

assignSign :: AssignOp -> Text
assignSign = \case
  AssignSet -> "="
  AssignAppend -> "+="

-- | Remove some assignments, which have to be in file order.
dropAssignments :: [Assignment] -> Text -> Either Text Text
dropAssignments as content = foldr (\a rest -> rest >>= dropAssignment a) (Right content) as

-- | Remove an assignment, with its line when nothing else is on it. A block
-- that needs a command would break without it, so that is an error.
dropAssignment :: Assignment -> Text -> Either Text Text
dropAssignment a content
  | asConditional a = Left (T.pack (show (asLine a)) <> ": " <> asName a <> " is assigned again in a condition")
  | T.null (T.strip (indent <> rest)) = Right (before <> T.drop 1 after)
  | otherwise = Right (T.take (asStart a) content <> T.drop (asEnd a) content)
  where
    (before, indent) = T.breakOnEnd "\n" (T.take (asStart a) content)
    (rest, after) = T.break (== '\n') (T.drop (asEnd a) content)

-- | Add an assignment after the last top-level @inherit@ and the blank lines
-- below it, or at the end of an ebuild without one.
addVariable :: Text -> Text -> Text -> Either Text Text
addVariable var value = addLines var [assignmentLine var value]

-- | 'addVariable' with the lines of one or more assignments to the variable.
addLines :: Text -> [Text] -> Text -> Either Text Text
addLines var new content =
  insertAfterInherit (<> new) content >>= \case
    Just added -> Right added
    Nothing
      | length (T.lines content) `elem` scBoundaries (scanEbuild content) ->
          Right (T.unlines (T.lines content <> [""] <> new))
      | otherwise -> Left ("no place for a new " <> var <> " line: the last command does not end")

-- | Put lines after the last top-level @inherit@ and the blank lines below it.
-- The function gets those blank lines and returns what to write in their
-- place. 'Nothing' without an @inherit@.
insertAfterInherit :: ([Text] -> [Text]) -> Text -> Either Text (Maybe Text)
insertAfterInherit new content = do
  let scan = scanEbuild content
  missing "inherit" scan
  pure ((\n -> insertAfterLine n new content) <$> scInheritEnd scan)

insertAfterLine :: Int -> ([Text] -> [Text]) -> Text -> Text
insertAfterLine n new content = T.unlines (before <> new blanks <> rest)
  where
    (before, after) = splitAt n (T.lines content)
    (blanks, rest) = span T.null after

-- | Put lines directly above the top-level command that has the assignment.
insertAbove :: Assignment -> [Text] -> Text -> Text
insertAbove a new content = T.unlines (before <> new <> after)
  where
    (before, after) = splitAt place (T.lines content)
    place = maximum (0 : filter (< asLine a) (scBoundaries (scanEbuild content)))

-- | Put lines below the top-level command that has the assignment. The
-- function works as for 'insertAfterInherit'.
insertBelow :: Assignment -> ([Text] -> [Text]) -> Text -> Either Text Text
insertBelow a new content =
  case filter (>= asEndLine a) (scBoundaries (scanEbuild content)) of
    [] -> Left (unreadable (asLine a) (asName a) "its command does not end")
    ends -> Right (insertAfterLine (minimum ends) new content)

------------------------------------------------------------------------
-- Variables of the overlay
------------------------------------------------------------------------

ebuildKeywords :: Text -> Either Text [Text]
ebuildKeywords = readWords "KEYWORDS"

-- | Set @KEYWORDS@. White space between the same words is no change.
setKeywords :: [Text] -> Text -> Either Text Text
setKeywords toks =
  setVariable (T.unwords . T.words . assignedValue) "KEYWORDS" (T.unwords (map stripSurroundingQuotes toks))

-- | The @SLOT@ as written. An ebuild without one has slot @0@.
parseEbuildSlot :: Text -> Either Text Text
parseEbuildSlot content = maybe "0" T.strip <$> readVariable "SLOT" content

setSlotField :: Text -> Text -> Either Text Text
setSlotField = setVariable assignedValue "SLOT"

-- | The crate list of the first @CRATES@. pycargoebuild writes an empty one as
-- a single line break.
ebuildCrates :: Text -> Either Text [Text]
ebuildCrates = readWords "CRATES"

-- | Force @CRATES=""@ (tarball packaging), if the ebuild assigns it at all.
ensureEmptyCrates :: Text -> Either Text Text
ensureEmptyCrates content =
  maybe content (\a -> setAssignment assignedValue a "" content) <$> firstAssignment "CRATES" content

-- | The normalized @RUST_MIN_VER@. A value that is not a version is none.
ebuildRustMinVer :: Text -> Either Text (Maybe Text)
ebuildRustMinVer content = (>>= normalizeRustVersion . T.strip) <$> readVariable "RUST_MIN_VER" content

-- | Leave exactly one @RUST_MIN_VER@, with the normalized version.
ensureRustMinVer :: Text -> Text -> Either Text Text
ensureRustMinVer ver content =
  case normalizeRustVersion ver of
    Nothing -> Left ("invalid RUST_MIN_VER: " <> ver)
    Just norm -> ensureVariable "RUST_MIN_VER" [] norm content

-- | The @ASSETS_REV@ of an ebuild: the revision suffix of its assets release.
-- 'Left' for any value that is not a Gentoo revision suffix.
ebuildAssetsRev :: Text -> Either Text (Maybe Text)
ebuildAssetsRev content =
  readVariable "ASSETS_REV" content >>= \case
    Nothing -> Right Nothing
    Just value
      | Just digits <- T.stripPrefix "-r" value,
        not (T.null digits),
        T.all isDigit digits ->
          Right (Just value)
      | otherwise -> Left (assignmentLine "ASSETS_REV" value <> " is not a Gentoo revision suffix such as -r1")

-- | The first @SRC_URI@ assignment with the appends directly below it.
data SrcUriBlock = SrcUriBlock
  { suBefore :: [Text],
    -- | The lines of the values.
    suValues :: [Text],
    -- | Comments after the values.
    suComments :: [Text],
    suAfter :: [Text]
  }
  deriving (Eq, Show)

-- | 'Nothing' without a @SRC_URI@.
splitSrcUri :: Text -> Either Text (Maybe SrcUriBlock)
splitSrcUri content =
  assignmentsTo "SRC_URI" content >>= \case
    [] -> Right Nothing
    a : as -> do
      let block = a : adjacent a as
          (before, rest) = splitAt (asLine a - 1) (T.lines content)
      comments <- traverse alone block
      pure
        ( Just
            SrcUriBlock
              { suBefore = before,
                suValues = concatMap (T.lines . assignedValue) block,
                suComments = filter (not . T.null) comments,
                suAfter = drop (asEndLine (last block) - asLine a + 1) rest
              }
        )
  where
    adjacent prev = \case
      a : as | asOp a == AssignAppend, asLine a == asEndLine prev + 1 -> a : adjacent a as
      _ -> []
    -- The whole lines are replaced, so nothing else may be on them.
    alone a
      | not (T.null (T.strip (T.takeWhileEnd (/= '\n') (T.take (asStart a) content)))) = Left (shared a)
      | T.null after || "#" `T.isPrefixOf` after = Right after
      | otherwise = Left (shared a)
      where
        after = T.strip (T.takeWhile (/= '\n') (T.drop (asEnd a) content))
    shared a = unreadable (asLine a) "SRC_URI" "another command is on the same line"

-- | The ebuild with other lines in place of the block. Comments of the block
-- stay below them.
joinSrcUri :: SrcUriBlock -> [Text] -> Text
joinSrcUri block new = T.unlines (suBefore block <> new <> suComments block <> suAfter block)

-- | Remove every @CRAFT_LANGS@ assignment, with the blank line after it when
-- another one is before it.
dropCraftLangs :: Text -> Either Text Text
dropCraftLangs content = assignmentsTo "CRAFT_LANGS" content >>= foldr (\a rest -> rest >>= dropOne a) (Right content)
  where
    dropOne a text = do
      dropped <- dropAssignment a text
      pure $ case splitAt (asLine a - 1) (T.lines dropped) of
        (before, next : more)
          | T.null next, prev : _ <- reverse before, T.null prev -> T.unlines (before <> more)
        _ -> dropped

-- | Whether the ebuild lists languages for @mndz-cargo@.
hasCraftLangs :: Text -> Either Text Bool
hasCraftLangs content = not . all (T.null . T.strip . assignedValue) <$> assignmentsTo "CRAFT_LANGS" content

-- | The CPython slots that @PYTHON_COMPAT@ names one by one, such as @3.13@.
pythonCompatSlots :: Text -> Either Text [Text]
pythonCompatSlots content = mapMaybe (pythonCompatSlot . stripSurroundingQuotes) <$> arrayWords "PYTHON_COMPAT" content

-- | The slot of @python3_13@ is @3.13@. A free-threaded @python3_13t@ has none.
pythonCompatSlot :: Text -> Maybe Text
pythonCompatSlot element = do
  digits <- T.stripPrefix "python" element
  case T.splitOn "_" digits of
    parts@[_, _] | all (\n -> not (T.null n) && T.all isDigit n) parts -> Just (T.intercalate "." parts)
    _ -> Nothing

------------------------------------------------------------------------
-- Walking
------------------------------------------------------------------------

data Cursor = Cursor
  { cuOffset :: Int,
    cuLine :: Int,
    cuRest :: String,
    -- | The comments on the way here, newest first.
    cuComments :: [Range]
  }

advance :: Cursor -> Cursor
advance cur = case cuRest cur of
  [] -> cur
  c : cs -> cur {cuOffset = cuOffset cur + 1, cuLine = if c == '\n' then cuLine cur + 1 else cuLine cur, cuRest = cs}

advanceBy :: Int -> Cursor -> Cursor
advanceBy n cur
  | n <= 0 = cur
  | otherwise = advanceBy (n - 1) (advance cur)

skipBlanks :: Cursor -> Cursor
skipBlanks cur = case cuRest cur of
  c : _ | isBlank c -> skipBlanks (advance cur)
  '\\' : '\n' : _ -> skipBlanks (advanceBy 2 cur)
  _ -> cur

isBlank :: Char -> Bool
isBlank c = c == ' ' || c == '\t'

-- | The text between two cursors.
slice :: Cursor -> Cursor -> String
slice from to = take (cuOffset to - cuOffset from) (cuRest from)

-- | A step over something that has to end.
type Skip = Cursor -> Either Unclosed Cursor

data BlockKind
  = -- | The name, and the characters before the body.
    InFunction Text Int
  | InGroup
  | InIf
  | InLoop
  | InCase

data Block = Block BlockKind Int

data HereDoc = HereDoc
  { hdDelimiter :: String,
    hdStripTabs :: Bool,
    hdLine :: Int
  }

data Walk = Walk
  { waCursor :: Cursor,
    -- | The next word is the first of a command.
    waStart :: Bool,
    -- | The command runs only if an earlier one did what it should.
    waChained :: Bool,
    -- | The command goes on after the line end.
    waOpen :: Bool,
    -- | Between @[[@ and @]]@.
    waTest :: Bool,
    -- | The body of this function comes next.
    waFunction :: Maybe Text,
    waBlocks :: [Block],
    -- | Newest first.
    waFunctions :: [Function],
    -- | Newest first.
    waHereDocs :: [HereDoc]
  }

data Event
  = Assigned Found
  | Inherited
  | -- | A top-level command can start after this line.
    Boundary Int
  | -- | The closing parenthesis of a nested command list.
    Closed Cursor
  | -- | The end of the text.
    Ended Walk
  | Stopped Unclosed

scanEbuild :: Text -> Scan
scanEbuild content = go False (Scan [] Nothing [0] Nothing [] []) (walk Nothing (startAt (Cursor 0 1 (T.unpack content) [])))
  where
    go _ scan [] = scan {scFound = reverse (scFound scan)}
    -- An inherit counts once the end of its line is known to be a boundary.
    go pending scan (event : rest) = case event of
      Assigned found -> go pending scan {scFound = found : scFound scan} rest
      Inherited -> go True scan rest
      Boundary line ->
        go False scan {scBoundaries = line : scBoundaries scan, scInheritEnd = if pending then Just line else scInheritEnd scan} rest
      Closed _ -> go pending scan rest
      Ended w -> go pending scan {scComments = reverse (cuComments (waCursor w)), scFunctions = waFunctions w} rest
      Stopped unclosed -> go pending scan {scUnclosed = Just unclosed} rest

startAt :: Cursor -> Walk
startAt cur =
  Walk
    { waCursor = cur,
      waStart = True,
      waChained = False,
      waOpen = False,
      waTest = False,
      waFunction = Nothing,
      waBlocks = [],
      waFunctions = [],
      waHereDocs = []
    }

-- | Walk a list of commands: the whole text, or what follows the opening
-- parenthesis on the given line.
walk :: Maybe Int -> Walk -> [Event]
walk nested w = case cuRest cur of
  []
    | Block kind line : _ <- waBlocks w -> [Stopped (Unclosed line (blockName kind))]
    | HereDoc {hdLine = line} : _ <- waHereDocs w -> [Stopped (Unclosed line "a here-document")]
    | Just line <- nested -> [Stopped (Unclosed line "a parenthesis")]
    | otherwise -> Ended w : [Boundary (cuLine cur) | not (waOpen w || waTest w)]
  '\n' : _ -> case hereDocBodies (reverse (waHereDocs w)) (advance cur) of
    Left unclosed -> [Stopped unclosed]
    Right next
      | waOpen w || waTest w -> continue w {waCursor = next, waHereDocs = []}
      | otherwise ->
          [Boundary (cuLine next - 1) | null (waBlocks w), isNothing (waFunction w)]
            <> continue (command next) {waHereDocs = []}
  '\\' : '\n' : _ -> continue w {waCursor = advanceBy 2 cur}
  c : _ | isBlank c || c == '\r' -> continue (at 1)
  '#' : _ -> continue w {waCursor = skipComment cur}
  ';' : _ -> continue (command (advance cur))
  '&' : '&' : _ -> continue chained
  '|' : '|' : _ -> continue chained
  '&' : '>' : _ -> continue (at 2)
  '&' : _ -> continue (command (advance cur))
  '|' : _ -> continue (command (advance cur)) {waChained = True, waOpen = True}
  '(' : '(' : _
    | waStart w, not (waTest w) -> skipping (arithmetic (cuLine cur) (advanceBy 2 cur)) argument
  '(' : _ -> skipping (parenthesis cur) $ \next ->
    (argument next)
      { waStart = inCase,
        waFunction = Nothing,
        waFunctions = [Function name (between cur next) | Just name <- [waFunction w]] <> waFunctions w
      }
  ')' : _
    | inCase -> continue (command (advance cur))
    | Just _ <- nested, null (waBlocks w) -> [Closed (advance cur)]
    | otherwise -> continue (at 1)
  '<' : '<' : '<' : _ -> continue (at 3)
  '<' : '<' : '-' : _ | not (waTest w) -> hereDoc True (advanceBy 3 cur)
  '<' : '<' : _ | not (waTest w) -> hereDoc False (advanceBy 2 cur)
  c : _ | c == '<' || c == '>' -> continue (at 1)
  _
    | waStart w, not (waTest w), Just (name, op, value) <- assignmentAt cur -> assignment name op value
    | otherwise -> skipping (word cur) (wordEvents . fst)
  where
    cur = waCursor w
    continue = walk nested
    at n = w {waCursor = advanceBy n cur}
    -- The next command, in the same block.
    command next = w {waCursor = next, waStart = True, waChained = False, waOpen = False}
    chained
      | waTest w = at 2
      | otherwise = (command (advanceBy 2 cur)) {waChained = True, waOpen = True}
    -- A word that is not the first of its command.
    argument next = w {waCursor = next, waStart = False, waOpen = False}
    inCase = case waBlocks w of
      Block InCase _ : _ -> True
      _ -> False

    skipping :: Either Unclosed a -> (a -> Walk) -> [Event]
    skipping (Left unclosed) _ = [Stopped unclosed]
    skipping (Right next) f = eventsOf (f next)
    -- 'wordEvents' marks an inherit by staying on the first word.
    eventsOf next
      | isInherit next = Inherited : continue next
      | otherwise = continue next
    isInherit next =
      waStart w
        && not (waTest w)
        && null (waBlocks w)
        && not (waChained w)
        && isNothing (waFunction w)
        && slice cur (waCursor next) == "inherit"

    hereDoc strip start =
      let from = skipBlanks start
       in case word from of
            Left unclosed -> [Stopped unclosed]
            Right (end, _) ->
              let delimiter = filter (`notElem` ("'\"\\" :: String)) (slice from end)
               in continue (argument end) {waHereDocs = HereDoc delimiter strip (cuLine cur) : waHereDocs w}

    wordEvents next
      | waTest w = (argument next) {waTest = text /= "]]"}
      | not (waStart w) = (argument next) {waStart = inCase && text == "in"}
      | Just body <- functionBody next = (command body) {waFunction = Just (T.pack text)}
      | otherwise = case text of
          "function"
            | name <- skipBlanks next,
              Right (end, _) <- word name ->
                (command (fromMaybe end (functionBody end))) {waFunction = Just (T.pack (slice name end))}
          "{" -> enter (maybe InGroup (`InFunction` cuOffset next) (waFunction w))
          "if" -> enter InIf
          "do" -> enter InLoop
          "case" -> (argument next) {waBlocks = Block InCase (cuLine cur) : waBlocks w}
          "[[" -> (argument next) {waTest = True}
          _
            | Block kind _ : outer <- waBlocks w, text == closingWord kind -> (argument next) {waBlocks = outer, waFunctions = ended kind <> waFunctions w}
            | text `elem` ["then", "else", "elif", "while", "until", "time", "!"] -> command next
            | otherwise -> argument next
      where
        text = slice cur next
        enter kind = (command next) {waBlocks = Block kind (cuLine cur) : waBlocks w, waFunction = Nothing}
        ended = \case
          InFunction name start -> [Function name (start, cuOffset cur)]
          _ -> []

    assignment name op value
      | '(' : _ <- cuRest value = case parenthesis value of
          Left unclosed -> found (Left "its closing parenthesis is missing") <> [Stopped unclosed]
          Right end -> outside [Array name (cuLine cur) (between value end)] <> continue (argument end) {waStart = True}
      | otherwise = case assignedWord value of
          Left unclosed@(Unclosed _ what) -> found (Left (what <> " is never closed")) <> [Stopped unclosed]
          Right (end, result) -> found (result >>= standsAlone end) <> continue (argument end) {waStart = True}
      where
        found result = outside [either (Unreadable name (cuLine cur)) Readable result]
        outside fs
          | or [True | Just _ <- [nested]] || or [True | Block InFunction {} _ <- waBlocks w] = []
          | otherwise = map Assigned fs
        assignedWord from = case cuRest from of
          '"' : _ -> quoted DoubleQuoted <$> doubleQuotes (cuLine from) (advance from)
          '\'' : _ -> quoted SingleQuoted <$> singleQuotes (cuLine from) (advance from)
          _ -> do
            (end, partlyQuoted) <- word from
            pure
              ( end,
                if partlyQuoted
                  then Left "only part of the value is quoted"
                  else Right (make Unquoted from (cuOffset end) end)
              )
          where
            -- The cursor is behind the closing quote.
            quoted kind end
              | wordEnds end = (end, Right (make kind (advance from) (cuOffset end - 1) end))
              | otherwise = (either (const end) fst (word end), Left "text after the closing quote")
        make kind from to end =
          Assignment
            { asName = name,
              asOp = op,
              asRaw = T.pack (take (to - cuOffset from) (cuRest from)),
              asQuoting = kind,
              asLine = cuLine cur,
              asEndLine = cuLine end,
              asStart = cuOffset cur,
              asEnd = cuOffset end,
              asConditional = waChained w || not (null (waBlocks w))
            }
        -- @VAR=value command@ sets the variable for that command only.
        standsAlone end a
          | wordEnds after || commentFollows || isAssignment = Right a
          | otherwise = Left "a command follows the value"
          where
            after = skipBlanks end
            commentFollows = take 1 (cuRest after) == "#"
            isAssignment = or [True | Just _ <- [assignmentAt after]]

-- | Between an opening parenthesis and what follows the closing one.
between :: Cursor -> Cursor -> Range
between open end = (cuOffset open + 1, cuOffset end - 1)

closingWord :: BlockKind -> String
closingWord = \case
  InFunction {} -> "}"
  InGroup -> "}"
  InIf -> "fi"
  InLoop -> "done"
  InCase -> "esac"

blockName :: BlockKind -> Text
blockName = \case
  InFunction {} -> "a function"
  InGroup -> "a group"
  InIf -> "an if"
  InLoop -> "a loop"
  InCase -> "a case"

-- | The name, the operator and the start of the value, when an assignment
-- starts here. An element of an array is not a variable.
assignmentAt :: Cursor -> Maybe (Text, AssignOp, Cursor)
assignmentAt cur = case span isNameChar (cuRest cur) of
  (name@(c : _), rest)
    | not (isDigit c) -> case rest of
        '=' : _ -> Just (T.pack name, AssignSet, advanceBy (length name + 1) cur)
        '+' : '=' : _ -> Just (T.pack name, AssignAppend, advanceBy (length name + 2) cur)
        _ -> Nothing
  _ -> Nothing

isNameChar :: Char -> Bool
isNameChar c = isAscii c && (isAlphaNum c || c == '_')

-- | Behind the @()@ of a function definition.
functionBody :: Cursor -> Maybe Cursor
functionBody end = do
  afterOpen <- expect '(' (skipBlanks end)
  expect ')' (skipBlanks afterOpen)
  where
    expect c cur
      | take 1 (cuRest cur) == [c] = Just (advance cur)
      | otherwise = Nothing

skipComment :: Cursor -> Cursor
skipComment start = end {cuComments = (cuOffset start, cuOffset end) : cuComments end}
  where
    end = go start
    go cur = case cuRest cur of
      c : _ | c /= '\n' -> go (advance cur)
      _ -> cur

-- | Behind the bodies of here-documents, from the start of a line.
hereDocBodies :: [HereDoc] -> Skip
hereDocBodies [] cur = Right cur
hereDocBodies (doc : docs) cur = body cur >>= hereDocBodies docs
  where
    body from
      | null (cuRest from) = Left (Unclosed (hdLine doc) "a here-document")
      | strip line == hdDelimiter doc = Right next
      | otherwise = body next
      where
        line = takeWhile (/= '\n') (cuRest from)
        next = advanceBy (length line + 1) from
    strip = if hdStripTabs doc then dropWhile (== '\t') else id

-- | From an opening parenthesis to behind the closing one.
parenthesis :: Skip
parenthesis open = case last (walk (Just (cuLine open)) (startAt (advance open))) of
  Closed end -> Right end
  Stopped unclosed -> Left unclosed
  _ -> Left (Unclosed (cuLine open) "a parenthesis")

wordEnds :: Cursor -> Bool
wordEnds cur = maybe True isMeta (listToMaybe (cuRest cur))

isMeta :: Char -> Bool
isMeta c = c `elem` (" \t\r\n;&|<>()" :: String)

-- | Behind one word, and whether a part of it is quoted.
word :: Cursor -> Either Unclosed (Cursor, Bool)
word = go False
  where
    go quoted cur = case cuRest cur of
      '\\' : _ : _ -> go quoted (advanceBy 2 cur)
      '\'' : _ -> singleQuotes (cuLine cur) (advance cur) >>= go True
      '"' : _ -> doubleQuotes (cuLine cur) (advance cur) >>= go True
      '$' : '\'' : _ -> untilQuote '\'' True "a quote" (cuLine cur) (advanceBy 2 cur) >>= go True
      '`' : _ -> backticks cur >>= go quoted
      '$' : _ -> expansion False cur >>= go quoted
      -- A pattern list such as @!(a|b)@.
      c : '(' : _ | c `elem` ("?*+@!" :: String) -> parenthesis (advance cur) >>= go quoted
      c : _ | not (isMeta c) -> go quoted (advance cur)
      _ -> Right (cur, quoted)

-- | Behind the closing quote, from behind the opening one.
singleQuotes :: Int -> Skip
singleQuotes = untilQuote '\'' False "a quote"

backticks :: Skip
backticks cur = untilQuote '`' True "a command substitution" (cuLine cur) (advance cur)

untilQuote :: Char -> Bool -> Text -> Int -> Skip
untilQuote quote escapes what line = go
  where
    go cur = case cuRest cur of
      [] -> Left (Unclosed line what)
      '\\' : _ : _ | escapes -> go (advanceBy 2 cur)
      c : _
        | c == quote -> Right (advance cur)
        | otherwise -> go (advance cur)

doubleQuotes :: Int -> Skip
doubleQuotes line = go
  where
    go cur = case cuRest cur of
      [] -> Left (Unclosed line "a quote")
      '"' : _ -> Right (advance cur)
      '\\' : _ : _ -> go (advanceBy 2 cur)
      '`' : _ -> backticks cur >>= go
      '$' : _ -> expansion True cur >>= go
      _ -> go (advance cur)

-- | Behind the expansion that starts with this dollar sign.
expansion :: Bool -> Skip
expansion inQuotes cur = case cuRest cur of
  '$' : '(' : '(' : _ -> arithmetic (cuLine cur) (advanceBy 3 cur)
  '$' : '(' : _ -> parenthesis (advance cur)
  '$' : '{' : rest ->
    -- Inside double quotes, a single quote is text, except in a pattern.
    let operator = dropWhile (\c -> isNameChar c || c `elem` ("!#@*[]" :: String)) (drop 1 rest)
        quotes = not inQuotes || take 1 operator `elem` ["%", "/", "#", "^", ","]
     in braces quotes (cuLine cur) (advanceBy 2 cur)
  _ -> Right (advance cur)

braces :: Bool -> Int -> Skip
braces quotes line = go
  where
    go cur = case cuRest cur of
      [] -> Left (Unclosed line "a ${")
      '}' : _ -> Right (advance cur)
      '\\' : _ : _ -> go (advanceBy 2 cur)
      '"' : _ -> doubleQuotes (cuLine cur) (advance cur) >>= go
      '\'' : _ | quotes -> singleQuotes (cuLine cur) (advance cur) >>= go
      '`' : _ -> backticks cur >>= go
      '$' : _ -> expansion (not quotes) cur >>= go
      _ -> go (advance cur)

-- | Behind the @))@ of an arithmetic expression, from behind its @((@.
arithmetic :: Int -> Skip
arithmetic line = go (0 :: Int)
  where
    go depth cur = case cuRest cur of
      [] -> Left (Unclosed line "a parenthesis")
      ')' : ')' : _ | depth == 0 -> Right (advanceBy 2 cur)
      ')' : _ -> go (depth - 1) (advance cur)
      '(' : _ -> go (depth + 1) (advance cur)
      '\\' : _ : _ -> go depth (advanceBy 2 cur)
      '"' : _ -> doubleQuotes (cuLine cur) (advance cur) >>= go depth
      '$' : _ -> expansion False cur >>= go depth
      _ -> go depth (advance cur)
