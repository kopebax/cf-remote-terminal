module Main (main) where

import Control.Concurrent (threadDelay)
import Control.Exception (bracket, bracket_, try)
import Control.Monad (void)
import Crypto.Hash (Digest, SHA256, hash)
import Crypto.Number.Serialize (i2osp)
import Crypto.PubKey.RSA (PrivateKey, PublicKey (..), generate)
import Crypto.PubKey.RSA.PKCS15 (signSaferDigest)
import Data.Aeson (Value (..), encode, object, (.=))
import Data.Aeson.Types (parseMaybe, withObject, (.:))
import Data.Aeson qualified as Aeson
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Base64.URL qualified as Base64
import Data.ByteString.Lazy qualified as BL
import Data.Either (isLeft)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8)
import Data.Text.IO qualified as T
import Data.Time.Clock (UTCTime)
import Data.Time.Clock.POSIX (posixSecondsToUTCTime)
import Network.Wai.Handler.Warp (testWithApplication)
import Network.WebSockets qualified as WS
import RemoteTerminal.Access
import RemoteTerminal.Bundle (bundle)
import RemoteTerminal.Config
import RemoteTerminal.Server (application)
import RemoteTerminal.Tmux
import System.Directory (createDirectory, getTemporaryDirectory, removeDirectoryRecursive)
import System.Environment (setEnv)
import System.Exit (ExitCode)
import System.Process (readProcess, readProcessWithExitCode)
import System.Timeout (timeout)
import Test.Tasty
import Test.Tasty.HUnit

main :: IO ()
main = do
  (public, private) <- generate 256 65537
  defaultMain $
    testGroup "cf-remote-terminal" [configTests, accessTests public private, tmuxTests, bundleTest, endToEnd]

configTests :: TestTree
configTests =
  testGroup
    "configuration"
    [ testCase "fills in the defaults" $
        parseConfig (config "https://Console.Example.com/" "myteam.cloudflareaccess.com")
          @?= Right (Config 8787 "myteam.cloudflareaccess.com" "aud" ["https://console.example.com"] "~" Nothing True)
    , testCase "rejects a team outside cloudflareaccess.com" $
        rejected (config "https://console.example.com" "cloudflareaccess.com.example.org")
    , testCase "rejects plain HTTP" $ rejected (config "http://console.example.com" "a.cloudflareaccess.com")
    , testCase "rejects an origin with a path" $ rejected (config "https://console.example.com/x" "a.cloudflareaccess.com")
    ]
  where
    rejected bytes = assertBool "accepted" (isLeft (parseConfig bytes))
    config :: Text -> Text -> ByteString
    config origin team =
      BL.toStrict . encode $
        object ["accessTeamDomain" .= team, "accessAudience" .= ("aud" :: Text), "allowedOrigins" .= [origin]]

