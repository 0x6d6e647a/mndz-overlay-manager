{-# LANGUAGE OverloadedStrings #-}

-- | Translations and proofing data for Storytold craft apps.
--
-- An app pins a @storytold/craft-i18n@ commit in @craft-i18n.rev@. Its own
-- catalogs, the shared catalogs of the same locales, and the proofing data are
-- packed under @cargo_home/craft-i18n/@ in the crates tarball. The ebuild
-- offers the catalog locales as Gentoo @L10N@ tags.
module Update.Cargo.LanguageData
  ( craftI18nPinFile,
    stageLanguageData,
    reuseLanguageLocales,
    languageTags,
    readLanguageTags,
  )
where

import Control.Exception (IOException, try)
import Control.Monad (filterM, forM_)
import Data.List (isPrefixOf, sort)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import System.Directory
  ( createDirectoryIfMissing,
    doesDirectoryExist,
    doesFileExist,
    listDirectory,
  )
import System.FilePath (splitDirectories, takeFileName, (</>))
import Update.Cargo.GitVendor (copyPath)
import Update.Cargo.Lock (isGitCommit)

-- | File at an app's repository root that holds its @craft-i18n@ commit.
craftI18nPinFile :: FilePath
craftI18nPinFile = "craft-i18n.rev"

failed :: Text -> Either Text a
failed why = Left ("craft language data failed: " <> why)

-- | Stage the language data @srcDir@ pins for @app@ under
-- @stageDir/cargo_home/craft-i18n/@ and return the catalog locales, sorted.
-- A source tree with no pin file stages nothing and returns no locales.
-- @fetch@ checks out a repository commit into a directory.
stageLanguageData ::
  (Text -> Text -> FilePath -> IO (Either Text ())) ->
  Text ->
  FilePath ->
  FilePath ->
  FilePath ->
  IO (Either Text [Text])
stageLanguageData fetch app srcDir checkout stageDir = do
  let pinPath = srcDir </> craftI18nPinFile
  pinned <- doesFileExist pinPath
  if not pinned
    then pure (Right [])
    else do
      pin <- T.strip <$> TIO.readFile pinPath
      if not (isGitCommit pin)
        then pure (failed (T.pack craftI18nPinFile <> " is not a full commit: " <> pin))
        else do
          fetched <- fetch "https://github.com/storytold/craft-i18n" pin checkout
          case fetched of
            Left err -> pure (failed ("craft-i18n " <> pin <> ": " <> T.strip err))
            Right () -> stageCheckout app pin checkout (stageDir </> "cargo_home" </> "craft-i18n")

stageCheckout :: Text -> Text -> FilePath -> FilePath -> IO (Either Text [Text])
stageCheckout app pin checkout target = do
  let localesDir = checkout </> "locales"
      catalog = T.unpack app <> ".tsv"
  hasLocales <- doesDirectoryExist localesDir
  names <- if hasLocales then sort <$> listDirectory localesDir else pure []
  locales <- filterM (\name -> doesFileExist (localesDir </> name </> catalog)) names
  hasData <- doesDirectoryExist (checkout </> "language-data")
  if null locales
    then pure (failed ("craft-i18n " <> pin <> " has no locales/*/" <> T.pack catalog))
    else
      if not hasData
        then pure (failed ("craft-i18n " <> pin <> " has no language-data/"))
        else do
          forM_ locales $ \locale -> do
            createDirectoryIfMissing True (target </> "locales" </> locale)
            files <- filterM (\f -> doesFileExist (localesDir </> locale </> f)) [catalog, "common.tsv"]
            forM_ files $ \f ->
              copyPath (localesDir </> locale </> f) (target </> "locales" </> locale </> f)
          top <- listDirectory checkout
          forM_ (filter packedTopLevel top) $ \name ->
            copyPath (checkout </> name) (target </> name)
          pure (Right (map T.pack locales))
  where
    packedTopLevel name =
      name `elem` ["language-data", "ATTRIBUTION.md"]
        || any (`isPrefixOf` name) ["LICENSE", "LICENCE", "COPYING"]

-- | Catalog locales of @app@ in a reused crates tarball's member names. A
-- tarball without any is an error naming @release@.
reuseLanguageLocales :: Text -> Text -> FilePath -> [FilePath] -> Either Text [Text]
reuseLanguageLocales release app tarball members
  | null locales =
      Left
        ( "assets release "
            <> release
            <> " has no language data: "
            <> T.pack (takeFileName tarball)
            <> " has no cargo_home/craft-i18n/locales/*/"
            <> app
            <> ".tsv; remove the release "
            <> release
            <> " so the full path can republish it"
        )
  | otherwise = Right locales
  where
    locales =
      Set.toAscList . Set.fromList $
        [ T.pack locale
        | member <- members,
          ["cargo_home", "craft-i18n", "locales", locale, file] <- [splitDirectories member],
          file == T.unpack app <> ".tsv"
        ]

-- | Gentoo @L10N@ tags of catalog locales, sorted, from an @l10n.desc@ body.
languageTags :: Text -> [Text] -> Either Text [Text]
languageTags desc locales =
  Set.toAscList . Set.fromList . concat <$> traverse tagsOf locales
  where
    tagsOf locale = traverse (known locale) (Map.findWithDefault [locale] locale scriptTags)
    known locale name =
      maybe
        (failed ("no L10N tag in profiles/desc/l10n.desc for catalog locale " <> locale))
        Right
        (Map.lookup (T.toLower name) tags)
    tags =
      Map.fromList
        [ (T.toLower tag, tag)
        | line <- T.lines desc,
          not ("#" `T.isPrefixOf` line),
          tag : "-" : _ <- [T.words line]
        ]
    -- Gentoo names Chinese by region, upstream by script.
    scriptTags =
      Map.fromList [("zh-hans", ["zh-CN"]), ("zh-hant", ["zh-HK", "zh-TW"])]

-- | 'languageTags' with @profiles/desc/l10n.desc@ of a Gentoo tree.
readLanguageTags :: FilePath -> [Text] -> IO (Either Text [Text])
readLanguageTags _ [] = pure (Right [])
readLanguageTags tree locales = do
  body <- try @IOException (TIO.readFile (tree </> "profiles" </> "desc" </> "l10n.desc"))
  pure $ case body of
    Left ex -> failed ("could not read l10n.desc: " <> T.pack (show ex))
    Right desc -> languageTags desc locales
