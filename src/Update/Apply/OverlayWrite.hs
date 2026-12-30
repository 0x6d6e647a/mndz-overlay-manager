{-# LANGUAGE OverloadedStrings #-}

-- | Post-asset overlay ebuild write, KEYWORDS/BDEPEND alignment, and template selection.
module Update.Apply.OverlayWrite
  ( overlayAfterAssets,
    findTemplate,
    CodexV8Overlay (..),
    WriteSource (..),
  )
where

import Control.Applicative ((<|>))
import Control.Monad (when, (>=>))
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT (..), runExceptT, throwE)
import Data.Bifunctor (first)
import Data.Containers.ListUtils (nubOrd)
import Data.List (partition)
import Data.Maybe (catMaybes, fromMaybe)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Overlay.Discovery (parseEbuildFileName)
import Overlay.Version (EbuildVersion (..), comparePV, parseEbuildVersion, renderPV, renderPVNoRev, samePV)
import System.Directory (doesFileExist)
import System.FilePath (dropExtension, takeDirectory, takeFileName, (</>))
import System.IO (stdout)
import Update.Apply.Commit (egencacheUnitPaths, unitCommitMessage)
import Update.Apply.Env (ApplyEnv (..), ManifestRun)
import Update.Apply.Errors
  ( ApplyUnitError (..),
    applyUnitHardFail,
  )
import Update.Apply.Publish (UnitCtx (..), UnitTail (..), finishUnit)
import Update.Architectures (EbuildArchitectures, setEbuildArchitectures)
import Update.Assets.Hash (FileDigests (..))
import Update.Assets.Layout (AssetsPlan (..), assetsRevision)
import Update.Assets.Verify (assetsDownloadPrefix)
import Update.AtomClosure
  ( AtomClosureObserve (..),
    awaitAtomProvider,
    observeAtomClosure,
    observeCommittedAtomClosure,
  )
import Update.Bun.Cache (isBunCompilePinPackage)
import Update.Check (PackageEntry (..))
import Update.DiskSpace (FetchFile (..), manifestFetchFiles, readMd5CacheSrcUri)
import Update.EbuildEdit
  ( AssetsHost (..),
    TagArchive (..),
    assetsOwnedTagCollisionFor,
    ebuildFileNameWithRev,
    ebuildHasDevLangGoBdepend,
    ebuildTagArchive,
    ensureBunBdependFor,
    ensureCargoAssetsSrcUriForHost,
    ensureCodexV8OverlayFor,
    ensureCraftLanguageData,
    ensureGoBdepend,
    ensureNodejsBdepend,
    ensurePythonSlot,
    ensureSbclAtom,
    ensureStorytoldGitSourcesHook,
    ensureUvArchiveTag,
    gitCratesConflict,
    isStorytoldCraftApp,
    parameterizeAssetsSrcUriFor,
    rewriteBunExactInvocations,
    setAssetsRev,
    setUpstreamCommit,
  )
import Update.EbuildSelection
  ( InventoryFile (..),
    selectCanonicalSamePV,
  )
import Update.EbuildText (ensureEmptyCrates, ensureRustMinVer, inEbuild)
import Update.Gastown.Gates (isGastownKey, prepareGastownEbuild)
import Update.Gate (GateIdentity (..))
import Update.Git (CandidateOps (..), GitOps (..), relativeOverlayPath)
import Update.Manifest.Dist (DistLookup (..), exactDistSHA512, lookupExactDist, removeDistRecords)
import Update.Md5Cache (listPackageMd5CacheRelPaths)
import Update.OverlayTree
  ( InTree,
    listEbuildNames,
    readEbuild,
    removeEbuild,
    withOverlayTreeChecked,
    writeEbuild,
  )
import Update.SourceArchive (SourceArchiveOps (..))
import Update.Types
  ( ApplyOutcome (..),
    CargoSource (..),
    EcosystemSpec (..),
    PackageKey (..),
    SuccessLine,
    cargoSource,
    packageKeyText,
    splitPackageKey,
  )
