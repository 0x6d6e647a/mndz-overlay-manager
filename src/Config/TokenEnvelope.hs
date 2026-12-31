{-# LANGUAGE OverloadedStrings #-}

-- | Password-wrapped @mndz1.@ ciphertext for the on-disk @github-token@ key.
module Config.TokenEnvelope
  ( Envelope,
    isMndz1Envelope,
    checkEnvelope,
    openEnvelope,
    wrapToken,
  )
where

import Control.Monad (unless, when)
import Crypto.Cipher.ChaChaPoly1305
  ( decrypt,
    encrypt,
    finalize,
    finalizeAAD,
    initializeX,
    nonce24,
  )
import Crypto.Error (CryptoFailable (..))
import Crypto.KDF.Argon2 qualified as Argon2
import Crypto.Random (getRandomBytes)
import Data.Bifunctor (first)
import Data.Bits (shiftR)
import Data.ByteArray (constEq, convert)
import Data.ByteArray.Encoding
  ( Base (Base64URLUnpadded),
    convertFromBase,
    convertToBase,
  )
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Char (isAsciiLower, isAsciiUpper, isDigit)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8, encodeUtf8)
import Data.Word (Word32)

-- | On-disk prefix. A later @mndz2.@ can version the payload independently.
envelopePrefix :: Text
envelopePrefix = "mndz1."

saltLen :: Int
saltLen = 16

nonceLen :: Int
nonceLen = 24

tagLen :: Int
tagLen = 16

keyLen :: Int
keyLen = 32

-- | Argon2id parameters, stored at the start of each envelope.
data EnvelopeParams = EnvelopeParams
  { epIterations :: Word32,
    epMemoryKib :: Word32,
    epParallelism :: Word32
  }
  deriving (Eq, Show)

-- | Interactive wrap defaults: 64 MiB, 3 iterations, single lane. The program
-- has never written other ones, so 'checkEnvelope' accepts no others.
defaultEnvelopeParams :: EnvelopeParams
defaultEnvelopeParams =
  EnvelopeParams
    { epIterations = 3,
      epMemoryKib = 64 * 1024,
      epParallelism = 1
    }

-- | An envelope without visible damage. Only 'checkEnvelope' makes one, so its
-- encryption settings are 'defaultEnvelopeParams'.
data Envelope = Envelope
  { envelopeSalt :: ByteString,
    envelopeNonce :: ByteString,
    -- | The encrypted token, then its tag.
    envelopeCiphertext :: ByteString
  }

-- | True when a stripped config value is a @mndz1.@ envelope (not a live PAT).
isMndz1Envelope :: Text -> Bool
isMndz1Envelope t = envelopePrefix `T.isPrefixOf` T.strip t

-- | Encrypt @plaintext@ under @password@ with caller-supplied salt and nonce.
encodeEnvelope ::
  EnvelopeParams ->
  ByteString ->
  ByteString ->
  Text ->
  Text ->
  Either Text Text
encodeEnvelope params salt nonce password plaintext
  | BS.length salt /= saltLen =
      Left "internal: wrap salt must be 16 bytes"
  | BS.length nonce /= nonceLen =
      Left "internal: wrap nonce must be 24 bytes"
  | otherwise = do
      key <- deriveKey params password salt
      (ct, tag) <- aeadEncrypt key nonce (encodeUtf8 plaintext)
      let payload =
            settingsBytes params
              <> salt
              <> nonce
              <> ct
              <> tag
          b64 = convertToBase Base64URLUnpadded payload :: ByteString
      Right (envelopePrefix <> decodeUtf8 b64)

