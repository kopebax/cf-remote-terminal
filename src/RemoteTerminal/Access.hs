-- | Verification of the token Cloudflare Access adds to every request it lets through.
module RemoteTerminal.Access
  ( Keys
  , KeyStore
  , Policy (..)
  , fetchKeys
  , newKeyStore
  , parseKeys
  , verify
  , verifyWith
  ) where

import Control.Concurrent.MVar (MVar, modifyMVar, newMVar)
import Control.Exception (SomeException, displayException, try)
import Control.Monad (unless, when)
import Crypto.Hash (Digest, SHA256, hash)
import Crypto.Number.Serialize (os2ip)
import Crypto.PubKey.RSA (PublicKey (..))
import Crypto.PubKey.RSA.PKCS15 qualified as PKCS15
import Data.Aeson (Value (..), eitherDecodeStrict, withObject, (.:), (.:?))
import Data.Aeson.Types (Parser, parseEither, parseMaybe)
import Data.Bifunctor (first)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Base64.URL qualified as Base64
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as BL
import Data.Foldable (toList)
import Data.Maybe (fromMaybe, mapMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (encodeUtf8)
import Data.Time.Clock (NominalDiffTime, UTCTime, diffUTCTime, getCurrentTime)
import Data.Time.Clock.POSIX (utcTimeToPOSIXSeconds)
import Network.HTTP.Client (httpLbs, parseUrlThrow, responseBody, responseTimeout, responseTimeoutMicro)
import Network.HTTP.Client.TLS (getGlobalManager)

data Policy = Policy
  { issuer :: Text
  , expectedAudience :: Text
  }

-- | Signing keys by key id.
type Keys = [(Text, PublicKey)]

-- | Checks a token against the given keys and returns who it was issued to.
verify :: Policy -> Keys -> UTCTime -> ByteString -> Either Text Text
verify policy keys now token = do
  (header, claims, signature) <- case BC.split '.' token of
    [header, claims, signature] | B.length token <= 16384 -> Right (header, claims, signature)
    _ -> Left "not a JWT"
  (algorithm, keyId) <- decodePart header (withObject "header" $ \o -> (,) <$> o .: "alg" <*> o .: "kid")
  unless (algorithm == ("RS256" :: Text)) (Left "unexpected algorithm")
  key <- maybe (Left unknownKey) Right (lookup keyId keys)
  signatureBytes <- first T.pack (Base64.decodeUnpadded signature)
  unless
    (PKCS15.verifyDigest key (hash (header <> "." <> claims) :: Digest SHA256) signatureBytes)
    (Left "wrong signature")
  (tokenIssuer, audiences, expires, notBefore, email) <- decodePart claims $
    withObject "claims" $ \o ->
      (,,,,)
        <$> o .: "iss"
        <*> (o .: "aud" >>= audienceList)
        <*> o .: "exp"
        <*> o .:? "nbf"
        <*> o .:? "email"
  unless (tokenIssuer == issuer policy) (Left "wrong issuer")
  unless (expectedAudience policy `elem` audiences) (Left "wrong audience")
  let time = realToFrac (utcTimeToPOSIXSeconds now) :: Double
  when (expires <= time) (Left "expired")
  when (maybe False (> time + 60) notBefore) (Left "not valid yet")
  pure (fromMaybe "unknown user" email)

unknownKey :: Text
unknownKey = "unknown signing key"

decodePart :: ByteString -> (Value -> Parser a) -> Either Text a
decodePart part parser = first T.pack $ do
  bytes <- Base64.decodeUnpadded part
  value <- eitherDecodeStrict bytes
  parseEither parser value

audienceList :: Value -> Parser [Text]
audienceList = \case
  String one -> pure [one]
  Array many -> pure [t | String t <- toList many]
  _ -> fail "aud must be a string or a list"

-- | Reads a JWKS document, skipping keys that are not usable RSA keys.
parseKeys :: ByteString -> Either Text Keys
parseKeys bytes = first T.pack $ do
  document <- eitherDecodeStrict bytes
  entries <- parseEither (withObject "key set" (.: "keys")) document
  pure (mapMaybe (parseMaybe rsaKey) entries)
  where
    rsaKey = withObject "key" $ \o -> do
      keyType <- o .: "kty"
      unless (keyType == ("RSA" :: Text)) (fail "not an RSA key")
      keyId <- o .: "kid"
      n <- o .: "n" >>= number
      e <- o .: "e" >>= number
      pure (keyId, PublicKey {public_size = B.length n, public_n = os2ip n, public_e = os2ip e})
    number :: Text -> Parser ByteString
    number = either fail (pure . B.dropWhile (== 0)) . Base64.decodeUnpadded . encodeUtf8

-- | Keys kept in memory: refreshed hourly, or sooner when an unknown key shows up.
data KeyStore = KeyStore (IO Keys) (MVar (Maybe (UTCTime, Keys)))

newKeyStore :: IO Keys -> IO KeyStore
newKeyStore fetch = KeyStore fetch <$> newMVar Nothing

verifyWith :: KeyStore -> Policy -> ByteString -> IO (Either Text Text)
verifyWith store policy token = do
  now <- getCurrentTime
  let attempt maximumAge = fmap (\keys -> verify policy keys now token) <$> keysFrom store now maximumAge
  attempt 3600 >>= \case
    Right (Left problem) | problem == unknownKey -> flatten <$> attempt 60
    other -> pure (flatten other)
  where
    flatten = either Left id

keysFrom :: KeyStore -> UTCTime -> NominalDiffTime -> IO (Either Text Keys)
keysFrom (KeyStore fetch cache) now maximumAge = modifyMVar cache $ \case
  Just (at, keys) | diffUTCTime now at < maximumAge -> pure (Just (at, keys), Right keys)
  old ->
    try fetch >>= \case
      Right keys -> pure (Just (now, keys), Right keys)
      Left e -> pure (old, Left ("cannot fetch the Access keys: " <> T.pack (displayException (e :: SomeException))))

-- | Downloads the current signing keys of a team.
fetchKeys :: Text -> IO Keys
fetchKeys team = do
  manager <- getGlobalManager
  request <- parseUrlThrow (T.unpack ("https://" <> team <> "/cdn-cgi/access/certs"))
  response <- httpLbs request {responseTimeout = responseTimeoutMicro 10000000} manager
  either (fail . T.unpack) pure (parseKeys (BL.toStrict (responseBody response)))
