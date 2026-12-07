-- | Compile-time embedding of the prefix bootstrap data under
-- @data/prefix/@. Each embedded file is registered as a dependent file, so
-- an edited pin or patch recompiles the splice.
module Smoke.Prefix.Embed
  ( embedTextFile,
    embedTextDir,
  )
where

import Data.List (sort)
import Language.Haskell.TH (Exp, Q, runIO)
import Language.Haskell.TH.Syntax (addDependentFile, lift)
import System.Directory (listDirectory, makeAbsolute)
import System.FilePath ((</>))

-- | The file's contents as a 'String' literal.
embedTextFile :: FilePath -> Q Exp
embedTextFile path = do
  abs' <- runIO (makeAbsolute path)
  addDependentFile abs'
  body <- runIO (readFile abs')
  lift body

-- | @[(name, contents)]@ of every file in the directory, sorted by name.
embedTextDir :: FilePath -> Q Exp
embedTextDir dir = do
  names <- runIO (sort <$> listDirectory dir)
  entries <- runIO . mapM (\n -> (,) n <$> makeAbsolute (dir </> n)) $ names
  mapM_ (addDependentFile . snd) entries
  bodies <- runIO (mapM (\(n, p) -> (,) n <$> readFile p) entries)
  lift bodies
