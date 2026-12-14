{-# LANGUAGE OverloadedStrings #-}

module Update.Materialize.BuildProgress (buildImage, newBuildObserver) where

import CLI.Jobs (ImageReporter)
import Data.Aeson (Value, decodeStrict', withObject, (.!=), (.:), (.:?))
import Data.Aeson.Types (Parser, parseMaybe)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as B8
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.List (isInfixOf, isPrefixOf)
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (encodeUtf8)
import Metrics.Core (trySync)
import System.Exit (ExitCode (..))
import Update.Materialize.ImageOps (docker)
import Update.Process (CommandRunner, Measure (Untimed), ProcessRequest (..), ProcessResult (..), observeStderr)

-- Test support before the one build. Never retry a failed build with
-- different output settings. Help is not part of the measured build.
buildImage :: CommandRunner -> Maybe ImageReporter -> [String] -> IO ProcessResult
buildImage run reporter args = do
  capable <- case reporter of
    Nothing -> pure False
    Just _ -> do
      help <- trySync (docker (\req -> run req {prMeasure = Untimed}) ["build", "--help"])
      pure $ case help of
        Right res -> prExitCode res == ExitSuccess && all (`isInfixOf` prStdout res) ["--progress", "rawjson"]
        Left _ -> False
  result <- case (capable, reporter) of
    (True, Just report) -> do
      observe <- newBuildObserver (report 4 6 "building image")
      docker (observeStderr observe run) ("build" : "--progress=rawjson" : args)
    _ -> docker run ("build" : args)
  pure $
    if prExitCode result == ExitSuccess
      then result
      else
        result {prStderr = diagnostics (prStderr result), prStdout = diagnostics (prStdout result)}
  where
    -- Keep Docker's ordinary trailing error and extract structured-only
    -- failures without printing logs, vertex names or raw events.
    diagnostics = unlines . concatMap diagnostic . lines
    diagnostic line
      | "{" `isPrefixOf` line,
        capableLine line,
        length (take 65537 line) <= 65536 =
          case decodeStrict' (encodeUtf8 (T.pack line)) >>= parseMaybe vertices of
            Just vs -> [T.unpack err | Vertex _ _ _ (Just err) <- vs]
            Nothing -> []
      | capableLine line = []
      | otherwise = [line]
    capableLine line = "{" `isPrefixOf` line && any (`isInfixOf` take 80 line) ["\"vertexes\"", "\"statuses\"", "\"logs\""]

data Vertex = Vertex Text (Maybe Text) Bool (Maybe Text)

vertices :: Value -> Parser [Vertex]
vertices = withObject "event" $ \obj -> do
  items <- obj .:? "vertexes" .!= []
  traverse (withObject "vertex" parseVertex) items
  where
    parseVertex obj = do
      digest <- obj .: "digest"
      name <- obj .:? "name" .!= ""
      started <- obj .:? "started" :: Parser (Maybe Text)
      completed <- obj .:? "completed" :: Parser (Maybe Text)
      cached <- obj .:? "cached" .!= False
      err <- obj .:? "error"
      pure (Vertex digest (started >> describe name) (cached || isJust completed || isJust err) err)

-- Only fixed labels reach the terminal. Never interpolate a Dockerfile
-- command, a build argument, a vertex identifier or streamed log content.
describe :: Text -> Maybe Text
describe name
  | "load build definition" `T.isInfixOf` name = Just "reading recipe"
  | "load metadata" `T.isInfixOf` name = Just "checking base image"
  | "load build context" `T.isInfixOf` name = Just "loading context"
  | "exporting" `T.isInfixOf` name = Just "exporting image"
  | "COPY " `T.isInfixOf` name = Just "copying files"
  | "RUN " `T.isInfixOf` name && "emerge " `T.isInfixOf` name = Just "installing packages"
  | "RUN " `T.isInfixOf` name = Just "running recipe step"
  | otherwise = Nothing

-- Called serially by the observer. Nothing in the buffer means discard
-- through the next newline after a dropped chunk or oversized record.
newBuildObserver :: (Maybe Text -> IO ()) -> IO (BS.ByteString -> IO ())
newBuildObserver report = do
  state <- newIORef (Just BS.empty, Map.empty)
  pure $ \chunk -> do
    (partial, active) <- readIORef state
    let (pending, next) = if BS.null chunk then (Nothing, Map.empty) else consume partial active chunk
        selected = fmap snd . Map.lookupMin
    writeIORef state (pending, next)
    if selected active == selected next then pure () else report (selected next)
  where
    consume partial active bytes =
      let (prefix, rest) = B8.break (== '\n') bytes
          buffered = do
            old <- partial
            if BS.length old + BS.length prefix > 65536 then Nothing else Just (old <> prefix)
          updated = case buffered >>= decodeStrict' >>= parseMaybe vertices of
            Nothing -> Map.empty
            Just vs -> foldl' update active vs
       in if BS.null rest
            then (buffered, if isJust buffered then active else Map.empty)
            else consume (Just BS.empty) updated (BS.drop 1 rest)
    update active (Vertex digest detail done _)
      | done = Map.delete digest active
      | T.length digest > 128 || T.null digest = active
      | Just label <- detail, Map.size active < 64 || Map.member digest active = Map.insert digest label active
      | otherwise = active
