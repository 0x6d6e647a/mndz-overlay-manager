{-# LANGUAGE ForeignFunctionInterface #-}
{-# LANGUAGE OverloadedStrings #-}

module Update.GpgAgent
  ( Keygrip (..),
    GpgAgentOps (..),
    GpgHandle,
    Supervisor (..),
    noopSupervisor,
    productionGpgAgentOps,
    mkGpgAgentOps,
    newGpgHandle,
    ensureGpgReady,
    readySigningKey,
    teardownGpgHandle,
    prepareSigningSession,
    armGpgSession,
    lookupGpgSessionHome,
    signingChildEnv,
    pinentryChildEnv,
    lookupControllingTty,
    parseSignCapableKeygrip,
    parseKeyinfoCached,
    buildGpgSessionHome,
    removeGpgSessionHome,
    gpgHomeUnder,
    takeGpgSessionSupervisor,
    spawnGpgSessionSupervisor,
    spawnGpgSessionSupervisorIn,
    passphraseAlertLoopIn,
  )
where

import Control.Applicative ((<|>))
import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (race, withAsync)
import Control.Concurrent.MVar
  ( MVar,
    modifyMVar_,
    newEmptyMVar,
    newMVar,
    readMVar,
    takeMVar,
    tryPutMVar,
    withMVar,
  )
import Control.Exception (IOException, bracket, bracket_, try)
import Control.Monad (unless, void, when)
import Data.Bits (shiftR, (.&.), (.|.))
import Data.Char (isDigit)
import Data.Containers.ListUtils (nubOrd)
import Data.Foldable (for_)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, mapMaybe)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Data.Word (Word32)
import Foreign.C.Error (throwErrnoIfMinus1_)
import Foreign.C.Types (CInt (..), CLong (..), CUInt (..), CULong (..))
import Foreign.Marshal.Alloc (alloca)
import Foreign.Ptr (Ptr)
import Foreign.Storable (peek, poke)
import Logging.Bootstrap (hPutLineQuiet)
import Metrics.Core (Metrics, Outcome (..), noopMetrics, openLifecycleSpan)
import Metrics.Process (timedRunner, wallClockProc)
import System.Directory
  ( copyFile,
    createDirectoryIfMissing,
    createFileLink,
    doesDirectoryExist,
    doesFileExist,
    getHomeDirectory,
    listDirectory,
    makeAbsolute,
    removeDirectory,
    removeFile,
    removePathForcibly,
  )
import System.Environment (getEnvironment, getExecutablePath, lookupEnv, unsetEnv)
import System.Exit (ExitCode (..), exitFailure)
import System.FilePath (takeDirectory, takeFileName, (</>))
import System.IO
  ( BufferMode (LineBuffering),
    hClose,
    hFlush,
    hGetLine,
    hSetBuffering,
    stderr,
    stdout,
  )
import System.Posix.Files (getFileStatus, setFileMode, specialDeviceID)
import System.Posix.IO
  ( OpenFileFlags (append, noctty),
    OpenMode (ReadWrite, WriteOnly),
    closeFd,
    defaultFileFlags,
    fdWrite,
    openFd,
  )
import System.Posix.Process (getParentProcessID)
import System.Posix.Signals (installHandler, sigTERM)
import System.Posix.Signals qualified as Signals
import System.Posix.Terminal (getTerminalName)
import System.Posix.Types (CDev (..), Fd (..))
import System.Process
  ( CreateProcess (..),
    StdStream (CreatePipe, NoStream),
    createProcess,
    proc,
    readCreateProcessWithExitCode,
    readProcessWithExitCode,
    terminateProcess,
    waitForProcess,
  )
import System.Timeout (timeout)
import Update.Process
  ( CommandRunner,
    Measure (..),
    ProcessMode (..),
    ProcessRequest (..),
    ProcessResult (..),
    executableOnPathOf,
    findOnPathOf,
    productionCommandRunner,
  )

-- | Env var set only on the supervisor child. The child unsets it before waiting.
gpgSupervisorEnv :: String
gpgSupervisorEnv = "MNDZ_OVERLAY_MANAGER_GPG_SUPERVISOR"

-- | Directory name of the session home under a product run root.
gpgSessionDirName :: String
gpgSessionDirName = "gpg-home"

-- | @\<run-root\>/gpg-home@.
gpgHomeUnder :: FilePath -> FilePath
gpgHomeUnder runRoot = runRoot </> gpgSessionDirName

-- | Linux @PR_SET_PDEATHSIG@.
prSetPdeathsig :: CInt
prSetPdeathsig = 1

foreign import ccall unsafe "prctl"
  c_prctl :: CInt -> CLong -> CLong -> CLong -> CLong -> IO CInt

-- | Linux @TIOCGDEV@, @_IOR('T', 0x32, unsigned int)@.
tiocgdevReq :: CULong
tiocgdevReq = 2147767346

foreign import ccall unsafe "ioctl"
  c_ioctl :: CInt -> CULong -> Ptr CUInt -> IO CInt

-- | GPG keygrip (hex string).
newtype Keygrip = Keygrip {unKeygrip :: Text}
  deriving (Eq, Ord, Show)

-- | Parent-death supervisor for one session agent.
newtype Supervisor = Supervisor
  { -- | Signal the supervisor and wait until it exits.
    supReap :: IO ()
  }

-- | Supervisor stand-in for tests that do not spawn a process.
noopSupervisor :: Supervisor
noopSupervisor = Supervisor {supReap = pure ()}

-- | Per-worktree readiness bookkeeping.
data WorktreeState = WorktreeState
  { wsSigningKey :: Text,
    wsKeygrip :: Keygrip
  }
  deriving (Eq, Show)

-- | One private GnuPG home and the supervisor that kills its agent.
data GpgSession = GpgSession
  { gsHome :: FilePath,
    gsSupervisor :: Supervisor
  }

-- | Process-lifetime GPG readiness handle.
data GpgHandle = GpgHandle
  { ghOps :: GpgAgentOps,
    ghLock :: MVar (),
    ghByRoot :: MVar (Map FilePath WorktreeState),
    ghSession :: MVar (Maybe GpgSession)
  }

-- | Injectable GPG agent operations (unit tests without live pinentry).
data GpgAgentOps = GpgAgentOps
  { -- | @git -C <repo> config --get user.signingkey@
    gaoGetSigningKey :: FilePath -> IO (Either Text Text),
    -- | Map signing key id to a sign-capable secret keygrip.
    gaoResolveKeygrip :: Text -> IO (Either Text Keygrip),
    -- | KEYINFO against the session home. @Nothing@ must not query the desktop agent.
    gaoKeyinfoCached :: Maybe FilePath -> Keygrip -> IO (Either Text Bool),
    -- | Dummy warm (clearsign). Home and controlling tty are passed in.
    gaoWarmKey :: Maybe FilePath -> Maybe FilePath -> Text -> IO (Either Text ()),
    -- | Controlling tty device node if available (e.g. @\/dev\/pts\/N@).
    gaoControllingTty :: IO (Maybe FilePath),
    -- | Pause activity indicators (clear panel) before interactive unlock.
    gaoPauseUi :: IO (),
    -- | Resume activity indicators after interactive unlock.
    gaoResumeUi :: IO (),
    -- | Populate a session home from the source GnuPG home for these key ids.
    gaoBuildSessionHome :: FilePath -> FilePath -> [Text] -> IO (Either Text ()),
    -- | @gpgconf --homedir <session> --kill gpg-agent@.
    gaoKillSessionAgent :: FilePath -> IO (),
    -- | Parent-death supervisor. @Left@ fails the run before unlock.
    gaoStartSupervisor :: FilePath -> IO (Either Text Supervisor),
    -- | Reap a supervisor started by 'gaoStartSupervisor'.
    gaoReapSupervisor :: Supervisor -> IO (),
    -- | Remove the session home. Must not follow a secret-key symlink.
    gaoRemoveSessionHome :: FilePath -> IO (),
    -- | Alert the operator to an open passphrase prompt on this tty, every
    -- interval (microseconds), until cancelled. Must not throw.
    gaoAlertLoop :: Int -> Maybe FilePath -> IO (),
    -- | Microseconds between alert rounds.
    gaoAlertInterval :: Int
  }

-- | Build GPG agent ops over an injectable command runner (Unit heat surface).
--
-- Process-oriented helpers (git config, gpg list/clearsign, gpg-connect-agent)
-- go through the runner. Controlling-tty discovery stays host-local (not
-- CommandRunner).
mkGpgAgentOps :: CommandRunner -> IO () -> IO () -> GpgAgentOps
mkGpgAgentOps run pauseUi resumeUi =
  GpgAgentOps
    { gaoGetSigningKey = gitGetSigningKey run,
      gaoResolveKeygrip = resolveKeygripViaGpg run,
      gaoKeyinfoCached = keyinfoCached run,
      gaoWarmKey = warmKeyDummy run,
      gaoControllingTty = controllingTtyPath,
      gaoPauseUi = pauseUi,
      gaoResumeUi = resumeUi,
      gaoBuildSessionHome = buildGpgSessionHome,
      gaoKillSessionAgent = killSessionAgent run,
      gaoStartSupervisor = spawnGpgSessionSupervisor,
      gaoReapSupervisor = supReap,
      gaoRemoveSessionHome = removeGpgSessionHome,
      gaoAlertLoop = \interval mTty -> do
        env0 <- getEnvironment
        passphraseAlertLoopIn env0 interval mTty,
      gaoAlertInterval = alertIntervalMicros
    }

-- | Five minutes between mid-run passphrase alerts.
alertIntervalMicros :: Int
alertIntervalMicros = 300_000_000

-- | Production ops. Pass pause\/resume from 'CLI.Progress' panel controls.
productionGpgAgentOps :: Metrics -> IO () -> IO () -> GpgAgentOps
productionGpgAgentOps m pauseUi resumeUi =
  (mkGpgAgentOps (timedRunner m productionCommandRunner) pauseUi resumeUi)
    { gaoBuildSessionHome = buildGpgSessionHomeWith m,
      gaoStartSupervisor = \home -> do
        close <- openLifecycleSpan m "gpg-session-supervisor"
        started <- spawnGpgSessionSupervisor home
        case started of
          Left err -> close OutcomeFail >> pure (Left err)
          Right sup -> pure (Right sup {supReap = supReap sup >> close OutcomeOk})
    }

-- | Create a process-lifetime handle.
newGpgHandle :: GpgAgentOps -> IO GpgHandle
newGpgHandle ops = do
  lock <- newMVar ()
  byRoot <- newMVar Map.empty
  session <- newMVar Nothing
  pure $
    GpgHandle
      { ghOps = ops,
        ghLock = lock,
        ghByRoot = byRoot,
        ghSession = session
      }

-- | Record a session that is already supervised. Tests use 'noopSupervisor'.
armGpgSession :: GpgHandle -> FilePath -> Supervisor -> IO ()
armGpgSession handle home sup =
  modifyMVar_ (ghSession handle) $ \_ ->
    pure (Just GpgSession {gsHome = home, gsSupervisor = sup})

-- | Session home, once 'prepareSigningSession' or 'armGpgSession' has run.
lookupGpgSessionHome :: GpgHandle -> IO (Maybe FilePath)
lookupGpgSessionHome handle = fmap gsHome <$> readMVar (ghSession handle)

-- | Ensure the worktree’s signing key is ready for @git commit -S@.
--
-- Cold session cache: unlock through the TTY pinentry (dummy warm). Warm
-- session cache: no prompt. A warm desktop agent is not a session-cache hit.
-- Missing @user.signingkey@ \/ no TTY when unlock is required: hard failure.
ensureGpgReady :: GpgHandle -> FilePath -> IO (Either Text ())
ensureGpgReady handle repoRoot = fmap void (readySigningKey handle repoRoot)

-- | Resolve and unlock the key from the original worktree even when Git
-- will perform the signed commit in a detached worktree.
readySigningKey :: GpgHandle -> FilePath -> IO (Either Text Text)
readySigningKey handle repoRoot =
  withMVar (ghLock handle) $ \() -> do
    rootAbs <- makeAbsolute repoRoot
    let ops = ghOps handle
    resolved <- resolveWorktree ops handle rootAbs
    case resolved of
      Left err -> pure (Left err)
      Right st -> fmap (wsSigningKey st <$) (unlockCold True handle st)

-- | Build the session home, start the supervisor, and unlock each distinct key.
--
-- Supervisor start failure returns before any warm-up and does not use the
-- desktop agent. The home is @\<runRoot\>/gpg-home@.
prepareSigningSession :: GpgHandle -> FilePath -> [FilePath] -> IO (Either Text ())
prepareSigningSession handle runRoot worktrees =
  withMVar (ghLock handle) $ \() -> do
    let ops = ghOps handle
        home = gpgHomeUnder runRoot
    roots <- mapM makeAbsolute worktrees
    resolved <- mapM (resolveWorktree ops handle) roots
    case sequence resolved of
      Left err -> pure (Left err)
      Right sts -> do
        source <- sourceGnuPGHome
        let keyIds = nubOrd (map wsSigningKey sts)
        writeGpgSessionSkeleton home
        started <- gaoStartSupervisor ops home
        case started of
          Left err -> do
            gaoRemoveSessionHome ops home
            pure (Left ("GPG session supervisor failed to start: " <> err))
          Right sup -> do
            armGpgSession handle home sup
            built <- gaoBuildSessionHome ops source home keyIds
            case built of
              Left err -> pure (Left err)
              Right () -> unlockMany handle sts

-- | Kill the session agent, reap the supervisor, and remove the session home.
-- Does not send @CLEAR_PASSPHRASE@ to the desktop agent. A second call is a no-op.
teardownGpgHandle :: GpgHandle -> IO ()
teardownGpgHandle handle = do
  mSess <- readMVar (ghSession handle)
  case mSess of
    Nothing -> pure ()
    Just sess -> do
      let ops = ghOps handle
      gaoKillSessionAgent ops (gsHome sess)
      gaoReapSupervisor ops (gsSupervisor sess)
      gaoRemoveSessionHome ops (gsHome sess)
      modifyMVar_ (ghSession handle) $ \_ -> pure Nothing

-- | Child environment for GPG unlock \/ @git commit -S@.
--
-- Sets @GPG_TTY@ when a controlling tty exists, sets @GNUPGHOME@ when a session
-- home exists, and clears @DISPLAY@ so pinentry prefers TTY over GUI. The
-- parent process environment is left unchanged.
pinentryChildEnv ::
  Maybe FilePath ->
  Maybe FilePath ->
  [(String, String)] ->
  [(String, String)]
pinentryChildEnv mTty mHome parentEnv =
  let stripped =
        filter
          (\(k, _) -> k /= "DISPLAY" && k /= "GPG_TTY" && k /= "GNUPGHOME")
          parentEnv
      withHome = case mHome of
        Just home | not (null home) -> ("GNUPGHOME", home) : stripped
        _ -> stripped
   in case mTty of
        Just tty | not (null tty) -> ("GPG_TTY", tty) : withHome
        _ -> withHome

-- | Child environment for the warm-up @gpg@ and for @git commit -S@.
signingChildEnv :: GpgHandle -> IO [(String, String)]
signingChildEnv handle = do
  mTty <- lookupControllingTty handle
  mHome <- lookupGpgSessionHome handle
  pinentryChildEnv mTty mHome <$> getEnvironment

-- | Controlling tty path from a handle’s ops (for signed-commit child env).
lookupControllingTty :: GpgHandle -> IO (Maybe FilePath)
lookupControllingTty handle = gaoControllingTty (ghOps handle)

------------------------------------------------------------------------
-- Session home
------------------------------------------------------------------------

gpgAgentConfText :: Text
gpgAgentConfText =
  T.unlines
    [ -- INT_MAX: gpg-agent keeps cache timers in an int. A default of 2^32 or
      -- more never caches, and larger maximums truncate or expire at once.
      -- The supervisor bounds the agent's life, so the cache needs no limit.
      "default-cache-ttl 2147483647",
      "max-cache-ttl 2147483647",
      -- INT_MAX: pinentry reads this with atoi, and 0 sends no timeout, which
      -- falls back to pinentry's 60 second default.
      "pinentry-timeout 2147483647",
      "pinentry-program /usr/bin/pinentry-tty"
    ]

-- | Mode-700 directory and @gpg-agent.conf@. Does not start an agent.
writeGpgSessionSkeleton :: FilePath -> IO ()
writeGpgSessionSkeleton dest = do
  createDirectoryIfMissing True dest
  setFileMode dest 0o700
  TIO.writeFile (dest </> "gpg-agent.conf") gpgAgentConfText

-- | Operator GnuPG home: @$GNUPGHOME@ when set, otherwise @~\/.gnupg@.
sourceGnuPGHome :: IO FilePath
sourceGnuPGHome = do
  m <- lookupEnv "GNUPGHOME"
  case m of
    Just p | not (null p) -> makeAbsolute p
    _ -> do
      home <- getHomeDirectory
      pure (home </> ".gnupg")

-- | Create a session home that can sign with the requested keys only.
--
-- Public keys are exported from @source@. Only each sign-capable secret key
-- file is linked, or copied when this GnuPG will not list the linked key.
-- @use-keyboxd@ is left off.
buildGpgSessionHome :: FilePath -> FilePath -> [Text] -> IO (Either Text ())
buildGpgSessionHome = buildGpgSessionHomeWith noopMetrics

-- | 'buildGpgSessionHome' with each direct @gpg@ call as a @proc@ span.
buildGpgSessionHomeWith :: Metrics -> FilePath -> FilePath -> [Text] -> IO (Either Text ())
buildGpgSessionHomeWith m source dest keyIds = do
  writeGpgSessionSkeleton dest
  go (nubOrd keyIds)
  where
    go [] = pure (Right ())
    go (keyId : rest) = do
      installed <- installSigningKey m source dest keyId
      case installed of
        Left err -> pure (Left err)
        Right () -> go rest

installSigningKey :: Metrics -> FilePath -> FilePath -> Text -> IO (Either Text ())
installSigningKey m source dest keyId = do
  exported <-
    runGpg
      m
      source
      ["--export", "--output", dest </> "session-pub.gpg", T.unpack keyId]
  case exported of
    Left err ->
      pure (Left ("could not export public key " <> keyId <> ": " <> err))
    Right _ -> do
      imported <- runGpg m dest ["--import", dest </> "session-pub.gpg"]
      _ <- try @IOException (removeFile (dest </> "session-pub.gpg"))
      case imported of
        Left err ->
          pure (Left ("could not import public key " <> keyId <> ": " <> err))
        Right _ -> do
          listed <-
            runGpg
              m
              source
              [ "--list-secret-keys",
                "--with-colons",
                "--with-keygrip",
                T.unpack keyId
              ]
          case listed >>= parseSignCapableKeygrip of
            Left err -> pure (Left err)
            Right (Keygrip grip) -> linkOrCopySecret m source dest grip

linkOrCopySecret :: Metrics -> FilePath -> FilePath -> Text -> IO (Either Text ())
linkOrCopySecret m source dest grip = do
  let src = source </> "private-keys-v1.d" </> T.unpack grip <> ".key"
      dstDir = dest </> "private-keys-v1.d"
      dst = dstDir </> T.unpack grip <> ".key"
  srcOk <- doesFileExist src
  if not srcOk
    then
      pure
        ( Left
            ("sign-capable secret key file is missing for keygrip " <> grip)
        )
    else do
      createDirectoryIfMissing True dstDir
      setFileMode dstDir 0o700
      linked <- try @IOException (createFileLink src dst)
      case linked of
        Left e ->
          pure (Left ("could not link secret key " <> grip <> ": " <> T.pack (show e)))
        Right () -> do
          visible <- sessionListsGrip m dest grip
          if visible
            then pure (Right ())
            else do
              -- A symlink GnuPG will not use is replaced by that one file.
              removeFile dst
              copied <- try @IOException (copyFile src dst)
              case copied of
                Left e ->
                  pure
                    ( Left
                        ( "could not copy secret key "
                            <> grip
                            <> ": "
                            <> T.pack (show e)
                        )
                    )
                Right () -> do
                  setFileMode dst 0o600
                  visible' <- sessionListsGrip m dest grip
                  pure $
                    if visible'
                      then Right ()
                      else
                        Left
                          ("session home cannot see secret keygrip " <> grip)

sessionListsGrip :: Metrics -> FilePath -> Text -> IO Bool
sessionListsGrip m dest grip = do
  listed <-
    runGpg
      m
      dest
      ["--list-secret-keys", "--with-colons", "--with-keygrip"]
  pure $ case listed of
    Right out -> grip `T.isInfixOf` T.pack out
    Left _ -> False

-- | @gpg --homedir@ so a caller @GNUPGHOME@ cannot redirect the command.
runGpg :: Metrics -> FilePath -> [String] -> IO (Either Text String)
runGpg m home args = do
  let argv = ["--homedir", home, "--batch", "--pinentry-mode", "cancel"] <> args
  result <-
    try @IOException $
      wallClockProc m "gpg" argv Nothing [] (\(c, _, _) -> Just c) $
        readProcessWithExitCode "gpg" argv ""
  pure $ case result of
    Left e -> Left (T.pack (show e))
    Right (code, out, err) ->
      if code == ExitSuccess
        then Right out
        else Left (T.strip (T.pack err))

-- | Remove @gpg-home@. Refuses any other path. Does not follow key symlinks,
-- and drops an empty parent run root after the home is gone.
removeGpgSessionHome :: FilePath -> IO ()
removeGpgSessionHome home
  | takeFileName home /= gpgSessionDirName = pure ()
  | otherwise = do
      removePathForcibly home
      let parent = takeDirectory home
      exists <- doesDirectoryExist parent
      when exists $ do
        entries <- listDirectory parent
        when (null entries) $
          void (try @IOException (removeDirectory parent))

------------------------------------------------------------------------
-- Supervisor
------------------------------------------------------------------------

-- | If this process was spawned as the session supervisor, run it and return
-- @True@. The normal program returns @False@ without starting a supervisor.
takeGpgSessionSupervisor :: IO Bool
takeGpgSessionSupervisor = do
  mHome <- lookupEnv gpgSupervisorEnv
  case mHome of
    Nothing -> pure False
    Just home -> do
      unsetEnv gpgSupervisorEnv
      runGpgSessionSupervisor home
      pure True

-- | Start the session agent with a child that kills it when its parent dies.
-- The child inherits the current process environment.
spawnGpgSessionSupervisor :: FilePath -> IO (Either Text Supervisor)
spawnGpgSessionSupervisor home = do
  env0 <- getEnvironment
  spawnGpgSessionSupervisorIn env0 home

-- | Like 'spawnGpgSessionSupervisor' with an explicit environment.
-- @GNUPGHOME@ is not added. The supervisor variable is set to @home@.
--
-- Runs @gpg-agent --homedir \<home\> --daemon -- \<exe\>@ in a new session.
-- The forked agent exits once the supervisor is gone, and the supervisor
-- kills the agent when this process dies. In its own session the supervisor
-- does not receive the terminal's hangup or a signal sent to this process
-- group. Any failure after the spawn reaps the child and kills the agent.
spawnGpgSessionSupervisorIn ::
  [(String, String)] ->
  FilePath ->
  IO (Either Text Supervisor)
spawnGpgSessionSupervisorIn env0 home = do
  exe <- getExecutablePath
  let env1 =
        (gpgSupervisorEnv, home)
          : filter (\(k, _) -> k /= gpgSupervisorEnv) env0
  agent <- executableOnPathOf env1 "gpg-agent"
  gpgconf <- executableOnPathOf env1 "gpgconf"
  let failed ph mOut msg = do
        reap ph
        mapM_ hClose mOut
        killSessionAgentWith gpgconf home
        pure (Left msg)
  started <-
    try @IOException $
      createProcess
        (proc agent ["--homedir", home, "--daemon", "--", exe])
          { env = Just env1,
            std_in = NoStream,
            std_out = CreatePipe,
            std_err = NoStream,
            new_session = True
          }
  case started of
    Left e ->
      pure (Left (T.pack (show e)))
    Right (Nothing, Just outH, Nothing, ph) -> do
      ready <- race (threadDelay 60_000_000) (try @IOException (hGetLine outH))
      case ready of
        Right (Right "ready") -> do
          hClose outH
          pure (Right (Supervisor {supReap = reap ph}))
        Left () ->
          failed ph (Just outH) "GPG session supervisor did not become ready"
        Right (Left _) -> do
          ec <- waitForProcess ph
          failed
            ph
            (Just outH)
            ("GPG session supervisor exited before ready: " <> T.pack (show ec))
        Right (Right other) ->
          failed ph (Just outH) ("GPG session supervisor sent " <> T.pack (show other))
    Right (_, mOut, _, ph) ->
      failed ph mOut "GPG session supervisor did not return a stdout pipe"
  where
    reap ph = do
      terminateProcess ph
      void (waitForProcess ph)

-- | Set the parent-death signal, recheck the parent, then wait for @SIGTERM@.
runGpgSessionSupervisor :: FilePath -> IO ()
runGpgSessionSupervisor home = do
  parent <- getParentProcessID
  done <- newEmptyMVar
  _ <-
    installHandler
      sigTERM
      (Signals.Catch (void (tryPutMVar done ())))
      Nothing
  rc <- c_prctl prSetPdeathsig (fromIntegral sigTERM) 0 0 0
  when (rc < 0) exitFailure
  parent2 <- getParentProcessID
  -- prctl then recheck: a parent that died in between is not signaled.
  if parent2 /= parent || parent2 == 1
    then killSessionAgentDirect home
    else do
      hSetBuffering stdout LineBuffering
      putStrLn "ready"
      hFlush stdout
      void (takeMVar done)
      killSessionAgentDirect home

killSessionAgentDirect :: FilePath -> IO ()
killSessionAgentDirect = killSessionAgentWith "gpgconf"

-- | @\<gpgconf\> --homedir \<home\> --kill gpg-agent@, ignoring failures.
killSessionAgentWith :: FilePath -> FilePath -> IO ()
killSessionAgentWith gpgconf home = go (3 :: Int)
  where
    go n = do
      result <-
        try @IOException $
          readProcessWithExitCode
            gpgconf
            ["--homedir", home, "--kill", "gpg-agent"]
            ""
      case result of
        -- A just-written helper can be ETXTBSY for a moment on Linux.
        Left e
          | n > 1 && isTextBusy e -> do
              threadDelay 20_000
              go (n - 1)
        _ -> pure ()
    isTextBusy e =
      let msg = T.pack (show e)
       in "Text file busy" `T.isInfixOf` msg || "resource busy" `T.isInfixOf` msg

------------------------------------------------------------------------
-- Unlock
------------------------------------------------------------------------

unlockMany :: GpgHandle -> [WorktreeState] -> IO (Either Text ())
unlockMany handle = go Set.empty
  where
    go _ [] = pure (Right ())
    go seen (st : rest)
      | Set.member (wsKeygrip st) seen = go seen rest
      | otherwise = do
          unlocked <- unlockCold False handle st
          case unlocked of
            Left err -> pure (Left err)
            Right () -> go (Set.insert (wsKeygrip st) seen) rest

-- | Unlock a cold key through the tty pinentry. With @alert@ set (a signed
-- commit after package work started), the operator is alerted while the
-- prompt is open; the unlock before package work passes 'False'.
unlockCold :: Bool -> GpgHandle -> WorktreeState -> IO (Either Text ())
unlockCold alert handle st = do
  let ops = ghOps handle
  mHome <- lookupGpgSessionHome handle
  cached <- gaoKeyinfoCached ops mHome (wsKeygrip st)
  case cached of
    Left err -> pure (Left err)
    Right True -> pure (Right ())
    Right False -> do
      mTty <- gaoControllingTty ops
      case mTty of
        Nothing ->
          pure $
            Left
              ( "GPG signing key is locked and no controlling TTY is available "
                  <> "for interactive unlock (worktree key "
                  <> wsSigningKey st
                  <> "). Run from a terminal."
              )
        Just _ ->
          bracket_ (gaoPauseUi ops) (gaoResumeUi ops) $
            alerting $
              gaoWarmKey ops mHome mTty (wsSigningKey st)
          where
            alerting warm
              | alert = withAsync (gaoAlertLoop ops (gaoAlertInterval ops) mTty) (const warm)
              | otherwise = warm

-- | Ring the bell on @mTty@ and show a desktop notification, then wait
-- @interval@ microseconds, until cancelled. The first notification prints its
-- id and later ones replace it, so at most one is shown. @notify-send@ is
-- found on the @PATH@ of @env0@ and runs with that environment. Every failure
-- is ignored: no @notify-send@, no session bus, a timeout, a tty write.
passphraseAlertLoopIn :: [(String, String)] -> Int -> Maybe FilePath -> IO ()
passphraseAlertLoopIn env0 interval mTty = do
  mNotifySend <- findOnPathOf env0 "notify-send"
  let go mId = do
        ringBell
        mId' <- maybe (pure Nothing) (`notify` mId) mNotifySend
        threadDelay interval
        go (mId' <|> mId)
  go Nothing
  where
    ringBell =
      for_ mTty $ \tty ->
        void . try @IOException $
          bracket
            (openFd tty WriteOnly defaultFileFlags {noctty = True, append = True})
            closeFd
            (\fd -> void (fdWrite fd "\a"))
    notify notifySend mId = do
      let idArgs = maybe ["--print-id"] (\i -> ["--replace-id=" <> i]) mId
          args =
            ["--app-name=mndz-overlay-manager", "--urgency=normal"]
              <> idArgs
              <> [ "GPG passphrase needed",
                   "mndz-overlay-manager is waiting for the GPG passphrase on "
                     <> fromMaybe "its terminal" mTty
                 ]
      sent <-
        timeout 10_000_000 . try @IOException $
          readCreateProcessWithExitCode (proc notifySend args) {env = Just env0} ""
      pure $ case (mId, sent) of
        (Nothing, Just (Right (ExitSuccess, out, _)))
          | [i] <- words out, all isDigit i -> Just i
        _ -> Nothing

------------------------------------------------------------------------
-- Resolve worktree state
------------------------------------------------------------------------

resolveWorktree ::
  GpgAgentOps ->
  GpgHandle ->
  FilePath ->
  IO (Either Text WorktreeState)
resolveWorktree ops handle rootAbs = do
  byRoot <- readMVar (ghByRoot handle)
  case Map.lookup rootAbs byRoot of
    Just st -> pure (Right st)
    Nothing -> do
      mKey <- gaoGetSigningKey ops rootAbs
      case mKey of
        Left err -> pure (Left err)
        Right signingKey -> do
          mGrip <- gaoResolveKeygrip ops signingKey
          case mGrip of
            Left err -> pure (Left err)
            Right grip -> do
              let st =
                    WorktreeState
                      { wsSigningKey = signingKey,
                        wsKeygrip = grip
                      }
              modifyMVar_ (ghByRoot handle) $ pure . Map.insert rootAbs st
              pure (Right st)

------------------------------------------------------------------------
-- Production ops
------------------------------------------------------------------------

gitGetSigningKey :: CommandRunner -> FilePath -> IO (Either Text Text)
gitGetSigningKey run repoRoot = do
  rootAbs <- makeAbsolute repoRoot
  res <-
    run
      ProcessRequest
        { prMode =
            ExecCmd
              "git"
              ["-C", rootAbs, "config", "--get", "user.signingkey"],
          prCwd = Nothing,
          prEnv = Nothing,
          prStdin = "",
          prMeasure = Timed
        }
  pure $
    if prExitCode res /= ExitSuccess
      then
        Left
          ( "git config user.signingkey is unset for worktree "
              <> T.pack rootAbs
              <> "; set it for GPG-signed commits (no default-key fallback)."
              <> nullSuffix (prStderr res)
          )
      else
        let key = T.strip (T.pack (prStdout res))
         in if T.null key
              then
                Left
                  ( "git config user.signingkey is empty for worktree "
                      <> T.pack rootAbs
                  )
              else Right key

resolveKeygripViaGpg :: CommandRunner -> Text -> IO (Either Text Keygrip)
resolveKeygripViaGpg run signingKey = do
  res <-
    run
      ProcessRequest
        { prMode =
            ExecCmd
              "gpg"
              [ "--list-secret-keys",
                "--with-colons",
                "--with-keygrip",
                T.unpack signingKey
              ],
          prCwd = Nothing,
          prEnv = Nothing,
          prStdin = "",
          prMeasure = Timed
        }
  pure $
    if prExitCode res /= ExitSuccess
      then
        Left
          ( "could not list secret key for user.signingkey="
              <> signingKey
              <> nullSuffix (prStderr res)
          )
      else parseSignCapableKeygrip (prStdout res)

-- | From @gpg --list-secret-keys --with-colons --with-keygrip@ output, pick the
-- first secret key (sec\/ssb) whose capabilities include @s@ and return its
-- keygrip (@grp:@ line that follows the key record).
parseSignCapableKeygrip :: String -> Either Text Keygrip
parseSignCapableKeygrip out =
  case go (lines out) of
    Just g -> Right (Keygrip (T.pack g))
    Nothing ->
      Left
        "no sign-capable secret keygrip found for user.signingkey"
  where
    go [] = Nothing
    go (line : rest) =
      case colonFields line of
        ("sec" : fields) | hasSign fields -> takeGrip rest
        ("ssb" : fields) | hasSign fields -> takeGrip rest
        _ -> go rest
    hasSign fields =
      -- capabilities are field 12 in colon format (index 11 after type).
      case drop 10 fields of
        (caps : _) -> 's' `elem` caps
        [] -> False
    takeGrip [] = Nothing
    takeGrip (line : rest) =
      case colonFields line of
        ("grp" : fields) ->
          case drop 8 fields of
            (g : _) | not (null g) -> Just g
            _ -> takeGrip rest
        ("sec" : _) -> Nothing
        ("ssb" : _) -> Nothing
        _ -> takeGrip rest

colonFields :: String -> [String]
colonFields = splitOn ':'
  where
    splitOn _ [] = [""]
    splitOn c s =
      case break (== c) s of
        (a, []) -> [a]
        (a, _ : b) -> a : splitOn c b

keyinfoCached :: CommandRunner -> Maybe FilePath -> Keygrip -> IO (Either Text Bool)
keyinfoCached _ Nothing _ =
  pure (Left "GPG session home is not active")
keyinfoCached run (Just home) (Keygrip grip) = do
  res <-
    run
      ProcessRequest
        { prMode = ExecCmd "gpg-connect-agent" ["--homedir", home],
          prCwd = Nothing,
          prEnv = Nothing,
          prStdin = "KEYINFO " <> T.unpack grip <> "\n",
          prMeasure = Timed
        }
  pure $
    if prExitCode res /= ExitSuccess
      then
        Left
          ( "gpg-connect-agent KEYINFO failed for keygrip "
              <> grip
              <> nullSuffix (prStderr res)
          )
      else parseKeyinfoCached (prStdout res) grip

-- | Parse @S KEYINFO <grip> <type> <serial> <idstr> <cached> …@ lines.
-- @cached@ is @1@ (warm) or @-@ (cold).
parseKeyinfoCached :: String -> Text -> Either Text Bool
parseKeyinfoCached out grip =
  case mapMaybe match (lines out) of
    (b : _) -> Right b
    [] ->
      Left
        ( "could not parse KEYINFO for keygrip "
            <> grip
            <> ": "
            <> T.pack (take 200 out)
        )
  where
    match line =
      case words line of
        ("S" : "KEYINFO" : g : _type : _serial : _idstr : cached : _)
          | T.pack g == grip ->
              case cached of
                "1" -> Just True
                "-" -> Just False
                _ -> Nothing
        _ -> Nothing

warmKeyDummy ::
  CommandRunner ->
  Maybe FilePath ->
  Maybe FilePath ->
  Text ->
  IO (Either Text ())
warmKeyDummy run mHome mTty signingKey = do
  env0 <- getEnvironment
  let env1 = pinentryChildEnv mTty mHome env0
      homeArgs = case mHome of
        Just home | not (null home) -> ["--homedir", home]
        _ -> []
  hPutLineQuiet stderr "Unlocking GPG signing key (TTY pinentry)…"
  res <-
    run
      ProcessRequest
        { prMode =
            ExecCmd
              "gpg"
              ( homeArgs
                  <> [ "--local-user",
                       T.unpack signingKey,
                       "--clearsign",
                       "--output",
                       "-",
                       "--yes"
                     ]
              ),
          prCwd = Nothing,
          prEnv = Just env1,
          prStdin = "mndz-overlay-manager gpg readiness warm\n",
          prMeasure = Timed
        }
  pure $
    if prExitCode res == ExitSuccess
      then Right ()
      else
        Left
          ( "GPG unlock (clearsign warm) failed for user.signingkey="
              <> signingKey
              <> nullSuffix (prStderr res)
          )

killSessionAgent :: CommandRunner -> FilePath -> IO ()
killSessionAgent run home = do
  _ <-
    run
      ProcessRequest
        { prMode =
            ExecCmd
              "gpgconf"
              ["--homedir", home, "--kill", "gpg-agent"],
          prCwd = Nothing,
          prEnv = Nothing,
          prStdin = "",
          prMeasure = Timed
        }
  pure ()

-- | Device node of the controlling terminal.
--
-- @ttyname@ of an fd opened from @\/dev\/tty@ is the string @\/dev\/tty@ on
-- glibc, because @readlink@ of @\/proc\/self\/fd@ reports the path that was
-- opened. That alias is not published. @TIOCGDEV@ names the underlying device,
-- and the result is @ttyname@ of that node (for example @\/dev\/pts\/N@).
-- An open failure, an empty name, or a name of @\/dev\/tty@ yields Nothing.
controllingTtyPath :: IO (Maybe FilePath)
controllingTtyPath = do
  named <- try @IOException discover
  pure $ case named of
    Left _ -> Nothing
    Right path -> publishableTty path
  where
    discover =
      bracket (openFd "/dev/tty" ReadWrite defaultFileFlags) closeFd $ \fd -> do
        named <- try @IOException (getTerminalName fd)
        case named of
          Right path
            | Just node <- publishableTty path -> pure node
          _ -> ttynameOfUnderlying fd

publishableTty :: FilePath -> Maybe FilePath
publishableTty path
  | null path || path == "/dev/tty" = Nothing
  | otherwise = Just path

ttynameOfUnderlying :: Fd -> IO FilePath
ttynameOfUnderlying (Fd fd) = do
  dev <- alloca $ \ptr -> do
    poke ptr (0 :: CUInt)
    throwErrnoIfMinus1_ "TIOCGDEV" (c_ioctl fd tiocgdevReq ptr)
    peek ptr
  let path = "/dev/pts/" <> show (gnuDevMinor dev)
  st <- getFileStatus path
  unless (specialDeviceID st == CDev (fromIntegral dev)) $
    ioError (userError "controlling tty device node mismatch")
  bracket
    (openFd path ReadWrite defaultFileFlags {noctty = True})
    closeFd
    getTerminalName

-- | glibc @gnu_dev_minor@.
gnuDevMinor :: CUInt -> Word32
gnuDevMinor dev =
  let d = fromIntegral dev :: Word32
   in (d .&. 0xff) .|. (shiftR d 12 .&. 0xfff00)

nullSuffix :: String -> Text
nullSuffix err =
  let t = T.strip (T.pack err)
   in if T.null t then "" else ": " <> t
