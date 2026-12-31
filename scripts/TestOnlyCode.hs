#!/usr/bin/env -S runghc --ghc-arg=-package-env=- --ghc-arg=-package --ghc-arg=ghc
{-# LANGUAGE GHC2024 #-}

-- | Limits the library code that only tests reach.
--
-- Weeder reads the HIE files of the library and the executable, without those
-- of the tests, and so reports every definition that the program never uses.
-- This script adds the length of each one from the same HIE files. It fails
-- when definitions that refer to each other are longer than 'limit' together.
--
-- As a script it can use only the packages that ship with GHC. The test suite
-- compiles it as a module too, for @Test.TestOnlyCode@.
module TestOnlyCode
  ( main,
    gate,
    Name (..),
    Definition (..),
    reported,
    Group (..),
    groups,
  )
where

import Control.Exception (Exception, Handler (..), IOException, catches, throwIO)
import Control.Monad (unless)
import Data.Char (isSpace)
import Data.Either (partitionEithers)
import Data.Foldable (for_, toList)
import Data.Graph (components, graphFromEdges)
import Data.List (dropWhileEnd, intercalate, sortOn, stripPrefix)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, listToMaybe, mapMaybe)
import Data.Ord (Down (..))
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Traversable (for)
import GHC.Data.FastString (unpackFS)
import GHC.Iface.Ext.Binary (hie_file_result, readHieFile)
import GHC.Iface.Ext.Types
  ( ContextInfo (..),
    HieAST (..),
    HieFile (..),
    TypeIndex,
    getAsts,
    getSourcedNodeInfo,
    identInfo,
    nodeAnnotConstr,
    nodeAnnotType,
    nodeAnnotations,
  )
import GHC.Iface.Ext.Utils (generateReferencesMap)
import GHC.Types.Name (nameModule_maybe, nameOccName, occNameString)
import GHC.Types.Name.Cache (initNameCache)
import GHC.Types.SrcLoc (srcSpanEndLine, srcSpanFile, srcSpanStartCol, srcSpanStartLine)
import GHC.Unit.Types (moduleName)
import Language.Haskell.Syntax.Module.Name (moduleNameString)
import System.Console.GetOpt (ArgDescr (..), ArgOrder (..), OptDescr (..), getOpt, usageInfo)
import System.Directory (doesDirectoryExist, doesFileExist, listDirectory, makeAbsolute)
import System.Environment (getArgs)
import System.Exit (ExitCode (..), exitFailure)
import System.FilePath (takeExtension, (</>))
import System.IO (Handle, hPutStrLn, stderr, stdout)
import System.Process (CreateProcess (..), proc, readCreateProcessWithExitCode)
import Text.Read (readMaybe)

-- | A group of definitions may have this many lines. Raising it loosens the
-- gate.
limit :: Int
limit = 20

-- Files, relative to the repository root.

weeder, weederConfig, testFiles :: FilePath
weeder = ".tools/bin/weeder"
weederConfig = ".config/weeder.toml"
testFiles = "dist/release/hie/test"

-- | The HIE files that say what the program reaches.
programFiles :: [FilePath]
programFiles = ["dist/release/hie/lib", "dist/release/hie/exe"]

------------------------------------------------------------------------
-- Command
------------------------------------------------------------------------

main :: IO ()
main = do
  passed <- getArgs >>= gate stdout stderr
  unless passed exitFailure

-- | Problems that end the check. Each one is reported as its own error.
newtype Stop = Stop [String]
  deriving stock (Show)

instance Exception Stop

-- | Runs the check. The result goes to the first handle and problems to the
-- second. Returns whether the check passed.
gate :: Handle -> Handle -> [String] -> IO Bool
gate out err args =
  run
    `catches` [ Handler $ \(Stop problems) -> stopped problems,
                Handler $ \e -> stopped [show (e :: IOException)]
              ]
  where
    stopped problems = False <$ for_ problems (hPutStrLn err . ("error: " <>))
    run = case getOpt Permute options args of
      (roots, [], []) -> check out err (fromMaybe "." (listToMaybe (reverse roots)))
      _ -> throwIO (Stop [usageInfo "usage: scripts/TestOnlyCode.hs [options]" options])
    options = [Option [] ["root"] (ReqArg id "DIR") "repository root (default: the current directory)"]

check :: Handle -> Handle -> FilePath -> IO Bool
check out err root = do
  found <- groups <$> reported root
  case filter ((> limit) . size) found of
    [] -> do
      hPutStrLn out (summary found)
      pure True
    failed -> do
      users <- testUsers root failed
      hPutStrLn err (explain (zip failed users))
      pure False

------------------------------------------------------------------------
-- Weeder's report
------------------------------------------------------------------------

-- | A line of the report: file, first line and column, and name.
data Weed = Weed FilePath (Int, Int) String