import Update.UpstreamTag (UpstreamTags, lookupTagCommit)

-- | Overlay writes for Codex rusty_v8 pin / Chromium GCS distfile names.
data CodexV8Overlay = CodexV8Overlay
  { cvoVer :: Text,
    -- | @Nothing@ copies donor @CLANG_DIST@ / @RUST_TC_DIST@.
    cvoClangDist :: Maybe Text,
    cvoRustTcDist :: Maybe Text
  }
  deriving (Eq, Show)

applyCodexV8 :: AssetsHost -> PackageKey -> Maybe CodexV8Overlay -> Text -> Either Text Text
applyCodexV8 host (PackageKey "dev-util/codex") (Just ov) content =
  ensureCodexV8OverlayFor host (cvoVer ov) (cvoClangDist ov) (cvoRustTcDist ov) content
applyCodexV8 _ _ _ content = Right content

overlayAfterAssets ::
  ApplyEnv ->
  FilePath ->
  PackageEntry ->
  EcosystemSpec ->
  EbuildArchitectures ->
  [SuccessLine] ->
  EbuildVersion ->
  -- | Distfile basename + digests pairs (primary first; may include companions).
  [(FilePath, FileDigests)] ->
  Maybe Text ->
  WriteSource ->
  -- | Optional ebuild body after full-path materialize (cargo pycargoebuild).
  Maybe Text ->
  -- | @CRAFT_LANGS@ tags; empty without craft app language data.
  [Text] ->
  -- | Codex rusty_v8 pin write; 'Nothing' for every other package.
  Maybe CodexV8Overlay ->
  -- | Gas Town tag checkout. Required for @dev-util/gastown@; ignored otherwise.
  Maybe FilePath ->
  -- | Gate, publish, and verification around the commit.
  UnitTail ->
  IO ApplyOutcome
overlayAfterAssets env overlayRoot entry eco architectures lines_ targetVer distDigests mReqVer source mEbuildBody craftLangs mCodexV8 mGastownSrc unitTail = do
  let key = peKey entry
      oldPath = pePath entry
      pkgDir = takeDirectory oldPath
      pn = pePN entry
      gitOps = aeGitOps env
      ebuildRun = aeEbuildRunner env key
      -- Whether a failure leaves published assets without an overlay update.
      orphan = utPublishedBefore unitTail
  eTemplate <-
    withOverlayTreeChecked (aeTreeLock env) $ \tree ->
      findTemplate tree pkgDir pn targetVer oldPath
  case eTemplate of
    Left err -> pure $ ApplyHardFail key err False orphan
    Right templatePath -> do
      templateExists <- doesFileExist templatePath
      if not templateExists
        then
          pure $
            applyUnitHardFail
              key
              ( ApplyMissingDonorTemplate
                  key
                  (renderPV targetVer)
                  templatePath
              )
              False
              orphan
        else do
          ebuildRel <- relativeOverlayPath overlayRoot templatePath
          manRel0 <- relativeOverlayPath overlayRoot (pkgDir </> "Manifest")
          dirty <- goPathsDirty gitOps overlayRoot [ebuildRel, manRel0]
          case dirty of
            Left err -> pure $ ApplyHardFail key err False orphan
            Right True ->
              pure $ applyUnitHardFail key ApplyDirtyInvolvedPaths False orphan
            Right False -> do
              eTemplateBody <-
                withOverlayTreeChecked (aeTreeLock env) $ \tree ->
                  readEbuild tree templatePath
              case eTemplateBody of
                Left err -> pure $ ApplyHardFail key err False orphan
                Right templateContent -> do
                  publishPrepared
                    env
                    overlayRoot
                    key
                    pn
                    pkgDir
                    templatePath
                    ebuildRel
                    orphan
                    eco
                    architectures
                    lines_
                    targetVer
                    distDigests
                    mReqVer
                    source
                    mEbuildBody
                    craftLangs
                    mCodexV8
                    mGastownSrc
                    templateContent
                    ebuildRun
                    gitOps
                    unitTail

