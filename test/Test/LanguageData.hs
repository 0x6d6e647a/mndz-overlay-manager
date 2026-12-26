{-# LANGUAGE OverloadedStrings #-}

-- | Unit tests for Storytold craft app language data (craft-language-data).
module Test.LanguageData (tests) where

import CLI.Jobs (newPackSlot)
import Control.Monad (forM_)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.List (elemIndex, isPrefixOf, sort)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import System.Directory (createDirectoryIfMissing)
import System.FilePath (takeDirectory, (</>))
import System.IO.Temp (withSystemTempDirectory)
import System.Process (readProcess)
import Test.Assert (assertEq, assertLeft, assertRight, assertTrue)
import Test.Support (plentyOfSpace)
import Test.Tasty (TestTree, testGroup)
import Test.Tasty.HUnit (testCase)
import Update.Cargo.Crates
  ( CargoOps (..),
    CargoProgress (..),
    CargoResult (..),
    buildCargoCratesTarball,
    languageTags,
    mkCargoOps,
    readLanguageTags,
    reuseLanguageLocales,
  )
import Update.EbuildEdit (ensureCraftLanguageData, ensureStorytoldGitSourcesHook)
import Update.Process (productionCommandRunner)
import Update.Types (CargoSource (..), PackageKey (..))

tests :: TestTree
tests =
  testGroup
    "LanguageData"
    [ testCase "tarball carries the app's language data" testPackPinned,
      testCase "unpinned app has no language data" testPackUnpinned,
      testCase "invalid pin" (testPackFailure "main\n" checkoutFiles "main" "not a full commit"),
      testCase "failed fetch" testFetchFailure,
      testCase "no catalog for the app" (testPackFailure (pin <> "\n") (without "wordcraft.tsv") pin "wordcraft.tsv"),
      testCase "missing language-data" (testPackFailure (pin <> "\n") (without "language-data") pin "language-data/"),
      testCase "regional and script tags" testTags,
      testCase "Chinese catalogs" testChineseTags,
      testCase "unknown locale" testUnknownLocale,
      testCase "l10n.desc from the managed tree" testReadTags,
      testCase "locales from tarball members" testReuseLocales,
      testCase "first insertion of CRAFT_LANGS and the hook" testFirstInsertion,
      testCase "changed language list" testChangedList,
      testCase "removal of CRAFT_LANGS and the hook" testRemoval,
      testCase "hook without git packages" testNoGitPackages,
      testCase "other packages are unchanged" testOtherPackage,
      testCase "inherit without cargo is an error" testNoCargoInherit
    ]

pin :: Text
pin = "217f4130d7d3dbb21a160f23f6b0021918906cc0"

------------------------------------------------------------------------
-- Packing

checkoutFiles :: [(FilePath, Text)]
checkoutFiles =
  [ ("locales/de/common.tsv", "shared"),
    ("locales/de/wordcraft.tsv", "app"),
    ("locales/de/pdfcraft.tsv", "other app"),
    ("locales/pt-br/wordcraft.tsv", "app"),
    ("locales/fi/common.tsv", "shared only"),
    ("language-data/manifest.toml", "data"),
    ("language-data/en-us/spelling.dic", "words"),
    ("ATTRIBUTION.md", "credits"),
    ("LICENSE-MIT", "MIT"),
    ("LICENSE-APACHE", "Apache"),
    ("README.md", "readme"),
    ("tools/sync_app.py", "tool")
  ]

without :: Text -> [(FilePath, Text)]
without needle = [f | f <- checkoutFiles, not (needle `T.isInfixOf` T.pack (fst f))]

writeFiles :: FilePath -> [(FilePath, Text)] -> IO ()
writeFiles root files =
  forM_ files $ \(path, body) -> do
    createDirectoryIfMissing True (takeDirectory (root </> path))
    TIO.writeFile (root </> path) body

-- | Build a wordcraft crates tarball with the real pack step. Returns the
-- result, the tarball members and the fetched (URL, reference) pairs.
buildWordcraft :: Maybe Text -> Either Text [(FilePath, Text)] -> IO (Either Text CargoResult, [FilePath], [(Text, Text)])
buildWordcraft mPin i18n =
  withSystemTempDirectory "mndz-language-data-" $ \tmp -> do
    slot <- newPackSlot
    fetched <- newIORef []
    let work = tmp </> "unit" </> "work"
        out = tmp </> "unit" </> "out"
        clone url ref dest = do
          modifyIORef' fetched (<> [(url, ref)])
          if "craft-i18n" `T.isSuffixOf` url
            then traverse (writeFiles dest) i18n
            else do
              writeFiles dest $
                [ ("Cargo.lock", "version = 4\n"),
                  ("Cargo.toml", "[package]\nname = \"wordcraft\"\nrust-version = \"1.85.0\"\n")
                ]
                  <> [("craft-i18n.rev", body) | Just body <- [mPin]]
              pure (Right ())
        ops =
          ((mkCargoOps 1 1 slot productionCommandRunner) {coFreeBytes = plentyOfSpace})
            { coClone = clone,
              coPycargoebuild = \_ _ _ _ -> pure (Right ()),
              coCheckVendored = \_ _ -> pure (Right ())
            }
        progress =
          CargoProgress
            { cgpOnCloneStart = pure (),
              cgpOnCloneDone = pure (),
              cgpOnPycargoStart = pure (),
              cgpOnPycargoDone = pure (),
              cgpOnStageCrate = \_ -> pure (),
              cgpOnVendorStart = pure (),
              cgpOnPackStart = pure (),
              cgpOnPackDone = pure ()
            }
    result <-
      buildCargoCratesTarball
        ops
        progress
        "storytold"
        "wordcraft"
        "v"
        "0.20.2"
        Nothing
        Nothing
        CargoGitTag
        "EAPI=8\ninherit cargo\n"
        Nothing
        False
        (PackageKey "app-office/wordcraft")
        Nothing
        "wordcraft"
        work
        out
        "wordcraft-0.20.2-crates.tar.xz"
    members <- case result of
      Right built -> lines <$> readProcess "tar" ["-tJf", crTarballPath built] ""
      Left _ -> pure []
    requests <- readIORef fetched
    pure (result, members, requests)

testPackPinned :: IO ()
testPackPinned = do
  (result, members, requests) <- buildWordcraft (Just (pin <> "\n")) (Right checkoutFiles)
  built <- assertRight "build" result
  assertEq "catalog locales" ["de", "pt-br"] (crLocales built)
  assertEq
    "packed files"
    ( sort
        [ "cargo_home/craft-i18n/" <> path
        | path <-
            [ "locales/de/common.tsv",
              "locales/de/wordcraft.tsv",
              "locales/pt-br/wordcraft.tsv",
              "language-data/manifest.toml",
              "language-data/en-us/spelling.dic",
              "ATTRIBUTION.md",
              "LICENSE-MIT",
              "LICENSE-APACHE"
            ]
        ]
    )
    (sort [m | m <- members, "cargo_home/craft-i18n/" `isPrefixOf` m, last m /= '/'])
  assertEq "fetched the pinned commit" [("https://github.com/storytold/craft-i18n", pin)] (drop 1 requests)

testPackUnpinned :: IO ()
testPackUnpinned = do
  (result, members, requests) <- buildWordcraft Nothing (Left "must not be fetched")
  built <- assertRight "build" result
  assertEq "no locales" [] (crLocales built)
  assertTrue "no craft-i18n directory" (not (any ("cargo_home/craft-i18n" `isPrefixOf`) members))
  assertEq "only the app is cloned" 1 (length requests)

testPackFailure :: Text -> [(FilePath, Text)] -> Text -> Text -> IO ()
testPackFailure pinBody files named cause = do
  (result, _, _) <- buildWordcraft (Just pinBody) (Right files)
  assertLanguageFailure [named, cause] =<< assertLeft "build" (crTarballPath <$> result)

testFetchFailure :: IO ()
testFetchFailure = do
  (result, _, _) <- buildWordcraft (Just pin) (Left "could not resolve host")
  assertLanguageFailure [pin, "could not resolve host"] =<< assertLeft "build" (crTarballPath <$> result)

assertLanguageFailure :: [Text] -> Text -> IO ()
assertLanguageFailure needles msg = do
  assertTrue ("prefix: " <> T.unpack msg) ("craft language data failed: " `T.isPrefixOf` msg)
  forM_ needles $ \needle ->
    assertTrue (T.unpack (needle <> " in " <> msg)) (needle `T.isInfixOf` msg)

------------------------------------------------------------------------
-- Tags

l10nDesc :: Text
l10nDesc =
  T.unlines
    [ "# Copyright 1999-2026 Gentoo Authors",
      "# de - not a tag",
      "",
      "de - German",
      "pt - Portuguese",
      "pt-BR - Portuguese (Brazil)",
      "sr - Serbian",
      "sr-Latn - Serbian (Latin script)",
      "zh-CN - Chinese (China)",
      "zh-HK - Chinese (Hong Kong)",
      "zh-TW - Chinese (Taiwan)"
    ]

testTags :: IO ()
testTags =
  assertEq "tags" (Right ["de", "pt-BR", "sr-Latn"]) (languageTags l10nDesc ["sr-latn", "pt-br", "de"])

testChineseTags :: IO ()
testChineseTags = do
  assertEq "simplified" (Right ["zh-CN"]) (languageTags l10nDesc ["zh-hans"])
  assertEq "traditional" (Right ["zh-HK", "zh-TW"]) (languageTags l10nDesc ["zh-hant"])
  assertEq "both" (Right ["zh-CN", "zh-HK", "zh-TW"]) (languageTags l10nDesc ["zh-hans", "zh-hant"])

testUnknownLocale :: IO ()
testUnknownLocale =
  assertLanguageFailure ["tlh"] =<< assertLeft "tags" (languageTags l10nDesc ["de", "tlh"])

testReadTags :: IO ()
testReadTags =
  withSystemTempDirectory "mndz-l10n-" $ \tree -> do
    assertLanguageFailure ["l10n.desc"] =<< assertLeft "no file" =<< readLanguageTags tree ["de"]
    assertEq "no locales need no file" (Right []) =<< readLanguageTags tree []
    writeFiles tree [("profiles/desc/l10n.desc", l10nDesc)]
    assertEq "tags" (Right ["de"]) =<< readLanguageTags tree ["de"]

testReuseLocales :: IO ()
testReuseLocales = do
  let locales = reuseLanguageLocales "pdfcraft-0.23.1" "pdfcraft" "/x/pdfcraft-0.23.1-crates.tar.xz"
  assertEq
    "only the app's catalogs"
    (Right ["de", "zh-hant"])
    ( locales
        [ "cargo_home/craft-i18n/locales/zh-hant/pdfcraft.tsv",
          "cargo_home/craft-i18n/locales/de/pdfcraft.tsv",
          "cargo_home/craft-i18n/locales/de/common.tsv",
          "cargo_home/craft-i18n/locales/fr/wordcraft.tsv"
        ]
    )
  msg <- assertLeft "none" (locales ["cargo_home/git/sources.toml"])
  assertTrue "names the release" ("remove the release pdfcraft-0.23.1" `T.isInfixOf` msg)

------------------------------------------------------------------------
-- Ebuild rewrite

donor :: Text
donor =
  T.unlines
    [ "EAPI=8",
      "",
      "CRATES=\"\"",
      "",
      "inherit cargo mndz-cargo desktop xdg",
      "",
      "IUSE=\"+gui +cli +X +wayland test\"",
      "",
      "src_prepare() {",
      "\tdefault",
      "\tmndz-cargo_git_sources",
      "\tsed -i 's/a/b/' src/lib.rs || die",
      "}"
    ]

-- | The two hook rewrites in the order apply runs them.
rewrite :: [Text] -> Text -> Either Text Text
rewrite tags body =
  ensureStorytoldGitSourcesHook "wordcraft" body >>= ensureCraftLanguageData "wordcraft" tags

testFirstInsertion :: IO ()
testFirstInsertion = do
  rewritten <- assertRight "rewrite" (rewrite ["zh-TW", "de"] donor)
  assertEq
    "body"
    ( T.unlines
        [ "EAPI=8",
          "",
          "CRATES=\"\"",
          "",
          "CRAFT_LANGS=\"de zh-TW\"",
          "",
          "inherit cargo mndz-cargo desktop xdg",
          "",
          "IUSE=\"+gui +cli +X +wayland test\"",
          "",
          "src_prepare() {",
          "\tdefault",
          "\tmndz-cargo_git_sources",
          "\tmndz-cargo_language_data",
          "\tsed -i 's/a/b/' src/lib.rs || die",
          "}"
        ]
    )
    rewritten
  assertEq "repeated rewrite" (Right rewritten) (rewrite ["zh-TW", "de"] rewritten)

testChangedList :: IO ()
testChangedList = do
  old <- assertRight "old" (rewrite ["de"] donor)
  expected <- assertRight "expected" (rewrite ["de", "fr", "ja"] donor)
  assertEq "one list, same layout" (Right expected) (rewrite ["de", "fr", "ja"] old)
  -- A hand-wrapped assignment after inherit is replaced too.
  let wrapped =
        T.replace
          "IUSE="
          "CRAFT_LANGS=\"\n\tde\n\tfr\n\"\n\nIUSE="
          donor
  assertEq "wrapped list" (Right expected) (rewrite ["de", "fr", "ja"] wrapped)

testRemoval :: IO ()
testRemoval = do
  withLanguages <- assertRight "insert" (rewrite ["de", "fr"] donor)
  assertEq "back to the donor" (Right donor) (rewrite [] withLanguages)
  assertEq "nothing to remove" (Right donor) (rewrite [] donor)

testNoGitPackages :: IO ()
testNoGitPackages = do
  let body = "EAPI=8\ninherit cargo xdg\n\nsrc_compile() {\n\tcargo_src_compile\n}\n"
  rewritten <- assertRight "rewrite" (rewrite ["de"] body)
  let lns = T.lines rewritten
  assertTrue "inherits the eclass" ("inherit cargo mndz-cargo xdg" `elem` lns)
  assertEq
    "hook after default"
    ((+ 1) <$> elemIndex "\tdefault" lns)
    (elemIndex "\tmndz-cargo_language_data" lns)
  assertEq "repeated rewrite" (Right rewritten) (rewrite ["de"] rewritten)

testOtherPackage :: IO ()
testOtherPackage =
  assertEq "unchanged" (Right donor) (ensureCraftLanguageData "hk" ["de"] donor)

testNoCargoInherit :: IO ()
testNoCargoInherit = do
  msg <- assertLeft "rewrite" (ensureCraftLanguageData "wordcraft" ["de"] "EAPI=8\ninherit xdg\n")
  assertTrue "names the hook" ("language-data hook" `T.isInfixOf` msg)
