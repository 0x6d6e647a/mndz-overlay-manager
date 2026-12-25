{-# LANGUAGE OverloadedStrings #-}

module Update.Git
  ( isGitWorkTree,
    pathsDirty,
    gitAddAndSignedCommit,
    OverlayCandidate (..),
    captureOverlayCandidate,
    rebaseOverlayCandidate,
    changedTreePaths,
    restoreOverlayCandidate,
    SignedCandidate (..),
    signOverlayCandidate,
    gitPush,
    OverlayTarget (..),
    resolveOverlayTarget,
    checkOverlaySync,
    pushOverlayCommit,
    overlayRecoveryCommand,
    gitRevParseHead,
    UpstreamSync (..),
    checkUpstreamSync,
    upstreamSyncError,
    relativeOverlayPath,
    GitOps (..),
    CandidateOps (..),
    productionGitOps,
  )
where

import Control.Exception (bracket_, finally, mask_)
import Control.Monad (unless, void)
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Trans.Except (ExceptT (..), runExceptT, throwE)
import Data.Containers.ListUtils (nubOrd)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Metrics.Core (Metrics)
import Metrics.Process (timedRunner)
import Smoke.Tree (shellQuote)
import System.Directory (makeAbsolute)
import System.Environment (getEnvironment)
import System.Exit (ExitCode (..))
import System.FilePath (isAbsolute, makeRelative, normalise, splitDirectories, takeFileName, (</>))
import System.IO.Error (tryIOError)
import System.IO.Temp (withSystemTempDirectory)
import Update.GpgAgent
  ( GpgHandle,
    ensureGpgReady,
    readySigningKey,
    signingChildEnv,
  )
import Update.OverlayTree (InTree, removeEbuild)
import Update.Process
  ( CommandRunner,
    Measure (..),
    ProcessMode (..),
    ProcessRequest (..),
    ProcessResult (..),
    productionCommandRunner,
  )

-- | Injectable git operations for tests.
data GitOps = GitOps
  { goIsWorkTree :: FilePath -> IO Bool,
    goPathsDirty :: FilePath -> [FilePath] -> IO (Either Text Bool),
    goAddAndCommit :: FilePath -> [FilePath] -> Text -> IO (Either Text ()),
    goPush :: FilePath -> IO (Either Text ()),
    -- | @git rev-parse HEAD@ in @dir@.
    goRevParseHead :: FilePath -> IO (Either Text Text),
    -- | The last commit that touched any of these paths.
    goLastCommit :: FilePath -> [FilePath] -> IO (Either Text Text),
    -- | How overlay units are captured, checked and signed as candidates.
    -- Production always sets it. A stand-in without it commits through
    -- 'goAddAndCommit' and skips the checks for pre-existing changes.
    goCandidate :: Maybe CandidateOps
  }

-- | Operations on the immutable candidate of an overlay unit.
data CandidateOps = CandidateOps
  { coRunner :: CommandRunner,
    coSign :: FilePath -> OverlayTarget -> OverlayCandidate -> Text -> IO (Either Text SignedCandidate)
  }

-- | Production git ops: GPG readiness before every signed commit, TTY pinentry
-- environment for @git commit -S@. Each git call is a measured @proc@ span.
productionGitOps :: Metrics -> GpgHandle -> GitOps
productionGitOps m gpg =
  GitOps
    { goIsWorkTree = isGitWorkTree run,
      goPathsDirty = pathsDirty run,
      goAddAndCommit = gitAddAndSignedCommit run gpg,
      goPush = gitPush run,
      goRevParseHead = gitRevParseHead run,
      goLastCommit = gitLastCommit run,
      goCandidate = Just CandidateOps {coRunner = run, coSign = signOverlayCandidate run gpg}
    }
  where
    run = timedRunner m productionCommandRunner

-- | @git args@ with captured output.
gitRead :: CommandRunner -> [String] -> IO (ExitCode, String, String)
gitRead run = gitReadWith run Timed Nothing

-- | @git args@ with the given measure and optional child environment.
gitReadWith ::
  CommandRunner ->
  Measure ->
  Maybe [(String, String)] ->
  [String] ->
  IO (ExitCode, String, String)
gitReadWith run measure env args = do
  res <-
    run
      ProcessRequest
        { prMode = ExecCmd "git" args,
          prCwd = Nothing,
          prEnv = env,
          prStdin = "",
          prMeasure = measure
        }
  pure (prExitCode res, prStdout res, prStderr res)

-- | The committed base, immutable tree, and exact paths changed by a unit.
data OverlayCandidate = OverlayCandidate
  { ocParent :: Text,
    ocTree :: Text,
    ocPaths :: [FilePath]
  }
  deriving (Eq, Show)

-- | Capture the requested paths from the worktree using a temporary index.
-- Paths absent from both the parent and the worktree need no index update.
captureOverlayCandidate :: CommandRunner -> FilePath -> Text -> [FilePath] -> IO (Either Text OverlayCandidate)
captureOverlayCandidate run root parent paths =
  withCandidateIndex run root $ \git -> do
    let exactPaths = nubOrd paths
        valid path =
          not (null path || isAbsolute path)
            && all (`notElem` [".", "..", ".git"]) (splitDirectories path)
    case filter (not . valid) exactPaths of
      [] -> pure ()
      invalid -> throwE ("invalid overlay candidate paths: " <> T.pack (show invalid))
    void (git ["read-tree", T.unpack parent])
    case exactPaths of
      [] -> pure ()
      _ -> do
        entries <- splitPaths <$> git (["ls-files", "-z", "--cached", "--others", "--"] <> exactPaths)
        let requested = Set.fromList exactPaths
        case filter (`Set.notMember` requested) entries of
          [] -> pure ()
          nested -> throwE ("overlay candidate paths must name files: " <> T.pack (show nested))
        case nubOrd entries of
          [] -> pure ()
          present -> void (git (["add", "-A", "--"] <> present))
    tree <- T.strip <$> git ["write-tree"]
    changed <- treeChanges git parent tree
    pure (OverlayCandidate parent tree changed)

withCandidateIndex :: CommandRunner -> FilePath -> (([String] -> ExceptT Text IO Text) -> ExceptT Text IO a) -> IO (Either Text a)
withCandidateIndex run root action =
  withSystemTempDirectory "overlay-candidate-" $ \tmp -> do
    base <- getEnvironment
    let env = Just (("GIT_INDEX_FILE", tmp </> "index") : filter ((/= "GIT_INDEX_FILE") . fst) base)
        git args = ExceptT $ do
          (code, out, err) <- gitReadWith run Timed env (["-C", root, "--literal-pathspecs"] <> args)
          pure $ case code of
            ExitSuccess -> Right (T.pack out)
            _ -> Left ("overlay candidate: git " <> T.pack (unwords (take 1 args)) <> " failed: " <> T.strip (T.pack err))
    runExceptT (action git)

splitPaths :: Text -> [FilePath]
splitPaths = map T.unpack . filter (not . T.null) . T.splitOn "\0"

treeChanges :: ([String] -> ExceptT Text IO Text) -> Text -> Text -> ExceptT Text IO [FilePath]
treeChanges git before after =
  splitPaths <$> git ["diff-tree", "--no-renames", "--name-only", "-r", "-z", T.unpack before, T.unpack after]

-- | Paths whose content differs between two trees or commits, deletions
-- included, without rename detection.
changedTreePaths :: CommandRunner -> FilePath -> Text -> Text -> IO (Either Text [FilePath])
changedTreePaths run root before after =
  runExceptT (treeChanges git before after)
  where
    git args = ExceptT $ do
      (code, out, err) <- gitRead run (["-C", root, "--literal-pathspecs"] <> args)
      pure $ case code of
        ExitSuccess -> Right (T.pack out)
        _ -> Left (T.strip (T.pack err))

-- | Carry the original captured changes forward without reading the worktree.
rebaseOverlayCandidate :: CommandRunner -> FilePath -> Text -> OverlayCandidate -> IO (Either Text OverlayCandidate)
rebaseOverlayCandidate run root parent candidate
  | parent == ocParent candidate = pure (Right candidate)
  | otherwise = withCandidateIndex run root $ \git -> do
      concurrent <- Set.fromList <$> treeChanges git (ocParent candidate) parent
      let conflicts = filter (`Set.member` concurrent) (ocPaths candidate)
      unless (null conflicts) $
        throwE ("committed changes overlap prepared unit paths: " <> T.pack (show conflicts))
      -- The isolated index needs Git's trivial deletion merge as well as
      -- its replacement and addition rules.
      void (git ["read-tree", "-i", "-m", "--aggressive", T.unpack (ocParent candidate), T.unpack parent, T.unpack (ocTree candidate)])
      tree <- T.strip <$> git ["write-tree"]
      pure (candidate {ocParent = parent, ocTree = tree})

-- | Restore paths whose prepared bytes and index entries still belong to the
-- unit. Paths changed in the meantime are left in place and reported.
restoreOverlayCandidate :: InTree -> CommandRunner -> FilePath -> OverlayCandidate -> IO [Text]
restoreOverlayCandidate tree run root candidate =
  case ocPaths candidate of
    [] -> pure []
    paths -> do
      checked <- runExceptT $ do
        headNow <- ExceptT (gitRevParseHead run root)
        actual <- ExceptT (captureOverlayCandidate run root (ocParent candidate) paths)
        committed <- treeChanges git (ocParent candidate) headNow
        edited <- treeChanges git (ocTree candidate) (ocTree actual)
        staged <- splitPaths <$> git (["diff", "--cached", "--no-renames", "--name-only", "-z", T.unpack (ocParent candidate), "--"] <> paths)
        tracked <- splitPaths <$> git (["ls-tree", "-r", "-z", "--name-only", T.unpack (ocParent candidate), "--"] <> paths)
        pure (Set.fromList (committed <> edited <> staged), Set.fromList tracked)
      case checked of
        Left err -> pure [T.pack (show paths) <> ": " <> err]
        Right (conflicts, tracked) ->
          concat <$> traverse (restorePath conflicts tracked) paths
  where
    git args = ExceptT $ do
      (code, out, err) <- gitRead run (["-C", root, "--literal-pathspecs"] <> args)
      pure $ case code of
        ExitSuccess -> Right (T.pack out)
        _ -> Left (T.strip (T.pack err))
    restorePath conflicts tracked path
      | path `Set.member` conflicts = pure [T.pack path]
      | path `Set.member` tracked = do
          result <- runExceptT (git ["restore", "--source=" <> T.unpack (ocParent candidate), "--worktree", "--", path])
          pure (either (\err -> [T.pack path <> ": " <> err]) (const []) result)
      | otherwise = do
          removed <- tryIOError (removeEbuild tree (root </> path))
          pure (either (\err -> [T.pack path <> ": " <> T.pack (show err)]) (const []) removed)

-- | Once the ref advances, a reconciliation error is a committed outcome.
data SignedCandidate = SignedCandidate
  { scCommit :: Text,
    scIndexError :: Maybe Text
  }
  deriving (Eq, Show)

signOverlayCandidate :: CommandRunner -> GpgHandle -> FilePath -> OverlayTarget -> OverlayCandidate -> Text -> IO (Either Text SignedCandidate)
signOverlayCandidate run gpg root target candidate message = runExceptT $ do
  key <- ExceptT (readySigningKey gpg root)
  commit <- ExceptT $ withSystemTempDirectory "overlay-sign-" $ \tmp -> do
    let checkout = tmp </> "checkout"
        local = git root Timed Nothing
        detached = git checkout Timed Nothing
        remove = void (runExceptT (local ["worktree", "remove", "--force", checkout]))
    runExceptT $ do
      void (local ["worktree", "add", "--detach", "--no-checkout", checkout, parent])
      ExceptT $ flip finally remove $ runExceptT $ do
        void (detached ["read-tree", "--reset", "-u", tree])
        env <- liftIO (signingChildEnv gpg)
        void (git checkout TimedInteractive (Just env) ["commit", "-S" <> T.unpack key, "-m", T.unpack message])
        result <- detached ["rev-parse", "HEAD"]
        actual <- detached ["show", "-s", "--format=%T%n%P", T.unpack result]
        unless (T.lines actual == [ocTree candidate, ocParent candidate]) $
          throwE "signed overlay commit has an unexpected tree or parent"
        pure result
  ExceptT $ mask_ $ runExceptT $ do
    let local = git root Timed Nothing
        branch = T.unpack (otLocalBranch target)
    current <- local ["symbolic-ref", "HEAD"]
    unless (current == otLocalBranch target) $
      throwE "the checked overlay branch is no longer checked out"
    case ocPaths candidate of
      [] -> pure ()
      paths -> do
        staged <- local (["--literal-pathspecs", "diff", "--cached", "--name-only", "-z", parent, "--"] <> paths)
        unless (T.null staged) $
          throwE ("index changed on prepared overlay paths: " <> T.pack (show (splitPaths staged)))
    void (local ["update-ref", "--no-deref", branch, T.unpack commit, parent])
    reconciled <- liftIO $ case ocPaths candidate of
      [] -> pure (Right ())
      paths -> do
        result <-
          tryIOError . runExceptT $
            void (local (["--literal-pathspecs", "reset", "--quiet", T.unpack commit, "--"] <> paths))
        pure (either (Left . T.pack . show) id result)
    pure (SignedCandidate commit (either Just (const Nothing) reconciled))
  where
    parent = T.unpack (ocParent candidate)
    tree = T.unpack (ocTree candidate)
    git dir measure env args = ExceptT $ do
      (code, out, err) <- gitReadWith run measure env (["-C", dir] <> args)
      pure $ case code of
        ExitSuccess -> Right (T.strip (T.pack out))
        _ -> Left ("overlay signing: git " <> T.pack (unwords (take 1 args)) <> " failed: " <> T.strip (T.pack err))

-- | True if @dir@ is inside a git work tree.
isGitWorkTree :: CommandRunner -> FilePath -> IO Bool
isGitWorkTree run dir = do
  (code, out, _) <-
    gitRead run ["-C", dir, "rev-parse", "--is-inside-work-tree"]
  pure $ code == ExitSuccess && "true" `T.isInfixOf` T.strip (T.pack out)

-- | Whether any of the given paths (relative to overlay or absolute under it)
-- are dirty (staged or unstaged) relative to HEAD.
pathsDirty :: CommandRunner -> FilePath -> [FilePath] -> IO (Either Text Bool)
pathsDirty run overlayRoot relPaths = do
  rootAbs <- makeAbsolute overlayRoot
  (code, out, err) <-
    gitRead run (["-C", rootAbs, "status", "--porcelain", "--"] <> relPaths)
  pure $
    if code /= ExitSuccess
      then Left ("git status failed: " <> T.pack err)
      else Right (not (null (lines out)))

-- | Stage only the given pathspecs and create a signed commit after GPG readiness.
gitAddAndSignedCommit ::
  CommandRunner ->
  GpgHandle ->
  FilePath ->
  [FilePath] ->
  Text ->
  IO (Either Text ())
gitAddAndSignedCommit run gpg overlayRoot relPaths message = do
  rootAbs <- makeAbsolute overlayRoot
  ready <- ensureGpgReady gpg rootAbs
  case ready of
    Left err -> pure (Left err)
    Right () -> do
      (codeAdd, _, errAdd) <-
        gitRead run (["-C", rootAbs, "add", "--"] <> relPaths)
      if codeAdd /= ExitSuccess
        then pure $ Left ("git add failed: " <> T.pack errAdd)
        else do
          env1 <- signingChildEnv gpg
          let commitArgs = ["-C", rootAbs, "commit", "-S", "-m", T.unpack message]
          -- Signing may prompt for a passphrase.
          (codeC, _, errC) <-
            gitReadWith run TimedInteractive (Just env1) commitArgs
          pure $
            if codeC == ExitSuccess
              then Right ()
              else Left ("git commit -S failed: " <> T.pack errC)

-- | @git rev-parse HEAD@ for the work tree at @dir@.
gitRevParseHead :: CommandRunner -> FilePath -> IO (Either Text Text)
gitRevParseHead run dir = do
  rootAbs <- makeAbsolute dir
  (code, out, err) <-
    gitRead run ["-C", rootAbs, "rev-parse", "HEAD"]
  pure $
    if code == ExitSuccess
      then Right (T.strip (T.pack out))
      else Left ("git rev-parse HEAD failed: " <> T.pack err)

-- | The last commit on @HEAD@'s history that touched any of these paths.
gitLastCommit :: CommandRunner -> FilePath -> [FilePath] -> IO (Either Text Text)
gitLastCommit run dir relPaths = do
  rootAbs <- makeAbsolute dir
  (code, out, err) <-
    gitRead run (["-C", rootAbs, "log", "-1", "--format=%H", "--"] <> relPaths)
  pure $ case T.strip (T.pack out) of
    _ | code /= ExitSuccess -> Left ("git log failed: " <> T.pack err)
    "" -> Left ("no commit touches " <> T.pack (unwords relPaths))
    commit -> Right commit

-- | Push the current branch to its configured remote.
gitPush :: CommandRunner -> FilePath -> IO (Either Text ())
gitPush run root = do
  rootAbs <- makeAbsolute root
  -- SSH may prompt (agent confirm or key passphrase).
  (code, _, err) <-
    gitReadWith run TimedInteractive Nothing ["-C", rootAbs, "push"]
  pure $
    if code == ExitSuccess
      then Right ()
      else Left ("git push failed: " <> T.pack err)

-- | The branch and endpoint checked before the run makes any commits.
data OverlayTarget = OverlayTarget
  { otLocalBranch :: Text,
    otRemote :: Text,
    otDestination :: Text,
    otEndpoint :: Text
  }
  deriving (Eq, Show)

resolveOverlayTarget :: CommandRunner -> FilePath -> IO (Either Text OverlayTarget)
resolveOverlayTarget run dir = runExceptT $ do
  (code, out, _) <- local ["symbolic-ref", "--quiet", "HEAD"]
  let branch = T.strip (T.pack out)
      short = T.drop (T.length "refs/heads/") branch
      missing = "overlay branch " <> short <> " has no upstream configured as a single remote branch; set one with git branch --set-upstream-to"
  if code /= ExitSuccess || not ("refs/heads/" `T.isPrefixOf` branch)
    then throwE "overlay is on a detached HEAD; check out a branch that tracks its upstream"
    else do
      remote <- setting "--get" missing ("branch." <> short <> ".remote")
      destination <- setting "--get-all" missing ("branch." <> short <> ".merge")
      (refCode, _, _) <- local ["check-ref-format", T.unpack destination]
      if remote == "." || refCode /= ExitSuccess || not ("refs/heads/" `T.isPrefixOf` destination)
        then throwE missing
        else do
          let label = "overlay upstream remote " <> remote
              mirrorKey = "remote." <> remote <> ".mirror"
          (mirrorCode, mirror, _) <- local ["config", "--bool", "--get", T.unpack mirrorKey]
          case (mirrorCode, lines mirror) of
            (ExitFailure 1, []) -> pure ()
            (ExitSuccess, ["false"]) -> pure ()
            _ -> throwE (label <> " must have mirror mode disabled; fix " <> mirrorKey)
          fetch <- oneLine (label <> " needs an effective fetch URL") =<< local ["remote", "get-url", "--", T.unpack remote]
          push <- oneLine (label <> " needs exactly one effective push URL") =<< local ["remote", "get-url", "--push", "--all", "--", T.unpack remote]
          if fetch /= push
            then throwE (label <> " must have matching effective fetch and push URLs; fix its url, pushurl, or URL rewriting settings")
            else do
              let target = OverlayTarget branch remote destination push
              ExceptT (checkOverlayAlias run dir target)
              pure target
  where
    local args = ExceptT (Right <$> gitRead run (["-C", dir] <> args))
    setting query message key = oneLine message =<< local ["config", query, T.unpack key]
    oneLine message = \case
      (ExitSuccess, out, _) | [value] <- lines out, not (null value) -> pure (T.pack value)
      _ -> throwE message

-- Git expands a URL rewrite once. An exact match for a synthetic URL binds
-- both transports to the already expanded endpoint without re-expanding it.
overlayAlias :: OverlayTarget -> String
overlayAlias target = "mndz-overlay-manager::" <> T.unpack (otEndpoint target)

checkOverlayAlias :: CommandRunner -> FilePath -> OverlayTarget -> IO (Either Text ())
checkOverlayAlias run dir target
  | "=" `T.isInfixOf` otEndpoint target = pure (Left "overlay endpoint cannot be bound because it contains =; use the canonical GitHub repository URL")
  | otherwise = do
      (code, out, err) <-
        gitRead run ["-C", dir, "config", "--null", "--get-regexp", "^(remote\\.|url\\..*\\.(insteadof|pushinsteadof)$)"]
      let alias = T.pack (overlayAlias target)
          entries = map (T.breakOn "\n") (T.splitOn "\0" (T.pack out))
          collides (key, value) =
            ("remote." <> alias <> ".") `T.isPrefixOf` key
              || ("url." `T.isPrefixOf` key && T.drop 1 value == alias)
          collision = "overlay endpoint conflicts with a Git setting for the reserved mndz-overlay-manager transport alias; remove that setting"
      case code of
        ExitSuccess | any collides entries -> pure (Left collision)
        _ | code == ExitSuccess || code == ExitFailure 1 -> do
          -- Also exclude legacy named remotes kept outside Git config.
          (remoteCode, _, remoteErr) <- gitRead run ["-C", dir, "remote", "get-url", "--", overlayAlias target]
          pure $ case remoteCode of
            ExitSuccess -> Left collision
            ExitFailure 2 -> Right ()
            _ -> Left ("could not check overlay transport alias: " <> T.strip (T.pack remoteErr))
        _ -> pure (Left ("could not check overlay URL rewriting: " <> T.strip (T.pack err)))

overlayTransportArgs :: FilePath -> OverlayTarget -> [String]
overlayTransportArgs dir target =
  ["-C", dir, "-c", rewrite "insteadOf", "-c", rewrite "pushInsteadOf"]
  where
    rewrite kind = "url." <> T.unpack (otEndpoint target) <> "." <> kind <> "=" <> overlayAlias target

overlayPushArgs :: FilePath -> OverlayTarget -> Text -> [String]
overlayPushArgs dir target commit =
  overlayTransportArgs dir target
    <> ["push", "--no-force", "--no-follow-tags", "--no-recurse-submodules", "--", overlayAlias target, T.unpack (commit <> "^{commit}:" <> otDestination target)]

pushOverlayCommit :: CommandRunner -> FilePath -> OverlayTarget -> Text -> IO (Either Text ())
pushOverlayCommit run dir target commit = runExceptT $ do
  ExceptT (checkOverlayAlias run dir target)
  ExceptT $ do
    (code, _, err) <- gitReadWith run TimedInteractive Nothing (overlayPushArgs dir target commit)
    pure $
      if code == ExitSuccess
        then Right ()
        else Left ("git push failed: " <> T.strip (T.pack err))

overlayRecoveryCommand :: FilePath -> OverlayTarget -> Text -> Text
overlayRecoveryCommand dir target commit =
  T.pack (unwords ("git" : "-C" : map shellQuote (drop 1 (overlayPushArgs dir target commit))))

-- | Fetch a single ref into a per-invocation ref so concurrent fetches cannot
-- substitute their FETCH_HEAD, and remove that ref on either exit path.
checkOverlaySync :: CommandRunner -> IO (Either Text ()) -> FilePath -> OverlayTarget -> IO (Either Text UpstreamSync)
checkOverlaySync run beforeFetch dir target =
  withSystemTempDirectory "overlay-sync-" $ \tmp -> do
    let fetched = "refs/mndz-overlay-manager/" <> takeFileName tmp
        refspec = T.unpack (otDestination target) <> ":" <> fetched
        destination = otRemote target <> "/" <> T.drop (T.length "refs/heads/") (otDestination target)
        cleanup = void (gitRead run ["-C", dir, "update-ref", "-d", fetched])
    runExceptT $ do
      ExceptT (checkOverlayAlias run dir target)
      ExceptT beforeFetch
      ExceptT $ bracket_ (pure ()) cleanup $ do
        (code, _, err) <-
          gitReadWith run TimedInteractive Nothing $
            overlayTransportArgs dir target
              <> ["fetch", "--quiet", "--no-write-fetch-head", "--no-tags", "--no-recurse-submodules", "--refmap=", "--", overlayAlias target, refspec]
        if code /= ExitSuccess
          then pure (Left ("git fetch of " <> destination <> " failed: " <> T.strip (T.pack err)))
          else compareUpstream run dir (T.drop (T.length "refs/heads/") (otLocalBranch target)) destination (T.unpack (otLocalBranch target)) fetched

-- | Path of @file@ relative to @overlayRoot@ (both absolute preferred).
relativeOverlayPath :: FilePath -> FilePath -> IO FilePath
relativeOverlayPath overlayRoot file = do
  rootAbs <- makeAbsolute overlayRoot
  fileAbs <- makeAbsolute file
  pure $ normalise (makeRelative rootAbs fileAbs)

-- | Where a worktree's current branch stands against its upstream.
data UpstreamSync
  = SyncDetached
  | -- | Branch.
    SyncNoUpstream Text
  | SyncInSync
  | -- | Branch, upstream, and the commits only on the local branch (count,
    -- then up to ten as @\<short-sha\> \<subject\>@).
    SyncAhead Text Text (Int, [Text])
  | -- | Branch, upstream, and the commits only on the upstream.
    SyncBehind Text Text (Int, [Text])
  | -- | Branch, upstream, local-only commits, upstream-only commits.
    SyncDiverged Text Text (Int, [Text]) (Int, [Text])
  deriving (Eq, Show)

-- | Resolve the branch and its upstream (failing before any fetch when
-- detached or without upstream), run @beforeFetch@ (the Git Operations
-- check), fetch the upstream's remote, and compare.
checkUpstreamSync :: CommandRunner -> IO (Either Text ()) -> FilePath -> IO (Either Text UpstreamSync)
checkUpstreamSync run beforeFetch dir = do
  (codeB, outB, _) <- gitRead run ["-C", dir, "symbolic-ref", "--quiet", "--short", "HEAD"]
  let branch = T.strip (T.pack outB)
  if codeB /= ExitSuccess || T.null branch
    then pure (Right SyncDetached)
    else do
      (codeU, outU, _) <- gitRead run ["-C", dir, "rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}"]
      let upstream = T.strip (T.pack outU)
      if codeU /= ExitSuccess || T.null upstream
        then pure (Right (SyncNoUpstream branch))
        else do
          (codeR, outR, errR) <- gitRead run ["-C", dir, "config", "--get", "branch." <> T.unpack branch <> ".remote"]
          let remote = T.strip (T.pack outR)
          if codeR /= ExitSuccess || T.null remote
            then pure (Left ("could not read the remote of branch " <> branch <> ": " <> T.strip (T.pack errR)))
            else do
              health <- beforeFetch
              case health of
                Left err -> pure (Left err)
                Right () -> do
                  -- SSH may prompt (agent confirm or key passphrase).
                  (codeF, _, errF) <- gitReadWith run TimedInteractive Nothing ["-C", dir, "fetch", "--quiet", T.unpack remote]
                  if codeF /= ExitSuccess
                    then pure (Left ("git fetch " <> remote <> " failed: " <> T.strip (T.pack errF)))
                    else compareUpstream run dir branch upstream "HEAD" "@{u}"

compareUpstream :: CommandRunner -> FilePath -> Text -> Text -> String -> String -> IO (Either Text UpstreamSync)
compareUpstream run dir branch upstream localRef upstreamRef = do
  (codeC, outC, errC) <- gitRead run ["-C", dir, "rev-list", "--left-right", "--count", upstreamRef <> "..." <> localRef]
  case map (reads @Int) (words outC) of
    [[(behind, "")], [(ahead, "")]] | codeC == ExitSuccess -> do
      local <- if ahead > 0 then commits (upstreamRef <> ".." <> localRef) else pure []
      remoteOnly <- if behind > 0 then commits (localRef <> ".." <> upstreamRef) else pure []
      pure . Right $ case (ahead > 0, behind > 0) of
        (False, False) -> SyncInSync
        (True, False) -> SyncAhead branch upstream (ahead, local)
        (False, True) -> SyncBehind branch upstream (behind, remoteOnly)
        (True, True) -> SyncDiverged branch upstream (ahead, local) (behind, remoteOnly)
    _ -> pure (Left ("could not compare " <> branch <> " with " <> upstream <> ": " <> T.strip (T.pack errC)))
  where
    commits range = do
      (code, out, _) <- gitRead run ["-C", dir, "log", "--format=%h %s", "--max-count=" <> show maxNamed, range]
      pure (if code == ExitSuccess then filter (not . T.null) (map T.strip (T.lines (T.pack out))) else [])
    maxNamed = 10 :: Int

-- | The refusal for a repository (@overlay@ or @assets@ worktree) that is
-- not in sync, or 'Nothing' when it is.
upstreamSyncError :: Text -> FilePath -> UpstreamSync -> Maybe Text
upstreamSyncError label dir = \case
  SyncInSync -> Nothing
  SyncDetached ->
    Just (label <> " " <> T.pack dir <> " is on a detached HEAD; check out a branch that tracks its upstream, then run update again")
  SyncNoUpstream branch ->
    Just (label <> " branch " <> branch <> " in " <> T.pack dir <> " has no upstream; set one with git branch --set-upstream-to, then run update again")
  SyncAhead branch upstream local ->
    Just (label <> " branch " <> branch <> " is ahead of " <> upstream <> " by " <> count local <> named local <> "; push or reconcile it, then run update again")
  SyncBehind branch upstream remote ->
    Just (label <> " branch " <> branch <> " is behind " <> upstream <> " by " <> count remote <> named remote <> "; pull it, then run update again")
  SyncDiverged branch upstream local remote ->
    Just
      ( label
          <> " branch "
          <> branch
          <> " has diverged from "
          <> upstream
          <> " (local only: "
          <> count local
          <> named local
          <> "; upstream only: "
          <> count remote
          <> named remote
          <> "); reconcile it, then run update again"
      )
  where
    count (n, _) = T.pack (show n) <> (if n == 1 then " commit" else " commits")
    named (_, cs) = " (" <> T.intercalate "; " cs <> ")"