-- | Align the donor body, then publish under the tree lock.
publishPrepared ::
  ApplyEnv ->
  FilePath ->
  PackageKey ->
  Text ->
  FilePath ->
  FilePath ->
  FilePath ->
  Bool ->
  EcosystemSpec ->
  EbuildArchitectures ->
  [SuccessLine] ->
  EbuildVersion ->
  [(FilePath, FileDigests)] ->
  Maybe Text ->
  WriteSource ->
  Maybe Text ->
  [Text] ->
  Maybe CodexV8Overlay ->
  Maybe FilePath ->
  Text ->
  ManifestRun ->
  GitOps ->
  UnitTail ->
  IO ApplyOutcome
publishPrepared
  env
  overlayRoot
  key
  pn
  pkgDir
  templatePath
  ebuildRel
  orphan
  eco
  architectures
  lines_
  targetVer
  distDigests
  mReqVer
  source
  mEbuildBody
  craftLangs
  mCodexV8
  mGastownSrc
  templateContent
  ebuildRun
  _gitOps
  unitTail = do
    let assetsHost =
          AssetsHost
            { ahOwner = aeAssetsOwner env,
              ahRepo = aeAssetsRepo env
            }
        inTemplate :: Either Text a -> Either Text a
        inTemplate = first (inEbuild templatePath)
        preparedOrErr = do
          -- The rewrites below know asset names without a revision.
          content <- inTemplate (setAssetsRev assetsHost pn Nothing (fromMaybe templateContent mEbuildBody))
          -- Empty CRATES first so list-era detection does not treat
          -- pycargoebuild's multiline CRATES="\\n" as a crate list.
          prepared <- case eco of
            Cargo {} -> inTemplate (ensureEmptyCrates content)
            Go _ -> Right content
            NpmEco -> Right content
            Bun -> Right content
            Sbcl -> Right content
            Uv _ -> Right content
            Pdm _ -> Right content
          maybe (Right prepared) Left (conflict content <|> assetsOwnedTagCollisionFor assetsHost pn prepared)
        conflict content = case eco of
          Cargo {cargoSource = CargoGitTag}
            -- Craft apps write no GIT_CRATES, so their literal is not checked.
            | isStorytoldCraftApp pn -> Nothing
            | otherwise -> gitCratesConflict key (renderPVNoRev targetVer) content
          _ -> Nothing
    case preparedOrErr of
      Left err -> pure $ ApplyHardFail key err False orphan
      Right prepared -> do
        -- Before the SRC_URI rewrite strips a craft app's GIT_CRATES, which
        -- tells the hook that the lock has git packages. A hook error must
        -- not write the ebuild, Manifest, or commit.
        let hookedOrErr = case eco of
              Cargo {cargoSource = CargoGitTag} ->
                ensureStorytoldGitSourcesHook pn prepared
                  >>= ensureCraftLanguageData pn craftLangs
              -- The craft app set is GitTag-only, so cargo-llvm-cov is
              -- returned unchanged.
              Cargo {cargoSource = CargoGitTagGenerateLock} ->
                ensureStorytoldGitSourcesHook pn prepared
              Cargo {cargoSource = CargoCratesIo} -> Right prepared
              Go _ -> Right prepared
              NpmEco -> Right prepared
              Bun -> Right prepared
              Sbcl -> Right prepared
              Uv _ -> Right prepared
              Pdm _ -> Right prepared
            alignedOrErr =
              hookedOrErr
                >>= inTemplate
                  . ( withAssetsFor
                        >=> setAssetsRev assetsHost pn (assetsRevision (wsAssets source) targetVer)
                        >=> setEbuildArchitectures architectures
                    )
            withAssetsFor hooked = case eco of
              Cargo {} ->
                ensureCargoAssetsSrcUriForHost
                  assetsHost
                  (cargoSource eco)
                  pn
                  hooked
              Go _ -> Right (parameterizeAssetsSrcUriFor assetsHost pn hooked)
              NpmEco -> Right (parameterizeAssetsSrcUriFor assetsHost pn hooked)
              Bun -> Right (parameterizeAssetsSrcUriFor assetsHost pn hooked)
              Sbcl -> Right (parameterizeAssetsSrcUriFor assetsHost pn hooked)
              Uv _ -> Right (parameterizeAssetsSrcUriFor assetsHost pn hooked)
              Pdm _ -> Right (parameterizeAssetsSrcUriFor assetsHost pn hooked)
        case alignedOrErr of
          Left err -> pure (ApplyHardFail key err False orphan)
          Right withKw -> do
            contentFixed <- case (eco, mReqVer) of
              (Go _, Just goVer) -> pure (inTemplate (ensureGoBdepend goVer withKw))
              (Go _, Nothing) ->
                pure $
                  inTemplate (ebuildHasDevLangGoBdepend withKw) >>= \case
                    True -> Right withKw
                    False -> Left "could not obtain go.mod version required for BDEPEND alignment"
              (NpmEco, Just ver) -> pure (inTemplate (ensureNodejsBdepend ver withKw))
              (NpmEco, Nothing) ->
                pure (Left "could not obtain engines.node for BDEPEND alignment")
              (Bun, Just ver) ->
                pure . inTemplate $
                  ensureBunBdependFor key ver withKw
                    >>= if isBunCompilePinPackage key then rewriteBunExactInvocations ver else Right
              (Bun, Nothing) ->
                pure (Left "could not obtain engines.bun for BDEPEND alignment")
              (Cargo {}, Just msrv) ->
                pure (inTemplate (ensureRustMinVer msrv withKw >>= applyCodexV8 assetsHost key mCodexV8))
              (Cargo {}, Nothing) ->
                pure
                  ( Left
                      "could not determine RUST_MIN_VER (no package.rust-version, \
                      \dependency rust-version, or donor RUST_MIN_VER)"
                  )
              (Sbcl, Just ver) -> pure (inTemplate (ensureSbclAtom ver withKw))
              (Sbcl, Nothing) ->
                pure (Left "could not obtain sbcl.version floor for SBCL atom alignment")
              (Uv _, Just slot) ->
                case wsPythonTag source of
                  Nothing ->
                    pure (Left "could not obtain the raw git tag for Uv archive alignment")
                  Just tag ->
                    pure (inTemplate (ensureUvArchiveTag tag withKw >>= ensurePythonSlot slot))
              (Uv _, Nothing) ->
                pure (Left "could not obtain dev-lang/python slot for Uv alignment")
              (Pdm _, Just slot) ->
                case wsPythonTag source of
                  Nothing ->
                    pure (Left "could not obtain the raw git tag for Pdm archive alignment")
                  Just tag ->
                    pure (inTemplate (ensureUvArchiveTag tag withKw >>= ensurePythonSlot slot))
              (Pdm _, Nothing) ->
                pure (Left "could not obtain dev-lang/python slot for Pdm alignment")
            case contentFixed of
              Left err -> pure $ ApplyHardFail key err False orphan
              Right fixed -> do
                gated <- applyGastownIfNeeded key templatePath mGastownSrc fixed
                case gated of
                  Left err -> pure $ ApplyHardFail key err False orphan
                  Right (gastownBody, mNotice) ->
                    case recordUpstreamCommit templatePath pn targetVer (wsUpstreamTags source) gastownBody of
                      Left err -> pure $ ApplyHardFail key err False orphan
                      Right (body, mArchive) ->
                        publishOverlayBody
                          env
                          overlayRoot
                          key
                          pn
                          pkgDir
                          templatePath
                          ebuildRel
                          orphan
                          lines_
                          targetVer
                          distDigests
                          body
                          mNotice
                          ( (if aplRebuild (wsAssets source) then freshManifestRun env overlayRoot key targetVer else id)
                              (checkedManifestRun (aeSourceArchives env) key mArchive ebuildRun)
                          )
                          unitTail
                          Set.empty

