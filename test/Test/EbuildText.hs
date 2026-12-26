{-# LANGUAGE OverloadedStrings #-}

-- | Reading and setting variables in ebuild text.
module Test.EbuildText (tests) where

import Control.Monad (forM_)
import Data.Text (Text)
import Data.Text qualified as T
import Test.Assert (assertEq, assertLeft, assertTrue)
import Test.Support (fromJson, referenceRows)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (testCase)
import Test.Tasty.QuickCheck
  ( Arbitrary (..),
    Gen,
    Property,
    checkCoverage,
    choose,
    chooseInt,
    conjoin,
    counterexample,
    cover,
    elements,
    forAllShrink,
    listOf1,
    resize,
    shrinkList,
    sublistOf,
    testProperty,
    vectorOf,
    (===),
    (==>),
  )
import Update.EbuildEdit
  ( AssignOp (..),
    Assignment (..),
    assignedValue,
    assignmentsTo,
    defaultAssetsHost,
    ebuildCrates,
    ebuildKeywords,
    ebuildRustMinVer,
    ensureCodexV8Overlay,
    ensureEmptyCrates,
    ensureRustMinVer,
    inEbuild,
    parseEbuildSlot,
    readVariable,
    replaceVariable,
    setAssetsRev,
    setKeywords,
    setSlotField,
  )

tests :: TestTree
tests =
  testGroup
    "EbuildText"
    [ testGroup
        "reading"
        [ testCase "every quoting form gives the same value" testForms,
          testCase "a value can span lines" testMultiLine,
          testCase "text in comments, quotes and functions is no assignment" testNoAssignment,
          testCase "a value that cannot be read is an error with its line" testUnreadable,
          testCase "an error names category, file and line" testInEbuild,
          testCase "bash gives the same values" testReference
        ],
      testGroup
        "setting"
        [ testCase "keywords keep the lines below" testSetKeywords,
          testCase "crates keep the lines below" testSetCrates,
          testCase "a slot on several lines is replaced as a whole" testSetSlot,
          testCase "one RUST_MIN_VER is left" testSetRustMinVer,
          testCase "a duplicate in a condition is refused" testConditionalDuplicate,
          testCase "an unreadable assignment is not replaced" testSetUnreadable
        ],
      testGroup
        "place of a new line"
        [ testCase "below a wrapped inherit" testPlaceWrapped,
          testCase "not in an if block" testPlaceCondition,
          testCase "not at a word that starts with inherit" testPlaceInherited,
          testCase "at the end without an inherit" testPlaceEnd,
          testCase "nowhere when the last command does not end" testPlaceOpen
        ],
      testGroup
        "Properties"
        [ testProperty "reading gives the value that was written" propRead,
          forSetters "only the assignment changes" propOnlyAssignment,
          forSetters "reading back gives what was set" propReadBack,
          forSetters "setting the current value changes nothing" propCurrent,
          forSetters "a second run changes nothing" propTwice,
          testGroup
            "a new assignment leaves the other lines alone"
            [testProperty (T.unpack (stVariable setter)) (propAdded setter) | setter <- setters, stAdds setter]
        ]
    ]

------------------------------------------------------------------------
-- Reading
------------------------------------------------------------------------

testForms :: IO ()
testForms =
  forM_ ["KEYWORDS=\"~amd64\"", "KEYWORDS='~amd64'", "KEYWORDS=~amd64", "KEYWORDS=\"~amd64\" # note", "\tKEYWORDS=~amd64 # \"arm\""] $ \line ->
    assertEq (T.unpack line) (Right ["~amd64"]) (ebuildKeywords (T.unlines ["EAPI=8", line, "SLOT=\"0\""]))

testMultiLine :: IO ()
testMultiLine = do
  assertEq "keywords" (Right ["~amd64", "~arm64"]) (ebuildKeywords "KEYWORDS=\"\n\t~amd64 ~arm64\n\"\nSLOT=\"0\"\n")
  assertEq "crates" (Right ["a@1", "b@2"]) (ebuildCrates "CRATES='\n\ta@1\n\tb@2\n' # list\n")
  assertEq "version before a comment" (Right (Just "1.88.0")) (ebuildRustMinVer "RUST_MIN_VER=\"1.88\" # from Cargo.toml\n")

testNoAssignment :: IO ()
testNoAssignment = do
  assertEq "comment" (Right "0") (parseEbuildSlot "# SLOT=\"1\"\nSLOT=\"0\"\n")
  assertEq "quoted value" (Right "0") (parseEbuildSlot "DESCRIPTION=\"\nSLOT=1\n\"\nSLOT=\"0\"\n")
  assertEq "function" (Right "0") (parseEbuildSlot "pkg_setup() {\n\tSLOT=\"1\"\n}\nSLOT=\"0\"\n")
  assertEq "here-document" (Right "0") (parseEbuildSlot "src_prepare() {\n\tcat <<-EOF\n\t}\n\tEOF\n}\nSLOT=\"0\"\n")
  assertEq "condition" (Right ["amd64"]) (ebuildKeywords "if [[ ${PV} != 9999 ]]; then\n\tKEYWORDS=\"amd64\"\nfi\n")

testUnreadable :: IO ()
testUnreadable =
  forM_
    [ ("KEYWORDS=\"~amd64\"${EXTRA}\n", "2: cannot read KEYWORDS: text after the closing quote"),
      ("KEYWORDS=~amd64\" ~arm64\"\n", "2: cannot read KEYWORDS: only part of the value is quoted"),
      ("KEYWORDS=( ~amd64 )\n", "2: cannot read KEYWORDS: the value is an array"),
      ("KEYWORDS=\"~amd64\n", "2: cannot read KEYWORDS: a quote is never closed"),
      ("KEYWORDS=\"~amd64\" emerge\n", "2: cannot read KEYWORDS: a command follows the value"),
      ("SLOT=\"0\n", "2: cannot read KEYWORDS: a quote is never closed")
    ]
    $ \(text, err) -> assertEq (T.unpack text) (Left err) (ebuildKeywords ("EAPI=8\n" <> text))

testInEbuild :: IO ()
testInEbuild = do
  let path = "/home/someone/overlay/dev-util/foo/foo-1.2.ebuild"
  assertEq "with a line" "dev-util/foo-1.2.ebuild:14: cannot read KEYWORDS: x" (inEbuild path "14: cannot read KEYWORDS: x")
  assertEq "without one" "dev-util/foo-1.2.ebuild: no SRC_URI" (inEbuild path "no SRC_URI")

-- | Joined parts are refused. Everything else has bash's value.
testReference :: IO ()
testReference = do
  rows <- referenceRows "assignments.tsv"
  assertTrue "has rows" (length rows > 60)
  forM_ rows $ \case
    [text, variable, value]
      | fromJson text `elem` joined -> do
          err <- assertLeft (T.unpack text) (assignmentsTo variable (fromJson text))
          assertTrue (T.unpack err) (("cannot read " <> variable) `T.isInfixOf` err)
      | otherwise -> assertEq (T.unpack text) (Right (fromJson value)) (finalValue <$> assignmentsTo variable (fromJson text))
    row -> assertEq "three columns" 3 (length row)
  where
    joined = ["V=\"a\"${PV}\n", "V='a'\"b\"\n", "V=a\"b\"\n", "V=\"a\"b\n"] :: [Text]
    finalValue = foldl' (\old a -> (if asOp a == AssignSet then "" else old) <> assignedValue a) ""

------------------------------------------------------------------------
-- Setting
------------------------------------------------------------------------

testSetKeywords :: IO ()
testSetKeywords =
  forM_ [("KEYWORDS='amd64'", ""), ("KEYWORDS=amd64", ""), ("KEYWORDS=\"amd64\" # tested", " # tested"), ("KEYWORDS=\"\n\tamd64\n\" # tested", " # tested")] $ \(line, comment) ->
    assertEq
      (T.unpack line)
      (Right (T.unlines ["EAPI=8", "KEYWORDS=\"~amd64\"" <> comment, bdepend]))
      (setKeywords ["~amd64"] (T.unlines ["EAPI=8", line, bdepend]))
  where
    bdepend = "BDEPEND=\"\n\tapp-arch/zstd\n\""

testSetCrates :: IO ()
testSetCrates =
  forM_ [("CRATES='a@1'", ""), ("CRATES=a@1", ""), ("CRATES=\"\n\ta@1\n\" # list", " # list")] $ \(line, comment) ->
    assertEq
      (T.unpack line)
      (Right (T.unlines ["CRATES=\"\"" <> comment, "", "inherit cargo", "", "SRC_URI=\"", "\thttps://example.org/a", "\""]))
      (ensureEmptyCrates (T.unlines [line, "", "inherit cargo", "", "SRC_URI=\"", "\thttps://example.org/a", "\""]))

testSetSlot :: IO ()
testSetSlot =
  assertEq
    "whole value"
    (Right "SLOT=\"1.3.14\"\nIUSE=\"a b\"\n")
    (setSlotField "1.3.14" "SLOT=\"\n\t0\n\"\nIUSE=\"a b\"\n")

testSetRustMinVer :: IO ()
testSetRustMinVer =
  assertEq
    "first one kept"
    (Right "RUST_MIN_VER=\"1.90.0\" # floor\ninherit cargo\n")
    (ensureRustMinVer "1.90" "RUST_MIN_VER='1.80.0' # floor\ninherit cargo\nRUST_MIN_VER=1.85.0\n")

testConditionalDuplicate :: IO ()
testConditionalDuplicate =
  assertEq
    "named"
    (Left "3: RUST_MIN_VER is assigned again in a condition")
    (ensureRustMinVer "1.90" "RUST_MIN_VER=\"1.80.0\"\nif true; then\n\tRUST_MIN_VER=\"1.85.0\"\nfi\n")

testSetUnreadable :: IO ()
testSetUnreadable = do
  assertEq "keywords" (Left "1: cannot read KEYWORDS: text after the closing quote") (setKeywords ["~amd64"] "KEYWORDS=\"~amd64\"${EXTRA}\n")
  assertEq "crates" (Left "2: cannot read CRATES: a quote is never closed") (ensureEmptyCrates "EAPI=8\nCRATES=\"\n\ta@1\n")

------------------------------------------------------------------------
-- Place of a new line
------------------------------------------------------------------------

testPlaceWrapped :: IO ()
testPlaceWrapped =
  assertEq
    "after both lines"
    (Right "EAPI=8\ninherit cargo \\\n\txdg\n\nKEYWORDS=\"~amd64\"\nDESCRIPTION=\"x\"\n")
    (setKeywords ["~amd64"] "EAPI=8\ninherit cargo \\\n\txdg\n\nDESCRIPTION=\"x\"\n")

testPlaceCondition :: IO ()
testPlaceCondition = do
  assertEq
    "after the inherit before it"
    (Right "inherit cargo\nKEYWORDS=\"~amd64\"\nif [[ ${PV} == 9999 ]]; then\n\tinherit git-r3\nfi\n")
    (setKeywords ["~amd64"] "inherit cargo\nif [[ ${PV} == 9999 ]]; then\n\tinherit git-r3\nfi\n")
  assertEq
    "at the end when there is no other"
    (Right "if [[ ${PV} == 9999 ]]; then\n\tinherit git-r3\nfi\n\nKEYWORDS=\"~amd64\"\n")
    (setKeywords ["~amd64"] "if [[ ${PV} == 9999 ]]; then\n\tinherit git-r3\nfi\n")

testPlaceInherited :: IO ()
testPlaceInherited =
  assertEq
    "after the command"
    (Right "inherit cargo\nKEYWORDS=\"~amd64\"\nDESCRIPTION=\"x\"\ninherited=1\n")
    (setKeywords ["~amd64"] "inherit cargo\nDESCRIPTION=\"x\"\ninherited=1\n")

testPlaceEnd :: IO ()
testPlaceEnd =
  assertEq "at the end" (Right "EAPI=8\nDESCRIPTION=\"x\"\n\nSLOT=\"1\"\n") (setSlotField "1" "EAPI=8\nDESCRIPTION=\"x\"")

testPlaceOpen :: IO ()
testPlaceOpen =
  assertEq "refused" (Left "no place for a new SLOT line: the last command does not end") (setSlotField "1" "EAPI=8\ntrue &&\n")

------------------------------------------------------------------------
-- Ebuilds for the properties
------------------------------------------------------------------------

data Form = Double | Single | Unquoted
  deriving (Bounded, Enum, Eq, Show)

-- | How one assignment is written, and what is around it.
data Layout = Layout
  { laBefore :: [Text],
    laIndent :: Text,
    laForm :: Form,
    laComment :: Text,
    laAfter :: [Text],
    laFinalNewline :: Bool
  }
  deriving (Show)

instance Arbitrary Layout where
  arbitrary =
    Layout
      <$> (surroundings >>= sublistOf)
      <*> elements ["", "\t", "  "]
      <*> elements [minBound ..]
      <*> elements ["", "", " # note", "\t# KEYWORDS=\"arm\" it's"]
      <*> (surroundings >>= sublistOf)
      <*> elements [True, True, False]
    where
      surroundings = do
        n <- chooseInt (0, 6)
        vectorOf n (elements snippets)
  shrink la =
    [la {laBefore = before} | before <- shrinkList (const []) (laBefore la)]
      <> [la {laAfter = after} | after <- shrinkList (const []) (laAfter la)]
      <> [la {laIndent = ""} | laIndent la /= ""]
      <> [la {laComment = ""} | laComment la /= ""]
      <> [la {laForm = Double} | laForm la /= Double]
      <> [la {laFinalNewline = True} | not (laFinalNewline la)]

-- | Whole commands that name the variables of the tests without setting them.
snippets :: [Text]
snippets =
  [ "",
    "EAPI=8",
    "# KEYWORDS=\"arm\" SLOT=\"9\" CRATES=\"x\" RUST_MIN_VER=\"1.0.0\"",
    "DESCRIPTION=\"Sets\nKEYWORDS=arm\nSLOT=9\nRUST_MIN_VER='1.0.0'\n\"",
    "HOMEPAGE='https://example.org/?q=\"\nCRATES=\"x\"'",
    "inherit cargo \\\n\txdg",
    "inherited=1",
    "if [[ ${PV} == *9999 ]]; then\n\tinherit git-r3\nfi",
    "BDEPEND=\"\n\t>=dev-lang/rust-1.80\n\tdev-util/foo\n\"",
    "src_install() {\n\tlocal SLOT=\"7\"\n\tKEYWORDS=\"none\"\n\tdefault\n}",
    "src_prepare() {\n\tcat > \"${T}/x\" <<-EOF || die\n\t\tCRATES=\"no\n\tEOF\n}",
    "S=${WORKDIR}/${P}",
    "RESTRICT=mirror\\ test # \"quoted"
  ]

-- | The part before the assignment, the assignment, and the part behind it.
-- 'Nothing' leaves the assignment out.
ebuild :: Layout -> Maybe Text -> Text
ebuild la assignment
  | laFinalNewline la = text
  | otherwise = T.dropWhileEnd (== '\n') text
  where
    text = T.unlines (laBefore la <> [laIndent la <> line <> laComment la | Just line <- [assignment]] <> laAfter la)

-- | An assignment of the value in the form. The value must fit the form.
written :: Form -> Text -> [Text] -> Text
written form variable value = variable <> "=" <> quoted
  where
    quoted = case form of
      Double -> "\"" <> T.concat (map (escape "\"\\") value) <> "\""
      Single -> "'" <> T.concat value <> "'"
      Unquoted -> T.concat (map (escape " \"\\#'()") value)
    escape special piece
      | "$" `T.isPrefixOf` piece = piece
      | otherwise = T.concatMap (\c -> if c `elem` (special :: String) then T.pack ['\\', c] else T.singleton c) piece

-- | Pieces of a value that the form can hold.
genValue :: Form -> Gen [Text]
genValue form = resize 8 (listOf1 (elements (filter fits pieces)))
  where
    pieces = ["~amd64", "-*", "a@1.2-r3", "${PV}", "$(ver_cut 1-2)", "SLOT=3", " ", " ", "\n\t", "\t", "#", "'", "\"", "\\", "(x)"]
    fits piece = case form of
      Double -> True
      Single -> piece /= "'"
      Unquoted -> piece `notElem` ["\n\t", "\t"]

forLayout :: (Layout -> [Text] -> Property) -> Property
forLayout law = forAllShrink generate reduce (uncurry law)
  where
    generate = do
      la <- arbitrary
      value <- genValue (laForm la)
      pure (la, value)
    reduce (la, value) = [(la', value) | la' <- shrink la, laForm la' == laForm la] <> [(la, value') | value' <- shrinkList (const []) value]

propRead :: Property
propRead = checkCoverage $ forLayout $ \la value ->
  let text = ebuild la (Just (written (laForm la) "SLOT" value))
   in cover 20 (laForm la == Double) "double quotes" $
        cover 20 (laForm la == Single) "single quotes" $
          cover 20 (laForm la == Unquoted) "no quotes" $
            cover 25 (laComment la /= "") "comment" $
              cover 10 (any (T.any (== '\n')) value) "several lines" $
                counterexample (T.unpack text) (readVariable "SLOT" text === Right (Just (T.concat value)))

------------------------------------------------------------------------
-- Laws for every setter
------------------------------------------------------------------------

data Setter = Setter
  { stVariable :: Text,
    -- | Values that it can set.
    stValue :: Gen Text,
    stSet :: Text -> Text -> Either Text Text,
    -- | It adds the variable to an ebuild without it.
    stAdds :: Bool
  }

setters :: [Setter]
setters =
  [ Setter "KEYWORDS" keywords (setKeywords . T.words) True,
    Setter "SLOT" (elements ["0", "1", "1.3.14", "0/2"]) setSlotField True,
    Setter "CRATES" (pure "") (const ensureEmptyCrates) False,
    Setter "RUST_MIN_VER" version ensureRustMinVer True,
    Setter "ASSETS_REV" (elements ["-r1", "-r2", "-r10"]) (setAssetsRev defaultAssetsHost "foo" . Just) True,
    Setter "RUSTY_V8_VER" version (\ver -> ensureCodexV8Overlay ver Nothing Nothing) True,
    Setter "GROK_BOT_COMMIT" (T.pack <$> vectorOf 40 (elements "0123456789abcdef")) (replaceVariable "GROK_BOT_COMMIT") False
  ]
  where
    keywords = T.unwords <$> resize 4 (listOf1 (elements ["amd64", "~amd64", "~arm64", "-*"]))
    version = T.intercalate "." . map (T.pack . show) <$> vectorOf 3 (choose (0 :: Int, 200))

forSetters :: String -> (Setter -> Property) -> TestTree
forSetters name law = testGroup name [testProperty (T.unpack (stVariable setter)) (law setter) | setter <- setters]

-- | An ebuild with some value, and another value to set.
forSetter :: Setter -> (Layout -> [Text] -> Text -> Property) -> Property
forSetter setter law = forLayout $ \la old ->
  forAllShrink (stValue setter) (const []) $ \new ->
    T.words (T.concat old) /= T.words new ==> law la old new

-- | A final newline can be added.
sameText :: Either Text Text -> Text -> Property
sameText result expected = counterexample (T.unpack expected) (fmap ended result === Right (ended expected))
  where
    ended = T.unlines . T.lines

propOnlyAssignment :: Setter -> Property
propOnlyAssignment setter = forSetter setter $ \la old new ->
  stSet setter new (ebuild la (Just (written (laForm la) variable old)))
    `sameText` ebuild la (Just (written Double variable [new]))
  where
    variable = stVariable setter

propReadBack :: Setter -> Property
propReadBack setter = forSetter setter $ \la old new ->
  (stSet setter new (ebuild la (Just (written (laForm la) variable old))) >>= readVariable variable) === Right (Just new)
  where
    variable = stVariable setter

propCurrent :: Setter -> Property
propCurrent setter = forLayout $ \la _ ->
  forAllShrink (stValue setter) (const []) $ \value ->
    let text = ebuild la (Just (written (laForm la) (stVariable setter) [value]))
     in stSet setter value text `sameText` text

propTwice :: Setter -> Property
propTwice setter = forSetter setter $ \la old new ->
  let once = stSet setter new (ebuild la (Just (written (laForm la) (stVariable setter) old)))
   in (once >>= stSet setter new) === once

propAdded :: Setter -> Property
propAdded setter = forLayout $ \la _ ->
  forAllShrink (stValue setter) (const []) $ \new ->
    let text = ebuild la Nothing
        result = stSet setter new text
        line = written Double (stVariable setter) [new]
        added = either (const []) (filter (== line) . T.lines) result
     in counterexample (show result) $
          conjoin
            [ (filter ((&&) <$> (/= line) <*> not . T.null) . T.lines <$> result) === Right (filter (not . T.null) (T.lines text)),
              length added === 1,
              (map asConditional <$> (result >>= assignmentsTo (stVariable setter))) === Right [False]
            ]
