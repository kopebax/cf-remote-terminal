-- | The HTTP and WebSocket server behind the Cloudflare Tunnel.
module RemoteTerminal.Server
  ( Authorize
  , application
  , serve
  ) where

import Control.Concurrent (forkIO, killThread, threadDelay)
import Control.Concurrent.MVar (newEmptyMVar, newMVar, putMVar, readMVar, withMVar)
import Control.Exception (SomeException, bracket, finally, handle, mask_, try)
import Control.Monad (forever, unless, void)
import Data.Aeson (eitherDecode, encode, object, (.=))
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Lazy qualified as BL
import Data.Foldable (for_)
import Data.IORef (newIORef, readIORef, writeIORef)
import Data.List (find)
import Data.String (fromString)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8Lenient)
import Data.Text.IO qualified as T
import Network.HTTP.Types (Status, hContentType, methodGet, status200, status401, status403, status404)
import Network.Wai (Application, Response, pathInfo, requestHeaders, requestMethod, responseLBS)
import Network.Wai.Handler.Warp qualified as Warp
import Network.Wai.Handler.WebSockets (websocketsApp)
import Network.WebSockets qualified as WS
import RemoteTerminal.Config (Config (..))
import RemoteTerminal.Protocol (Reply (..), Request (..))
import RemoteTerminal.Pty qualified as Pty
import RemoteTerminal.Tmux (Session (..), SessionId, Size, attachArguments, createSession, killSession, listSessions, listWindows, performOnWindow, renameSession, tmuxEnvironment)

-- | Turns an Access token into the user's name, or says what is wrong with it.
type Authorize = ByteString -> IO (Either Text Text)

serve :: Config -> Authorize -> IO ()
serve config authorize = Warp.runSettings settings (application config authorize)
  where
    settings =
      Warp.setHost (fromString "127.0.0.1")
        . Warp.setPort (port config)
        . Warp.setServerName ""
        . Warp.setBeforeMainLoop (T.putStrLn ("Listening on http://127.0.0.1:" <> T.pack (show (port config))))
        $ Warp.defaultSettings

application :: Config -> Authorize -> Application
application config authorize request respond =
  case lookup "Cf-Access-Jwt-Assertion" (requestHeaders request) of
    Nothing -> respond (plain status401 "Cloudflare Access sign-in required.\n")
    Just token ->
      authorize token >>= \case
        Left problem -> do
          T.putStrLn ("Rejected an Access token: " <> problem)
          respond (plain status401 "Cloudflare Access sign-in required.\n")
        Right user -> route user
  where
    route user
      | requestMethod request /= methodGet = respond notFound
      | otherwise = case pathInfo request of
          [] -> respond (plain status200 "You are signed in. Close this tab and connect from the terminal page.\n")
          ["api", "health"] -> respond (response status200 "application/json" (encode (object ["ok" .= True])))
          ["ws"]
            | not originAllowed -> respond (plain status403 "This origin is not in allowedOrigins.\n")
            | otherwise -> respond =<< maybe (pure notFound) pure (websocketsApp options (browser config user) request)
          _ -> respond notFound
    originAllowed = case lookup "Origin" (requestHeaders request) of
      Just value -> T.toLower (decodeUtf8Lenient value) `elem` allowedOrigins config
      Nothing -> False
    options = WS.defaultConnectionOptions {WS.connectionMessageDataSizeLimit = WS.SizeLimit 1048576}
    notFound = plain status404 "Not found.\n"

plain :: Status -> BL.ByteString -> Response
plain status = response status "text/plain; charset=utf-8"

response :: Status -> ByteString -> BL.ByteString -> Response
response status contentType =
  responseLBS status [(hContentType, contentType), ("Cache-Control", "no-store"), ("X-Content-Type-Options", "nosniff")]

-- | One browser tab. Each has its own tmux client, so several can be open at once.
browser :: Config -> Text -> WS.ServerApp
browser config user pending = do
  connection <- WS.acceptRequest pending
  lock <- newMVar ()
  attachment <- newIORef Nothing
  closed <- newIORef False
  let -- One frame at a time, and none after the browser has said goodbye.
      locked action = withMVar lock $ \_ -> readIORef closed >>= (`unless` action)
      reply = locked . WS.sendTextData connection . encode
      report = either (reply . Problem) pure
      sendList = listSessions >>= either (reply . Problem) (reply . Sessions)

      detach = mask_ $ do
        current <- readIORef attachment
        writeIORef attachment Nothing
        for_ current $ \(_, pty, waitForReader) -> Pty.close pty waitForReader

      -- The session may have just ended, which 'forward' reports.
      sendWindows = readIORef attachment >>= mapM_ (\(target, _, _) -> listWindows target >>= mapM_ (reply . Windows))

      attach :: SessionId -> Size -> IO ()
      attach target size = do
        detach
        sessions <- listSessions
        case sessions of
          Left problem -> reply (Problem problem)
          Right list -> case find ((== target) . identifier) list of
            Nothing -> reply (Problem "This session no longer exists.") >> reply (Sessions list)
            Just session -> do
              environment <- tmuxEnvironment
              reply (Attached session)
              mask_ $ do
                pty <- Pty.open environment size "tmux" (attachArguments target)
                done <- newEmptyMVar
                void . forkIO $ forward pty `finally` putMVar done ()
                writeIORef attachment (Just (target, pty, readMVar done))
              sendWindows
              sendList

      -- Runs until the tmux client ends: detached, session closed or 'detach'.
      forward pty = handle connectionLost $ do
        let loop = do
              bytes <- Pty.readOutput pty
              unless (B.null bytes) (locked (WS.sendBinaryData connection bytes) >> loop)
        loop
        reply Detached
      connectionLost :: SomeException -> IO ()
      connectionLost _ = pure ()

      perform = \case
        List -> sendList
        Attach target size -> attach target size
        Create title size ->
          createSession (directory config) (command config) (mouse config) title size >>= \case
            Left problem -> reply (Problem problem)
            Right new -> T.putStrLn (user <> " created a session") >> attach new size
        Rename target title -> renameSession target title >>= report >> sendList
        Kill target -> killSession target >>= report >> sendList
        Detach -> detach
        Resize size -> readIORef attachment >>= mapM_ (\(_, pty, _) -> Pty.resize pty size)
        ListWindows -> sendWindows
        OnWindow action -> do
          readIORef attachment >>= mapM_ (\(target, _, _) -> performOnWindow target action >>= report)
          sendWindows

      -- Cloudflare closes connections that stay silent for 100 seconds.
      keepAlive = forever (threadDelay 30000000 >> locked (WS.sendPing connection B.empty))

      receive = forever $
        WS.receiveDataMessage connection >>= \case
          WS.Binary bytes -> readIORef attachment >>= mapM_ (\(_, pty, _) -> Pty.writeInput pty (BL.toStrict bytes))
          WS.Text bytes _ -> either (reply . Problem . T.pack) perform (eitherDecode bytes)

  T.putStrLn (user <> " connected")
  result <-
    try (bracket (forkIO (handle connectionLost keepAlive)) killThread (const (sendList >> receive)))
      `finally` (writeIORef closed True >> detach)
  T.putStrLn (user <> " disconnected")
  case result of
    Left (_ :: WS.ConnectionException) -> pure ()
    Right () -> pure ()