-- | Find the damage that shows without the password. Decrypting has to start
-- here: the numbers for the key derivation come out of the envelope, and wrong
-- ones make it crash, run for years or use up the memory.
checkEnvelope :: Text -> Either Text Envelope
checkEnvelope raw = first damaged $ do
  encoded <-
    maybe (Left "it does not start with mndz1.") Right $
      T.stripPrefix envelopePrefix (T.strip raw)
  unless (T.all isBase64Url encoded) $
    Left "it contains invalid characters"
  -- With only valid characters, the decoder fails on an impossible length.
  payload <- first (const cutOff) (convertFromBase Base64URLUnpadded (encodeUtf8 encoded))
  when (BS.length payload < BS.length writtenSettings + saltLen + nonceLen + tagLen) $
    Left cutOff
  let (settings, afterSettings) = BS.splitAt (BS.length writtenSettings) payload
      (salt, afterSalt) = BS.splitAt saltLen afterSettings
      (nonce, ciphertext) = BS.splitAt nonceLen afterSalt
  unless (settings == writtenSettings) $
    Left "its encryption settings are not the ones that this program writes"
  Right
    Envelope
      { envelopeSalt = salt,
        envelopeNonce = nonce,
        envelopeCiphertext = ciphertext
      }
  where
    damaged reason = "github-token in the config file is damaged (" <> reason <> "); " <> storeAgain
    cutOff = "it is cut off"
    writtenSettings = settingsBytes defaultEnvelopeParams
    isBase64Url c = isAsciiUpper c || isAsciiLower c || isDigit c || c == '-' || c == '_'

-- | Decrypt a checked envelope with @password@.
openEnvelope :: Text -> Envelope -> Either Text Text
openEnvelope password envelope = do
  key <- deriveKey defaultEnvelopeParams password (envelopeSalt envelope)
  let (ct, tag) = BS.splitAt (BS.length ctAndTag - tagLen) ctAndTag
  decodeUtf8 <$> aeadDecrypt key (envelopeNonce envelope) ct tag
  where
    ctAndTag = envelopeCiphertext envelope

-- | The repair that every error about an envelope names.
storeAgain :: Text
storeAgain = "run github-token --force to store a fine-grained PAT again"

-- | Wrap with a fresh salt and XChaCha nonce from the system CSPRNG.
wrapToken :: Text -> Text -> IO (Either Text Text)
wrapToken password plaintext = do
  salt <- getRandomBytes saltLen
  nonce <- getRandomBytes nonceLen
  pure (encodeEnvelope defaultEnvelopeParams salt nonce password plaintext)

deriveKey :: EnvelopeParams -> Text -> ByteString -> Either Text ByteString
deriveKey params password salt =
  case Argon2.hash opts (encodeUtf8 password) salt keyLen of
    CryptoPassed key -> Right key
    CryptoFailed err -> Left ("wrap key derivation failed: " <> T.pack (show err))
  where
    opts =
      Argon2.Options
        { Argon2.iterations = epIterations params,
          Argon2.memory = epMemoryKib params,
          Argon2.parallelism = epParallelism params,
          Argon2.variant = Argon2.Argon2id,
          Argon2.version = Argon2.Version13
        }

aeadEncrypt ::
  ByteString ->
  ByteString ->
  ByteString ->
  Either Text (ByteString, ByteString)
aeadEncrypt key nonce plaintext = do
  xn <- crypto "nonce" (nonce24 nonce)
  st0 <- crypto "aead" (initializeX key xn)
  let st1 = finalizeAAD st0
      (ct, st2) = encrypt plaintext st1
      tag = convert (finalize st2) :: ByteString
  Right (ct, tag)

aeadDecrypt ::
  ByteString ->
  ByteString ->
  ByteString ->
  ByteString ->
  Either Text ByteString
aeadDecrypt key nonce ciphertext tag = do
  xn <- crypto "nonce" (nonce24 nonce)
  st0 <- crypto "aead" (initializeX key xn)
  let st1 = finalizeAAD st0
      (pt, st2) = decrypt ciphertext st1
      computed = convert (finalize st2) :: ByteString
  if constEq computed tag
    then Right pt
    else Left ("incorrect wrap password, or github-token in the config file is damaged; try again, or " <> storeAgain)

crypto :: Text -> CryptoFailable a -> Either Text a
crypto what = \case
  CryptoPassed a -> Right a
  CryptoFailed err ->
    Left ("wrap " <> what <> " failed: " <> T.pack (show err))

-- | The settings as an envelope starts with them.
settingsBytes :: EnvelopeParams -> ByteString
settingsBytes params =
  putU32BE (epIterations params)
    <> putU32BE (epMemoryKib params)
    <> BS.singleton (fromIntegral (epParallelism params))

putU32BE :: Word32 -> ByteString
putU32BE n =
  BS.pack
    [ fromIntegral (n `shiftR` 24),
      fromIntegral (n `shiftR` 16),
      fromIntegral (n `shiftR` 8),
      fromIntegral n
    ]