-- | What an ebuild write takes from the plan about the upstream source.
data WriteSource = WriteSource
  { -- | Raw git tag for a Uv or Pdm archive URL. 'Nothing' for every other
    -- ecosystem.
    wsPythonTag :: Maybe Text,
    -- | Tags planning saw. 'Nothing' for a source without git tags.
    wsUpstreamTags :: Maybe UpstreamTags,
    wsAssets :: AssetsPlan
  }

-- | Name the commit of the tag archive an ebuild downloads. The second part is
-- that commit and the archive's file name.
recordUpstreamCommit ::
  FilePath -> Text -> EbuildVersion -> Maybe UpstreamTags -> Text -> Either Text (Text, Maybe (Text, FilePath))
recordUpstreamCommit path pn ver mTags body =
  case ebuildTagArchive pn (renderPVNoRev ver) body of
    Nothing -> (,Nothing) <$> withCommit Nothing
    Just archive ->
      case mTags >>= (`lookupTagCommit` taTag archive) of
        Nothing -> Left ("the commit of upstream tag " <> taTag archive <> " is not known")
        Just commit -> (,Just (commit, taDistfile archive)) <$> withCommit (Just commit)
  where
    withCommit commit = first (inEbuild path) (setUpstreamCommit commit body)

-- | Regenerate the Manifest as if this version's upstream files were new:
-- they are downloaded again, and what upstream serves now is recorded. A file
-- that another version also uses keeps its record.
freshManifestRun :: ApplyEnv -> FilePath -> PackageKey -> EbuildVersion -> ManifestRun -> ManifestRun
freshManifestRun env overlayRoot key targetVer run pkgDir ebuildName = runExceptT $ do
  (category, pn) <- maybe (throwE "invalid package key") pure (splitPackageKey key)
  cachePaths <- lift (listPackageMd5CacheRelPaths overlayRoot category pn)
  byVersion <- mapM upstreamFiles cachePaths
  let (own, others) = partition (samePV targetVer . fst) byVersion
      names = nubOrd (concatMap snd own)
      shared = concatMap snd others
  when (null own) $
    throwE ("no md5-cache entry lists the upstream files of " <> pn <> "-" <> renderPVNoRev targetVer <> "; run gencache")
  mapM_ (ExceptT . saDiscard (aeSourceArchives env) . T.unpack) names
  lift $ do
    records <- TIO.readFile (pkgDir </> "Manifest")
    TIO.writeFile (pkgDir </> "Manifest") (removeDistRecords (filter (`notElem` shared) names) records)
  ExceptT (run pkgDir ebuildName)
  where
    assetsPrefix = assetsDownloadPrefix (aeAssetsOwner env) (aeAssetsRepo env)
    upstreamFiles rel = do
      srcUri <- lift (readMd5CacheSrcUri (overlayRoot </> rel)) >>= maybe (throwE ("could not read " <> T.pack rel)) pure
      (_, version) <- maybe (throwE ("no version in " <> T.pack rel)) pure (parseEbuildFileName (takeFileName rel <> ".ebuild"))
      let ver = parseEbuildVersion (T.pack version)
          pv = renderPVNoRev ver
      pure (ver, map ffOld (manifestFetchFiles assetsPrefix pv pv srcUri))

