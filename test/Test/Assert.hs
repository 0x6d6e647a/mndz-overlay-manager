{-# LANGUAGE LambdaCase #-}

module Test.Assert
  ( assertEq,
    assertTrue,
    assertLeft,
    assertRight,
    orFail,
    withStderr,
  )
where

import Control.Exception (bracket, finally)
import Data.Text (Text)
import Data.Text qualified as T
import GHC.IO.Handle (hDuplicate, hDuplicateTo)
import GHC.Stack (HasCallStack)
import System.FilePath ((</>))
import System.IO (IOMode (WriteMode), hClose, hFlush, readFile', stderr, withFile)
import System.IO.Temp (withSystemTempDirectory)
import Test.Tasty.HUnit (assertBool, assertEqual, assertFailure)

assertEq :: (Eq a, Show a) => String -> a -> a -> IO ()
assertEq = assertEqual

assertTrue :: String -> Bool -> IO ()
assertTrue = assertBool

assertLeft :: (Show a) => String -> Either e a -> IO e
assertLeft label = \case
  Left e -> pure e
  Right a -> assertFailure $ label <> ": expected Left, got Right " <> show a

assertRight :: (Show e) => String -> Either e a -> IO a
assertRight label = \case
  Right a -> pure a
  Left e -> assertFailure $ label <> ": expected Right, got Left " <> show e

-- | The result of a pure function that has to succeed for the test to go on.
orFail :: (HasCallStack) => Either Text a -> a
orFail = either (error . T.unpack) id

-- | Runs an action and returns what it wrote to standard error. This replaces
-- the standard error of the whole process, so only a test that runs before
-- every other test may use it.
withStderr :: IO a -> IO (a, String)
withStderr action = withSystemTempDirectory "stderr" $ \dir -> do
  let path = dir </> "stderr"
  result <- withFile path WriteMode $ \file ->
    bracket (hFlush stderr *> hDuplicate stderr) hClose $ \saved -> do
      hDuplicateTo file stderr
      action `finally` (hFlush stderr *> hDuplicateTo saved stderr)
  (result,) <$> readFile' path
