{-# LANGUAGE OverloadedStrings #-}

-- | Host-arch runtime ceilings for smoke planning, read from local trees only
-- (the managed Gentoo tree, and the overlay for Bun). Nothing here takes an
-- HTTP manager or reads the check cache.
module Smoke.Ceilings
  ( loadHostCeilings,
  )
where

import Data.Functor ((<&>))
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Smoke.Plan (HostCeilings (..), LaneRuntime (..), runtimeLabelAtom)
import Update.OverlayTree (withNewTreeLock)
import Update.Runtime.Ceilings
  ( ArchCeilings (..),
    RuntimeCeilings (..),
    Skipping,
    discoverBunBinCeilings,
    discoverGoCeilingsWith,
    discoverNodejsCeilingsWith,
    discoverRustProviders,
    discoverSbclCeilingsWith,
    mergeCeilingsMax,
    rustUnionRuntimeAtom,
  )

-- | Ceilings of @runtimes@ on host arch @arch@. A runtime whose package
-- directory is missing has no ceiling; any other read failure is an error.
loadHostCeilings ::
  -- | Host @KEYWORDS@ token.
  Text ->
  -- | Managed Gentoo tree root.
  FilePath ->
  -- | Overlay root.
  FilePath ->
  [LaneRuntime] ->
  -- | With an error for each Gentoo ebuild that cannot be read.
  IO (Either Text (Skipping (Map LaneRuntime HostCeilings)))
loadHostCeilings arch gentoo overlay runtimes = do
  results <- traverse one runtimes
  pure (fmap Map.fromList . sequenceA <$> sequence results)
  where
    one rt = do
      res <- discover rt
      pure $ case res of
        Right c -> Right ((rt,) <$> c)
        Left err
          | missingDir err -> Right ([], (rt, HostCeilings [] Nothing Nothing))
          | otherwise -> Left ("could not read " <> runtimeLabelAtom rt <> " ceilings: " <> err)
    discover RuntimeGo = single (discoverGoCeilingsWith gentoo)
    discover RuntimeNodejs = single (discoverNodejsCeilingsWith gentoo)
    discover RuntimeBun = single (fmap ([],) <$> withNewTreeLock (`discoverBunBinCeilings` overlay))
    discover RuntimeSbcl = single (discoverSbclCeilingsWith gentoo)
    discover RuntimeRust = do
      pair <- discoverRustProviders gentoo
      pure $
        pair <&> fmap (\(src, bin) -> (forHost (mergeCeilingsMax rustUnionRuntimeAtom src bin)) {hcProviders = [(rcAtom c, ac) | c <- [bin, src], Just ac <- [Map.lookup arch (rcByArch c)]]})
    single = fmap (fmap (fmap forHost))
    forHost c = case Map.lookup arch (rcByArch c) of
      Nothing -> HostCeilings [] Nothing Nothing
      Just ac -> HostCeilings [] (acPlain ac) (acTilde ac)
    missingDir err =
      "directory not found:" `T.isInfixOf` err || "neither dev-lang/rust nor" `T.isPrefixOf` err
