{-# LANGUAGE OverloadedStrings #-}

module Test.Targets (tests) where

import Data.List (sort)
import Data.Text qualified as T
import Overlay.Discovery (UnreadablePackage (..), packageNames)
import Overlay.Types (Ebuild (..))
import System.Exit (exitFailure)
import System.IO (hPutStrLn, stderr)
import Test.Assert (assertEq, assertLeft, assertRight, assertTrue)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (testCase)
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
      testCase "a package whose directory cannot be read is a target" testUnreadableTarget,
      testCase "ExcludeSelection" testExcludeSelection
    ]

------------------------------------------------------------------------
-- Targets / preflight / apply helpers
------------------------------------------------------------------------

inventory :: [PackageKey]
inventory = map PackageKey ["dev-lang/deno-bin", "dev-util/grok-build-bin", "bar/foo", "baz/foo"]

testUnreadableTarget :: IO ()
testUnreadableTarget = do
  let ebuild pn = Ebuild "dev-util" pn "1.0" ("/ov/dev-util/" <> T.unpack pn)
      opencode = PackageKey "dev-util/opencode"
      hk = PackageKey "dev-util/hk"
      keys unreadable = map PackageKey (packageNames (map ebuild ["hk", "hk"]) [UnreadablePackage cat pn "permission denied" | (cat, pn) <- unreadable])
      one = keys [("dev-util", "opencode")]
  assertEq "every package once" [hk, opencode] one
  assertEq "by its full name" (Right [opencode]) (resolveTargets one ["dev-util/opencode"])
  assertEq "by its bare name" (Right [opencode]) (resolveTargets one ["opencode"])
  assertEq "excluded" (Right (PackageSelection [hk] [opencode])) (selectExcluding one [] ["opencode"])
  assertEq
    "a bare name that a readable package has too"
    (Left [AmbiguousPackage "hk" [PackageKey "app-misc/hk", hk]])
    (resolveTargets (keys [("app-misc", "hk")]) ["hk"])

testTargetResolution :: IO ()
testTargetResolution = do
  -- category/package exact key
  assertEq
    "full key"
    (Right (PackageKey "dev-lang/deno-bin"))
    (resolveTargetToken inventory "dev-lang/deno-bin")
  -- bare package name (unambiguous)
  assertEq
    "bare unique"
    (Right (PackageKey "dev-util/grok-build-bin"))
    (resolveTargetToken inventory "grok-build-bin")
  -- ambiguous bare name hard-fails
  case resolveTargetToken inventory "foo" of
    Left (AmbiguousPackage "foo" keys) ->
      assertEq
        "ambiguous keys"
        (sort (map packageKeyText keys))
        ["bar/foo", "baz/foo"]
    other -> do
      hPutStrLn stderr $ "expected ambiguous foo, got " <> show other
      exitFailure
  -- zero tokens = full inventory (outdated/update/gencache)
  case resolveTargets inventory [] of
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
  case resolveTargets inventory ["dev-lang/deno-bin", "grok-build-bin"] of
    Right keys -> do
      assertEq
        "selected keys"
        (sort (map packageKeyText keys))
        ["dev-lang/deno-bin", "dev-util/grok-build-bin"]
    Left e -> do
      hPutStrLn stderr $ "selected targets: " <> show e
      exitFailure
  -- unknown package hard-fails (alone or with valid tokens)
  case resolveTargets inventory ["missing/pkg"] of
    Left errs ->
      assertTrue "unknown alone" (any isUnknown errs)
    Right _ -> do
      hPutStrLn stderr "expected unknown missing/pkg"
      exitFailure
  case resolveTargets inventory ["deno-bin", "nope"] of
    Left errs ->
      assertTrue "has unknown" (any isUnknown errs)
    Right _ -> do
      hPutStrLn stderr "expected unknown error"
      exitFailure
  -- ambiguous bare name in multi-token resolve hard-fails
  case resolveTargets inventory ["foo"] of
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
        inventory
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
      selectExcluding inventory [] ["grok-build-bin"]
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
        inventory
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
        inventory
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
        inventory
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
  commaErrors <- assertLeft "comma-separated exclusion" $ selectExcluding inventory [] [commaList]
  assertEq "comma-separated exclusion is one unknown package" [UnknownPackage commaList] commaErrors
  -- A PV token is not a package key.
  pvErrs <-
    assertLeft "pv token" $
      selectExcluding inventory [] ["deno-bin-2.9.2"]
  assertEq
    "pv rejected"
    [UnknownPackage "deno-bin-2.9.2"]
    pvErrs
  -- A resolved exclude outside the base is not a removed key and is not named.
  outside <-
    assertRight "outside base" $
      selectExcluding
        inventory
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
        inventory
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
        inventory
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