accessTests :: PublicKey -> PrivateKey -> TestTree
accessTests public private =
  testGroup
    "Access token"
    [ testCase "accepts a valid token" $ check (token good) @?>= Right "me@example.com"
    , testCase "accepts a single audience" $ check (token (claims "https://t" (String "aud") 2000)) @?>= Right "me@example.com"
    , testCase "rejects a wrong audience" $ check (token (claims "https://t" (String "other") 2000)) @?>= Left "wrong audience"
    , testCase "rejects a wrong issuer" $ check (token (claims "https://x" (String "aud") 2000)) @?>= Left "wrong issuer"
    , testCase "rejects an expired token" $ check (token (claims "https://t" (String "aud") 1000)) @?>= Left "expired"
    , testCase "rejects changed claims" $ do
        signed <- token good
        let forged = case B.split 46 signed of
              [h, _, s] -> B.intercalate "." [h, part (claims "https://t" (String "aud") 9999), s]
              _ -> signed
        verify policy keys now forged @?= Left "wrong signature"
    , testCase "rejects an unsigned token" $
        verify policy keys now (part (object ["alg" .= t "none", "kid" .= t "k"]) <> "." <> part good <> ".")
          @?= Left "unexpected algorithm"
    , testCase "refuses to verify when the keys are unavailable" $ do
        store <- newKeyStore (fail "offline")
        result <- token good >>= verifyWith store policy
        assertBool "accepted" (isLeft result)
    ]
  where
    t = id :: Text -> Text
    policy = Policy {issuer = "https://t", expectedAudience = "aud"}
    keys = either (error . T.unpack) id . parseKeys . BL.toStrict . encode $
      object ["keys" .= [object ["kty" .= t "RSA", "kid" .= t "k", "n" .= number (public_n public), "e" .= number (public_e public)], object ["kty" .= t "EC"]]]
    number = decodeUtf8 . Base64.encodeUnpadded . i2osp
    now = posixSecondsToUTCTime 1500 :: UTCTime
    good = claims "https://t" (Aeson.toJSON [t "x", "aud"]) 2000
    claims :: Text -> Value -> Int -> Value
    claims iss aud expires = object ["iss" .= iss, "aud" .= aud, "exp" .= expires, "email" .= t "me@example.com"]
    part = Base64.encodeUnpadded . BL.toStrict . encode
    token body = do
      let content = part (object ["alg" .= t "RS256", "kid" .= t "k"]) <> "." <> part body
      signature <- signSaferDigest private (hash content :: Digest SHA256) >>= either (fail . show) pure
      pure (content <> "." <> Base64.encodeUnpadded signature)
    check action = verify policy keys now <$> action
    action @?>= expected = action >>= (@?= expected)

tmuxTests :: TestTree
tmuxTests =
  testGroup
    "tmux output"
    [ testCase "reads sessions, the most recent first" $
        map (\s -> (name s, path s)) (parseSessions "$0:1:5:0:1:old:bash:/a\n$1:1:9:1:2:my work:vim:/b:c\n")
          @?= [("my work", "/b:c"), ("old", "/a")]
    , testCase "skips lines it cannot read" $ parseSessions "nonsense\n$x:1:2:3:4:a:b:c\n" @?= []
    , testCase "reads windows" $
        map (\w -> (index w, active w, zoomed w, panes w, title w)) (parseWindows "@1:0:0:0:1:bash\n@4:2:1:1:3:a:b\n")
          @?= [(0, False, False, 1, "bash"), (2, True, True, 3, "a:b")]
    , testCase "accepts names with spaces and accents" $ validName " Zażółć 1 " @?= Right "Zażółć 1"
    , testCase "rejects tmux syntax in names" $
        assertBool "accepted" (all (isLeft . validName) ["", "a:b", "a.b", "#(id)", "a\nb"])
    ]

bundleTest :: TestTree
bundleTest = testCase "worker.js matches frontend/" $ do
  expected <- bundle "frontend"
  actual <- T.readFile "worker.js"
  assertBool "run: cabal run cf-remote-terminal -- bundle" (expected == actual)

