{-# LANGUAGE OverloadedStrings #-}

-- | Docker session for full-path DepsAndAssets materialize child processes.
--
-- Production builders keep their @CommandRunner@ bodies; this module creates
-- one container per unit, then prefixes language / @tar@ / @git@ /
-- @pycargoebuild@ invocations with @docker exec@. Unit tests inject a fake
-- inner runner so no live daemon is required.
module Update.Process.Docker
  ( defaultMaterializeImage,
    materializeImageEnvVar,
    materializeBuilderHome,
    secretMaterializeEnvKeys,
    MaterializeDockerCfg (..),
    MaterializeUnitRef (..),
    resolveMaterializeImage,
    resolveMaterializeDockerCfg,
    materializeSessionName,
    materializeCreateArgs,
    materializeExecArgs,
    wrapMaterializeExecRequest,
    withUnitMaterializeSession,
    withPackageContainer,
    measuredContainerExec,
    waitUntilRunning,
    registerContainerCgroup,
    snapshotContainer,
    inspectRunning,
    tryDocker,
    removeContainer,
    inspectMaterializeImage,
    missingImageMessage,

    -- * Leftover sweep
    SweepKind (..),
    SweepResult (..),
    SweptItem (..),
    ownerLabelFields,
    sweepItem,
    sweepStaleContainers,
    reportSweep,

    -- * Portage tools container
    toolsGentooTreeDir,
    toolsScratchDir,
    toolsEgencacheCacheDir,
    ToolsContainerCfg (..),
    resolveToolsContainerCfg,
    toolsContainerName,
    toolsRepositoriesConfiguration,
    toolsCreateArgs,
    toolsExecArgs,
    ToolsSession,
    newToolsSession,
    toolsSessionRunner,
    closeToolsSession,
    withToolsSession,
  )
where

import Control.Concurrent (threadDelay)
import Control.Concurrent.MVar (MVar, modifyMVar, modifyMVar_, newMVar)
import Control.Exception (SomeException, bracket, displayException, finally, mask, onException, throwIO, try)
import Control.Monad (void, when)
import Data.Aeson ((.=))
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.List (intercalate, isPrefixOf)
import Data.Maybe (catMaybes, fromMaybe, isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Word (Word64)
import Metrics.Container (CgroupRoots, cgroupOfPid, cgroupSnapshot, currentMemory)
import Metrics.Core (Metrics (..), Outcome (..), trySync, withSpan)
import Metrics.Process (ingestTimeFile, procEndAttrs, procStartAttrs, timeFileName, timeWrapArgs)
import Metrics.Startup (gnuTimePath)
import Portage.MakeOpts (configureMakeOpts)
import Process.Owner
import Process.Priority (EffectivePriority, priorityToolCheck, priorityWrap)
import System.Directory (makeAbsolute)
import System.Environment (lookupEnv)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.Posix.User (getRealGroupID, getRealUserID)
import Text.Read (readMaybe)
import Update.Process
  ( CommandRunner,
    Measure (..),
    ProcessMode (..),
    ProcessRequest (..),
    ProcessResult (..),
    RemovalClock (..),
    Teardown (..),
    plainTeardown,
  )
import Update.TempWorkspace (UnitDirs (..))

-- | Default image tag used when @MNDZ_MATERIALIZE_IMAGE@ is unset.
defaultMaterializeImage :: String
defaultMaterializeImage = "mndz-overlay-manager/materialize:local"

-- | Environment override for the materialize image tag.
materializeImageEnvVar :: String
materializeImageEnvVar = "MNDZ_MATERIALIZE_IMAGE"

-- | Generic @HOME@ inside the materialize container (not the operator home).
materializeBuilderHome :: FilePath
materializeBuilderHome = "/home/builder"

-- | Host secrets that must never be passed into the materialize container.
secretMaterializeEnvKeys :: [String]
secretMaterializeEnvKeys =
  [ "GITHUB_TOKEN",
    "GH_TOKEN",
    "GNUPGHOME",
    "SSH_AUTH_SOCK",
    "SSH_AGENT_PID"
  ]

forcedEnvKeys :: [String]
forcedEnvKeys =
  [ "HOME",
    "XDG_CONFIG_HOME",
    "XDG_CACHE_HOME",
    "PATH",
    "SBCL_HOME",
    "SBCL_SOURCE_ROOT",
    "npm_config_nodedir",
    "npm_config_python",
    "PYTHON"
  ]

-- | Image + identity for one materialize session (binds come from the unit).
data MaterializeDockerCfg = MaterializeDockerCfg
  { -- | Image tag (@mndz-overlay-manager/materialize:local@ or override).
    mdcImage :: String,
    -- | @uid:gid@ passed to @docker create@/@exec --user@.
    mdcUser :: String,
    -- | Run-id segment used in the container name and run label.
    mdcRunId :: String,
    mdcJobs :: Int,
    -- | This command, recorded on the owner labels (not parsed from run-id).
    mdcOwner :: Owner,
    -- | Run metrics @time/@ directory, bind-mounted when recording.
    mdcTimeDir :: Maybe FilePath,
    -- | Host path of the managed Gentoo tree, bound read-only at
    -- @/var/db/repos/gentoo@ (for example @pycargoebuild@'s license mapping).
    mdcGentooTree :: FilePath,
    -- | The manager's effective priority, applied to every workload exec.
    mdcPriority :: EffectivePriority,
    -- | How a session container is removed ('plainTeardown' outside @update@).
    mdcTeardown :: Teardown
  }
  deriving (Eq, Show)

-- | Category / package / PV used in the session name.
data MaterializeUnitRef = MaterializeUnitRef
  { murCategory :: Text,
    murPackage :: Text,
    murPV :: Text
  }
  deriving (Eq, Show)

resolveMaterializeImage :: IO String
resolveMaterializeImage = do
  m <- lookupEnv materializeImageEnvVar
  pure (fromMaybe defaultMaterializeImage (nonEmpty m))
  where
    nonEmpty (Just s) | not (null s) = Just s
    nonEmpty _ = Nothing

-- | Resolve image, host uid:gid, and this command's identity for a run. @timeDir@ is the
-- run metrics @time/@ directory when recording; @gentooTree@ the managed tree.
resolveMaterializeDockerCfg :: Int -> String -> Maybe FilePath -> FilePath -> EffectivePriority -> IO MaterializeDockerCfg
resolveMaterializeDockerCfg jobs runId timeDir gentooTree priority = do
  image <- resolveMaterializeImage
  uid <- getRealUserID
  gid <- getRealGroupID
  owner <- currentOwner
  pure
    MaterializeDockerCfg
      { mdcImage = image,
        mdcUser = show uid <> ":" <> show gid,
        mdcRunId = runId,
        mdcJobs = jobs,
        mdcOwner = owner,
        mdcTimeDir = timeDir,
        mdcGentooTree = gentooTree,
        mdcPriority = priority,
        mdcTeardown = plainTeardown
      }

-- | @mndz-mat-\<runId\>-\<cat\>-\<pn\>-\<pv\>@ with @/@ replaced by @-@.
materializeSessionName :: MaterializeDockerCfg -> MaterializeUnitRef -> String
materializeSessionName cfg unit =
  sanitizeDockerName $
    "mndz-mat-"
      <> mdcRunId cfg
      <> "-"
      <> T.unpack (murCategory unit)
      <> "-"
      <> T.unpack (murPackage unit)
      <> "-"
      <> T.unpack (murPV unit)

sanitizeDockerName :: String -> String
sanitizeDockerName = map (\c -> if c == '/' then '-' else c)

-- | @docker create@ argv (no @docker@ binary): @--rm@, name, labels, user,
-- forced env, the managed tree read-only at @/var/db/repos/gentoo@, unit
-- @work/@ and @out/@ binds (plus the run metrics @time/@ directory when
-- recording), image, @sleep infinity@.
materializeCreateArgs ::
  MaterializeDockerCfg ->
  MaterializeUnitRef ->
  UnitDirs ->
  [String]
materializeCreateArgs cfg unit dirs =
  [ "create",
    "--rm",
    "--user",
    mdcUser cfg,
    "--name",
    materializeSessionName cfg unit
  ]
    <> labelFlags (mdcRunId cfg) (mdcOwner cfg)
    <> [ "--env",
         "HOME=" <> materializeBuilderHome,
         "--env",
         "XDG_CONFIG_HOME=" <> materializeBuilderHome <> "/.config",
         "--env",
         "XDG_CACHE_HOME=/tmp/builder-cache",
         "--env",
         "npm_config_nodedir=/usr",
         "--env",
         "npm_config_python=/usr/bin/python3",
         "--env",
         "PYTHON=/usr/bin/python3",
         "--mount",
         "type=bind,src=" <> mdcGentooTree cfg <> ",dst=" <> toolsGentooTreeDir <> ",readonly",
         "--mount",
         bindMount (udWork dirs),
         "--mount",
         bindMount (udOut dirs)
       ]
    <> concat [["--mount", bindMount d] | Just d <- [mdcTimeDir cfg]]
    <> [ mdcImage cfg,
         "sleep",
         "infinity"
       ]
  where
    bindMount p = "type=bind,src=" <> p <> ",dst=" <> p

-- | @docker exec@ argv for one builder request. With @innerTime@, the
-- in-container command runs under GNU time writing that @.inner@ file. The
-- priority prelude runs outside GNU time, which still measures the command.
materializeExecArgs :: MaterializeDockerCfg -> String -> Maybe FilePath -> ProcessRequest -> [String]
materializeExecArgs cfg name innerTime req =
  ["exec"]
    ++ ["--user", mdcUser cfg]
    ++ workdirFlags
    ++ concatMap envFlag (execEnv req)
    ++ stdinFlags
    ++ [name]
    ++ innerCmd
  where
    workdirFlags = case prCwd req of
      Just d -> ["--workdir", d]
      Nothing -> []
    stdinFlags
      | null (prStdin req) = []
      | otherwise = ["-i"]
    argv = case prMode req of
      ExecCmd cmd args -> cmd : args
      ShellCmd sh -> ["sh", "-c", sh]
    innerCmd = priorityWrap (mdcPriority cfg) $ case innerTime of
      Nothing -> argv
      Just file -> let (t, targs) = timeWrapArgs file argv in t : targs

-- | Rewrite a host process request into @docker exec … name cmd@.
wrapMaterializeExecRequest ::
  MaterializeDockerCfg ->
  String ->
  Maybe FilePath ->
  ProcessRequest ->
  ProcessRequest
wrapMaterializeExecRequest cfg name innerTime req =
  ProcessRequest
    { prMode = ExecCmd "docker" (materializeExecArgs cfg name innerTime req),
      prCwd = Nothing,
      prEnv = Nothing,
      prStdin = prStdin req,
      prMeasure = maybe (prMeasure req) (const TimedContainerExec) innerTime
    }

envFlag :: (String, String) -> [String]
envFlag (k, v) = ["--env", k <> "=" <> v]

execEnv :: ProcessRequest -> [(String, String)]
execEnv req =
  [ (k, v)
  | (k, v) <- fromMaybe [] (prEnv req),
    not (dropKey k)
  ]
  where
    dropKey k =
      k `elem` secretMaterializeEnvKeys
        || k `elem` forcedEnvKeys
        || "SSH_" `isPrefixOf` k

-- | Create/start one unit session, run the continuation with an exec runner,
-- and @docker rm -f@ on success, @Left@, or exception.
--
-- Create/start failure is @Left@ (unit hard-fail). Exec into a session that is
-- not running is a hard-fail; a replacement session is not opened.
--
-- When run metrics record, the session is one @container.session@ span, the
-- image must provide GNU time, and the container's cgroup totals are written
-- as a @container@ event before removal.
withUnitMaterializeSession ::
  Metrics ->
  CgroupRoots ->
  CommandRunner ->
  MaterializeDockerCfg ->
  MaterializeUnitRef ->
  UnitDirs ->
  (CommandRunner -> IO (Either Text a)) ->
  IO (Either Text a)
withUnitMaterializeSession m roots inner cfg unit dirs k = do
  let name = materializeSessionName cfg unit
      recording = mEnabled m && isJust (mdcTimeDir cfg)
      session =
        withSpan m "container.session" ["container" .= name, "image" .= mdcImage cfg] $ do
          withPackageContainer
            m
            (mdcTeardown cfg)
            inner
            "materialize container"
            name
            (dockerCreate inner cfg unit dirs)
            (dockerStart inner name)
            $ do
              ready <- configurePortageSession inner name (mdcJobs cfg) (mdcPriority cfg)
              case ready of
                Left err -> pure (Left err)
                Right () -> do
                  timeOk <-
                    if recording
                      then checkContainerGnuTime inner cfg name
                      else pure (Right ())
                  case timeOk of
                    Left err -> pure (Left err)
                    Right () -> do
                      mCgroup <-
                        if recording
                          then registerContainerCgroup m roots inner name
                          else pure Nothing
                      mWithPackContext m name (currentMemory roots (mCgroup >>= either (const Nothing) Just)) (k (sessionExecRunner m inner cfg name))
                        `finally` snapshotContainer m roots name mCgroup
  session

-- | Create and start the package container @name@, run the body, and remove
-- the container on return or exception. The result is the body's own: a
-- removal that cannot be confirmed is logged, keeps the container counted as
-- live, and is passed to 'blockAdmission', so that @update@ never runs more
-- package containers than it has jobs.
withPackageContainer ::
  Metrics ->
  Teardown ->
  CommandRunner ->
  -- | What the container is, for messages.
  Text ->
  String ->
  IO (Either Text ()) ->
  IO (Either Text ()) ->
  IO (Either Text a) ->
  IO (Either Text a)
withPackageContainer m teardown run what name create start body = mask $ \restore -> do
  blocked <- admissionError teardown
  case blocked of
    Just why -> pure (Left ("container not started: " <> why))
    Nothing -> do
      live <- newIORef False
      let container = what <> " " <> T.pack name
          unconfirmed err = do
            blockAdmission teardown container
            void (trySync (warnTeardown teardown ("could not confirm the removal of " <> container <> ": " <> err)))
          remove =
            removeContainer (removalClock teardown) run name >>= \case
              Left err -> unconfirmed err
              Right () -> do
                counted <- readIORef live
                when counted (mPackageDelta m (-1))
          cleanup = runTeardown teardown ("removing " <> container) remove `onException` unconfirmed "interrupted"
          started =
            start >>= \case
              Left err -> pure (Left err)
              Right () -> do
                writeIORef live True
                mPackageDelta m 1
                restore body
      create >>= \case
        Left err -> pure (Left err)
        Right () -> started `finally` cleanup

-- | Wait for the container, configure Portage, and check for the priority
-- tools (only when a priority change applies) before any workload exec.
configurePortageSession :: CommandRunner -> String -> Int -> EffectivePriority -> IO (Either Text ())
configurePortageSession run name jobs priority = do
  ready <- waitUntilRunning run name
  case ready of
    Left err -> pure (Left err)
    Right () -> do
      configured <- runDockerAs Lifecycle run ["exec", "--user", "0:0", name, "sh", "-c", T.unpack (configureMakeOpts (T.pack (show jobs)))] ""
      case configured of
        Left err -> pure (Left ("container setup failed configuring /etc/portage/make.conf: " <> err))
        Right _ -> case priorityToolCheck priority of
          Nothing -> pure (Right ())
          Just check -> do
            found <- runDockerAs Lifecycle run ["exec", name, "sh", "-c", T.unpack check] ""
            pure $ case found of
              Left err -> Left ("container setup failed: " <> err)
              Right _ -> Right ()

-- | Once per recording session: @/usr/bin/time@ in the container must be GNU
-- Time, or the unit hard-fails naming the image and @--no-metrics@.
checkContainerGnuTime :: CommandRunner -> MaterializeDockerCfg -> String -> IO (Either Text ())
checkContainerGnuTime run cfg name = do
  res <- runDocker run ["exec", name, gnuTimePath, "--version"] ""
  pure $ case res of
    Right out | "GNU Time" `T.isInfixOf` T.pack out -> Right ()
    _ ->
      Left $
        "materialize image "
          <> T.pack (mdcImage cfg)
          <> " does not provide GNU time at "
          <> T.pack gnuTimePath
          <> "; run metrics need it in the image (rebuild it with sys-process/time) \
             \or pass --no-metrics"

-- | Resolve the container's cgroup through its init PID and register it with
-- the recorder (sampler "ours" test). 'Nothing' when it cannot be resolved.
registerContainerCgroup :: Metrics -> CgroupRoots -> CommandRunner -> String -> IO (Maybe (Either Text Text))
registerContainerCgroup m roots run name = do
  pidOut <- runDocker run ["inspect", "--format", "{{.State.Pid}}", name] ""
  cg <- case pidOut >>= parsePid of
    Left err -> pure (Left err)
    Right pid -> cgroupOfPid roots pid
  case cg of
    Right path -> mRegisterCgroup m path
    Left _ -> pure ()
  pure (Just cg)
  where
    parsePid out = case readMaybe (trim out) :: Maybe Int of
      Just p | p > 0 -> Right p
      _ -> Left ("container has no running init pid: " <> T.strip (T.pack out))

-- | @container@ event with cgroup CPU and peak memory, or the reason it could
-- not be read.
snapshotContainer :: Metrics -> CgroupRoots -> String -> Maybe (Either Text Text) -> IO ()
snapshotContainer m roots name = \case
  Nothing -> pure ()
  Just (Left err) -> mEvent m "container" ["container" .= name, "error" .= err]
  Just (Right cg) -> do
    attrs <- cgroupSnapshot roots cg
    mEvent m "container" (("container" .= name) : attrs)

sessionExecRunner ::
  Metrics ->
  CommandRunner ->
  MaterializeDockerCfg ->
  String ->
  CommandRunner
sessionExecRunner m inner cfg name req = do
  res <- case (mEnabled m, mdcTimeDir cfg, prMeasure req) of
    (True, Just dir, Timed) ->
      measuredContainerExec m inner name dir (\f -> wrapMaterializeExecRequest cfg name f req) req
    _ -> inner (wrapMaterializeExecRequest cfg name Nothing req)
  checkSession res
  where
    checkSession res =
      if prExitCode res == ExitSuccess
        then pure res
        else do
          running <- inspectRunning inner name
          case running of
            Right True -> pure res
            _ ->
              pure
                res
                  { prExitCode = ExitFailure 1,
                    prStderr = T.unpack deadSessionMessage
                  }

-- | One @container.exec@ parent span named after the container, with the
-- inner @proc@ (in-container GNU time, @.inner@) and the outer @proc@ (host
-- @docker exec@, @.outer@) under it. @wrap@ builds the host request given
-- the @.inner@ time file; @req@ is the in-container command it runs.
measuredContainerExec ::
  Metrics ->
  CommandRunner ->
  String ->
  FilePath ->
  (Maybe FilePath -> ProcessRequest) ->
  ProcessRequest ->
  IO ProcessResult
measuredContainerExec m inner name dir wrap req = do
  innerAttrs <- procStartAttrs m cmd args (prCwd req)
  mask $ \restore -> do
    parent <- mSpanStart m "container.exec" ["container" .= name, "cmd" .= T.pack cmd]
    innerSid <- mSpanStart m "proc" (innerAttrs <> ["container" .= name, "side" .= ("inner" :: Text)])
    pkg <- mCurrentPackage m
    let innerFile = dir </> timeFileName innerSid pkg cmd ".inner"
        execReq = wrap (Just innerFile)
    r <- try @SomeException (restore (mWithParent m (Just parent) (inner execReq)))
    case r of
      Left e -> do
        mSpanEnd m innerSid OutcomeFail []
        mSpanEnd m parent OutcomeFail []
        throwIO e
      Right res -> do
        timeAttrs <- ingestTimeFile innerFile
        let outcome = if prExitCode res == ExitSuccess then OutcomeOk else OutcomeFail
        mSpanEnd m innerSid outcome (procEndAttrs res <> timeAttrs)
        mSpanEnd m parent outcome []
        pure res
  where
    (cmd, args) = case prMode req of
      ExecCmd c as -> (c, as)
      ShellCmd s -> ("sh", ["-c", s])

deadSessionMessage :: Text
deadSessionMessage = "materialize session is not running"

dockerCreate ::
  CommandRunner ->
  MaterializeDockerCfg ->
  MaterializeUnitRef ->
  UnitDirs ->
  IO (Either Text ())
dockerCreate run cfg unit dirs = do
  -- The session's idle process lives until @docker rm@: never GNU-time wrapped.
  res <-
    runDockerAs
      Lifecycle
      run
      (materializeCreateArgs cfg unit dirs)
      ""
  pure $
    either
      (Left . ("could not create materialize session: " <>))
      (const (Right ()))
      res

dockerStart :: CommandRunner -> String -> IO (Either Text ())
dockerStart run name = do
  res <- runDocker run ["start", name] ""
  pure $
    either
      (Left . ("could not start materialize session: " <>))
      (const (Right ()))
      res

dockerRm :: CommandRunner -> String -> IO ()
dockerRm run name = do
  _ <- runDocker run ["rm", "-f", name] ""
  pure ()

waitUntilRunning :: CommandRunner -> String -> IO (Either Text ())
waitUntilRunning run name = go (50 :: Int)
  where
    go 0 =
      pure $
        Left $
          "materialize session did not become running: " <> T.pack name
    go n = do
      running <- inspectRunning run name
      case running of
        Left err -> pure (Left err)
        Right True -> pure (Right ())
        Right False -> do
          threadDelay 100_000
          go (n - 1)

inspectRunning :: CommandRunner -> String -> IO (Either Text Bool)
inspectRunning run name = do
  res <-
    runDocker
      run
      ["inspect", "--format", "{{.State.Running}}", name]
      ""
  pure $ case res of
    Left err ->
      Left ("could not inspect materialize session: " <> err)
    Right out ->
      case T.toLower (T.strip (T.pack out)) of
        "true" -> Right True
        "false" -> Right False
        _ ->
          Left $
            "could not parse materialize session state from: "
              <> T.strip (T.pack out)

runDocker :: CommandRunner -> [String] -> String -> IO (Either Text String)
runDocker = runDockerAs Timed

runDockerAs :: Measure -> CommandRunner -> [String] -> String -> IO (Either Text String)
runDockerAs measure run args stdin = do
  res <-
    run
      ProcessRequest
        { prMode = ExecCmd "docker" args,
          prCwd = Nothing,
          prEnv = Nothing,
          prStdin = stdin,
          prMeasure = measure
        }
  pure $
    if prExitCode res == ExitSuccess
      then Right (prStdout res)
      else Left (T.strip (T.pack (prStderr res)))

-- | 'runDocker' with a synchronous exception as its 'Left'.
tryDocker :: CommandRunner -> [String] -> IO (Either Text String)
tryDocker run args =
  either (Left . T.pack . displayException) (either (Left . named) Right) <$> trySync (runDocker run args "")
  where
    named err = if T.null err then "docker " <> T.pack (unwords (take 1 args)) <> " failed" else err

------------------------------------------------------------------------
-- Confirmed removal

-- | How long a container may stay listed after its removal reported an error.
removalWaitNs :: Word64
removalWaitNs = 60_000_000_000

-- | @docker rm -f@. When it reports an error, the removal still counts once
-- Docker no longer lists the container: another client may be removing it, or
-- it may be gone already. A failed listing confirms nothing. Names are
-- compared whole, because Docker's own name filter is a pattern.
removeContainer :: RemovalClock -> CommandRunner -> String -> IO (Either Text ())
removeContainer clock run name = tryDocker run ["rm", "-f", name] >>= either confirm (const (pure (Right ())))
  where
    confirm err = do
      start <- rcNow clock
      let poll = do
            listed <- tryDocker run ["ps", "-a", "--filter", "label=" <> materializeProductLabel, "--format", "{{.Names}}"]
            now <- rcNow clock
            case listed of
              Right out | not (present out) -> pure (Right ())
              _
                | now - min now start < removalWaitNs -> rcDelay clock 1_000_000 >> poll
                | otherwise -> pure (Left (err <> either ("; could not list containers: " <>) (const "; still listed after 60 seconds") listed))
      poll
    present = elem (T.pack name) . concatMap (map T.strip . T.splitOn ",") . T.lines . T.pack

------------------------------------------------------------------------
-- Leftover sweep

data SweepKind = SweepContainer | SweepSnapshot
  deriving (Eq, Show)

data SweepResult
  = SweepRemoved
  | SweepKept
  | -- | The removal failed, and why.
    SweepFailed Text
  deriving (Eq, Show)

-- | An item a sweep examined, what became of it, and why.
data SweptItem = SweptItem
  { swKind :: SweepKind,
    swName :: Text,
    -- | Run id of the owner, when recorded.
    swRun :: Maybe Text,
    -- | 'Nothing' when no usable process id is recorded.
    swOwner :: Maybe Owner,
    swVerdict :: OwnerVerdict,
    swResult :: SweepResult
  }
  deriving (Eq, Show)

-- | Tab-separated run, pid and start labels of an item in a Docker format
-- string, given the template that looks up one label.
ownerLabelFields :: (String -> String) -> String
ownerLabelFields field = intercalate "\t" (map field [materializeRunLabelKey, materializePidLabelKey, materializeStartLabelKey])

-- | Remove one item with @remove@ unless its owner still runs. @labels@ are
-- the values of 'ownerLabelFields'. 'Nothing' for an item of the sweeping
-- process @self@, and for one whose labels could not be read.
sweepItem :: SweepKind -> Owner -> IO (Either Text ()) -> Text -> [Text] -> IO (Maybe SweptItem)
sweepItem kind self remove name = \case
  [runLabel, pidLabel, startLabel]
    | owner /= Just self -> do
        verdict <- ownerVerdict owner
        result <-
          if ownerAlive verdict
            then pure SweepKept
            else either SweepFailed (const SweepRemoved) <$> remove
        pure . Just $
          SweptItem
            { swKind = kind,
              swName = name,
              swRun = if T.null runLabel then Nothing else Just runLabel,
              swOwner = owner,
              swVerdict = verdict,
              swResult = result
            }
    where
      owner = ownerFromLabels pidLabel startLabel
  _ -> pure Nothing

-- | Remove the containers of commands that no longer run: every container
-- with the product label, whatever it was for. Best effort: a failure
-- removes nothing more than it has to and never throws. The items of @self@,
-- the sweeping process, are neither touched nor returned.
sweepStaleContainers :: CommandRunner -> Owner -> IO [SweptItem]
sweepStaleContainers run self = do
  listed <-
    tryDocker
      run
      [ "ps",
        "-a",
        "--filter",
        "label=" <> materializeProductLabel,
        "--format",
        "{{.ID}}\t{{.Names}}\t" <> ownerLabelFields (\key -> "{{.Label \"" <> key <> "\"}}")
      ]
  catMaybes <$> traverse sweepOne (either (const []) (T.lines . T.pack) listed)
  where
    sweepOne line = case T.splitOn "\t" line of
      cid : name : labels -> sweepItem SweepContainer self (void <$> tryDocker run ["rm", "-f", T.unpack cid]) name labels
      _ -> pure Nothing

-- | One warning per removal and one @sweep@ event per examined item.
reportSweep :: Metrics -> (Text -> IO ()) -> [SweptItem] -> IO ()
reportSweep m warn = mapM_ $ \item -> do
  when (swResult item == SweepRemoved) (warn (removalLine item))
  mEvent m "sweep" $
    [ "kind" .= kindText (swKind item),
      "name" .= swName item
    ]
      <> ["owner_run" .= runId | Just runId <- [swRun item]]
      <> ["owner_pid" .= ownerPid owner | Just owner <- [swOwner item]]
      <> [ "result" .= case swResult item of
             SweepRemoved -> "removed" :: Text
             SweepKept -> "kept"
             SweepFailed _ -> "failed",
           "cause" .= verdictText (swVerdict item)
         ]
      <> ["reason" .= why | SweepFailed why <- [swResult item]]
  where
    kindText = \case
      SweepContainer -> "container" :: Text
      SweepSnapshot -> "snapshot"
    removalLine item =
      "removed leftover "
        <> kindText (swKind item)
        <> " "
        <> swName item
        <> maybe "" (" of run " <>) (swRun item)
        <> ": "
        <> case swOwner item of
          Nothing -> "it records no process id"
          Just owner ->
            "process "
              <> T.pack (show (ownerPid owner))
              <> (if swVerdict item == OwnerPidReused then " is now another program" else " is not running")

inspectMaterializeImage :: CommandRunner -> String -> IO (Either Text ())
inspectMaterializeImage run image = do
  res <-
    run
      ProcessRequest
        { prMode = ExecCmd "docker" ["image", "inspect", image],
          prCwd = Nothing,
          prEnv = Nothing,
          prStdin = "",
          prMeasure = Timed
        }
  pure $
    if prExitCode res == ExitSuccess
      then Right ()
      else Left (missingImageMessage image)

missingImageMessage :: String -> Text
missingImageMessage image =
  "materialize image is not usable: "
    <> T.pack image
    <> " (update ensures the default tag "
    <> T.pack defaultMaterializeImage
    <> " when full-path work needs it; set "
    <> T.pack materializeImageEnvVar
    <> " only to an existing inspect-only override; see README)"

trim :: String -> String
trim = T.unpack . T.strip . T.pack

------------------------------------------------------------------------
-- Portage tools container

-- | Container path of the managed Gentoo tree (bound read-only).
toolsGentooTreeDir :: FilePath
toolsGentooTreeDir = "/var/db/repos/gentoo"

-- | Writable tmpfs for @HOME@ and @PORTAGE_TMPDIR@ inside the tools container.
toolsScratchDir :: FilePath
toolsScratchDir = "/tmp/mndz-tools"

-- | Writable tmpfs for @egencache --cache-dir@.
toolsEgencacheCacheDir :: FilePath
toolsEgencacheCacheDir = "/tmp/mndz-egencache"

-- | Identity and binds of the run's Portage tools container. Overlay and
-- distfiles bind at their host absolute paths, so request cwd and
-- @DISTDIR@ carry over unchanged.
data ToolsContainerCfg = ToolsContainerCfg
  { -- | @uid:gid@ for create and exec.
    tccUser :: String,
    tccRunId :: String,
    tccJobs :: Int,
    -- | This command, recorded on the owner labels.
    tccOwner :: Owner,
    -- | Host path of the managed Gentoo tree.
    tccGentooTree :: FilePath,
    -- | Absolute effective overlay path.
    tccOverlay :: FilePath,
    -- | Absolute effective manager distfiles path, when the command uses one.
    tccDistDir :: Maybe FilePath,
    -- | The manager's effective priority, applied to every tool exec.
    tccPriority :: EffectivePriority
  }
  deriving (Eq, Show)

-- | Operator uid:gid and this command's identity, with absolute overlay and distfiles
-- paths.
resolveToolsContainerCfg :: Int -> String -> FilePath -> FilePath -> Maybe FilePath -> EffectivePriority -> IO ToolsContainerCfg
resolveToolsContainerCfg jobs runId gentooTree overlay mDistDir priority = do
  uid <- getRealUserID
  gid <- getRealGroupID
  owner <- currentOwner
  overlayAbs <- makeAbsolute overlay
  distAbs <- traverse makeAbsolute mDistDir
  pure
    ToolsContainerCfg
      { tccUser = show uid <> ":" <> show gid,
        tccRunId = runId,
        tccJobs = jobs,
        tccOwner = owner,
        tccGentooTree = gentooTree,
        tccOverlay = overlayAbs,
        tccDistDir = distAbs,
        tccPriority = priority
      }

-- | @mndz-tools-\<runId\>@.
toolsContainerName :: ToolsContainerCfg -> String
toolsContainerName cfg = sanitizeDockerName ("mndz-tools-" <> tccRunId cfg)

-- | @PORTAGE_REPOSITORIES@: gentoo at the container tree, mndz at the overlay.
toolsRepositoriesConfiguration :: ToolsContainerCfg -> String
toolsRepositoriesConfiguration cfg =
  unlines
    [ "[DEFAULT]",
      "main-repo = gentoo",
      "",
      "[gentoo]",
      "location = " <> toolsGentooTreeDir,
      "auto-sync = no",
      "",
      "[mndz]",
      "location = " <> tccOverlay cfg,
      "masters = gentoo",
      "auto-sync = no"
    ]

-- | @docker create@ argv (no @docker@ binary) for the tools container from
-- @image@. No token, GPG, or SSH agent is passed.
toolsCreateArgs :: ToolsContainerCfg -> String -> [String]
toolsCreateArgs cfg image =
  [ "create",
    "--rm",
    "--user",
    tccUser cfg,
    "--name",
    toolsContainerName cfg
  ]
    <> labelFlags (tccRunId cfg) (tccOwner cfg)
    <> [ "--env",
         "HOME=" <> toolsScratchDir,
         "--env",
         "PORTAGE_TMPDIR=" <> toolsScratchDir,
         "--env",
         "PORTAGE_REPOSITORIES=" <> toolsRepositoriesConfiguration cfg,
         "--tmpfs",
         toolsScratchDir <> ":rw,exec,mode=1777",
         "--tmpfs",
         toolsEgencacheCacheDir <> ":rw,mode=1777",
         "--mount",
         "type=bind,src=" <> tccGentooTree cfg <> ",dst=" <> toolsGentooTreeDir <> ",readonly",
         "--mount",
         bindSame (tccOverlay cfg)
       ]
    <> concat [["--mount", bindSame d] | Just d <- [tccDistDir cfg]]
    <> [image, "sleep", "infinity"]
  where
    bindSame p = "type=bind,src=" <> p <> ",dst=" <> p

-- | @docker exec@ argv for one tool request: operator user, request cwd,
-- request environment (secrets dropped), then the command at the effective
-- priority.
toolsExecArgs :: ToolsContainerCfg -> ProcessRequest -> [String]
toolsExecArgs cfg req =
  ["exec", "--user", tccUser cfg]
    <> maybe [] (\d -> ["--workdir", d]) (prCwd req)
    <> concatMap envFlag (toolsEnv req)
    <> ["-i" | not (null (prStdin req))]
    <> [toolsContainerName cfg]
    <> priorityWrap (tccPriority cfg) argv
  where
    argv = case prMode req of
      ExecCmd cmd args -> cmd : args
      ShellCmd sh -> ["sh", "-c", sh]

toolsEnv :: ProcessRequest -> [(String, String)]
toolsEnv req =
  [ (k, v)
  | (k, v) <- fromMaybe [] (prEnv req),
    k `notElem` secretMaterializeEnvKeys,
    not ("SSH_" `isPrefixOf` k),
    k `notElem` ["HOME", "PATH", "PORTAGE_REPOSITORIES", "PORTAGE_TMPDIR"]
  ]

data ToolsState
  = ToolsIdle
  | ToolsRunning String
  | ToolsFailed Text

-- | The run's lazily created tools container.
data ToolsSession = ToolsSession
  { tsCfg :: ToolsContainerCfg,
    tsInner :: CommandRunner,
    -- | Image to create from; may build a base-only image (first use only).
    tsImage :: IO (Either Text String),
    tsState :: MVar ToolsState
  }

newToolsSession :: CommandRunner -> ToolsContainerCfg -> IO (Either Text String) -> IO ToolsSession
newToolsSession inner cfg image = ToolsSession cfg inner image <$> newMVar ToolsIdle

-- | Run a tool request in the session container, creating it on first use.
-- A failure to create it fails this and every later request with an error
-- naming the container failure.
toolsSessionRunner :: ToolsSession -> CommandRunner
toolsSessionRunner ts req = do
  ready <- modifyMVar (tsState ts) $ \case
    ToolsRunning name -> pure (ToolsRunning name, Right name)
    ToolsFailed err -> pure (ToolsFailed err, Left err)
    ToolsIdle -> do
      started <- startTools ts
      pure $ case started of
        Right name -> (ToolsRunning name, Right name)
        Left err -> (ToolsFailed err, Left err)
  case ready of
    Left err ->
      pure
        ProcessResult
          { prExitCode = ExitFailure 1,
            prStdout = "",
            prStderr = T.unpack err
          }
    Right _ -> do
      cwd <- traverse makeAbsolute (prCwd req)
      tsInner
        ts
        ProcessRequest
          { prMode = ExecCmd "docker" (toolsExecArgs (tsCfg ts) req {prCwd = cwd}),
            prCwd = Nothing,
            prEnv = Nothing,
            prStdin = prStdin req,
            prMeasure = prMeasure req
          }

startTools :: ToolsSession -> IO (Either Text String)
startTools ts = do
  let cfg = tsCfg ts
      name = toolsContainerName cfg
      failed = Left . ("could not start the Portage tools container: " <>)
  eImage <- tsImage ts
  case eImage of
    Left err -> pure (failed err)
    Right image -> do
      created <- runDockerAs Lifecycle (tsInner ts) (toolsCreateArgs cfg image) ""
      case created of
        Left err -> pure (failed err)
        Right _ -> do
          started <- runDocker (tsInner ts) ["start", name] ""
          ready <- either (pure . Left) (const (configurePortageSession (tsInner ts) name (tccJobs cfg) (tccPriority cfg))) started
          case ready of
            Left err -> failed err <$ dockerRm (tsInner ts) name
            Right () -> pure (Right name)

-- | Remove the container when one was created.
closeToolsSession :: ToolsSession -> IO ()
closeToolsSession ts =
  modifyMVar_ (tsState ts) $ \case
    ToolsRunning name -> ToolsIdle <$ dockerRm (tsInner ts) name
    other -> pure other

-- | 'newToolsSession' for the continuation, removed on exit.
withToolsSession ::
  CommandRunner ->
  ToolsContainerCfg ->
  IO (Either Text String) ->
  (ToolsSession -> IO a) ->
  IO a
withToolsSession inner cfg image =
  bracket (newToolsSession inner cfg image) closeToolsSession