-- | Regenerate the Manifest with a source archive of the planned commit only:
-- an older cached one is dropped first, and what was recorded is checked.
--
-- Portage does not download a file that the Manifest records already, as it
-- does for a new revision of a version. So when the archive is not cached, its
-- record is taken out, and the new record has to be the same.
checkedManifestRun :: SourceArchiveOps -> PackageKey -> Maybe (Text, FilePath) -> ManifestRun -> ManifestRun
checkedManifestRun _ _ Nothing run pkgDir ebuildName = run pkgDir ebuildName
checkedManifestRun archives key (Just (commit, name)) run pkgDir ebuildName =
  runExceptT $ do
    cached <- ExceptT (saDiscardStale archives commit name)
    before <- lift readManifest
    let published = recorded before
    when (not cached && published /= DistAbsent) $
      lift (TIO.writeFile (pkgDir </> "Manifest") (removeDistRecords [T.pack name] before))
    ExceptT (run pkgDir ebuildName)
    ExceptT (saVerify archives commit name)
    now <- recorded <$> lift readManifest
    when (published /= DistAbsent && now /= published) $
      throwE
        ( "source archive "
            <> T.pack name
            <> " is not the one that the Manifest records, although it was made from the same commit; run `rebuild "
            <> packageKeyText key
            <> "` to accept it"
        )
  where
    recorded = (`lookupExactDist` name)
    readManifest = do
      exists <- doesFileExist (pkgDir </> "Manifest")
      if exists then TIO.readFile (pkgDir </> "Manifest") else pure ""

