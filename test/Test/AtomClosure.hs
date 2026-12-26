{-# LANGUAGE OverloadedStrings #-}

-- | Pure overlay-internal atom parse, match, keep-set, rename-away, cycle.
module Test.AtomClosure (unitTests) where

import Data.Containers.ListUtils (nubOrd)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Overlay.Version (EbuildVersion, parseEbuildVersion)
import System.Directory (createDirectoryIfMissing, createFileLink, removeFile)
import System.FilePath (takeDirectory, (</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Process (callProcess)
import Test.Assert (assertEq, assertLeft, assertRight, assertTrue)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (testCase)
import Update.Apply.TestSupport
  ( DepNeed (..),
    GitMvRenamePlan (..),
    ObservableSet (..),
    OverlayAtom (..),
    ProviderVer (..),
    VersionOp (..),
    asSlotZero,
    atomMatchesPV,
    committedKeepPVs,
    committedRenamePlan,
    extrasBeyondKeep,
    firstObservableChange,
    keepProviderPVs,
    observablePath,
    observableSet,
    parseConsumerNeeds,
    prettyOverlayAtom,
    prettyWaitCycle,
    pvsSatisfyNeed,
    renameAwayUnsatisfied,
    validateCandidateClosure,
    waitCycleWithEdge,
  )
import Update.Git (OverlayCandidate (..), captureOverlayCandidate, gitRevParseHead)
import Update.Process (productionCommandRunner)
import Update.Types (PackageKey (..), mkPackageKey, packageKeyText)

unitTests :: TestTree
unitTests =
  testGroup
    "AtomClosure"
    [ testCase "hk USE-conditional usage is overlay-internal" testHkUsageConditional,
      testCase "opencode ripgrep is not overlay-internal" testOpencodeRipgrepIgnored,
      testCase "ralph bun-bin >= is overlay-internal" testRalphBunBinGe,
      testCase "autolith gentoo || is ignored" testAutolithOrIgnored,
      testCase "self-atom is ignored" testSelfAtomIgnored,
      testCase "same-file ${RDEPEND} expand" testRdependExpand,
      testCase ":= slot operator is stripped" testColonEqStrip,
      testCase "PV operators match via comparePV" testPvOperators,
      testCase "unparseable DEPEND-family is Left" testUnparseableFailClosed,
      testCase "overlay-internal blocker is Left" testBlockerFailClosed,
      testCase "explicit non-0 slot is Left" testNonZeroSlotFailClosed,
      testCase "unknown operator is Left" testUnknownOpFailClosed,
      testCase "keep-set retains exact-pin extra" testKeepExactPin,
      testCase "keep-set drops unneeded siblings" testKeepDropsUnversionedExtra,
      testCase "keep-set handles alternatives and disjoint exact pins together" testJointPins,
      testCase "keep-set does not invent a missing PV" testKeepDoesNotInvent,
      testCase "a pin in a shared variable keeps its version" testKeepSharedVariable,
      testCase "rename-away exact pin fails; >= and unversioned succeed" testRenameAway,
      testCase "bun-bin :0 floor matches SLOT=0 only" testBunBinSlotSatisfy,
      testCase "wait cycle path names both packages" testWaitCycle,
      testCase "candidate closure uses committed consumers and providers" testCommittedClosure,
      testCase "bun-bin concrete revision differs for exact pins" testBunRevision,
      testGroup
        "observable set"
        [ testCase "direct and transitive overlay providers are observable" testObservableProviders,
          testCase "Gentoo-only atoms add nothing" testObservableGentooOnly,
          testCase "an unreadable ebuild makes everything observable" testObservableUnreadable,
          testCase "every retained non-live PV of a prune unit contributes" testObservableRetainedPvs,
          testCase "path attribution maps package paths and keeps shared paths observable" testObservablePaths
        ]
    ]

hkKey :: PackageKey
hkKey = mkPackageKey "dev-util" "hk"

usageKey :: PackageKey
usageKey = mkPackageKey "dev-util" "usage"

ralphKey :: PackageKey
ralphKey = mkPackageKey "dev-util" "ralph-tui"

opencodeKey :: PackageKey
opencodeKey = mkPackageKey "dev-util" "opencode"

autolithKey :: PackageKey
autolithKey = mkPackageKey "dev-util" "autolith"

bunBinKey :: PackageKey
bunBinKey = mkPackageKey "dev-lang" "bun-bin"

overlayKeys :: Set.Set PackageKey
overlayKeys =
  Set.fromList
    [hkKey, usageKey, ralphKey, opencodeKey, autolithKey, bunBinKey]

needsOf :: PackageKey -> Text -> IO [DepNeed]
needsOf consumer body =
  assertRight "parse" (parseConsumerNeeds overlayKeys consumer body)

needKeys :: [DepNeed] -> [PackageKey]
needKeys = concatMap keys
  where
    keys (NeedAtom a) = [oaKey a]
    keys (NeedOr as) = map oaKey as

hkUsageBody :: Text
hkUsageBody =
  T.unlines
    [ "EAPI=8",
      "IUSE=\"bash-completion\"",
      "RDEPEND=\"",
      "\tbash-completion? ( dev-util/usage )",
      "\""
    ]

testHkUsageConditional :: IO ()
testHkUsageConditional = do
  needs <- needsOf hkKey hkUsageBody
  assertEq "usage atom" [usageKey] (needKeys needs)
  case needs of
    [NeedAtom a] -> do
      assertEq "unversioned" OpUnversioned (oaOp a)
      assertEq "pretty" "dev-util/usage" (prettyOverlayAtom a)
    other ->
      assertEq "single usage atom" True (null other)

testOpencodeRipgrepIgnored :: IO ()
testOpencodeRipgrepIgnored = do
  let body =
        T.unlines
          [ "RDEPEND=\"sys-apps/ripgrep\"",
            "BDEPEND=\">=dev-lang/bun-bin-1.3.6\""
          ]
  needs <- needsOf opencodeKey body
  assertTrue "ripgrep not overlay-internal" (usageKey `notElem` needKeys needs)
  assertEq "bun-bin kept" [bunBinKey] (needKeys needs)

testRalphBunBinGe :: IO ()
testRalphBunBinGe = do
  needs <- needsOf ralphKey "BDEPEND=\">=dev-lang/bun-bin-1.3.6\"\n"
  case needs of
    [NeedAtom a] -> do
      assertEq "key" bunBinKey (oaKey a)
      assertEq ">=" OpGe (oaOp a)
      assertEq "pretty" ">=dev-lang/bun-bin-1.3.6" (prettyOverlayAtom a)
      assertTrue
        "1.4.1 matches"
        (atomMatchesPV a (parseEbuildVersion "1.4.1"))
      assertTrue
        "1.3.6 matches"
        (atomMatchesPV a (parseEbuildVersion "1.3.6"))
      assertTrue
        "1.3.5 does not"
        (not (atomMatchesPV a (parseEbuildVersion "1.3.5")))
    other -> assertEq "one >= atom" [] other

testAutolithOrIgnored :: IO ()
testAutolithOrIgnored = do
  needs <-
    needsOf
      autolithKey
      "BDEPEND=\"|| ( dev-lang/rust-bin dev-lang/rust )\"\n"
  assertEq "gentoo or-group ignored" [] needs

testSelfAtomIgnored :: IO ()
testSelfAtomIgnored = do
  needs <-
    needsOf
      hkKey
      "RDEPEND=\"dev-util/hk\n\tdev-util/usage\"\n"
  assertEq "self ignored; usage kept" [usageKey] (needKeys needs)

testRdependExpand :: IO ()
testRdependExpand = do
  let body =
        T.unlines
          [ "RDEPEND=\"dev-util/usage\"",
            "DEPEND=\"${RDEPEND}\""
          ]
  needs <- needsOf hkKey body
  assertEq "expanded usage" [usageKey] (nubOrd (needKeys needs))

testColonEqStrip :: IO ()
testColonEqStrip = do
  needs <- needsOf ralphKey "BDEPEND=\">=dev-lang/bun-bin-1.3.6:=\"\n"
  case needs of
    [NeedAtom a] -> assertEq "still >=" OpGe (oaOp a)
    other -> assertEq "parsed :=" [] other

testPvOperators :: IO ()
testPvOperators = do
  let pv661 = parseEbuildVersion "6.6.1"
      pv680 = parseEbuildVersion "6.8.0"
      unv = OverlayAtom usageKey OpUnversioned Nothing
      ge = OverlayAtom usageKey OpGe (Just pv661)
      le = OverlayAtom usageKey OpLe (Just pv661)
      gt = OverlayAtom usageKey OpGt (Just pv661)
      lt = OverlayAtom usageKey OpLt (Just pv680)
      eq = OverlayAtom usageKey OpEq (Just pv661)
      approx = OverlayAtom usageKey OpApprox (Just pv661)
  assertTrue "unversioned any" (atomMatchesPV unv pv680)
  assertTrue ">=" (atomMatchesPV ge pv680)
  assertTrue "<= eq" (atomMatchesPV le pv661)
  assertTrue "<= not newer" (not (atomMatchesPV le pv680))
  assertTrue ">" (atomMatchesPV gt pv680)
  assertTrue "<" (atomMatchesPV lt pv661)
  assertTrue "=" (atomMatchesPV eq pv661)
  assertTrue "= not other" (not (atomMatchesPV eq pv680))
  assertTrue "~ same pv" (atomMatchesPV approx pv661)
  assertTrue "~ ignores rev" (atomMatchesPV approx (parseEbuildVersion "6.6.1-r1"))

failClosed :: PackageKey -> Text -> IO Text
failClosed consumer body = do
  err <- assertLeft "expected Left" (parseConsumerNeeds overlayKeys consumer body)
  assertTrue "names consumer" (packageKeyText consumer `T.isInfixOf` err)
  assertTrue "not empty-success" (not (T.null err))
  pure err

testUnparseableFailClosed :: IO ()
testUnparseableFailClosed = do
  err <- failClosed hkKey "RDEPEND=\"unterminated\n"
  assertTrue "unparseable reason" ("could not parse" `T.isInfixOf` err)

testBlockerFailClosed :: IO ()
testBlockerFailClosed = do
  err <- failClosed hkKey "RDEPEND=\"!dev-util/usage\"\n"
  assertTrue "blocker" ("blocker" `T.isInfixOf` err)
  assertTrue "names usage" ("dev-util/usage" `T.isInfixOf` err)

testNonZeroSlotFailClosed :: IO ()
testNonZeroSlotFailClosed = do
  err <- failClosed hkKey "RDEPEND=\"dev-util/usage:1\"\n"
  assertTrue "slot" ("slot" `T.isInfixOf` err)

testUnknownOpFailClosed :: IO ()
testUnknownOpFailClosed = do
  err <- failClosed hkKey "RDEPEND=\"*dev-util/usage\"\n"
  assertTrue "unknown operator" ("unknown version operator" `T.isInfixOf` err)

pvsUsage :: [EbuildVersion] -> PackageKey -> [ProviderVer]
pvsUsage usagePvs k
  | k == usageKey = asSlotZero usagePvs
  | otherwise = []

testKeepExactPin :: IO ()
testKeepExactPin = do
  let unique = [parseEbuildVersion "6.8.0"]
      disk = [parseEbuildVersion "6.6.1", parseEbuildVersion "6.8.0"]
      pin =
        NeedAtom
          OverlayAtom
            { oaKey = usageKey,
              oaOp = OpEq,
              oaVersion = Just (parseEbuildVersion "6.6.1")
            }
      keep = keepProviderPVs usageKey unique (asSlotZero disk) (pvsUsage unique) [pin]
      extras = extrasBeyondKeep disk keep
  assertTrue "keeps 6.6.1" (parseEbuildVersion "6.6.1" `elem` keep)
  assertTrue "keeps planned" (parseEbuildVersion "6.8.0" `elem` keep)
  assertEq "no extras to delete" [] extras

testKeepDropsUnversionedExtra :: IO ()
testKeepDropsUnversionedExtra = do
  let unique = [parseEbuildVersion "6.8.0"]
      disk = [parseEbuildVersion "6.6.1", parseEbuildVersion "6.8.0"]
      unv = NeedAtom OverlayAtom {oaKey = usageKey, oaOp = OpUnversioned, oaVersion = Nothing}
      keep = keepProviderPVs usageKey unique (asSlotZero disk) (pvsUsage unique) [unv]
      extras = extrasBeyondKeep disk keep
  assertEq "only planned" unique keep
  assertEq "drop 6.6.1" [parseEbuildVersion "6.6.1"] extras

testJointPins :: IO ()
testJointPins = do
  let version = parseEbuildVersion
      versions = map version ["1", "2", "3", "4"]
      atom key pv = OverlayAtom key OpEq (Just (version pv))
      needs = [NeedAtom (atom usageKey "1"), NeedAtom (atom usageKey "2"), NeedOr [atom usageKey "3", atom hkKey "1"]]
      other key
        | key == hkKey = asSlotZero [version "1"]
        | otherwise = []
      retained = keepProviderPVs usageKey [version "4"] (asSlotZero versions) other needs
  assertEq "both exact pins retained and alternate provider used" (map version ["1", "2", "4"]) retained

testKeepDoesNotInvent :: IO ()
testKeepDoesNotInvent = do
  let unique = [parseEbuildVersion "6.8.0"]
      disk = [parseEbuildVersion "6.8.0"]
      pin =
        NeedAtom
          OverlayAtom
            { oaKey = usageKey,
              oaOp = OpEq,
              oaVersion = Just (parseEbuildVersion "6.6.1")
            }
      keep = keepProviderPVs usageKey unique (asSlotZero disk) (pvsUsage unique) [pin]
  assertEq "does not invent 6.6.1" disk keep
  assertTrue "6.6.1 absent" (parseEbuildVersion "6.6.1" `notElem` keep)

testKeepSharedVariable :: IO ()
testKeepSharedVariable = do
  needs <- needsOf hkKey "COMMON_DEPEND=\"=dev-util/usage-6.6.1\"\nRDEPEND=\"${COMMON_DEPEND}\"\n"
  let unique = [parseEbuildVersion "6.8.0"]
      disk = [parseEbuildVersion "6.6.1", parseEbuildVersion "6.8.0"]
  assertEq "nothing is pruned" disk (keepProviderPVs usageKey unique (asSlotZero disk) (pvsUsage unique) needs)

testRenameAway :: IO ()
testRenameAway = do
  let bunDisk = [parseEbuildVersion "1.3.14"]
      old = parseEbuildVersion "1.3.14"
      new = parseEbuildVersion "1.4.0"
      ge =
        NeedAtom
          OverlayAtom
            { oaKey = bunBinKey,
              oaOp = OpGe,
              oaVersion = Just (parseEbuildVersion "1.3.6")
            }
      unv = NeedAtom OverlayAtom {oaKey = bunBinKey, oaOp = OpUnversioned, oaVersion = Nothing}
      pin =
        NeedAtom
          OverlayAtom
            { oaKey = usageKey,
              oaOp = OpEq,
              oaVersion = Just (parseEbuildVersion "6.6.1")
            }
      none _ = []
  assertEq
    ">= still satisfied by New"
    Nothing
    (renameAwayUnsatisfied bunBinKey (asSlotZero bunDisk) old new none [ge])
  assertEq
    "unversioned still satisfied by New"
    Nothing
    (renameAwayUnsatisfied bunBinKey (asSlotZero bunDisk) old new none [unv])
  let usageDisk = [parseEbuildVersion "6.6.1"]
      usageNew = parseEbuildVersion "6.8.0"
  case renameAwayUnsatisfied usageKey (asSlotZero usageDisk) (parseEbuildVersion "6.6.1") usageNew none [pin] of
    Just atom -> assertEq "exact pin" OpEq (oaOp atom)
    Nothing -> assertEq "expected pin fail" True False

testBunBinSlotSatisfy :: IO ()
testBunBinSlotSatisfy = do
  let floorAtom =
        OverlayAtom
          { oaKey = bunBinKey,
            oaOp = OpGe,
            oaVersion = Just (parseEbuildVersion "1.3.6")
          }
      pinAtom =
        OverlayAtom
          { oaKey = bunBinKey,
            oaOp = OpEq,
            oaVersion = Just (parseEbuildVersion "1.3.14")
          }
      latest = ProviderVer (parseEbuildVersion "1.4.2") (Right True)
      pin = ProviderVer (parseEbuildVersion "1.3.14") (Right False)
      pvsBoth k
        | k == bunBinKey = [latest, pin]
        | otherwise = []
      pvsPinOnly k
        | k == bunBinKey = [pin]
        | otherwise = []
  assertTrue
    "latest SLOT=0 satisfies :0 floor"
    (pvsSatisfyNeed pvsBoth (NeedAtom floorAtom))
  assertTrue
    "pin alone does not satisfy :0 floor"
    (not (pvsSatisfyNeed pvsPinOnly (NeedAtom floorAtom)))
  assertTrue
    "exact pin matches pin-slot PV"
    (pvsSatisfyNeed pvsPinOnly (NeedAtom pinAtom))
  let tildePin =
        OverlayAtom
          { oaKey = bunBinKey,
            oaOp = OpApprox,
            oaVersion = Just (parseEbuildVersion "1.3.14")
          }
  assertTrue
    "tilde pin matches pin-slot PV"
    (pvsSatisfyNeed pvsPinOnly (NeedAtom tildePin))
  err <- failClosed ralphKey "BDEPEND=\">=dev-lang/bun-bin-1.3.6:1.3.14\"\n"
  assertTrue "consumer pin slot hard-fails" ("slot" `T.isInfixOf` err)

testWaitCycle :: IO ()
testWaitCycle = do
  let waiting = Map.singleton hkKey usageKey
  case waitCycleWithEdge waiting usageKey hkKey of
    Just cyc -> do
      assertTrue "names hk" (packageKeyText hkKey `T.isInfixOf` prettyWaitCycle cyc)
      assertTrue "names usage" (packageKeyText usageKey `T.isInfixOf` prettyWaitCycle cyc)
      assertTrue "cycle wording" ("cycle" `T.isInfixOf` prettyWaitCycle cyc)
    Nothing -> assertEq "expected cycle" True False
  assertEq
    "no cycle on first edge"
    Nothing
    (waitCycleWithEdge Map.empty hkKey usageKey)

testBunRevision :: IO ()
testBunRevision = do
  let version = parseEbuildVersion
      atom op text = OverlayAtom bunBinKey op (Just (version text))
  assertTrue "unrevisioned exact pin rejects r1" (not (atomMatchesPV (atom OpEq "1.4.2") (version "1.4.2-r1")))
  assertTrue "tilde pin accepts r1" (atomMatchesPV (atom OpApprox "1.4.2") (version "1.4.2-r1"))
  assertTrue "omitted and r0 compare equal" (atomMatchesPV (atom OpEq "1.4.2") (version "1.4.2-r0"))

testCommittedClosure :: IO ()
testCommittedClosure = withSystemTempDirectory "atom-candidate-" $ \root -> do
  let run = productionCommandRunner
      git args = callProcess "git" (["-C", root] <> args)
      write path contents = do
        createDirectoryIfMissing True (takeDirectory (root </> path))
        writeFile (root </> path) contents
      consumer = "dev-util/hk/hk-1.ebuild"
      provider = "dev-util/usage/usage-1.ebuild"
      repair = "dev-util/usage/usage-2.ebuild"
      bun = "dev-lang/bun-bin/bun-bin-1.4.2.ebuild"
      pin = "dev-util/opencode/opencode-1.ebuild"
      body = "RDEPEND=\"=dev-util/usage-2\"\n"
      base = assertRight "HEAD" =<< gitRevParseHead run root
      capture paths = do
        parent <- base
        assertRight "candidate" =<< captureOverlayCandidate run root parent paths
      validate paths = validateCandidateClosure run root =<< capture paths
      commit msg = git ["add", "."] >> git ["commit", "-qm", msg]
  git ["init", "-q"]
  git ["config", "user.name", "Test"]
  git ["config", "user.email", "test@example.com"]
  git ["config", "commit.gpgsign", "false"]
  write provider "EAPI=8\n"
  write consumer body
  write "dev-util/usage/usage-9999.ebuild" "EAPI=8\n"
  write "dev-util/hk/hk-9999.ebuild" "RDEPEND=\"=dev-util/usage-100\"\n"
  write bun "SLOT=\"0\"\n"
  write pin "BDEPEND=\"=dev-lang/bun-bin-1.4.2\"\n"
  commit "broken HEAD"
  err <- assertLeft "inherited violation" =<< validate []
  assertTrue "diagnostic names consumer and HEAD" (all (`T.isInfixOf` err) [T.pack consumer, "=dev-util/usage-2", "already present in HEAD"])
  write repair "EAPI=8\n"
  assertRight "new provider repairs inherited failure" =<< validate [repair]
  commit "repair"
  write consumer "RDEPEND=\"dev-util/usage\"\n"
  keep <- assertRight "committed prune keep" =<< committedKeepPVs run root usageKey [parseEbuildVersion "1"]
  assertTrue "local edit does not release committed pin" (parseEbuildVersion "2" `elem` keep)
  mode <- assertRight "bun-bin plan" =<< committedRenamePlan run root bunBinKey (parseEbuildVersion "1.4.2") (parseEbuildVersion "1.4.2-r1") "SLOT=\"0\""
  assertEq "same-PV revision replacement keeps committed bun pin" GitMvAddKeepPin mode
  let revision = "dev-lang/bun-bin/bun-bin-1.4.2-r1.ebuild"
  removeFile (root </> bun)
  write revision "SLOT=\"0\"\n"
  exact <- assertLeft "exact pin rejects concrete candidate revision" =<< validate [bun, revision]
  assertTrue "exact revision diagnostic names the pin" ("=dev-lang/bun-bin-1.4.2" `T.isInfixOf` exact)
  write pin "BDEPEND=\"~dev-lang/bun-bin-1.4.2\"\n"
  assertRight "tilde pin allows the same replacement" =<< validate [bun, revision, pin]
  write pin "BDEPEND=\"unterminated\n"
  malformed <- assertLeft "candidate parse fails closed" =<< validate [pin]
  assertTrue "invalid dependency text names its ebuild" (T.pack pin `T.isInfixOf` malformed)
  -- An unreadable slot matters only for a floor on that package.
  let slotless = "dev-lang/bun-bin/bun-bin-1.4.3.ebuild"
  write slotless "SLOT=\"0\"${EXTRA}\n"
  write pin "BDEPEND=\"~dev-lang/bun-bin-1.4.2\"\n"
  assertRight "a pin does not look at the slot" =<< validate [bun, revision, pin, slotless]
  write pin "BDEPEND=\">=dev-lang/bun-bin-1.4.2\"\n"
  slotFailure <- assertLeft "a floor does" =<< validate [bun, revision, pin, slotless]
  assertTrue (T.unpack slotFailure) ((T.pack slotless <> ": could not read or parse ebuild: 1: cannot read SLOT") `T.isInfixOf` slotFailure)
  removeFile (root </> slotless)
  removeFile (root </> pin)
  createFileLink "missing-target" (root </> pin)
  unreadable <- assertLeft "candidate requires a readable ebuild" =<< validate [pin]
  assertTrue "unreadable candidate names its ebuild" (T.pack pin `T.isInfixOf` unreadable)
  let newProvider = "dev-util/optional/optional-1.ebuild"
  write consumer "RDEPEND=\"=dev-util/optional-2\"\n"
  write newProvider "EAPI=8\n"
  assertRight "the atom is external before the first provider is added" =<< validate [consumer]
  added <- assertLeft "the first provider makes the atom internal" =<< validate [consumer, newProvider]
  assertTrue "new provider's incompatible atom is reported" ("=dev-util/optional-2" `T.isInfixOf` added)
  removeFile (root </> provider)
  removeFile (root </> repair)
  rejected <- assertLeft "live provider cannot replace the last non-live provider" =<< validate [provider, repair]
  assertTrue "removed package named as introduced violation" (all (`T.isInfixOf` rejected) [T.pack consumer, "introduced by candidate"])
  rejectedLast <- assertLeft "last provider deletion remains internal" =<< validate [provider, repair, "dev-util/usage/usage-9999.ebuild"]
  assertTrue "deleted package stays internal" ("=dev-util/usage-2" `T.isInfixOf` rejectedLast)

-- | A committed overlay of the given ebuild bodies, and the observable set of
-- @unit@ read from its tree.
observableFrom :: [(FilePath, String)] -> PackageKey -> IO ObservableSet
observableFrom files unit = withSystemTempDirectory "atom-observable-" $ \root -> do
  let run = productionCommandRunner
      git args = callProcess "git" (["-C", root] <> args)
  git ["init", "-q"]
  git ["config", "user.name", "Test"]
  git ["config", "user.email", "test@example.com"]
  git ["config", "commit.gpgsign", "false"]
  mapM_
    ( \(path, contents) -> do
        createDirectoryIfMissing True (takeDirectory (root </> path))
        writeFile (root </> path) contents
    )
    files
  git ["add", "."]
  git ["commit", "-qm", "overlay"]
  parent <- assertRight "HEAD" =<< gitRevParseHead run root
  candidate <- assertRight "candidate" =<< captureOverlayCandidate run root parent []
  observableSet run root (ocTree candidate) unit

packages :: [PackageKey] -> ObservableSet
packages = ObservePackages . Set.fromList

testObservableProviders :: IO ()
testObservableProviders = do
  direct <-
    observableFrom
      [ ("dev-util/hk/hk-1.ebuild", "RDEPEND=\"dev-util/usage\"\n"),
        ("dev-util/usage/usage-1.ebuild", "EAPI=8\n"),
        ("dev-util/other/other-1.ebuild", "RDEPEND=\"dev-util/hk\"\n")
      ]
      hkKey
  assertEq "a direct provider is observable and an unselected consumer is not" (packages [hkKey, usageKey]) direct
  let deep = mkPackageKey "dev-libs" "deep"
  transitive <-
    observableFrom
      [ ("dev-util/hk/hk-1.ebuild", "RDEPEND=\"dev-util/usage\"\n"),
        ("dev-util/usage/usage-1.ebuild", "BDEPEND=\"dev-libs/deep\"\n"),
        ("dev-libs/deep/deep-1.ebuild", "EAPI=8\n"),
        ("dev-libs/unrelated/unrelated-1.ebuild", "EAPI=8\n")
      ]
      hkKey
  assertEq "a transitive provider is observable" (packages [hkKey, usageKey, deep]) transitive

testObservableGentooOnly :: IO ()
testObservableGentooOnly = do
  observed <-
    observableFrom
      [ ("dev-util/hk/hk-1.ebuild", "RDEPEND=\"dev-libs/openssl:= || ( app-misc/foo app-misc/bar )\"\n"),
        ("dev-util/usage/usage-1.ebuild", "EAPI=8\n")
      ]
      hkKey
  assertEq "only the unit's own package" (packages [hkKey]) observed

testObservableUnreadable :: IO ()
testObservableUnreadable = do
  unparseable <-
    observableFrom
      [ ("dev-util/hk/hk-1.ebuild", "RDEPEND=\"dev-util/usage\"\n"),
        ("dev-util/usage/usage-1.ebuild", "BDEPEND=\"unterminated\n")
      ]
      hkKey
  assertEq "an unparseable provider ebuild" ObserveAll unparseable
  withSystemTempDirectory "atom-observable-empty-" $ \root -> do
    -- Not a repository: the tree cannot be read.
    observed <- observableSet productionCommandRunner root "0000000000000000000000000000000000000000" hkKey
    assertEq "an unreadable tree" ObserveAll observed

testObservableRetainedPvs :: IO ()
testObservableRetainedPvs = do
  let old = mkPackageKey "dev-libs" "old"
      new = mkPackageKey "dev-libs" "new"
  observed <-
    observableFrom
      [ ("dev-util/hk/hk-1.ebuild", "RDEPEND=\"dev-libs/old\"\n"),
        ("dev-util/hk/hk-2.ebuild", "RDEPEND=\"dev-libs/new\"\n"),
        ("dev-util/hk/hk-9999.ebuild", "RDEPEND=\"dev-libs/live\"\n"),
        ("dev-libs/old/old-1.ebuild", "EAPI=8\n"),
        ("dev-libs/new/new-1.ebuild", "EAPI=8\n"),
        ("dev-libs/live/live-1.ebuild", "EAPI=8\n")
      ]
      hkKey
  assertEq "both retained PVs contribute and the live ebuild does not" (packages [hkKey, old, new]) observed
  assertTrue "the live provider stays unobserved" (not (observablePath observed "dev-libs/live/live-1.ebuild"))
  assertTrue "the reached provider is observed" (observablePath observed "dev-libs/old/old-1.ebuild")

testObservablePaths :: IO ()
testObservablePaths = do
  let observed = packages [hkKey, usageKey]
      table =
        [ ("own ebuild", "dev-util/hk/hk-1.ebuild", True),
          ("own Manifest", "dev-util/hk/Manifest", True),
          ("own files directory", "dev-util/hk/files/fix.patch", True),
          ("resolved provider", "dev-util/usage/usage-2.ebuild", True),
          ("unrelated package", "dev-util/other/other-1.ebuild", False),
          ("unrelated package files", "dev-util/other/files/fix.patch", False),
          ("own md5-cache entry", "metadata/md5-cache/dev-util/hk-1", True),
          ("provider md5-cache entry", "metadata/md5-cache/dev-util/usage-2-r1", True),
          ("unrelated md5-cache entry", "metadata/md5-cache/dev-util/other-1", False),
          ("an eclass", "eclass/foo.eclass", True),
          ("profiles", "profiles/package.mask/overlay", True),
          ("profiles three levels deep", "profiles/updates/1Q-2026", True),
          ("licenses", "licenses/Proprietary", True),
          ("layout.conf", "metadata/layout.conf", True),
          ("metadata outside the cache", "metadata/news/2026-01-01-x/x.txt", True),
          ("scripts", "scripts/tool/run", True),
          ("a root file", "README.md", True),
          ("a hidden directory", ".github/workflows/ci.yml", True),
          ("a category file", "dev-util/README", True),
          ("a malformed md5-cache entry", "metadata/md5-cache/dev-util/not-a-version", True),
          ("an md5-cache path with a missing category", "metadata/md5-cache/hk-1", True),
          ("an empty path", "", True)
        ]
  mapM_ (\(label, path, expected) -> assertEq label expected (observablePath observed path)) table
  assertTrue "every path is observable when the tree was unreadable" (all (\(_, path, _) -> observablePath ObserveAll path) table)
  assertEq "the first observable change is reported" (Just "dev-util/usage/usage-2.ebuild") (firstObservableChange observed ["dev-util/other/other-1.ebuild", "dev-util/usage/usage-2.ebuild", "eclass/x.eclass"])
  assertEq "no observable change" Nothing (firstObservableChange observed ["dev-util/other/other-1.ebuild"])
