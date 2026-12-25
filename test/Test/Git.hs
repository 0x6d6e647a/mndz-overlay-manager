{-# LANGUAGE OverloadedStrings #-}

-- | Unit coverage for Update.Git production helpers via controlled temp repos
-- and injectable GpgHandle (no live pinentry).
module Test.Git (clearGitLocalEnv, withSignedRepo, withSigningRepo, tests) where

import Control.Exception (IOException, bracket, try)
import Control.Monad (forM_, unless, void, when)
import Data.ByteString qualified as BS
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.Text qualified as T
import Metrics.Core (noopMetrics)
import Metrics.Process (timedRunner)
import System.Directory (createDirectoryIfMissing)
import System.Environment (getEnvironment, getExecutablePath, lookupEnv, unsetEnv)
import System.Exit (ExitCode (..))
import System.FilePath (isAbsolute, takeDirectory, (</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Process
  ( CreateProcess (env),
    callProcess,
    createProcess,
    proc,
    readProcessWithExitCode,
    waitForProcess,
  )
import Test.Assert (assertEq, assertLeft, assertRight, assertTrue)
import Test.Metrics (spanStarts, withRecorded)
import Test.Support (installScript)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (testCase)
import Update.Git
  ( GitOps (..),
    UpstreamSync (..),
    checkUpstreamSync,
    gitAddAndSignedCommit,
    gitPush,
    gitRevParseHead,
    isGitWorkTree,
    pathsDirty,
    productionGitOps,
    relativeOverlayPath,
    upstreamSyncError,
  )
import Update.Git qualified as Git
import Update.GitHub (gitRemoteOriginUrl, gitRemotePushUrl)
import Update.GpgAgent
  ( GpgAgentOps (..),
    GpgHandle,
    Keygrip (..),
    ensureGpgReady,
    newGpgHandle,
    noopSupervisor,
    teardownGpgHandle,
  )
import Update.Process
  ( CommandRunner,
    Measure (..),
    ProcessMode (..),
    ProcessRequest (..),
    ProcessResult (..),
    productionCommandRunner,
  )

tests :: TestTree
tests =
  testGroup
    "Git"
    [ testCase "Is Git Work Tree" testIsGitWorkTree,
      testCase "Launch clears linked worktree git env" testLaunchClearsLinkedWorktreeEnv,
      testCase "Cleared env temporary init" testClearedEnvTemporaryInit,
      testCase "Paths Dirty Clean And Dirty" testPathsDirty,
      testCase "Paths Dirty Treats Deleted And Untracked" testPathsDirtyDeletedUntracked,
      testCase "Paths Dirty Git Status Failure" testPathsDirtyStatusFailure,
      testCase "Overlay candidate captures only exact unit changes" testOverlayCandidate,
      testCase "Changed tree paths report additions, edits, and deletions" testChangedTreePaths,
      testCase "Overlay candidate signing isolates the index and checks the branch parent" testSignOverlayCandidate,
      testCase "Relative Overlay Path" testRelativeOverlayPath,
      testCase "Git Push No Remote Fails" testGitPushNoRemote,
      testCase "Git Add Commit Gpg Not Ready" testGitAddCommitGpgNotReady,
      testCase "Git Add Commit Commit Failure" testGitAddCommitCommitFails,
      testCase "Production GitOps Wiring" testProductionGitOpsWiring,
      testCase "Rev-parse HEAD" testGitRevParseHead,
      testCase "Last Commit Of Paths" testLastCommit,
      testGroup
        "Scripted runner"
        [ testCase "isGitWorkTree argv, measure, stdout" testFakeWorkTree,
          testCase "pathsDirty argv, measure, mapping" testFakePathsDirty,
          testCase "gitRevParseHead argv, trim, mapping" testFakeRevParse,
          testCase "gitPush is interactive and maps failure" testFakePush,
          testCase "signed commit: add then interactive commit with env" testFakeSignedCommit,
          testCase "signed commit: add failure stops before commit" testFakeAddFails,
          testCase "signed commit: commit failure maps stderr" testFakeCommitFails,
          testCase "signed commit: gpg not ready runs no git" testFakeGpgNotReady,
          testCase "remote URL argv and mapping" testFakeRemoteUrl,
          testCase "missing git raises the same IOException with metrics" testMissingGit,
          testCase "signing environment is not recorded" testSigningEnvNotRecorded
        ],
      testGroup
        "Overlay upstream"
        [ testCase "resolve and refuse invalid targets" testOverlayTargetResolution,
          testCase "fetch fresh destination and classify divergence" testFreshOverlaySync,
          testCase "bounded push, conflict, and escaped recovery" testBoundOverlayPush
        ],
      testGroup
        "Upstream sync"
        [ testCase "detached HEAD fails before health and fetch" testSyncDetached,
          testCase "no upstream fails before health and fetch" testSyncNoUpstream,
          testCase "in sync after health and fetch" testSyncInSync,
          testCase "ahead names the local commit" testSyncAhead,
          testCase "behind names the branch" testSyncBehind,
          testCase "diverged names both sides" testSyncDiverged,
          testCase "Git Operations failure stops before fetch" testSyncHealthFails
        ]
    ]

-- | Drop Git's repository-location variables so later git commands target the
-- directory they are given. A missing @git@ leaves the environment unchanged.
clearGitLocalEnv :: IO ()
clearGitLocalEnv = do
  (code, out, _) <-
    readProcessWithExitCode "git" ["rev-parse", "--local-env-vars"] ""
  when (code == ExitSuccess) $
    forM_ (lines out) $ \name ->
      unless (null name) (unsetEnv name)

-- | Passed to the child suite. Not a Git local variable, so the clear keeps it.
probeRootEnv :: String
probeRootEnv = "MNDZ_GIT_ENV_PROBE_ROOT"

-- | Start this executable with a linked worktree's repository environment.
-- @main@ clears that environment before the child initializes a repository.
testLaunchClearsLinkedWorktreeEnv :: IO ()
testLaunchClearsLinkedWorktreeEnv =
  withSystemTempDirectory "git-clear-env-" $ \tmp -> do
    let mainRepo = tmp </> "main"
        linked = tmp </> "linked"
    createDirectoryIfMissing True mainRepo
    initRepo mainRepo
    callProcess "git" ["-C", mainRepo, "worktree", "add", "-q", "-b", "clear-env", linked]
    gitDir <- gitPath linked ["rev-parse", "--absolute-git-dir"]
    commonDir <- gitPath linked ["rev-parse", "--git-common-dir"]
    exe <- getExecutablePath
    env0 <- getEnvironment
    let dropped =
          [ "GIT_DIR",
            "GIT_WORK_TREE",
            "GIT_COMMON_DIR",
            "GIT_INDEX_FILE",
            probeRootEnv
          ]
        -- A private tix path so this child does not rewrite the suite's .tix.
        env1 =
          (probeRootEnv, mainRepo)
            : ("GIT_DIR", gitDir)
            : ("GIT_WORK_TREE", linked)
            : ("GIT_COMMON_DIR", commonDir)
            : ("HPCTIXFILE", tmp </> "child.tix")
            : filter
              (\(k, _) -> k `notElem` dropped && k /= "HPCTIXFILE")
              env0
    (_, _, _, ph) <-
      createProcess
        (proc exe ["-p", "Cleared env temporary init"])
          { env = Just env1
          }
    code <- waitForProcess ph
    assertEq "child suite cleared the hook environment" ExitSuccess code

-- | Initialize a temporary repository after @main@ has cleared Git's environment.
testClearedEnvTemporaryInit :: IO ()
testClearedEnvTemporaryInit =
  withSystemTempDirectory "git-cleared-init-" $ \tmp -> do
    let other = tmp </> "other"
    createDirectoryIfMissing True other
    callProcess "git" ["-C", other, "init", "-q"]
    inside <- isGitWorkTree productionCommandRunner other
    assertEq "temporary directory is a work tree" True inside
    mRoot <- lookupEnv probeRootEnv
    forM_ mRoot assertCommonConfigOmitsWorktree

assertCommonConfigOmitsWorktree :: FilePath -> IO ()
assertCommonConfigOmitsWorktree root = do
  (code, out, _) <-
    readProcessWithExitCode "git" ["-C", root, "config", "--get", "core.worktree"] ""
  assertEq "common config omits core.worktree" (ExitFailure 1) code
  assertEq "core.worktree empty" "" (T.unpack (T.strip (T.pack out)))

-- | Absolute path printed by @git -C dir args@.
gitPath :: FilePath -> [String] -> IO FilePath
gitPath dir args = do
  (code, out, err) <-
    readProcessWithExitCode "git" (["-C", dir] <> args) ""
  assertEq (unwords ("git" : args) <> ": " <> err) ExitSuccess code
  let path = T.unpack (T.strip (T.pack out))
  pure $ if isAbsolute path then path else dir </> path

initRepo :: FilePath -> IO ()
initRepo root = do
  callProcess "git" ["-C", root, "init"]
  callProcess "git" ["-C", root, "config", "user.email", "test@example.com"]
  callProcess "git" ["-C", root, "config", "user.name", "Test User"]
  -- Avoid signing for baseline commits used to establish HEAD.
  callProcess "git" ["-C", root, "config", "commit.gpgsign", "false"]
  writeFile (root </> "README") "hello\n"
  callProcess "git" ["-C", root, "add", "README"]
  callProcess "git" ["-C", root, "commit", "-m", "init"]

testOverlayCandidate :: IO ()
testOverlayCandidate =
  withSystemTempDirectory "git-candidate-" $ \root -> do
    initRepo root
    let run = productionCommandRunner
        git args = callProcess "git" (["-C", root] <> args)
        old = "cat/pkg/pkg-1.ebuild"
        new = "cat/pkg/pkg-2.ebuild"
        manifest = "cat/pkg/Manifest"
        unrelated = "cat/pkg/notes"
        oldCache = "metadata/md5-cache/cat/pkg-1"
        newCache = "metadata/md5-cache/cat/pkg-2"
        write path = writeFile (root </> path)
        readGit args = do
          (code, out, err) <- readProcessWithExitCode "git" (["-C", root] <> args) ""
          assertEq err ExitSuccess code
          pure out
    createDirectoryIfMissing True (root </> takeDirectory old)
    createDirectoryIfMissing True (root </> takeDirectory oldCache)
    mapM_ (`write` "original\n") [old, manifest, oldCache, unrelated]
    git ["add", "."]
    git ["commit", "-m", "package"]
    parent <- assertRight "parent" =<< gitRevParseHead run root
    git ["mv", old, new]
    git ["rm", oldCache]
    createDirectoryIfMissing True (root </> takeDirectory newCache)
    write new "new ebuild\n"
    write newCache "new cache\n"
    write manifest "updated manifest\n"
    write unrelated "staged\n"
    git ["add", unrelated]
    write unrelated "unstaged\n"
    status <- readGit ["status", "--porcelain=v1"]
    candidate <- assertRight "candidate" =<< Git.captureOverlayCandidate run root parent [old, new, oldCache, newCache, manifest, "absent"]
    assertEq "base" parent (Git.ocParent candidate)
    assertEq "exact changes" [manifest, old, new, oldCache, newCache] (Git.ocPaths candidate)
    write new "later edit\n"
    let readTree path = readGit ["show", T.unpack (Git.ocTree candidate) <> ":" <> path]
    assertEq "immutable addition" "new ebuild\n" =<< readTree new
    assertEq "new cache" "new cache\n" =<< readTree newCache
    assertEq "replacement" "updated manifest\n" =<< readTree manifest
    assertEq "unrelated path comes from parent" "original\n" =<< readTree unrelated
    write new "new ebuild\n"
    assertEq "index and worktree status unchanged" status =<< readGit ["status", "--porcelain=v1"]
    assertEq "unrelated staged bytes" "staged\n" =<< readGit ["show", ":" <> unrelated]
    assertEq "unrelated worktree bytes" "unstaged\n" =<< readFile (root </> unrelated)

testChangedTreePaths :: IO ()
testChangedTreePaths =
  withSystemTempDirectory "git-changed-" $ \root -> do
    initRepo root
    let run = productionCommandRunner
        git args = callProcess "git" (["-C", root] <> args)
        write path body = do
          createDirectoryIfMissing True (root </> takeDirectory path)
          writeFile (root </> path) body
        headNow = assertRight "HEAD" =<< gitRevParseHead run root
        changed before after = assertRight "changed" =<< Git.changedTreePaths run root before after
    write "cat/a/a-1.ebuild" "a\n"
    write "cat/b/b-1.ebuild" "b\n"
    write "cat/b/Manifest" "m\n"
    git ["add", "."]
    git ["commit", "-m", "packages"]
    base <- headNow
    write "cat/a/a-2.ebuild" "a2\n"
    git ["add", "."]
    git ["commit", "-m", "unrelated package change"]
    first <- headNow
    assertEq "an unrelated package change" ["cat/a/a-2.ebuild"] =<< changed base first
    write "cat/b/Manifest" "changed\n"
    write "cat/b/b-2.ebuild" "b2\n"
    git ["add", "."]
    git ["commit", "-m", "inside one package"]
    second <- headNow
    assertEq "changes inside one package directory" ["cat/b/Manifest", "cat/b/b-2.ebuild"] =<< changed first second
    git ["rm", "-q", "cat/a/a-1.ebuild"]
    git ["commit", "-m", "deletion"]
    third <- headNow
    assertEq "a deletion" ["cat/a/a-1.ebuild"] =<< changed second third
    assertEq "identical trees" [] =<< changed third third
    failed <- Git.changedTreePaths run root "0000000000000000000000000000000000000000" third
    void (assertLeft "unknown tree" failed)

testSignOverlayCandidate :: IO ()
testSignOverlayCandidate =
  withSystemTempDirectory "git-sign-candidate-" $ \root -> do
    initRepo root
    let run = productionCommandRunner
        git args = callProcess "git" (["-C", root] <> args)
        signer = root </> "signer"
        readGit args = do
          (code, out, err) <- readProcessWithExitCode "git" (["-C", root] <> args) ""
          assertEq err ExitSuccess code
          pure (T.strip (T.pack out))
    branch <- readGit ["symbolic-ref", "HEAD"]
    parent <- readGit ["rev-parse", "HEAD"]
    let target = Git.OverlayTarget branch "origin" branch "unused"
    writeFile (root </> "unit") "candidate\n"
    writeFile (root </> "README") "staged\n"
    git ["add", "README"]
    writeFile (root </> "README") "unstaged\n"
    candidate <- assertRight "candidate" =<< Git.captureOverlayCandidate run root parent ["unit"]
    git ["config", "gpg.format", "openpgp"]
    git ["config", "gpg.program", signer]
    installScript signer "#!/bin/sh\nexit 1\n"
    handle <- newGpgHandle fakeGpgOps
    void $ assertLeft "signing fails" =<< Git.signOverlayCandidate run handle root target candidate "candidate"
    assertEq "failed signer leaves HEAD" parent =<< readGit ["rev-parse", "HEAD"]
    installScript signer fakeSignProgram
    signed <- assertRight "signed" =<< Git.signOverlayCandidate run handle root target candidate "candidate"
    assertEq "no reconciliation error" Nothing (Git.scIndexError signed)
    assertEq "signed commit advanced HEAD" (Git.scCommit signed) =<< readGit ["rev-parse", "HEAD"]
    assertEq "validated tree signed" (Git.ocTree candidate) =<< readGit ["show", "-s", "--format=%T", "HEAD"]
    assertEq "only committed parent" parent =<< readGit ["show", "-s", "--format=%P", "HEAD"]
    assertTrue "signature embedded" . T.isInfixOf "gpgsig" =<< readGit ["cat-file", "-p", "HEAD"]
    assertEq "unit reconciled" "candidate" =<< readGit ["show", ":unit"]
    assertEq "unrelated index preserved" "staged" =<< readGit ["show", ":README"]
    assertEq "unrelated worktree preserved" "unstaged\n" =<< readFile (root </> "README")
    void $ assertLeft "branch has advanced" =<< Git.signOverlayCandidate run handle root target candidate "stale"
    assertEq "branch race leaves newer commit" (Git.scCommit signed) =<< readGit ["rev-parse", "HEAD"]
    teardownGpgHandle handle

-- | Give an integration fixture an actual overlay Git repository and signer.
-- The fake OpenPGP process produces a signature so Git takes its signing path.
withSigningRepo :: FilePath -> GitOps -> (GitOps -> IO a) -> IO a
withSigningRepo root base action = withSignedRepo root $ \ops ->
  action
    ops
      { goAddAndCommit = goAddAndCommit base,
        goPush = goPush base,
        goPathsDirty = \dir paths -> goPathsDirty (if dir == root then ops else base) dir paths,
        goLastCommit = goLastCommit base,
        goRevParseHead = \dir -> goRevParseHead (if dir == root then ops else base) dir
      }

-- | Turn a directory with files into a repository whose signed commits pass
-- without a real key.
withSignedRepo :: FilePath -> (GitOps -> IO a) -> IO a
withSignedRepo root action = do
  let git args = callProcess "git" (["-C", root] <> args)
      signer = root </> ".git" </> "test-signer"
  git ["init", "-q", "-b", "main"]
  git ["config", "user.name", "Test"]
  git ["config", "user.email", "test@example.com"]
  git ["config", "commit.gpgsign", "false"]
  git ["config", "gpg.format", "openpgp"]
  git ["config", "gpg.program", signer]
  installScript signer fakeSignProgram
  git ["add", "."]
  git ["commit", "-qm", "seed overlay"]
  bracket (newGpgHandle fakeGpgOps) teardownGpgHandle (action . productionGitOps noopMetrics)

fakeSignProgram :: String
fakeSignProgram = "#!/bin/sh\ncat >/dev/null\nprintf '[GNUPG:] SIG_CREATED test\\n' >&2\nprintf '%s\\n' '-----BEGIN PGP SIGNATURE-----' 'test' '-----END PGP SIGNATURE-----'\n"

testIsGitWorkTree :: IO ()
testIsGitWorkTree =
  withSystemTempDirectory "git-wt" $ \tmp -> do
    createDirectoryIfMissing True (tmp </> "plain")
    plain <- isGitWorkTree productionCommandRunner (tmp </> "plain")
    assertEq "non-git" False plain
    createDirectoryIfMissing True (tmp </> "repo")
    initRepo (tmp </> "repo")
    inside <- isGitWorkTree productionCommandRunner (tmp </> "repo")
    assertEq "git worktree" True inside

testPathsDirty :: IO ()
testPathsDirty =
  withSystemTempDirectory "git-dirty" $ \tmp -> do
    let root = tmp </> "repo"
    createDirectoryIfMissing True root
    initRepo root
    clean <- assertRight "clean" =<< pathsDirty productionCommandRunner root ["README"]
    assertEq "clean false" False clean
    writeFile (root </> "README") "dirty\n"
    dirty <- assertRight "dirty" =<< pathsDirty productionCommandRunner root ["README"]
    assertEq "dirty true" True dirty
    -- missing pathspec is still a successful status (not dirty)
    missing <- assertRight "missing path" =<< pathsDirty productionCommandRunner root ["no-such-file"]
    assertEq "missing not dirty" False missing

testPathsDirtyDeletedUntracked :: IO ()
testPathsDirtyDeletedUntracked =
  withSystemTempDirectory "git-dirty-du" $ \tmp -> do
    let root = tmp </> "repo"
        pkg = root </> "dev-lang" </> "bun-bin"
    createDirectoryIfMissing True pkg
    initRepo root
    writeFile (pkg </> "bun-bin-1.3.14.ebuild") "EAPI=8\n"
    callProcess "git" ["-C", root, "add", "dev-lang/bun-bin"]
    callProcess "git" ["-C", root, "commit", "-m", "bun-bin"]
    callProcess
      "git"
      ["-C", root, "rm", "-q", "dev-lang/bun-bin/bun-bin-1.3.14.ebuild"]
    createDirectoryIfMissing True pkg
    writeFile (pkg </> "bun-bin-1.4.0.ebuild") "EAPI=8\n"
    dirty <-
      assertRight "D and ??" =<< pathsDirty productionCommandRunner root ["dev-lang/bun-bin"]
    assertEq "untracked and deleted count as dirty" True dirty

testPathsDirtyStatusFailure :: IO ()
testPathsDirtyStatusFailure =
  withSystemTempDirectory "git-status-fail" $ \tmp -> do
    -- Not a git repo → git status fails
    createDirectoryIfMissing True (tmp </> "plain")
    err <- assertLeft "status fail" =<< pathsDirty productionCommandRunner (tmp </> "plain") ["x"]
    assertTrue "mentions status" ("git status failed" `T.isInfixOf` err)

testRelativeOverlayPath :: IO ()
testRelativeOverlayPath =
  withSystemTempDirectory "git-rel" $ \tmp -> do
    let root = tmp </> "overlay"
        file = root </> "cat" </> "pkg" </> "pkg-1.ebuild"
    createDirectoryIfMissing True (takeDirectory file)
    writeFile file "EAPI=8\n"
    rel <- relativeOverlayPath root file
    assertEq "relative" ("cat" </> "pkg" </> "pkg-1.ebuild") rel

testGitPushNoRemote :: IO ()
testGitPushNoRemote =
  withSystemTempDirectory "git-push" $ \tmp -> do
    let root = tmp </> "repo"
    createDirectoryIfMissing True root
    initRepo root
    err <- assertLeft "push fail" =<< gitPush productionCommandRunner root
    assertTrue "push failed msg" ("git push failed" `T.isInfixOf` err)

fakeGpgOps :: GpgAgentOps
fakeGpgOps =
  GpgAgentOps
    { gaoGetSigningKey = \_ -> pure (Right "TESTKEY"),
      gaoResolveKeygrip = \_ -> pure (Right (Keygrip "GRIP")),
      gaoKeyinfoCached = \_ _ -> pure (Right True),
      gaoWarmKey = \_ _ _ -> pure (Right ()),
      gaoControllingTty = pure Nothing,
      gaoPauseUi = pure (),
      gaoResumeUi = pure (),
      gaoBuildSessionHome = \_ _ _ -> pure (Right ()),
      gaoKillSessionAgent = \_ -> pure (),
      gaoStartSupervisor = \_ -> pure (Right noopSupervisor),
      gaoReapSupervisor = \_ -> pure (),
      gaoRemoveSessionHome = \_ -> pure (),
      gaoAlertLoop = \_ _ -> pure (),
      gaoAlertInterval = 0
    }

testGitAddCommitGpgNotReady :: IO ()
testGitAddCommitGpgNotReady =
  withSystemTempDirectory "git-commit-gpg" $ \tmp -> do
    let root = tmp </> "repo"
    createDirectoryIfMissing True root
    initRepo root
    writeFile (root </> "extra") "x\n"
    let ops =
          fakeGpgOps
            { gaoGetSigningKey = \_ -> pure (Left "signingkey unset")
            }
    h <- newGpgHandle ops
    err <-
      assertLeft "gpg gate" =<< gitAddAndSignedCommit productionCommandRunner h root ["extra"] "msg"
    assertTrue "signingkey" ("signingkey" `T.isInfixOf` err)
    teardownGpgHandle h

testGitAddCommitCommitFails :: IO ()
testGitAddCommitCommitFails =
  withSystemTempDirectory "git-commit-fail" $ \tmp -> do
    let root = tmp </> "repo"
    createDirectoryIfMissing True root
    initRepo root
    writeFile (root </> "extra") "x\n"
    -- GPG "ready" but no real key → commit -S fails after git add.
    h <- newGpgHandle fakeGpgOps
    void $ assertRight "gpg ready" =<< ensureGpgReady h root
    err <-
      assertLeft "commit -S" =<< gitAddAndSignedCommit productionCommandRunner h root ["extra"] "signed"
    assertTrue "commit failed" ("git commit -S failed" `T.isInfixOf` err)
    teardownGpgHandle h

testProductionGitOpsWiring :: IO ()
testProductionGitOpsWiring =
  withSystemTempDirectory "git-ops" $ \tmp -> do
    let root = tmp </> "repo"
    createDirectoryIfMissing True root
    initRepo root
    h <- newGpgHandle fakeGpgOps
    let ops = productionGitOps noopMetrics h
    assertTrue "worktree via ops" =<< Git.goIsWorkTree ops root
    dirty <- assertRight "paths" =<< Git.goPathsDirty ops root ["README"]
    assertEq "clean" False dirty
    -- push still fails without remote
    err <- assertLeft "push ops" =<< Git.goPush ops root
    assertTrue "push" ("git push failed" `T.isInfixOf` err)
    teardownGpgHandle h

testGitRevParseHead :: IO ()
testGitRevParseHead =
  withSystemTempDirectory "git-rev-parse" $ \tmp -> do
    let root = tmp </> "repo"
    createDirectoryIfMissing True root
    initRepo root
    sha <- assertRight "HEAD" =<< gitRevParseHead productionCommandRunner root
    assertTrue "sha nonempty" (T.length sha >= 7)
    missing <-
      assertLeft "missing repo"
        =<< gitRevParseHead productionCommandRunner (tmp </> "not-a-repo")
    assertTrue "rev-parse fail" ("git rev-parse HEAD failed" `T.isInfixOf` missing)

testLastCommit :: IO ()
testLastCommit =
  withSystemTempDirectory "git-last-commit" $ \root -> do
    let paths = ["cat/a/x.sha256", "cat/a/x.b3"]
        write path = writeFile (root </> path)
    mapM_ (createDirectoryIfMissing True . (root </>)) ["cat/a", "cat/b"]
    mapM_ (`write` "1\n") paths
    withSignedRepo root $ \ops -> do
      first <- assertRight "HEAD" =<< goRevParseHead ops root
      write "cat/b/y.sha256" "1\n"
      assertRight "other package" =<< goAddAndCommit ops root ["cat/b/y.sha256"] "cat/b"
      assertEq "unchanged" (Right False) =<< goPathsDirty ops root paths
      assertEq "earlier commit" (Right first) =<< goLastCommit ops root paths
      write "cat/a/x.b3" "2\n"
      assertEq "changed" (Right True) =<< goPathsDirty ops root paths
      assertRight "changed file" =<< goAddAndCommit ops root paths "cat/a"
      latest <- goRevParseHead ops root
      assertEq "one changed file is enough" latest =<< goLastCommit ops root paths
      assertEq "never committed" (Left "no commit touches cat/a/z.b3") =<< goLastCommit ops root ["cat/a/z.b3"]
      failed <- assertLeft "not a repository" =<< goLastCommit ops (root </> ".git/absent") paths
      assertTrue "says what failed" ("git log failed" `T.isInfixOf` failed)

------------------------------------------------------------------------
-- Scripted runner
------------------------------------------------------------------------

okOut :: String -> ProcessResult
okOut out = ProcessResult {prExitCode = ExitSuccess, prStdout = out, prStderr = ""}

failErr :: String -> ProcessResult
failErr err = ProcessResult {prExitCode = ExitFailure 1, prStdout = "", prStderr = err}

-- | Runner that records requests and answers each from @answer@.
recordingRunner ::
  (ProcessRequest -> ProcessResult) ->
  IO (CommandRunner, IO [ProcessRequest])
recordingRunner answer = do
  seen <- newIORef []
  let run req = do
        modifyIORef' seen (<> [req])
        pure (answer req)
  pure (run, readIORef seen)

-- | Single-answer 'recordingRunner'.
constRunner :: ProcessResult -> IO (CommandRunner, IO [ProcessRequest])
constRunner = recordingRunner . const

gitArgs :: ProcessRequest -> [String]
gitArgs req = case prMode req of
  ExecCmd "git" args -> args
  other -> error ("not a git exec: " <> show other)

testFakeWorkTree :: IO ()
testFakeWorkTree = do
  (run, seen) <- constRunner (okOut " true\n")
  yes <- isGitWorkTree run "/some/dir"
  assertTrue "trimmed true" yes
  reqs <- seen
  assertEq "argv" [["-C", "/some/dir", "rev-parse", "--is-inside-work-tree"]] (map gitArgs reqs)
  assertEq "measure" [Timed] (map prMeasure reqs)
  assertEq "no env" [Nothing] (map prEnv reqs)
  (runF, _) <- constRunner (okOut "false\n")
  no <- isGitWorkTree runF "/x"
  assertTrue "false stdout" (not no)
  (runE, _) <- constRunner (failErr "fatal: not a git repository")
  err <- isGitWorkTree runE "/x"
  assertTrue "non-zero exit" (not err)

testFakePathsDirty :: IO ()
testFakePathsDirty = do
  (run, seen) <- constRunner (okOut " M cat/pkg/Manifest\n")
  dirty <- assertRight "dirty" =<< pathsDirty run "/overlay" ["cat/pkg", "other"]
  assertTrue "dirty from output" dirty
  reqs <- seen
  assertEq
    "argv"
    [["-C", "/overlay", "status", "--porcelain", "--", "cat/pkg", "other"]]
    (map gitArgs reqs)
  assertEq "measure" [Timed] (map prMeasure reqs)
  (runC, _) <- constRunner (okOut "")
  clean <- assertRight "clean" =<< pathsDirty runC "/overlay" ["x"]
  assertTrue "empty output is clean" (not clean)
  (runE, _) <- constRunner (failErr "boom")
  err <- assertLeft "status failure" =<< pathsDirty runE "/overlay" ["x"]
  assertEq "message" "git status failed: boom" err

testFakeRevParse :: IO ()
testFakeRevParse = do
  (run, seen) <- constRunner (okOut "abc1234\n")
  sha <- assertRight "HEAD" =<< gitRevParseHead run "/repo"
  assertEq "trimmed" "abc1234" sha
  reqs <- seen
  assertEq "argv" [["-C", "/repo", "rev-parse", "HEAD"]] (map gitArgs reqs)
  assertEq "measure" [Timed] (map prMeasure reqs)
  (runE, _) <- constRunner (failErr "bad revision")
  err <- assertLeft "failure" =<< gitRevParseHead runE "/repo"
  assertEq "message" "git rev-parse HEAD failed: bad revision" err

testFakePush :: IO ()
testFakePush = do
  (run, seen) <- constRunner (okOut "")
  assertRight "push" =<< gitPush run "/repo"
  reqs <- seen
  assertEq "argv" [["-C", "/repo", "push"]] (map gitArgs reqs)
  assertEq "measure" [TimedInteractive] (map prMeasure reqs)
  (runE, _) <- constRunner (failErr "rejected")
  err <- assertLeft "failure" =<< gitPush runE "/repo"
  assertEq "message" "git push failed: rejected" err

-- | Fake GPG ops whose child environment carries a recognizable GPG_TTY.
ttyGpgOps :: GpgAgentOps
ttyGpgOps = fakeGpgOps {gaoControllingTty = pure (Just "/dev/pts/mndz-test-tty")}

withReadyHandle :: (FilePath -> GpgHandle -> IO a) -> IO a
withReadyHandle act =
  withSystemTempDirectory "git-fake-commit" $ \tmp -> do
    let root = tmp </> "repo"
    createDirectoryIfMissing True root
    initRepo root
    h <- newGpgHandle ttyGpgOps
    r <- act root h
    teardownGpgHandle h
    pure r

testFakeSignedCommit :: IO ()
testFakeSignedCommit = withReadyHandle $ \root h -> do
  (run, seen) <- constRunner (okOut "")
  assertRight "commit" =<< gitAddAndSignedCommit run h root ["a", "b"] "the message"
  reqs <- seen
  assertEq
    "argv"
    [ ["-C", root, "add", "--", "a", "b"],
      ["-C", root, "commit", "-S", "-m", "the message"]
    ]
    (map gitArgs reqs)
  assertEq "measures" [Timed, TimedInteractive] (map prMeasure reqs)
  case map prEnv reqs of
    [Nothing, Just env1] ->
      assertEq "signing tty" (Just "/dev/pts/mndz-test-tty") (lookup "GPG_TTY" env1)
    other -> assertTrue ("unexpected envs: " <> show other) False

testFakeAddFails :: IO ()
testFakeAddFails = withReadyHandle $ \root h -> do
  (run, seen) <- constRunner (failErr "pathspec 'a' did not match")
  err <- assertLeft "add" =<< gitAddAndSignedCommit run h root ["a"] "m"
  assertEq "message" "git add failed: pathspec 'a' did not match" err
  reqs <- seen
  assertEq "only add ran" 1 (length reqs)

testFakeCommitFails :: IO ()
testFakeCommitFails = withReadyHandle $ \root h -> do
  (run, seen) <-
    recordingRunner $ \req ->
      if "commit" `elem` gitArgs req then failErr "no secret key" else okOut ""
  err <- assertLeft "commit" =<< gitAddAndSignedCommit run h root ["a"] "m"
  assertEq "message" "git commit -S failed: no secret key" err
  reqs <- seen
  assertEq "add then commit" 2 (length reqs)

testFakeGpgNotReady :: IO ()
testFakeGpgNotReady =
  withSystemTempDirectory "git-fake-gpg" $ \tmp -> do
    let root = tmp </> "repo"
    createDirectoryIfMissing True root
    initRepo root
    h <- newGpgHandle fakeGpgOps {gaoGetSigningKey = \_ -> pure (Left "signingkey unset")}
    (run, seen) <- constRunner (okOut "")
    err <- assertLeft "gpg gate" =<< gitAddAndSignedCommit run h root ["a"] "m"
    assertTrue "signingkey" ("signingkey" `T.isInfixOf` err)
    reqs <- seen
    assertEq "no git ran" [] (map gitArgs reqs)
    teardownGpgHandle h

testFakeRemoteUrl :: IO ()
testFakeRemoteUrl = do
  (run, seen) <- constRunner (okOut " git@github.com:o/r.git\n")
  origin <- assertRight "origin" =<< gitRemoteOriginUrl run "/assets"
  assertEq "trimmed" "git@github.com:o/r.git" origin
  pushUrl <- assertRight "push url" =<< gitRemotePushUrl run "/assets"
  assertEq "trimmed push" "git@github.com:o/r.git" pushUrl
  reqs <- seen
  assertEq
    "argv"
    [ ["-C", "/assets", "remote", "get-url", "origin"],
      ["-C", "/assets", "remote", "get-url", "--push", "origin"]
    ]
    (map gitArgs reqs)
  assertEq "measure" [Timed, Timed] (map prMeasure reqs)
  (runE, _) <- constRunner (failErr "")
  noErr <- assertLeft "no stderr" =<< gitRemoteOriginUrl runE "/assets"
  assertEq "bare message" "assets-path origin remote is missing or unreadable" noErr
  (runS, _) <- constRunner (failErr "fatal: No such remote 'origin'\n")
  withErr <- assertLeft "stderr" =<< gitRemoteOriginUrl runS "/assets"
  assertEq
    "message with stderr"
    "assets-path origin remote is missing or unreadable: fatal: No such remote 'origin'"
    withErr
  pushErr <- assertLeft "push stderr" =<< gitRemotePushUrl runS "/assets"
  assertEq
    "push message"
    "assets-path origin push URL is missing or unreadable: fatal: No such remote 'origin'"
    pushErr
  (runB, _) <- constRunner (okOut "  \n")
  empty <- assertLeft "empty" =<< gitRemoteOriginUrl runB "/assets"
  assertEq "empty message" "assets-path origin remote URL is empty" empty
  emptyPush <- assertLeft "empty push" =<< gitRemotePushUrl runB "/assets"
  assertEq "empty push message" "assets-path origin push URL is empty" emptyPush

-- | Point @git@ requests at an executable that does not exist, so GNU time
-- cannot be asked to exec it.
missingGit :: CommandRunner -> CommandRunner
missingGit run req = run req {prMode = mode}
  where
    mode = case prMode req of
      ExecCmd "git" args -> ExecCmd "mndz-no-such-git" args
      other -> other

testMissingGit :: IO ()
testMissingGit = do
  plain <- try @IOException (isGitWorkTree (missingGit productionCommandRunner) "/x")
  (timed, _) <- withRecorded $ \m ->
    try @IOException (isGitWorkTree (missingGit (timedRunner m productionCommandRunner)) "/x")
  case (plain, timed) of
    (Left a, Left b) -> assertEq "same failure" (show a) (show b)
    _ -> assertTrue "expected IOException from both runners" False

testSigningEnvNotRecorded :: IO ()
testSigningEnvNotRecorded = withReadyHandle $ \root h -> do
  seenEnv <- newIORef []
  let inner req = do
        modifyIORef' seenEnv (<> [prEnv req])
        case prMode req of
          ExecCmd "/usr/bin/time" ("-o" : file : _) -> BS.writeFile file "{}"
          _ -> pure ()
        pure (okOut "")
  (res, evs) <- withRecorded $ \m ->
    gitAddAndSignedCommit (timedRunner m inner) h root ["a"] "m"
  assertRight "commit" res
  envs <- readIORef seenEnv
  assertTrue
    "the commit really carried the tty"
    (any (maybe False (elem ("GPG_TTY", "/dev/pts/mndz-test-tty"))) envs)
  assertTrue
    "git commit span recorded"
    (length [() | (_, _, "proc", _) <- spanStarts evs] == 2)
  assertTrue "tty value absent from every event" (not ("mndz-test-tty" `T.isInfixOf` T.pack (show evs)))

-- | Scripted answers for the sync check: branch (empty for detached),
-- upstream (empty for none), and the @behind ahead@ counts.
syncRunner :: String -> String -> (Int, Int) -> IO (CommandRunner, IO [ProcessRequest])
syncRunner branch upstream (behind, ahead) =
  recordingRunner $ \req -> case drop 2 (gitArgs req) of
    "symbolic-ref" : _ -> if null branch then failErr "fatal: ref HEAD is not a symbolic ref" else okOut (branch <> "\n")
    "rev-parse" : _ -> if null upstream then failErr "fatal: no upstream configured" else okOut (upstream <> "\n")
    "config" : _ -> okOut "origin\n"
    "fetch" : _ -> okOut ""
    "rev-list" : _ -> okOut (show behind <> "\t" <> show ahead <> "\n")
    ["log", _, _, "@{u}..HEAD"] -> okOut "abc1234 local change\n"
    ["log", _, _, "HEAD..@{u}"] -> okOut "def5678 upstream change\n"
    other -> failErr ("unexpected " <> unwords other)

subcommands :: [ProcessRequest] -> [String]
subcommands = map (\r -> case drop 2 (gitArgs r) of c : _ -> c; [] -> "")

healthOk :: IO (IO (Either T.Text ()), IO Int)
healthOk = do
  n <- newIORef (0 :: Int)
  pure (modifyIORef' n (+ 1) >> pure (Right ()), readIORef n)

testSyncDetached :: IO ()
testSyncDetached = do
  (run, seen) <- syncRunner "" "" (0, 0)
  (health, calls) <- healthOk
  got <- assertRight "sync" =<< checkUpstreamSync run health "/ov"
  assertEq "state" SyncDetached got
  assertEq "no fetch" ["symbolic-ref"] . subcommands =<< seen
  assertEq "no health" 0 =<< calls
  case upstreamSyncError "overlay" "/ov" got of
    Just e -> assertTrue "names detached" ("detached" `T.isInfixOf` e)
    Nothing -> assertTrue "refused" False

testSyncNoUpstream :: IO ()
testSyncNoUpstream = do
  (run, seen) <- syncRunner "main" "" (0, 0)
  (health, calls) <- healthOk
  got <- assertRight "sync" =<< checkUpstreamSync run health "/ov"
  assertEq "state" (SyncNoUpstream "main") got
  assertEq "no fetch" ["symbolic-ref", "rev-parse"] . subcommands =<< seen
  assertEq "no health" 0 =<< calls
  case upstreamSyncError "overlay" "/ov" got of
    Just e -> assertTrue "names missing upstream" ("no upstream" `T.isInfixOf` e && "main" `T.isInfixOf` e)
    Nothing -> assertTrue "refused" False

testSyncInSync :: IO ()
testSyncInSync = do
  (run, seen) <- syncRunner "main" "origin/main" (0, 0)
  (health, calls) <- healthOk
  got <- assertRight "sync" =<< checkUpstreamSync run health "/ov"
  assertEq "state" SyncInSync got
  reqs <- seen
  assertEq "order" ["symbolic-ref", "rev-parse", "config", "fetch", "rev-list"] (subcommands reqs)
  assertEq "fetches the branch's remote" ["-C", "/ov", "fetch", "--quiet", "origin"] (gitArgs (reqs !! 3))
  assertEq "fetch may prompt" TimedInteractive (prMeasure (reqs !! 3))
  assertEq "health once" 1 =<< calls
  assertEq "no refusal" Nothing (upstreamSyncError "overlay" "/ov" got)

testSyncAhead :: IO ()
testSyncAhead = do
  (run, _) <- syncRunner "main" "origin/main" (0, 1)
  (health, _) <- healthOk
  got <- assertRight "sync" =<< checkUpstreamSync run health "/ov"
  assertEq "state" (SyncAhead "main" "origin/main" (1, ["abc1234 local change"])) got
  case upstreamSyncError "overlay" "/ov" got of
    Just e -> do
      assertTrue "says ahead" ("ahead of origin/main" `T.isInfixOf` e)
      assertTrue "names the commit" ("abc1234 local change" `T.isInfixOf` e)
      assertTrue "says push" ("push" `T.isInfixOf` e)
    Nothing -> assertTrue "refused" False

testSyncBehind :: IO ()
testSyncBehind = do
  (run, _) <- syncRunner "main" "origin/main" (2, 0)
  (health, _) <- healthOk
  got <- assertRight "sync" =<< checkUpstreamSync run health "/assets"
  assertEq "state" (SyncBehind "main" "origin/main" (2, ["def5678 upstream change"])) got
  case upstreamSyncError "assets worktree" "/assets" got of
    Just e -> assertTrue "says behind" ("assets worktree branch main is behind origin/main by 2 commits" `T.isInfixOf` e)
    Nothing -> assertTrue "refused" False

testSyncDiverged :: IO ()
testSyncDiverged = do
  (run, _) <- syncRunner "main" "origin/main" (1, 1)
  (health, _) <- healthOk
  got <- assertRight "sync" =<< checkUpstreamSync run health "/ov"
  assertEq "state" (SyncDiverged "main" "origin/main" (1, ["abc1234 local change"]) (1, ["def5678 upstream change"])) got
  case upstreamSyncError "overlay" "/ov" got of
    Just e -> do
      assertTrue "says diverged" ("diverged" `T.isInfixOf` e)
      assertTrue "local side" ("abc1234" `T.isInfixOf` e)
      assertTrue "upstream side" ("def5678" `T.isInfixOf` e)
    Nothing -> assertTrue "refused" False

testSyncHealthFails :: IO ()
testSyncHealthFails = do
  (run, seen) <- syncRunner "main" "origin/main" (0, 0)
  err <- assertLeft "health" =<< checkUpstreamSync run (pure (Left "GitHub Git Operations: major_outage")) "/ov"
  assertTrue "health error" ("major_outage" `T.isInfixOf` err)
  reqs <- seen
  assertTrue "no fetch" ("fetch" `notElem` subcommands reqs)

withOverlayUpstream :: (FilePath -> FilePath -> FilePath -> IO ()) -> IO ()
withOverlayUpstream action =
  withSystemTempDirectory "git-overlay" $ \tmp -> do
    let root = tmp </> "overlay's checkout"
        origin = tmp </> "origin.git"
        upstream = tmp </> "upstream's repo.git"
    createDirectoryIfMissing True root
    initRepo root
    gitAt root ["branch", "-M", "main"]
    forM_ [origin, upstream] $ \remote -> gitAt root ["init", "--bare", remote]
    gitAt root ["remote", "add", "origin", origin]
    gitAt root ["remote", "add", "upstream", upstream]
    gitAt root ["push", "origin", "HEAD:refs/heads/fork"]
    gitAt root ["push", "-u", "upstream", "HEAD:refs/heads/stable"]
    gitAt root ["push", "upstream", "HEAD:refs/heads/other"]
    action root origin upstream

gitAt :: FilePath -> [String] -> IO ()
gitAt root args = callProcess "git" (["-C", root] <> args)

gitOutput :: FilePath -> [String] -> IO T.Text
gitOutput root args = do
  (code, out, err) <- readProcessWithExitCode "git" (["-C", root] <> args) ""
  assertEq ("git " <> unwords args <> ": " <> err) ExitSuccess code
  pure (T.strip (T.pack out))

testOverlayTargetResolution :: IO ()
testOverlayTargetResolution = withOverlayUpstream $ \root origin upstream -> do
  let resolve = Git.resolveOverlayTarget productionCommandRunner root
      refuses reason = do
        err <- assertLeft "overlay target refused" =<< resolve
        assertTrue (T.unpack err) (reason `T.isInfixOf` err)
  assertEq
    "differently named branch on its upstream"
    (Right (Git.OverlayTarget "refs/heads/main" "upstream" "refs/heads/stable" (T.pack upstream)))
    =<< resolve
  gitAt root ["config", "remote.upstream.pushurl", origin]
  refuses "matching effective fetch and push URLs"
  gitAt root ["config", "--add", "remote.upstream.pushurl", upstream]
  refuses "exactly one effective push URL"
  gitAt root ["config", "--unset-all", "remote.upstream.pushurl"]
  gitAt root ["config", "remote.upstream.mirror", "true"]
  refuses "remote.upstream.mirror"
  gitAt root ["config", "--unset", "remote.upstream.mirror"]
  gitAt root ["switch", "--detach"]
  refuses "detached HEAD"
  gitAt root ["switch", "main"]
  gitAt root ["branch", "--unset-upstream"]
  refuses "has no upstream"

testFreshOverlaySync :: IO ()
testFreshOverlaySync = withOverlayUpstream $ \root _ upstream -> do
  let run = productionCommandRunner
      tracking = "refs/remotes/upstream/stable"
      dest = "refs/heads/stable"
  target <- assertRight "resolved target" =<< Git.resolveOverlayTarget run root
  let sync = Git.checkOverlaySync run (pure (Right ())) root target
      state = assertRight "fresh overlay comparison" =<< sync
  base <- gitOutput root ["rev-parse", "HEAD"]
  assertEq "initial sync" SyncInSync =<< state
  gitAt root ["commit", "--allow-empty", "-m", "local change"]
  state >>= \case
    SyncAhead "main" "upstream/stable" (1, [msg]) -> assertTrue "names local commit" ("local change" `T.isSuffixOf` msg)
    other -> assertTrue (show other) False
  gitAt root ["switch", "--detach", T.unpack base]
  gitAt root ["commit", "--allow-empty", "-m", "upstream change"]
  gitAt root ["push", upstream, "HEAD:" <> dest]
  gitAt root ["config", "remote.upstream.fetch", "+refs/heads/other:refs/remotes/upstream/other"]
  gitAt root ["update-ref", tracking, T.unpack base]
  gitAt root ["switch", "main"]
  state >>= \case
    SyncDiverged "main" "upstream/stable" (1, [_]) (1, [msg]) -> assertTrue "names upstream commit" ("upstream change" `T.isSuffixOf` msg)
    other -> assertTrue (show other) False
  gitAt root ["reset", "--hard", T.unpack base]
  state >>= \case
    SyncBehind "main" "upstream/stable" (1, [_]) -> pure ()
    other -> assertTrue (show other) False
  gitAt upstream ["update-ref", "-d", dest]
  assertEq "cached tracking ref still matches local branch" base =<< gitOutput root ["rev-parse", tracking]
  err <- assertLeft "missing fresh destination" =<< sync
  assertTrue "names the failed fetch" ("git fetch of upstream/stable failed" `T.isInfixOf` err)
  assertEq "temporary fetch refs cleaned up" "" =<< gitOutput root ["for-each-ref", "refs/mndz-overlay-manager/"]

testBoundOverlayPush :: IO ()
testBoundOverlayPush = withOverlayUpstream $ \root origin upstream -> do
  let run = productionCommandRunner
      push = Git.pushOverlayCommit run root
      refs dir = gitOutput dir ["for-each-ref", "--format=%(refname) %(objectname)"]
      dest = "refs/heads/stable"
  base <- gitOutput root ["rev-parse", "HEAD"]
  originBefore <- refs origin
  gitAt root ["remote", "set-url", "upstream", "overlay:stable"]
  gitAt root ["config", "url." <> upstream <> ".insteadOf", "overlay:stable"]
  gitAt root ["config", "url." <> origin <> ".insteadOf", upstream]
  gitAt root ["config", "url." <> origin <> ".pushInsteadOf", upstream]
  gitAt root ["config", "remote.pushDefault", "origin"]
  gitAt root ["config", "branch.main.pushRemote", "origin"]
  gitAt root ["config", "--add", "remote.upstream.push", "+refs/heads/main:refs/heads/stable"]
  gitAt root ["config", "--add", "remote.upstream.push", "refs/heads/main:refs/heads/extra"]
  gitAt root ["config", "push.followTags", "true"]
  gitAt root ["config", "push.recurseSubmodules", "only"]
  target <- assertRight "resolved rewritten target" =<< Git.resolveOverlayTarget run root
  assertEq "one rewrite gives the checked endpoint" (T.pack upstream) (Git.otEndpoint target)
  assertEq
    "fetch uses the checked endpoint despite the second rewrite"
    (Right SyncInSync)
    =<< Git.checkOverlaySync run (pure (Right ())) root target
  gitAt root ["commit", "--allow-empty", "-m", "unit"]
  unit <- gitOutput root ["rev-parse", "HEAD"]
  gitAt root ["tag", "-a", "reachable", "-m", "reachable"]
  let signingKey = root </> "test-signing-key"
  callProcess "ssh-keygen" ["-q", "-t", "ed25519", "-N", "", "-f", signingKey]
  gitAt root ["-c", "gpg.format=ssh", "-c", "user.signingkey=" <> signingKey, "commit", "-S", "--allow-empty", "-m", "later signed local commit"]
  gitAt root ["branch", T.unpack unit]
  assertEq "only the captured commit is published" (Right ()) =<< push target unit
  assertEq "origin is untouched" originBefore =<< refs origin
  assertEq
    "upstream only has its original refs"
    ("refs/heads/other " <> base <> "\nrefs/heads/stable " <> unit)
    =<< refs upstream
  gitAt root ["switch", "--detach", T.unpack unit]
  gitAt root ["commit", "--allow-empty", "-m", "upstream advance"]
  advance <- gitOutput root ["rev-parse", "HEAD"]
  gitAt upstream ["fetch", "--quiet", "--no-tags", root, T.unpack advance <> ":" <> dest]
  gitAt root ["switch", "main"]
  kept <- gitOutput root ["rev-parse", "HEAD"]
  beforeReject <- refs upstream
  err <- assertLeft "non-fast-forward must fail despite forced config" =<< push target kept
  assertTrue "Git rejected the update" ("rejected" `T.isInfixOf` err)
  assertEq "all upstream refs preserved" beforeReject =<< refs upstream
  assertEq "all origin refs preserved" originBefore =<< refs origin
  assertEq "unit commit kept locally" kept =<< gitOutput root ["rev-parse", "HEAD"]
  keptObject <- gitOutput root ["cat-file", "commit", T.unpack kept]
  assertTrue "kept commit is signed" ("gpgsig -----BEGIN SSH SIGNATURE-----" `T.isInfixOf` keptObject)
  gitAt root ["commit", "--allow-empty", "-m", "local HEAD moves again"]
  gitAt upstream ["update-ref", dest, T.unpack unit]
  let recovery = Git.overlayRecoveryCommand root target kept
  callProcess "sh" ["-c", T.unpack recovery]
  assertEq
    "escaped recovery publishes the kept commit alone"
    ("refs/heads/other " <> base <> "\nrefs/heads/stable " <> kept)
    =<< refs upstream
  assertEq "recovery leaves origin untouched" originBefore =<< refs origin