runWeeder :: FilePath -> IO [Weed]
runWeeder root = do
  program <- makeAbsolute (root </> weeder)
  installed <- doesFileExist program
  unless installed $
    throwIO (Stop [weeder <> " is missing. Install the project tools: ./scripts/install-dev-tools"])
  let args = ("--config=" <> weederConfig) : map ("--hie-directory=" <>) programFiles
  (status, report, problems) <- readCreateProcessWithExitCode (proc program args) {cwd = Just root} ""
  case status of
    ExitSuccess -> pure []
    ExitFailure 228 -> case partitionEithers (map parseWeed (filter (not . null . words) (lines report))) of
      ([], []) -> throwIO (Stop ["weeder found unused code, but its report is empty"])
      ([], weeds) -> pure weeds
      (unreadable, _) -> throwIO (Stop ["cannot read this line of weeder's report: " <> line | line <- unreadable])
    ExitFailure code ->
      throwIO (Stop ["weeder stopped with exit status " <> show code <> ":\n" <> dropWhileEnd isSpace (problems <> report)])

-- | Reads @package: file:line:column: name@, or returns the line.
parseWeed :: String -> Either String Weed
parseWeed line = maybe (Left line) Right $ do
  (_, afterPackage) <- breakOn ": " line
  (file, afterFile) <- breakOn ":" afterPackage
  (row, afterRow) <- breakOn ":" afterFile
  (column, name) <- breakOn ": " afterRow
  start <- (,) <$> readMaybe row <*> readMaybe column
  if null file || length (words name) /= 1 then Nothing else Just (Weed file start name)

-- | The text before and after the first separator.
breakOn :: String -> String -> Maybe (String, String)
breakOn separator = go ""
  where
    go before rest
      | Just after <- stripPrefix separator rest = Just (reverse before, after)
    go before (c : rest) = go (c : before) rest
    go _ "" = Nothing

------------------------------------------------------------------------
-- Definitions
------------------------------------------------------------------------

data Name = Name {definedIn :: String, plainName :: String}
  deriving stock (Eq, Ord, Show)

-- | A library definition that the program never uses.
data Definition = Definition
  { file :: FilePath,
    -- | First line and column. They identify the definition in its file.
    start :: (Int, Int),
    lastLine :: Int,
    -- | Several for a pattern binding such as @(a, b) = …@.
    names :: [Name],
    -- | The reported names that it refers to.
    uses :: Set Name
  }
  deriving stock (Eq, Show)

-- | The first equation to the last line, without the signature.
lineCount :: Definition -> Int
lineCount definition = lastLine definition - fst (start definition) + 1

-- | The library definitions that the program never uses, one for each line of
-- weeder's report. A binding with two reported names is in the result twice.
reported :: FilePath -> IO [Definition]
reported root = runWeeder root >>= definitions root

-- | Finds every line of the report in the HIE files.
definitions :: FilePath -> [Weed] -> IO [Definition]
definitions _ [] = pure []
definitions root weeds = do
  files <- concat <$> for programFiles (readHieFiles . (root </>))
  let -- Weeder prints the file that GHC compiled. For a .hsc module that is a
      -- generated one.
      nodes = Map.fromListWith (<>) [(hie_hs_file hie, [hie]) | hie <- files]
      inFile = Map.fromSet locate (Set.fromList [path | Weed path _ _ <- weeds])
      locate path =
        Map.fromList
          [ (startOf node, (hie, node, references [node]))
          | hie <- Map.findWithDefault [] path nodes,
            node <- concatMap definitionNodes (getAsts (hie_asts hie))
          ]
      (missing, found) = partitionEithers (map (look inFile) weeds)
      weedNames = Set.fromList (concatMap names found)
  unless (null missing) $ throwIO (Stop missing)
  pure [definition {uses = Set.intersection weedNames (uses definition)} | definition <- found]
  where
    startOf node = (srcSpanStartLine (nodeSpan node), srcSpanStartCol (nodeSpan node))
    look inFile (Weed path position@(row, column) name) =
      case Map.lookup path inFile >>= Map.lookup position of
        Just (hie, node, found)
          | let defined = Name (moduleNameString (moduleName (hie_module hie))) name,
            any (any (/= Use)) (Map.lookup defined found) ->
              Right
                Definition
                  { file = unpackFS (srcSpanFile (nodeSpan node)),
                    start = position,
                    lastLine = srcSpanEndLine (nodeSpan node),
                    names = [defined],
                    uses = Map.keysSet (Map.filter (Use `Set.member`) found)
                  }
        _ ->
          Left ("weeder reports " <> name <> " at " <> intercalate ":" [path, show row, show column] <> ", but the HIE files hold no such definition there")

-- | The bindings and classes at the top of a module.
definitionNodes :: HieAST a -> [HieAST a]
definitionNodes node
  | any isDefinition (getSourcedNodeInfo (sourcedNodeInfo node)) = [node]
  | otherwise = concatMap definitionNodes (nodeChildren node)
  where
    isDefinition info =
      or
        [ (unpackFS (nodeAnnotConstr kind), unpackFS (nodeAnnotType kind)) `elem` kinds
        | kind <- toList (nodeAnnotations info)
        ]
    kinds = [("FunBind", "HsBindLR"), ("PatBind", "HsBindLR"), ("ClassDecl", "TyClDecl")]