-- | Rewrite Gas Town's Dolt atom and Beads window before any overlay write.
applyGastownIfNeeded ::
  PackageKey ->
  FilePath ->
  Maybe FilePath ->
  Text ->
  IO (Either Text (Text, Maybe Text))
applyGastownIfNeeded key path mSrc body
  | not (isGastownKey key) = pure (Right (body, Nothing))
  | otherwise =
      case mSrc of
        Nothing ->
          pure
            ( Left
                "dev-util/gastown: tag checkout is required to read MinDoltVersion and the Beads version gate"
            )
        Just src -> prepareGastownEbuild src path body

publishOverlayBody ::
  ApplyEnv ->
  FilePath ->
  PackageKey ->
  Text ->
  FilePath ->
  FilePath ->
  FilePath ->
  Bool ->
  [SuccessLine] ->
  EbuildVersion ->
  [(FilePath, FileDigests)] ->
  Text ->
  -- | Beads window notice, printed only after the signed commit succeeds.
  Maybe Text ->
  ManifestRun ->
  UnitTail ->
  Set PackageKey ->
  IO ApplyOutcome
publishOverlayBody
  env
  overlayRoot
  key
  pn
  pkgDir
  templatePath
  ebuildRel
  orphan
  lines_
  targetVer
  distDigests
  fixed
  mNotice
  ebuildRun
  unitTail
  waited = do
    let newName = ebuildFileNameWithRev pn targetVer
        newPath = pkgDir </> newName
    newRelBefore <- relativeOverlayPath overlayRoot newPath
    eWrote <-
      withOverlayTreeChecked (aeTreeLock env) $ \tree -> do
        eObs <- case goCandidate (aeGitOps env) of
          Just CandidateOps {coRunner = run} ->
            observeCommittedAtomClosure run (aeAtomClosure env) overlayRoot key fixed waited
          Nothing ->
            observeAtomClosure tree (aeAtomClosure env) overlayRoot key fixed waited
        case eObs of
          Left err -> pure (Left err)
          Right (AtomClosureRefuse msg) -> pure (Left msg)
          Right (AtomClosureWait provider) -> pure (Right (Left provider))
          Right AtomClosureSatisfied -> do
            dirty <- case aeGitOps env of
              GitOps {goCandidate = Just _, goPathsDirty = check} -> check overlayRoot [newRelBefore]
              GitOps {goCandidate = Nothing} -> pure (Right False)
            case dirty of
              Left err -> pure (Left err)
              Right True -> pure (Left ("target ebuild contains pre-existing changes: " <> T.pack newRelBefore))
              Right False -> do
                writeEbuild tree newPath fixed
                removedTemplate <- removeTemplateIfTarget tree templatePath newPath newName targetVer
                pure (Right (Right removedTemplate))
    case eWrote of
      Left err ->
        pure $ ApplyHardFail key err True orphan
      Right (Left err) ->
        pure $ applyUnitHardFail key (ApplyAtomClosure err) False orphan
      Right (Right (Left provider)) -> do
        waitedRes <-
          awaitAtomProvider (aeAtomClosure env) (aeMulti env) key provider
        case waitedRes of
          Left err ->
            pure $ applyUnitHardFail key (ApplyAtomClosure err) False orphan
          Right () ->
            publishOverlayBody
              env
              overlayRoot
              key
              pn
              pkgDir
              templatePath
              ebuildRel
              orphan
              lines_
              targetVer
              distDigests
              fixed
              mNotice
              ebuildRun
              unitTail
              (Set.insert provider waited)
      Right (Right (Right removedTemplate)) -> do
        manResult <- ebuildRun pkgDir newName
        case manResult of
          Left err -> pure $ ApplyHardFail key err True orphan
          Right () -> do
            manText <- TIO.readFile (pkgDir </> "Manifest")
            case verifyManifestDigests manText distDigests of
              Left err -> pure $ ApplyHardFail key err True orphan
              Right () -> do
                newRel <- relativeOverlayPath overlayRoot newPath
                manRel <- relativeOverlayPath overlayRoot (pkgDir </> "Manifest")
                let unitPaths =
                      nubOrd $
                        [newRel, manRel]
                          <> [ebuildRel | removedTemplate]
                    msg = unitCommitMessage key (renderPV targetVer)
                    pv = T.pack (drop (T.length pn + 1) (dropExtension newName))
                ePaths <- egencacheUnitPaths env overlayRoot key unitPaths
                case ePaths of
                  Left err -> pure (ApplyHardFail key err True orphan)
                  Right paths -> do
                    utStepDone unitTail "regenerating manifest"
                    outcome <-
                      finishUnit
                        env
                        overlayRoot
                        UnitCtx
                          { ucKey = key,
                            ucIdentity = GatePV pv,
                            ucBaseHead = Nothing,
                            ucPaths = paths,
                            ucMessage = msg,
                            ucLines = lines_,
                            ucTail = unitTail
                          }
                    case outcome of
                      ApplySuccess {} -> mapM_ (TIO.hPutStrLn stdout) mNotice
                      _ -> pure ()
                    pure outcome

