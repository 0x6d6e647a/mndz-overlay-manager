#!/usr/bin/env -S runghc --ghc-arg=-package-env=-
{-# LANGUAGE GHC2024 #-}

-- | Checks test coverage against the floors in @.config/coverage.floors@.
--
-- @scripts/coverage@ calls it twice. @hpc-filters@ runs before the tests: it
-- validates the floor file and prints the arguments that make @hpc@ score the
-- right modules. @check@ runs after the reports: it prints the table, writes
-- @coverage/summary.json@, and fails when coverage breaks a rule.
--
-- As a script it can use only the packages that ship with GHC. The test suite
-- compiles it as a module too, for @Test.CoverageGate@.
module CoverageGate
  ( main,
    gate,
    Count (..),
    Counts (..),
    Metric (..),
    Policy (..),
    Listing (..),
    Failure (..),
    failures,
    raises,
  )
where

import Control.Exception
  ( ErrorCall (..),
    Exception,
    Handler (..),
    IOException,
    catches,
    evaluate,
    handle,
    throwIO,
  )
import Control.Monad (unless, when)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BSC
import Data.Char (isDigit, isSpace)
import Data.Either (partitionEithers)
import Data.Foldable (fold, for_)
import Data.List (intercalate, isSuffixOf, sortOn, stripPrefix)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, listToMaybe, mapMaybe)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Time (defaultTimeLocale, formatTime, getZonedTime)
import Data.Traversable (for)
import Distribution.Fields (Field (..), FieldLine (..), Name (..), SectionArg (..), readFields)
import Distribution.Parsec.Position (Position, positionRow)
import System.Console.GetOpt (ArgDescr (..), ArgOrder (..), OptDescr (..), getOpt, usageInfo)
import System.Directory (doesDirectoryExist, doesFileExist, listDirectory, renameFile)
import System.Environment (getArgs)
import System.Exit (exitFailure)
import System.FilePath ((</>))
import System.IO (Handle, hFlush, hPutStrLn, readFile', stderr, stdout)
import Text.Read (readMaybe)
import Trace.Hpc.Mix (BoxLabel (..), Mix (..), readMix)
import Trace.Hpc.Tix (Tix (..), TixModule, readTix, tixModuleHash, tixModuleName, tixModuleTixs)

-- Rules. They are not measurements, so relaxing one loosens the gate.

-- | A metric may be this many points above its floor before the floor has to
-- go up.
maxDistance :: Rational
maxDistance = 1

-- | A suggested floor is at least this many points below the measured value.
suggestionMargin :: Rational
suggestionMargin = 1 / 10

-- | An exception has to go once its module is this many points above the
-- per-module floor.
exceptionMargin :: Rational
exceptionMargin = 5

-- | The flavor that the floors apply to.
gateFlavor :: String
gateFlavor = "coverage-dev"

-- Files, relative to the repository root.

floorFile, packageFile, summaryFile, recordFile, htmlReport :: FilePath
floorFile = ".config/coverage.floors"
packageFile = "mndz-overlay-manager.cabal"
summaryFile = "coverage/summary.json"
recordFile = "coverage/last-pass"
htmlReport = "coverage/html/hpc_index.html"

-- | The rows of the table, with the coverage file of each. Overall is first.
rows :: [(String, FilePath)]
rows =
  [ ("Overall", "coverage/tix/overall.tix"),
    ("Unit", "coverage/tix/unit.tix"),
    ("Integration", "coverage/tix/integration.tix")
  ]

------------------------------------------------------------------------
-- Commands
------------------------------------------------------------------------

main :: IO ()
main = do
  passed <- getArgs >>= gate stdout stderr
  unless passed exitFailure

-- | Problems that end a command. Each one is reported as its own error.
newtype Stop = Stop [String]
  deriving stock (Show)

instance Exception Stop

data Options = Options {optRoot :: FilePath, optFlavor :: String}

-- | Runs one command. Results go to the first handle and problems to the
-- second. Returns whether the command passed.
gate :: Handle -> Handle -> [String] -> IO Bool
gate out err args =
  run
    `catches` [ Handler $ \(Stop problems) -> stopped problems,
                Handler $ \e -> stopped [show (e :: IOException)]
              ]
  where
    stopped problems = False <$ for_ problems (hPutStrLn err . ("error: " <>))
    run = case getOpt Permute options args of
      (edits, [command], [])
        | opts <- foldl' (flip id) (Options "." gateFlavor) edits,
          optFlavor opts `elem` [gateFlavor, "coverage-release"] ->
            case command of
              "hpc-filters" -> True <$ hpcFilters out (optRoot opts)
              "check" -> check out err (optRoot opts) (optFlavor opts)
              _ -> throwIO (Stop [usage])
      _ -> throwIO (Stop [usage])
    usage = usageInfo "usage: scripts/CoverageGate.hs (hpc-filters | check) [options]" options
    options =
      [ Option [] ["root"] (ReqArg (\dir opts -> opts {optRoot = dir}) "DIR") "repository root (default: the current directory)",
        Option [] ["flavor"] (ReqArg (\name opts -> opts {optFlavor = name}) "FLAVOR") "coverage-dev (default) or coverage-release"
      ]

-- | Prints the arguments that make @hpc@ score the library without the
-- excluded modules, one on each line.
hpcFilters :: Handle -> FilePath -> IO ()
hpcFilters out root = do
  (package, policy) <- readInputs root
  hPutStrLn out ("--include=" <> libraryUnit package <> ":")
  for_ (listed Excluded policy) $ hPutStrLn out . ("--exclude=" <>)

-- | Prints the table and writes the summary. In the gate flavor it also runs
-- the checks and returns whether all of them passed.
check :: Handle -> Handle -> FilePath -> String -> IO Bool
check out err root flavor = do
  (package, policy) <- readInputs root
  measured <- readCoverage root flavor package policy
  let overall = fromMaybe Map.empty (lookup "Overall" measured)
      totals = fmap fold <$> measured
      enforced = flavor == gateFlavor
  when (Map.null overall) $
    throwIO (Stop ["no coverage data for the library " <> libraryUnit package])
  writeFile (root </> summaryFile) (summary flavor enforced policy totals)
  hPutStrLn out (table policy totals)
  case failures policy (libraryModules package) overall of
    _ | not enforced -> do
      hPutStrLn out $
        "The coverage floors apply to " <> gateFlavor <> ". This " <> flavor <> " run only reports."
      pure True
    [] -> do
      writeRecord (root </> recordFile) overall
      hPutStrLn out ("Every coverage check passed (floors: " <> floorFile <> ").")
      pure True
    failed -> do
      record <- readRecord (root </> recordFile)
      -- The table comes first when both handles lead to the same terminal.
      hFlush out
      hPutStrLn err (explain policy overall record failed)
      pure False

------------------------------------------------------------------------
-- The package file and the floor file
------------------------------------------------------------------------

type ModuleName = String

data Package = Package
  { -- | The name GHC gives the library, which prefixes its coverage data.
    libraryUnit :: String,
    libraryModules :: Set ModuleName
  }

-- | What the floor file can say about a module.
data Listing = Excepted | Excluded | Unscored
  deriving stock (Eq, Show)

-- | The contents of the floor file. Floors are percentages.
data Policy = Policy
  { expressionsFloor :: Rational,
    alternativesFloor :: Rational,
    moduleFloor :: Rational,
    listings :: Map ModuleName Listing
  }
  deriving stock (Eq, Show)

listed :: Listing -> Policy -> [ModuleName]
listed listing = Map.keys . Map.filter (== listing) . listings

readInputs :: FilePath -> IO (Package, Policy)
readInputs root = do
  package <- readFile_ packageFile >>= orStop . parsePackage
  policy <- readFile_ floorFile >>= orStop . parsePolicy (libraryModules package)
  pure (package, policy)
  where
    readFile_ path = do
      exists <- doesFileExist (root </> path)
      unless exists $ throwIO (Stop [path <> " is missing"])
      BS.readFile (root </> path)
    orStop = either (throwIO . Stop) pure

parseFields :: FilePath -> BS.ByteString -> Either [String] [Field Position]
parseFields path = either (Left . pure . located) Right . readFields
  where
    -- The parser's message starts with a quoted source name, then the line.
    located e = path <> ": " <> unwords (lines (dropWhile (/= '(') (show e)))

parsePackage :: BS.ByteString -> Either [String] Package
parsePackage contents = do
  fields <- parseFields packageFile contents
  let value name = listToMaybe [text ls | field@(Field _ ls) <- fields, nameOf field == name]
      modules =
        [ name
        | section@(Section _ [] body) <- fields,
          nameOf section == "library",
          field@(Field _ ls) <- body,
          nameOf field `elem` ["exposed-modules", "other-modules"],
          name <- words (map (\c -> if c == ',' then ' ' else c) (text ls))
        ]
  case (value "name", value "version") of
    (Just name, Just version)
      | not (null modules) ->
          Right (Package (name <> "-" <> version <> "-inplace") (Set.fromList modules))
    _ -> Left [packageFile <> " has no name, version, or library modules"]

-- | One valid entry of the floor file.
data Entry = Floor String Rational | Listed ModuleName Listing

parsePolicy :: Set ModuleName -> BS.ByteString -> Either [String] Policy
parsePolicy known contents = do
  fields <- parseFields floorFile contents
  let (invalid, entries) = partitionEithers (map (parseEntry known) fields)
      floors = Map.fromList [(name, value) | (_, Floor name value) <- entries]
      keys = map (entryKey . snd) entries
      repeated =
        [ (row, "repeated entry " <> show key)
        | (index, (row, _), key) <- zip3 [0 ..] entries keys,
          key `elem` take index keys
        ]
      problems =
        [floorFile <> ":" <> show row <> ": " <> problem | (row, problem) <- sortOn fst (invalid <> repeated)]
          <> [floorFile <> ": missing entry " <> show name | name <- floorNames, name `notElem` map nameOf fields]
      policy =
        Policy
          <$> Map.lookup "expressions" floors
          <*> Map.lookup "alternatives" floors
          <*> Map.lookup "module-expressions" floors
          <*> pure (Map.fromList [(name, listing) | (_, Listed name listing) <- entries])
  case policy of
    Just valid | null problems -> Right valid
    _ -> Left problems
  where
    entryKey = \case
      Floor name _ -> name
      Listed name _ -> name

floorNames :: [String]
floorNames = ["expressions", "alternatives", "module-expressions"]

-- | An entry or a problem, with its line.
parseEntry :: Set ModuleName -> Field Position -> Either (Int, String) (Int, Entry)
parseEntry known field = either (Left . (row,)) (Right . (row,)) entry
  where
    row = case field of
      Field (Name position _) _ -> positionRow position
      Section (Name position _) _ _ -> positionRow position
    name = nameOf field
    entry = case field of
      Field _ ls | name `elem` floorNames -> Floor name <$> parseFloor (text ls)
      Section _ args body | Just listing <- lookup name listingNames -> do
        moduleName <- case args of
          [SecArgName _ arg] -> Right (BSC.unpack arg)
          _ -> Left (show name <> " needs one module name")
        unless (moduleName `Set.member` known) $
          Left (packageFile <> " has no library module " <> show moduleName)
        case body of
          [reason@(Field _ ls)] | nameOf reason == "reason", not (all isSpace (text ls)) -> Right ()
          _ -> Left (show name <> " needs a reason, and nothing else, for " <> moduleName)
        Right (Listed moduleName listing)
      Section {} | name `elem` floorNames -> Left ("unknown entry " <> show name <> ": a floor needs a colon")
      _ -> Left ("unknown entry " <> show name)
    listingNames = [("exception", Excepted), ("excluded", Excluded), ("unscored", Unscored)]
    parseFloor value = case readDecimal value of
      Nothing -> Left (show name <> " is not a number: " <> show value)
      Just number
        | number > 100 -> Left (show name <> " is not between 0 and 100: " <> value)
        | otherwise -> Right number

nameOf :: Field ann -> String
nameOf = \case
  Field (Name _ name) _ -> BSC.unpack name
  Section (Name _ name) _ _ -> BSC.unpack name

text :: [FieldLine ann] -> String
text ls = unwords [BSC.unpack line | FieldLine _ line <- ls]

-- | Reads plain decimals such as @83@ and @83.0@ exactly.
readDecimal :: String -> Maybe Rational
readDecimal value = case break (== '.') value of
  (whole, "") | digits whole -> Just (fromInteger (read whole))
  (whole, '.' : part)
    | digits whole,
      digits part ->
        Just (fromInteger (read (whole <> part)) / 10 ^ length part)
  _ -> Nothing
  where
    digits s = not (null s) && all isDigit s

------------------------------------------------------------------------
-- Counts
------------------------------------------------------------------------

data Count = Count {covered :: !Int, total :: !Int}
  deriving stock (Eq, Show)

instance Semigroup Count where
  Count c1 t1 <> Count c2 t2 = Count (c1 + c2) (t1 + t2)

instance Monoid Count where
  mempty = Count 0 0

data Counts = Counts
  { expressions :: !Count,
    alternatives :: !Count,
    booleans :: !Count
  }
  deriving stock (Eq, Show)

instance Semigroup Counts where
  Counts e1 a1 b1 <> Counts e2 a2 b2 = Counts (e1 <> e2) (a1 <> a2) (b1 <> b2)

instance Monoid Counts where
  mempty = Counts mempty mempty mempty

-- | The scored modules of every row with their counts. A module without
-- coverage data is missing from the result.
readCoverage :: FilePath -> String -> Package -> Policy -> IO [(String, Map ModuleName Counts)]
readCoverage root flavor package policy = do
  dirs <- mixDirs (root </> "dist" </> flavor)
  tixes <- for rows $ traverse readScored
  let modules = Map.fromList [(tixModuleName tix, tix) | (_, scored) <- tixes, (_, tix) <- scored]
  mixes <- for modules $ \tix -> orStale (readMix dirs (Right tix))
  for tixes . traverse $ \scored ->
    Map.fromList <$> for scored (\(name, tix) -> (name,) <$> count mixes tix)
  where
    -- The modules of one coverage file that count, by their plain names.
    readScored path = do
      contents <- readTix (root </> path)
      Tix modules <- maybe (throwIO (Stop ["cannot read " <> path])) (orStale . evaluate) contents
      pure
        [ (name, tix)
        | tix <- modules,
          Just name <- [stripPrefix (libraryUnit package <> "/") (tixModuleName tix)],
          Map.lookup name (listings policy) /= Just Excluded
        ]
    count :: Map String Mix -> TixModule -> IO Counts
    count mixes tix = case Map.lookup (tixModuleName tix) mixes of
      Just (Mix _ _ hash _ entries)
        | hash == tixModuleHash tix -> pure (countTicks (zip (map snd entries) (tixModuleTixs tix)))
      _ -> stale ("the runs disagree on " <> tixModuleName tix)
    orStale :: IO a -> IO a
    orStale = handle $ \(ErrorCall problem) -> stale problem
    stale :: String -> IO a
    stale problem =
      throwIO (Stop ["the coverage data does not fit the build: " <> problem <> ". Try `just clean " <> flavor <> "`."])

-- | Every directory under a build tree that describes the instrumented code.
mixDirs :: FilePath -> IO [FilePath]
mixDirs dir = do
  names <- listDirectory dir
  fmap concat . for names $ \name -> do
    let path = dir </> name
    doesDirectoryExist path >>= search path
  where
    search path isDir
      | not isDir = pure []
      | "/hpc/vanilla/mix" `isSuffixOf` path = pure [path]
      | otherwise = mixDirs path

-- | Counts the way @hpc report@ does. A condition is covered once it was both
-- true and false. Its two outcomes are neighbors in the data.
countTicks :: [(BoxLabel, Integer)] -> Counts
countTicks = go mempty
  where
    go !counts = \case
      (ExpBox isAlternative, ticks) : rest ->
        let hit = one (ticks > 0)
         in go (counts <> mempty {expressions = hit, alternatives = if isAlternative then hit else mempty}) rest
      (BinBox _ True, yes) : (BinBox _ False, no) : rest ->
        go (counts <> mempty {booleans = one (yes > 0 && no > 0)}) rest
      _ : rest -> go counts rest
      [] -> counts
    one hit = Count (fromEnum hit) 1

------------------------------------------------------------------------
-- Checks
------------------------------------------------------------------------

-- | The metrics that have an Overall floor.
data Metric = Expressions | Alternatives
  deriving stock (Bounded, Enum, Eq, Show)

ofMetric :: Metric -> Counts -> Count
ofMetric = \case
  Expressions -> expressions
  Alternatives -> alternatives

floorOf :: Metric -> Policy -> Rational
floorOf = \case
  Expressions -> expressionsFloor
  Alternatives -> alternativesFloor

metricName :: Metric -> String
metricName = \case
  Expressions -> "expressions"
  Alternatives -> "alternatives"

data Failure
  = -- | Overall coverage of the metric is below its floor.
    BelowFloor Metric Count
  | -- | Overall coverage of the metric outgrew its floor.
    AboveFloor Metric Count
  | -- | The module is below the per-module floor and not an exception.
    ModuleBelowFloor ModuleName Count
  | -- | The exception is no longer needed.
    NeedlessException ModuleName Count
  | -- | The library module is neither scored nor listed.
    NoCoverageData ModuleName
  | -- | The module is listed as unscored, but it is scored.
    HasCoverageData ModuleName
  deriving stock (Eq, Show)

-- | Every broken rule, given the modules of the library and the counts of the
-- scored ones.
failures :: Policy -> Set ModuleName -> Map ModuleName Counts -> [Failure]
failures policy known scored =
  concat
    [ concatMap overallFailures [minBound ..],
      concatMap moduleFailures (Map.toList (expressions <$> scored)),
      [NoCoverageData name | name <- Set.toList known, name `Map.notMember` scored, listing name `notElem` [Just Excluded, Just Unscored]],
      [HasCoverageData name | name <- listed Unscored policy, name `Map.member` scored]
    ]
  where
    listing name = Map.lookup name (listings policy)
    overallFailures metric
      | not (count `reaches` limit) = [BelowFloor metric count]
      | percentOf count > limit + maxDistance = [AboveFloor metric count]
      | otherwise = []
      where
        count = ofMetric metric (fold scored)
        limit = floorOf metric policy
    moduleFailures (name, count)
      | listing name == Just Excepted = [NeedlessException name count | count `reaches` (moduleFloor policy + exceptionMargin)]
      | otherwise = [ModuleBelowFloor name count | not (count `reaches` moduleFloor policy)]

-- | The exact share. Nothing to cover counts as fully covered.
percentOf :: Count -> Rational
percentOf (Count c t)
  | t == 0 = 100
  | otherwise = 100 * fromIntegral c / fromIntegral t

reaches :: Count -> Rational -> Bool
reaches count limit = percentOf count >= limit

-- | How many more hits the count needs to reach the limit.
shortfall :: Count -> Rational -> Int
shortfall (Count c t) limit = ceiling (limit * fromIntegral t / 100) - c

-- | A new value for every Overall floor that can go up, given the Overall
-- counts: the measured value minus the margin, rounded down to a half point.
raises :: Policy -> Counts -> [(Metric, Rational)]
raises policy overall =
  [ (metric, new)
  | metric <- [minBound ..],
    let new = fromInteger (floor (2 * (percentOf (ofMetric metric overall) - suggestionMargin))) / 2,
    new > floorOf metric policy
  ]

------------------------------------------------------------------------
-- The last passing run
------------------------------------------------------------------------

data Record = Record
  { recordTime :: String,
    -- | Covered and total expressions and alternatives.
    recordCounts :: Map ModuleName (Count, Count)
  }

writeRecord :: FilePath -> Map ModuleName Counts -> IO ()
writeRecord path scored = do
  now <- formatTime defaultTimeLocale "%Y-%m-%d %H:%M" <$> getZonedTime
  let line (name, counts) =
        unwords (name : [show n | metric <- [minBound ..], let Count c t = ofMetric metric counts, n <- [c, t]])
  writeFile (path <> ".new") (unlines (now : map line (Map.toList scored)))
  renameFile (path <> ".new") path

-- | Nothing when there is no record or it is not readable.
readRecord :: FilePath -> IO (Maybe Record)
readRecord path = do
  exists <- doesFileExist path
  contents <- if exists then readFile' path else pure ""
  pure $ case lines contents of
    time : modules -> Record time . Map.fromList <$> traverse (line . words) modules
    [] -> Nothing
  where
    line = \case
      name : numbers | Just [ec, et, ac, at] <- traverse readMaybe numbers -> Just (name, (Count ec et, Count ac at))
      _ -> Nothing

------------------------------------------------------------------------
-- Output
------------------------------------------------------------------------

-- | Two decimals, cut off, so that a value below a floor never looks equal
-- to it.
showPercent :: Count -> Maybe String
showPercent (Count c t)
  | t == 0 = Nothing
  | otherwise = Just (show whole <> "." <> padLeft '0' 2 (show part))
  where
    (whole, part) = (c * 10000 `div` t) `divMod` 100

-- | An exact decimal with at least one digit after the point.
showFloor :: Rational -> String
showFloor value = show whole <> "." <> if part == 0 then "0" else digits part
  where
    (whole, part) = properFraction value :: (Integer, Rational)
    digits 0 = ""
    digits r = let (digit, rest) = properFraction (r * 10) :: (Integer, Rational) in show digit <> digits rest

padLeft, padRight :: Char -> Int -> String -> String
padLeft c width s = replicate (width - length s) c <> s
padRight c width s = s <> replicate (width - length s) c

table :: Policy -> [(String, Counts)] -> String
table policy totals =
  intercalate "\n" $
    "Coverage of the library:"
      : row "" ["expressions", "alternatives", "booleans"]
      : [ row name [maybe "n/a" (<> "%") (showPercent count) | count <- [expressions counts, alternatives counts, booleans counts]]
        | (name, counts) <- totals
        ]
        <> [row "Overall floor" [showFloor (expressionsFloor policy) <> "%", showFloor (alternativesFloor policy) <> "%", "none"]]
  where
    row name cells = "  " <> padRight ' ' 13 name <> concatMap (padLeft ' ' 14) cells

summary :: String -> Bool -> Policy -> [(String, Counts)] -> String
summary flavor enforced policy totals =
  object
    ""
    [ ("engine", show "hpc"),
      ("flavor", show flavor),
      ("floors_enforced", if enforced then "true" else "false"),
      ( "floors",
        object
          "  "
          [ ("expressions", showFloor (expressionsFloor policy)),
            ("alternatives", showFloor (alternativesFloor policy)),
            ("module_expressions", showFloor (moduleFloor policy))
          ]
      ),
      ("excludes", "[" <> intercalate ", " (map show (listed Excluded policy)) <> "]"),
      ("metrics", object "  " [(name, metrics counts) | (name, counts) <- totals])
    ]
    <> "\n"
  where
    metrics counts =
      object
        "    "
        [ ("expressions", metric (expressions counts)),
          ("alternatives", metric (alternatives counts)),
          ("booleans", metric (booleans counts))
        ]
    metric count =
      object
        "      "
        [ ("covered", show (covered count)),
          ("total", show (total count)),
          ("percent", fromMaybe "null" (showPercent count))
        ]

-- | A JSON object from values that are JSON already.
object :: String -> [(String, String)] -> String
object indent fields =
  "{\n" <> intercalate ",\n" [indent <> "  " <> show key <> ": " <> value | (key, value) <- fields] <> "\n" <> indent <> "}"

-- | The whole message for a failed check.
explain :: Policy -> Map ModuleName Counts -> Maybe Record -> [Failure] -> String
explain policy scored record failed =
  intercalate
    "\n\n"
    [ "error: " <> show (length failed) <> " coverage " <> (if length failed == 1 then "check" else "checks") <> " failed (floors: " <> floorFile <> ")",
      intercalate "\n" (columns (map (describe policy) failed) <> suggestions),
      maybe
        ("No earlier local pass is recorded in " <> recordFile <> ", so there is nothing to compare with.")
        (showChanges metric (floorOf metric policy) scored)
        record,
      "HTML report: " <> htmlReport
    ]
  where
    suggestions = case raises policy (fold scored) of
      raised@(_ : _)
        | or [True | AboveFloor _ _ <- failed] ->
            ("  Set in " <> floorFile <> ":") : ["    " <> metricName m <> ": " <> showFloor new | (m, new) <- raised]
      _ -> []
    -- Changes are shown for the metric that failed.
    metric = fromMaybe Expressions . listToMaybe $ mapMaybe failedMetric failed
    failedMetric = \case
      BelowFloor m _ -> Just m
      AboveFloor m _ -> Just m
      _ -> Nothing

-- | What failed, and how.
describe :: Policy -> Failure -> (String, String)
describe policy = \case
  BelowFloor metric count ->
    ("Overall " <> metricName metric, measured count <> ", floor " <> below count (floorOf metric policy))
  AboveFloor metric count ->
    ( "Overall " <> metricName metric,
      measured count <> " is more than " <> showFloor maxDistance <> " point above its floor of " <> showFloor (floorOf metric policy) <> "%."
    )
  ModuleBelowFloor name count ->
    (name, measured count <> ", module floor " <> below count (moduleFloor policy))
  NeedlessException name count ->
    ( name,
      measured count <> " is " <> showFloor exceptionMargin <> " points or more above the module floor of " <> showFloor (moduleFloor policy) <> "%. Remove \"exception " <> name <> "\"."
    )
  NoCoverageData name ->
    (name, "is not scored: it has no coverage data. Test it, or list it as \"unscored " <> name <> "\" with a reason.")
  HasCoverageData name ->
    (name, "is listed as unscored, but it has coverage data. Remove \"unscored " <> name <> "\".")
  where
    measured count@(Count c t) = maybe "" (<> "% ") (showPercent count) <> "(" <> show c <> " of " <> show t <> ")"
    below count limit = showFloor limit <> "%: " <> show (shortfall count limit) <> " more needed"

-- | The ten modules with the largest effect on Overall, the worst first. The
-- effect counts new untested code as well as deleted tested code.
showChanges :: Metric -> Rational -> Map ModuleName Counts -> Record -> String
showChanges metric limit scored record =
  intercalate "\n" $ case take 10 (sortOn effect changed) of
    [] -> ["No change in the " <> metricName metric <> " of any module since " <> lastPass <> "."]
    largest ->
      ("Largest changes since " <> lastPass <> ":")
        : columns [(name, unwords [metricName metric, side "new module" old, "->", side "removed" new]) | (name, old, new) <- largest]
  where
    lastPass = "the last local pass (" <> recordTime record <> ")"
    before = (case metric of Expressions -> fst; Alternatives -> snd) <$> recordCounts record
    after = ofMetric metric <$> scored
    changed =
      [ (name, old, new)
      | name <- Set.toList (Map.keysSet before <> Map.keysSet after),
        let old = Map.lookup name before
            new = Map.lookup name after,
        fold old /= fold new
      ]
    effect (_, old, new) = 100 * delta covered - limit * delta total
      where
        delta field = fromIntegral (field (fold new) - field (fold old))
    side missing = maybe ("(" <> missing <> ")") (\(Count c t) -> show c <> " of " <> show t)

-- | Indented lines with aligned names.
columns :: [(String, String)] -> [String]
columns pairs = ["  " <> padRight ' ' width name <> "  " <> value | (name, value) <- pairs]
  where
    width = maximum (0 : map (length . fst) pairs)
