{-# LANGUAGE OverloadedStrings #-}

-- | Smoke types: the native stage3 container and the Gentoo Prefix on
-- CentOS 7. Planning is type-agnostic; each planned run is repeated once
-- per selected type, native first.
module Smoke.Type
  ( SmokeType (..),
    allSmokeTypes,
    smokeTypeLabel,
    parseSmokeTypes,
  )
where

import Data.Text (Text)

data SmokeType
  = Native
  | Prefix
  deriving (Eq, Ord, Show, Enum, Bounded)

-- | Every type, in run order.
allSmokeTypes :: [SmokeType]
allSmokeTypes = [minBound .. maxBound]

-- | @native@ or @prefix@, as in result-line labels.
smokeTypeLabel :: SmokeType -> Text
smokeTypeLabel = \case
  Native -> "native"
  Prefix -> "prefix"

-- | A @--type@ value: @native@, @prefix@, or @all@.
parseSmokeTypes :: String -> Either String [SmokeType]
parseSmokeTypes = \case
  "native" -> Right [Native]
  "prefix" -> Right [Prefix]
  "all" -> Right allSmokeTypes
  other -> Left ("unknown smoke type " <> show other <> " (expected native, prefix, or all)")