removeTemplateIfTarget ::
  InTree ->
  FilePath ->
  FilePath ->
  FilePath ->
  EbuildVersion ->
  IO Bool
removeTemplateIfTarget tree templatePath newPath newName targetVer =
  if templatePath /= newPath && takeFileName templatePath /= newName
    then do
      let templateIsTarget =
            case parseEbuildFileName (takeFileName templatePath) of
              Just (_, verStr) ->
                case comparePV (parseEbuildVersion (T.pack verStr)) targetVer of
                  Just EQ -> True
                  _ -> False
              Nothing -> False
      if templateIsTarget
        then removeEbuild tree templatePath >> pure True
        else pure False
    else pure False

findTemplate :: InTree -> FilePath -> Text -> EbuildVersion -> FilePath -> IO FilePath
findTemplate tree pkgDir pn targetVer fallback = do
  names <- listEbuildNames tree pkgDir
  let files =
        [ InventoryFile (parseEbuildVersion (T.pack verStr)) (pkgDir </> n)
        | n <- names,
          Just (pkg, verStr) <- [parseEbuildFileName n],
          T.pack pkg == pn
        ]
  pure $ case selectCanonicalSamePV targetVer files of
    Right (Just f) -> invPath f
    _ -> fallback

-- | Every managed distfile's SHA512 must appear in Manifest.
verifyManifestDigests :: Text -> [(FilePath, FileDigests)] -> Either Text ()
verifyManifestDigests _ [] =
  Left "no distfile digests provided for Manifest verification"
verifyManifestDigests manText distDigests =
  case mapM checkOne distDigests of
    Left err -> Left err
    Right names ->
      case catMaybes names of
        [] -> Right ()
        missing ->
          Left $
            "Manifest SHA512 does not match local distfile(s): "
              <> T.intercalate ", " (map (T.pack . takeFileName) missing)
  where
    checkOne (name, digests) =
      case exactDistSHA512 manText name of
        Left err -> Left err
        Right (Just manSha)
          | manSha == digestSHA512 digests -> Right Nothing
          | otherwise -> Right (Just name)
        Right Nothing -> Right (Just name)
