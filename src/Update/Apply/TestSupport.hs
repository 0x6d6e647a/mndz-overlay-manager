{-# LANGUAGE OverloadedStrings #-}

-- | Test-only Apply helpers.
--
-- Not part of the product CLI surface. The executable should depend on
-- 'Update.Apply' only. Unit tests may import this module for per-package
-- apply steps, materialize budgets, and related re-exports.
module Update.Apply.TestSupport
  ( applyDepsAndAssetsFromPlan,
    applyPackagePhase1,
    renderPVNoRev,
    contentFixNeeded,
    goPublishAndOverlay,
    markSuccessLinesReused,
    signedOverlayCommit,
    materializePlan,
    orderNeedPlannedUnits,
    overlayAfterAssets,
    WriteSource (..),
    UnitTail (..),
    reusedTail,
    mkHold,
    fullPathMaterializeSteps,
    reusePathMaterializeSteps,
    materializeStepTotalUpper,
    reviseMaterializeStepTotal,
    parseConsumerNeeds,
    ObservableSet (..),
    observableSet,
    observablePath,
    firstObservableChange,
    prettyOverlayAtom,
    harvestVsLaneCeiling,
    atomMatchesPV,
    keepProviderPVs,
    extrasBeyondKeep,
    validateCandidateClosure,
    committedKeepPVs,
    committedRenamePlan,
    renameAwayUnsatisfied,
    waitCycleWithEdge,
    prettyWaitCycle,
    OverlayAtom (..),
    VersionOp (..),
    DepNeed (..),
    ProviderVer (..),
    asSlotZero,
    pvsSatisfyNeed,
    GitMvRenamePlan (..),
    AtomClosureTerminal (..),
    awaitAtomProvider,
    mkAtomClosureSession,
    recordAtomClosureTerminal,
    wireAtomClosureDiskWait,
    PortageVersion,
    parsePortageVersion,
    AtomParts (..),
    atomParts,
    CacheEntry (..),
    parseCacheEntry,
    readCacheEntry,
    PackageVersion (..),
    parsePackageVersion,
    newPackageVersions,
    versionsOf,
    satisfiesAtom,
    Architectures (..),
    FlagRule (..),
    architecturesOf,
    neededPackages,
    withoutDownload,
    EbuildArchitectures (..),
    ebuildArchitectures,
    setEbuildArchitectures,
    describeChanges,
  )
where

import Overlay.PortageVersion (PortageVersion, parsePortageVersion)
import Overlay.Version (renderPVNoRev)
import Update.Apply (applyPackagePhase1)
import Update.Apply.Commit (signedOverlayCommit)
import Update.Apply.Materialize
  ( applyDepsAndAssetsFromPlan,
    contentFixNeeded,
    fullPathMaterializeSteps,
    goPublishAndOverlay,
    harvestVsLaneCeiling,
    markSuccessLinesReused,
    materializePlan,
    materializeStepTotalUpper,
    orderNeedPlannedUnits,
    reusePathMaterializeSteps,
    reviseMaterializeStepTotal,
  )
import Update.Apply.OverlayWrite (WriteSource (..), overlayAfterAssets)
import Update.Apply.Publish (UnitTail (..), mkHold, noPublish)
import Update.Architectures (Architectures (..), EbuildArchitectures (..), FlagRule (..), describeChanges, ebuildArchitectures, setEbuildArchitectures)
import Update.Architectures.Rule (architecturesOf, neededPackages, withoutDownload)
import Update.AtomClosure
  ( AtomClosureTerminal (..),
    DepNeed (..),
    GitMvRenamePlan (..),
    ObservableSet (..),
    OverlayAtom (..),
    ProviderVer (..),
    VersionOp (..),
    asSlotZero,
    atomMatchesPV,
    awaitAtomProvider,
    committedKeepPVs,
    committedRenamePlan,
    extrasBeyondKeep,
    firstObservableChange,
    keepProviderPVs,
    mkAtomClosureSession,
    observablePath,
    observableSet,
    parseConsumerNeeds,
    prettyOverlayAtom,
    prettyWaitCycle,
    pvsSatisfyNeed,
    recordAtomClosureTerminal,
    renameAwayUnsatisfied,
    validateCandidateClosure,
    waitCycleWithEdge,
    wireAtomClosureDiskWait,
  )
import Update.CacheEntry
  ( CacheEntry (..),
    PackageVersion (..),
    newPackageVersions,
    parseCacheEntry,
    parsePackageVersion,
    readCacheEntry,
    satisfiesAtom,
    versionsOf,
  )
import Update.DependText (AtomParts (..), atomParts)

-- | A reuse-path tail: assets already published, nothing to publish after
-- the gate.
reusedTail :: UnitTail
reusedTail = (noPublish "DepsAndAssets Go" (Just "reuse")) {utPublishedBefore = True}
