{-# LANGUAGE OverloadedStrings #-}

module Test.Targets (tests) where

import Data.List (sort)
import Overlay.Version
  ( parseEbuildVersion,
  )
import System.Exit (exitFailure)
import System.IO (hPutStrLn, stderr)
import Test.Assert (assertEq, assertLeft, assertRight, assertTrue)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (testCase)
import Update.Check (PackageEntry (..))
import Update.Targets
  ( PackageSelection (..),
    TargetError (..),
    emptySelectionError,
    exclusionWarning,
    resolveTargetToken,
    resolveTargets,
    selectExcluding,
  )
import Update.Types
  ( PackageKey (..),
    packageKeyText,
  )

tests :: TestTree
tests =
  testGroup
    "Targets"
    [ testCase "Target Resolution" testTargetResolution,
      testCase "ExcludeSelection" testExcludeSelection
    ]

------------------------------------------------------------------------
-- Targets / preflight / apply helpers
------------------------------------------------------------------------

sampleEntries :: [PackageEntry]
sampleEntries =
  [ PackageEntry
      { peKey = PackageKey "dev-lang/deno-bin",
        pePN = "deno-bin",
        peLocal = parseEbuildVersion "2.9.2",
        pePath = "/overlay/dev-lang/deno-bin/deno-bin-2.9.2.ebuild"
      },
    PackageEntry
      { peKey = PackageKey "dev-util/grok-build-bin",
        pePN = "grok-build-bin",
        peLocal = parseEbuildVersion "1.0",
        pePath = "/overlay/dev-util/grok-build-bin/grok-build-bin-1.0.ebuild"
      },
    PackageEntry
      { peKey = PackageKey "bar/foo",
        pePN = "foo",
        peLocal = parseEbuildVersion "1.0",
        pePath = "/overlay/bar/foo/foo-1.0.ebuild"
      },
    PackageEntry
      { peKey = PackageKey "baz/foo",
        pePN = "foo",
        peLocal = parseEbuildVersion "1.0",
        pePath = "/overlay/baz/foo/foo-1.0.ebuild"
      }
  ]

testTargetResolution :: IO ()
testTargetResolution = do
  -- category/package exact key
  assertEq
    "full key"
    (Right (PackageKey "dev-lang/deno-bin"))
    (resolveTargetToken sampleEntries "dev-lang/deno-bin")
  -- bare package name (unambiguous)
  assertEq
    "bare unique"
    (Right (PackageKey "dev-util/grok-build-bin"))
    (resolveTargetToken sampleEntries "grok-build-bin")
  -- ambiguous bare name hard-fails
  case resolveTargetToken sampleEntries "foo" of
    Left (AmbiguousPackage "foo" keys) ->
      assertEq
        "ambiguous keys"
        (sort (map packageKeyText keys))
        ["bar/foo", "baz/foo"]
    other -> do
      hPutStrLn stderr $ "expected ambiguous foo, got " <> show other
      exitFailure
  -- zero tokens = full inventory (outdated/update/gencache)
  case resolveTargets sampleEntries [] of
    Right keys -> do
      assertEq "all keys count" 4 (length keys)
      assertEq
        "all keys set"
        (sort (map packageKeyText keys))
        ["bar/foo", "baz/foo", "dev-lang/deno-bin", "dev-util/grok-build-bin"]
    Left e -> do
      hPutStrLn stderr $ "all targets: " <> show e
      exitFailure
  -- cat/pn and bare pn together; selected set only those keys
  case resolveTargets sampleEntries ["dev-lang/deno-bin", "grok-build-bin"] of
    Right keys -> do
      assertEq
        "selected keys"
        (sort (map packageKeyText keys))
        ["dev-lang/deno-bin", "dev-util/grok-build-bin"]
      let selected = [e | e <- sampleEntries, peKey e `elem` keys]
      assertEq "filtered entry count" 2 (length selected)
      assertTrue
        "unselected packages excluded"
        (all (\e -> pePN e /= "foo") selected)
    Left e -> do
      hPutStrLn stderr $ "selected targets: " <> show e
      exitFailure
  -- unknown package hard-fails (alone or with valid tokens)
  case resolveTargets sampleEntries ["missing/pkg"] of
    Left errs ->
      assertTrue "unknown alone" (any isUnknown errs)
    Right _ -> do
      hPutStrLn stderr "expected unknown missing/pkg"
      exitFailure
  case resolveTargets sampleEntries ["deno-bin", "nope"] of
    Left errs ->
      assertTrue "has unknown" (any isUnknown errs)
    Right _ -> do
      hPutStrLn stderr "expected unknown error"
      exitFailure
  -- ambiguous bare name in multi-token resolve hard-fails
  case resolveTargets sampleEntries ["foo"] of
    Left errs ->
      assertTrue "has ambiguous" (any isAmbiguous errs)
    Right _ -> do
      hPutStrLn stderr "expected ambiguous foo"
      exitFailure
  where
    isUnknown (UnknownPackage _) = True
    isUnknown _ = False
    isAmbiguous (AmbiguousPackage _ _) = True
    isAmbiguous _ = False

testExcludeSelection :: IO ()
testExcludeSelection = do
  let key = PackageKey
  -- Untargeted subtraction keeps inventory order, and duplicate exclude
  -- tokens collapse. Removed keys are inventory order, not token order.
  untargeted <-
    assertRight "untargeted" $
      selectExcluding
        sampleEntries
        []
        ["baz/foo", "dev-lang/deno-bin", "baz/foo"]
  assertEq
    "untargeted selected"
    [key "dev-util/grok-build-bin", key "bar/foo"]
    (selectedKeys untargeted)
  assertEq
    "untargeted removed"
    [key "dev-lang/deno-bin", key "baz/foo"]
    (removedKeys untargeted)
  assertEq
    "multi-key warning"
    (Just "excluding 2 packages: dev-lang/deno-bin, baz/foo")
    (exclusionWarning (removedKeys untargeted))
  -- One dropped key leaves the packages before and after it in place.
  oneDrop <-
    assertRight "one drop" $
      selectExcluding sampleEntries [] ["grok-build-bin"]
  assertEq
    "one drop selected"
    [ key "dev-lang/deno-bin",
      key "bar/foo",
      key "baz/foo"
    ]
    (selectedKeys oneDrop)
  assertEq
    "one-key warning"
    (Just "excluding dev-util/grok-build-bin")
    (exclusionWarning (removedKeys oneDrop))
  -- Explicit positional order survives deletion of one key.
  positional <-
    assertRight "positional" $
      selectExcluding
        sampleEntries
        ["baz/foo", "dev-util/grok-build-bin", "dev-lang/deno-bin"]
        ["dev-util/grok-build-bin"]
  assertEq
    "explicit order kept"
    [key "baz/foo", key "dev-lang/deno-bin"]
    (selectedKeys positional)
  assertEq
    "positional removed"
    [key "dev-util/grok-build-bin"]
    (removedKeys positional)
  -- Duplicate positional tokens collapse, and a repeated exclude key is one key.
  collapsed <-
    assertRight "duplicates" $
      selectExcluding
        sampleEntries
        [ "deno-bin",
          "dev-lang/deno-bin",
          "bar/foo",
          "bar/foo",
          "grok-build-bin",
          "dev-util/grok-build-bin"
        ]
        ["grok-build-bin", "dev-util/grok-build-bin"]
  assertEq
    "duplicate positionals collapsed"
    [key "dev-lang/deno-bin", key "bar/foo"]
    (selectedKeys collapsed)
  assertEq
    "duplicate exclude collapsed"
    [key "dev-util/grok-build-bin"]
    (removedKeys collapsed)
  -- Unknown and ambiguous tokens from both sides are reported together.
  errs <-
    assertLeft "bad tokens" $
      selectExcluding
        sampleEntries
        ["missing/pkg", "foo"]
        ["not-there"]
  assertEq
    "unknown and ambiguous with bad positionals"
    [ UnknownPackage "missing/pkg",
      AmbiguousPackage "foo" [key "bar/foo", key "baz/foo"],
      UnknownPackage "not-there"
    ]
    errs
  let commaList = "bar/foo,baz/foo"
  commaErrors <- assertLeft "comma-separated exclusion" $ selectExcluding sampleEntries [] [commaList]
  assertEq "comma-separated exclusion is one unknown package" [UnknownPackage commaList] commaErrors
  -- A PV token is not a package key.
  pvErrs <-
    assertLeft "pv token" $
      selectExcluding sampleEntries [] ["deno-bin-2.9.2"]
  assertEq
    "pv rejected"
    [UnknownPackage "deno-bin-2.9.2"]
    pvErrs
  -- A resolved exclude outside the base is not a removed key and is not named.
  outside <-
    assertRight "outside base" $
      selectExcluding
        sampleEntries
        ["dev-lang/deno-bin", "bar/foo"]
        ["baz/foo", "dev-lang/deno-bin"]
  assertEq
    "outside selected"
    [key "bar/foo"]
    (selectedKeys outside)
  assertEq
    "outside omitted from removed"
    [key "dev-lang/deno-bin"]
    (removedKeys outside)
  assertEq
    "warning omits key outside the base"
    (Just "excluding dev-lang/deno-bin")
    (exclusionWarning (removedKeys outside))
  assertEq "no removal has no warning" Nothing (exclusionWarning [])
  -- Empty selection names the removed keys in inventory order.
  emptied <-
    assertRight "emptied" $
      selectExcluding
        sampleEntries
        ["baz/foo", "bar/foo"]
        ["baz/foo", "bar/foo"]
  assertEq "emptied selected" [] (selectedKeys emptied)
  assertEq
    "emptied removed order"
    [key "bar/foo", key "baz/foo"]
    (removedKeys emptied)
  assertEq
    "empty-selection error"
    "exclusions removed every selected package: bar/foo, baz/foo"
    (emptySelectionError (removedKeys emptied))
  oneEmpty <-
    assertRight "one empty" $
      selectExcluding
        sampleEntries
        ["dev-util/grok-build-bin"]
        ["grok-build-bin"]
  assertEq
    "one-key empty-selection error"
    "exclusions removed every selected package: dev-util/grok-build-bin"
    (emptySelectionError (removedKeys oneEmpty))
  assertTrue
    "empty-selection error is not the warning"
    ( emptySelectionError (removedKeys oneEmpty)
        /= "excluding dev-util/grok-build-bin"
    )
