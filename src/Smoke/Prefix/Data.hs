{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TemplateHaskell #-}

-- | The prefix bootstrap's embedded data: the pinned upstream
-- @bootstrap-prefix.sh@, the local patch series, the static ccache pin, the
-- CentOS 7 and EPEL 7 archive mirrors, and the EPEL signing key. Also the
-- bootstrap identity those pins make up.
module Smoke.Prefix.Data
  ( -- * Bootstrap script pin
    BootstrapPin (..),
    bootstrapPin,
    bootstrapScriptUrl,

    -- * Patch series
    prefixPatches,
    patchSeriesHash,

    -- * Static ccache
    CcachePin (..),
    ccachePin,
    ccacheTarballUrl,

    -- * Repositories
    Mirror (..),
    prefixMirrors,
    mirrorsFor,
    epelGpgKey,
    centosDigestFor,

    -- * Identity
    BootstrapIdentity (..),
    currentBootstrapIdentity,
    bootstrapIdentityKey,

    -- * Pin files
    parsePinFile,
  )
where

import Crypto.Hash (Digest, SHA256, hash)
import Data.ByteArray.Encoding (Base (Base16), convertToBase)
import Data.ByteString (ByteString)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8, encodeUtf8)
import Smoke.Prefix.Embed (embedTextDir, embedTextFile)

-- | The upstream commit of @scripts/bootstrap-prefix.sh@ and its sha256.
data BootstrapPin = BootstrapPin
  { bpCommit :: Text,
    bpSha256 :: Text,
    -- | Raw URL with a @{commit}@ placeholder.
    bpUrlTemplate :: Text
  }
  deriving (Eq, Show)

-- | The source tarball of the static ccache used only while bootstrapping.
data CcachePin = CcachePin
  { cpVersion :: Text,
    cpSha256 :: Text,
    -- | Download URL with a @{version}@ placeholder.
    cpUrlTemplate :: Text
  }
  deriving (Eq, Show)

-- | One archive mirror of a repository family (@centos@ or @epel@).
data Mirror = Mirror
  { mFamily :: Text,
    -- | Host @uname -m@ values served; 'Nothing' for every architecture.
    mArches :: Maybe [Text],
    -- | @baseurl@ with @${repo}@ and yum's @$basearch@.
    mBaseUrl :: Text
  }
  deriving (Eq, Show)

-- | @key=value@ lines; blank lines and @#@ comments are ignored.
parsePinFile :: Text -> Map.Map Text Text
parsePinFile body =
  Map.fromList
    [ (T.strip k, T.strip (T.drop 1 v))
    | line <- T.lines body,
      let l = T.strip line,
      not (T.null l),
      not ("#" `T.isPrefixOf` l),
      let (k, v) = T.breakOn "=" l,
      not (T.null v)
    ]

pinField :: Text -> Map.Map Text Text -> Text -> Text
pinField file fields key = case Map.lookup key fields of
  Just v | not (T.null v) -> v
  _ -> error ("data/prefix/" <> T.unpack file <> ": missing " <> T.unpack key)

bootstrapPin :: BootstrapPin
bootstrapPin =
  let fields = parsePinFile (T.pack $(embedTextFile "data/prefix/bootstrap.pin"))
      field = pinField "bootstrap.pin" fields
   in BootstrapPin (field "commit") (field "sha256") (field "url")

bootstrapScriptUrl :: BootstrapPin -> Text
bootstrapScriptUrl pin = T.replace "{commit}" (bpCommit pin) (bpUrlTemplate pin)

ccachePin :: CcachePin
ccachePin =
  let fields = parsePinFile (T.pack $(embedTextFile "data/prefix/ccache.pin"))
      field = pinField "ccache.pin" fields
   in CcachePin (field "version") (field "sha256") (field "url")

ccacheTarballUrl :: CcachePin -> Text
ccacheTarballUrl pin = T.replace "{version}" (cpVersion pin) (cpUrlTemplate pin)

-- | The local patch series in application order, as @(file name, text)@.
prefixPatches :: [(FilePath, Text)]
prefixPatches = [(n, T.pack b) | (n, b) <- $(embedTextDir "data/prefix/patches")]

-- | sha256 over every patch's name and text, in order.
patchSeriesHash :: Text
patchSeriesHash =
  sha256Hex . encodeUtf8 . T.concat $
    [T.pack n <> "\0" <> body <> "\0" | (n, body) <- prefixPatches]

prefixMirrors :: [Mirror]
prefixMirrors =
  [ Mirror family (arches a) url
  | line <- T.lines (T.pack $(embedTextFile "data/prefix/mirrors")),
    let l = T.strip line,
    not (T.null l),
    not ("#" `T.isPrefixOf` l),
    [family, a, url] <- [T.words l]
  ]
  where
    arches "*" = Nothing
    arches a = Just (T.splitOn "," a)

-- | Mirrors of one family serving the host @uname -m@, in listed order.
mirrorsFor :: Text -> String -> [Mirror]
mirrorsFor family uname =
  [m | m <- prefixMirrors, mFamily m == family, maybe True (T.pack uname `elem`) (mArches m)]

-- | The EPEL 7 package signing key, installed into the image for
-- @gpgcheck@ (CentOS 7's own key ships with the base image).
epelGpgKey :: Text
epelGpgKey = T.pack $(embedTextFile "data/prefix/RPM-GPG-KEY-EPEL-7")

-- | The pinned @centos:7@ platform manifest digest for a host @uname -m@;
-- 'Nothing' when no official image exists for it.
centosDigestFor :: String -> Maybe Text
centosDigestFor uname =
  lookup
    (T.pack uname)
    [ (a, d)
    | line <- T.lines (T.pack $(embedTextFile "data/prefix/centos7.digests")),
      let l = T.strip line,
      not (T.null l),
      not ("#" `T.isPrefixOf` l),
      [a, d] <- [T.words l]
    ]

-- | Everything that decides the bootstrap layer. The managed tree commit is
-- deliberately not part of it: the refresh layer re-syncs the tree.
data BootstrapIdentity = BootstrapIdentity
  { biGenerator :: Text,
    -- | @centos:7@ manifest digest for the host architecture.
    biBaseDigest :: Text,
    biCommit :: Text,
    biScriptSha256 :: Text,
    biPatchSeries :: Text,
    -- | @version:sha256@ of the static ccache.
    biCcache :: Text
  }
  deriving (Eq, Show)

-- | The identity of a bootstrap by this program for a base digest.
currentBootstrapIdentity :: Text -> Text -> BootstrapIdentity
currentBootstrapIdentity generator digest =
  BootstrapIdentity
    { biGenerator = generator,
      biBaseDigest = digest,
      biCommit = bpCommit bootstrapPin,
      biScriptSha256 = bpSha256 bootstrapPin,
      biPatchSeries = patchSeriesHash,
      biCcache = cpVersion ccachePin <> ":" <> cpSha256 ccachePin
    }

-- | One hash over every part, for labels and comparisons.
bootstrapIdentityKey :: BootstrapIdentity -> Text
bootstrapIdentityKey bi =
  sha256Hex . encodeUtf8 . T.intercalate "\0" $
    [biGenerator bi, biBaseDigest bi, biCommit bi, biScriptSha256 bi, biPatchSeries bi, biCcache bi]

sha256Hex :: ByteString -> Text
sha256Hex bs = decodeUtf8 (convertToBase Base16 (hash bs :: Digest SHA256))