-- | Drives a real tmux server, separate from the user's own.
endToEnd :: TestTree
endToEnd = testCase "browser to tmux and back" $ withTmux $ \directory' -> do
  let config = Config 0 "" "" ["https://console.example.com"] directory' (Just "sh") True
      authorize given = pure (if given == "good" then Right "me" else Left "bad")
  testWithApplication (pure (application config authorize)) $ \port' -> do
    let connect token origin = WS.runClientWith "127.0.0.1" port' "/ws" WS.defaultConnectionOptions
          [("Cf-Access-Jwt-Assertion", token), ("Origin", origin)]
        refused token origin = do
          result <- try (connect token origin (const (pure ())))
          assertBool "connected" (isLeft (result :: Either WS.HandshakeException ()))
    refused "forged" "https://console.example.com"
    refused "good" "https://evil.example.com"
    connect "good" "https://console.example.com" $ \browser -> do
      waitFor browser "an empty list" (isType "sessions")
      send browser ["type" .= t "create", "name" .= t "work", "cols" .= n 91, "rows" .= n 31]
      waitFor browser "attached" (isType "attached")
      input browser "stty size; echo a$((40+2))b\r"
      waitFor browser "the command's output" (contains "a42b")
      waitFor browser "sessions" (const True)
      -- tmux keeps one row for its status bar
      send browser ["type" .= t "resize", "cols" .= n 77, "rows" .= n 21]
      threadDelay 300000
      input browser "clear; echo size=$(stty size)\r"
      waitFor browser "the new size" (contains "size=20 77")

      -- A second tab on the same session sees the same screen.
      connect "good" "https://console.example.com" $ \second -> do
        listed <- readProcess "tmux" ["list-sessions", "-F", "#{session_id}"] ""
        send second ["type" .= t "attach", "id" .= T.strip (T.pack listed), "cols" .= n 77, "rows" .= n 21]
        waitFor second "the shared screen" (contains "size=20 77")

      -- Windows and panes
      let windowsAre expected = do
            waitFor browser ("windows " <> show expected) $ \case
              Right value -> parseMaybe windowList value == Just expected
              Left _ -> False
          windowList = withObject "reply" $ \o -> o .: "windows" >>= mapM (withObject "window" $ \w -> (,,) <$> w .: "panes" <*> w .: "zoomed" <*> w .: "active")
          act kind = send browser ["type" .= t kind]
      act "split-right"
      windowsAre [(2 :: Int, False, True)]
      act "zoom-pane"
      windowsAre [(2, True, True)]
      act "next-pane"
      act "close-pane"
      windowsAre [(1, False, True)]
      act "new-window"
      windowsAre [(1, False, False), (1, False, True)]
      first' <- head . lines <$> readProcess "tmux" ["list-windows", "-t", "work", "-F", "#{window_id}"] ""
      send browser ["type" .= t "rename-window", "id" .= first', "name" .= t "logs"]
      waitFor browser "the window name" (contains "\"name\":\"logs\"")
      send browser ["type" .= t "select-window", "id" .= first']
      windowsAre [(1, False, True), (1, False, False)]
      act "split-down"
      windowsAre [(2, False, True), (1, False, False)]
      send browser ["type" .= t "close-window", "id" .= first']
      windowsAre [(1, False, True)]

      send browser ["type" .= t "detach"]
      waitFor browser "detached" (isType "detached")
      running <- readProcess "tmux" ["list-sessions", "-F", "#{session_name}"] ""
      running @?= "work\n"

      identifier' <- T.strip . T.pack <$> readProcess "tmux" ["list-sessions", "-F", "#{session_id}"] ""
      send browser ["type" .= t "rename", "id" .= identifier', "name" .= t "renamed ż"]
      waitFor browser "the new name" (contains "renamed ż")
      send browser ["type" .= t "kill", "id" .= identifier']
      waitFor browser "no sessions" (contains "\"sessions\":[]")
      send browser ["type" .= t "attach", "id" .= identifier', "cols" .= n 80, "rows" .= n 24]
      waitFor browser "an error" (isType "error")
  where
    t = id :: Text -> Text
    n = id :: Int -> Int
    send connection = WS.sendTextData connection . encode . object
    input connection text = WS.sendBinaryData connection (text :: ByteString)
    contains text = T.isInfixOf text . either id (decodeUtf8 . BL.toStrict . encode)
    isType kind = \case
      Right value -> parseMaybe (withObject "reply" (.: "type")) value == Just (kind :: Text)
      Left _ -> False
    waitFor connection what matches = do
      let loop = do
            message <- WS.receiveDataMessage connection
            let item = case message of
                  WS.Text bytes _ -> maybe (Left "") Right (Aeson.decode bytes :: Maybe Value)
                  WS.Binary bytes -> Left (T.pack (map (toEnum . fromEnum) (B.unpack (BL.toStrict bytes))))
            if matches item then pure () else loop
      timeout 8000000 loop >>= maybe (assertFailure ("timed out waiting for " <> what)) pure

withTmux :: (FilePath -> IO a) -> IO a
withTmux action = do
  parent <- getTemporaryDirectory
  let directory' = parent <> "/cf-remote-terminal-test"
  bracket_ (createDirectory directory') (removeDirectoryRecursive directory') $ do
    setEnv "TMUX_TMPDIR" directory'
    bracket (pure ()) (const (void (readProcessWithExitCode "tmux" ["kill-server"] "" :: IO (ExitCode, String, String)))) (const (action directory'))
