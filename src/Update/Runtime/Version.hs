{-# LANGUAGE OverloadedStrings #-}

-- | Versions of language runtimes and toolchains, as upstream files, ebuilds
-- and command output write them.
module Update.Runtime.Version
  ( parseRuntimeVersion,
    compareRuntimeVersions,
  )
where

import Data.Char (isDigit)
import Data.Text (Text)
import Data.Text qualified as T

-- | The first three numeric components of a version, with zero for each one
-- that is missing. Accepts a leading @go@ (@go1.26.4@), and drops everything
-- from the first character that is neither a digit nor a dot
-- (@1.26.4-X:nodwarf5@).
parseRuntimeVersion :: Text -> Maybe [Int]
parseRuntimeVersion raw =
  let t0 = T.strip raw
      t1 =
        if "go" `T.isPrefixOf` t0 && T.length t0 > 2 && isDigit (T.index t0 2)
          then T.drop 2 t0
          else t0
      -- Strip distro/experiment suffixes: 1.26.4-X:nodwarf5 → 1.26.4
      core = T.takeWhile (\c -> isDigit c || c == '.') t1
   in if T.null core
        then Nothing
        else
          let parts = T.splitOn "." core
           in case traverse readInt parts of
                Just comps@(_ : _) -> Just (pad3 comps)
                _ -> Nothing
  where
    readInt s
      | T.null s = Nothing
      | T.all isDigit s = Just (read (T.unpack s) :: Int)
      | otherwise = Nothing
    pad3 [a] = [a, 0, 0]
    pad3 [a, b] = [a, b, 0]
    pad3 (a : b : c : _) = [a, b, c]
    pad3 [] = [0, 0, 0]

-- | Compare two version tokens. @LT@ means left is older than right.
compareRuntimeVersions :: Text -> Text -> Maybe Ordering
compareRuntimeVersions a b = do
  ca <- parseRuntimeVersion a
  cb <- parseRuntimeVersion b
  pure (compare ca cb)