-- | Every module-level name in the trees, and how they mention it.
references :: (Foldable f) => f (HieAST TypeIndex) -> Map Name (Set ContextInfo)
references trees =
  Map.fromListWith
    (<>)
    [ (Name (moduleNameString (moduleName unit)) (occNameString (nameOccName name)), foldMap (identInfo . snd) places)
    | (Right name, places) <- Map.toList (generateReferencesMap trees),
      Just unit <- [nameModule_maybe name]
    ]

-- | Every HIE file under a directory.
readHieFiles :: FilePath -> IO [HieFile]
readHieFiles top = do
  cache <- initNameCache 'z' []
  let visit dir = do
        entries <- listDirectory dir
        fmap concat . for entries $ \entry -> do
          let path = dir </> entry
          doesDirectoryExist path >>= load path
      load path isDir
        | isDir = visit path
        | takeExtension path == ".hie" = pure . hie_file_result <$> readHieFile cache path
        | otherwise = pure []
  visit top

------------------------------------------------------------------------
-- Groups
------------------------------------------------------------------------

-- | Definitions that references connect, the longest first.
data Group = Group {size :: Int, members :: [Definition]}
  deriving stock (Eq, Show)

-- | The connected groups of the reported definitions, the longest first. The
-- direction of a reference does not matter.
groups :: [Definition] -> [Group]
groups found = sortOn (Down . size) (map (group . map definitionOf . toList) (components graph))
  where
    group unsorted =
      Group (sum (map lineCount unsorted)) (sortOn (\d -> (Down (lineCount d), key d)) unsorted)
    definitionOf vertex = let (definition, _, _) = fromVertex vertex in definition
    (graph, fromVertex, _) =
      graphFromEdges [(d, key d, mapMaybe (`Map.lookup` owners) (toList (uses d))) | d <- toList bindings]
    owners = Map.fromList [(name, key d) | d <- toList bindings, name <- names d]
    -- One binding for each position, with all of its reported names.
    bindings = Map.fromListWith (\new old -> old {names = names old <> names new}) [(key d, d) | d <- found]
    key d = (file d, start d)

-- | The test files that use each group, by name.
testUsers :: FilePath -> [Group] -> IO [[FilePath]]
testUsers root failed = do
  present <- doesDirectoryExist (root </> testFiles)
  tests <- if present then readHieFiles (root </> testFiles) else pure []
  let used = [(hie_hs_file hie, Map.keysSet (Map.filter (Use `Set.member`) (references (getAsts (hie_asts hie))))) | hie <- tests]
      defined group = Set.fromList (concatMap names (members group))
  pure [Set.toList (Set.fromList [path | (path, found) <- used, not (Set.disjoint found (defined group))]) | group <- failed]

------------------------------------------------------------------------
-- Output
------------------------------------------------------------------------

summary :: [Group] -> String
summary found = case found of
  [] -> "The program reaches every library definition that tests use."
  largest : _ ->
    unwords
      [ "Only tests reach",
        count (length (concatMap members found)) "library definition",
        "in",
        count (length found) "group" <> ".",
        "The largest group has",
        count (size largest) "line",
        "(limit: " <> show limit <> ")."
      ]

count :: Int -> String -> String
count 1 thing = "1 " <> thing
count n thing = show n <> " " <> thing <> "s"

-- | The whole message for groups over the limit, each with its test files.
explain :: [(Group, [FilePath])] -> String
explain failed =
  intercalate "\n" $
    ("error: tests reach this library code, but the program never does (limit: " <> show limit <> " lines)")
      : concatMap describe failed
        <> [ "",
             "These tests say nothing about what the program does.",
             "  - If the program does the same job elsewhere, test that code and delete this.",
             "  - If nothing needs it, delete it together with its tests.",
             "  - If it only helps tests, move it to test/.",
             "See \"Code that only tests reach\" in CONTRIBUTING.md."
           ]
  where
    describe (Group total definitionsOf, tests) =
      ["", "  " <> count total "line" <> " in " <> count (length definitionsOf) "definition" <> usedBy tests <> ":"]
        <> columns [[file d <> ":" <> show (fst (start d)), intercalate ", " (map plainName (names d)), show (lineCount d)] | d <- definitionsOf]
    usedBy tests = if null tests then "" else ", used by " <> intercalate ", " tests

-- | Indented rows of three cells. The last one is a number.
columns :: [[String]] -> [String]
columns rows = [unwords ["   ", left 0 row, "", left 1 row, "", right 2 row] | row <- rows]
  where
    width n = maximum (map (length . (!! n)) rows)
    left n row = let cell = row !! n in cell <> replicate (width n - length cell) ' '
    right n row = let cell = row !! n in replicate (width n - length cell) ' ' <> cell
