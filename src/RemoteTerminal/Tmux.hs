-- | Listing and changing tmux sessions through the tmux command.
module RemoteTerminal.Tmux
  ( Session (..)
  , SessionId
  , Size (..)
  , Window (..)
  , WindowAction (..)
  , WindowId
  , attachArguments
  , createSession
  , killSession
  , listSessions
  , listWindows
  , parseSessions
  , parseWindows
  , performOnWindow
  , renameSession
  , sessionId
  , tmuxEnvironment
  , tmuxVersion
  , validName
  , windowId
  ) where

import Control.Exception (IOException, try)
import Control.Monad (void, when)
import Data.Aeson (ToJSON (..), object, (.=))
import Data.Bifunctor (first)
import Data.Char (isAlphaNum, isDigit)
import Data.List (sortOn)
import Data.Maybe (mapMaybe)
import Data.Ord (Down (..))
import Data.Text (Text)
import Data.Text qualified as T
import System.Environment (getEnvironment)
import System.Exit (ExitCode (..))
import System.IO.Error (isDoesNotExistError)
import System.Process (CreateProcess (..), proc, readCreateProcessWithExitCode)
import Text.Read (readMaybe)

-- | The id tmux gives a session, such as @$3@. It survives renaming.
newtype SessionId = SessionId Text
  deriving (Eq, Show)

sessionId :: Text -> Maybe SessionId
sessionId value = case T.uncons value of
  Just ('$', digits) | not (T.null digits), T.all isDigit digits -> Just (SessionId value)
  _ -> Nothing

data Session = Session
  { identifier :: SessionId
  , created :: Int
  , activity :: Int
  , clients :: Int
  , windows :: Int
  , name :: Text
  , running :: Text
  , path :: Text
  }
  deriving (Eq, Show)

instance ToJSON Session where
  toJSON s =
    let SessionId i = identifier s
     in object
          [ "id" .= i
          , "name" .= name s
          , "created" .= created s
          , "activity" .= activity s
          , "clients" .= clients s
          , "windows" .= windows s
          , "command" .= running s
          , "path" .= path s
          ]

data Size = Size {columns :: Int, rows :: Int}
  deriving (Eq, Show)

-- | Session names cannot contain colons, so everything before the command is
-- unambiguous; the path comes last because it may contain anything.
sessionFormat :: String
sessionFormat =
  "#{session_id}:#{session_created}:#{session_activity}:#{session_attached}:#{session_windows}"
    <> ":#{session_name}:#{pane_current_command}:#{pane_current_path}"

-- | Most recently used first.
parseSessions :: Text -> [Session]
parseSessions = sortOn (Down . activity) . mapMaybe (parse . T.splitOn ":") . T.lines
  where
    parse (i : c : a : n : w : label : program : rest) =
      Session <$> sessionId i <*> number c <*> number a <*> number n <*> number w
        <*> pure label
        <*> pure program
        <*> pure (T.intercalate ":" rest)
    parse _ = Nothing
    number = readMaybe . T.unpack

listSessions :: IO (Either Text [Session])
listSessions =
  tmux ["list-sessions", "-F", sessionFormat] >>= \case
    Left problem | any (`T.isInfixOf` problem) ["no server running", "error connecting", "no sessions"] -> pure (Right [])
    result -> pure (parseSessions <$> result)

-- | Letters, digits, spaces, hyphens and underscores. tmux gives a meaning to
-- colons and dots and expands @#@, so they are left out.
validName :: Text -> Either Text Text
validName raw
  | T.null label = Left "Enter a name."
  | T.length label > 60 = Left "The name is too long."
  | T.all allowed label = Right label
  | otherwise = Left "Use letters, digits, spaces, hyphens and underscores in the name."
  where
    label = T.strip raw
    allowed c = isAlphaNum c || c `elem` (" -_" :: String)

-- | Starts a detached session. An empty name lets tmux number it.
createSession :: FilePath -> Maybe Text -> Bool -> Text -> Size -> IO (Either Text SessionId)
createSession startDirectory program withMouse rawName size =
  case if T.null (T.strip rawName) then Right [] else (\n -> ["-s", T.unpack n]) <$> validName rawName of
    Left problem -> pure (Left problem)
    Right nameArguments -> do
      result <-
        tmux $
          ["new-session", "-d", "-P", "-F", "#{session_id}", "-c", startDirectory]
            <> ["-x", show (columns size), "-y", show (rows size)]
            <> nameArguments
            <> maybe [] (pure . T.unpack) program
      case result >>= maybe (Left "tmux returned no session id.") Right . sessionId . T.strip of
        Left problem -> pure (Left problem)
        Right new@(SessionId i) -> do
          when withMouse (void (tmux ["set-option", "-t", T.unpack i, "mouse", "on"]))
          pure (Right new)

renameSession :: SessionId -> Text -> IO (Either Text ())
renameSession (SessionId i) rawName = case validName rawName of
  Left problem -> pure (Left problem)
  Right new -> void <$> tmux ["rename-session", "-t", T.unpack i, "--", T.unpack new]

killSession :: SessionId -> IO (Either Text ())
killSession (SessionId i) = void <$> tmux ["kill-session", "-t", T.unpack i]

-- | The id tmux gives a window, such as @\@3@.
newtype WindowId = WindowId Text
  deriving (Eq, Show)

windowId :: Text -> Maybe WindowId
windowId value = case T.uncons value of
  Just ('@', digits) | not (T.null digits), T.all isDigit digits -> Just (WindowId value)
  _ -> Nothing

data Window = Window
  { window :: WindowId
  , index :: Int
  , active :: Bool
  , zoomed :: Bool
  , panes :: Int
  , title :: Text
  }
  deriving (Eq, Show)

instance ToJSON Window where
  toJSON w =
    let WindowId i = window w
     in object ["id" .= i, "index" .= index w, "active" .= active w, "zoomed" .= zoomed w, "panes" .= panes w, "name" .= title w]

-- | Actions without a window apply to the active window or pane of the session.
data WindowAction
  = NewWindow
  | SelectWindow WindowId
  | RenameWindow WindowId Text
  | CloseWindow WindowId
  | SplitRight
  | SplitDown
  | NextPane
  | ZoomPane
  | ClosePane
  deriving (Eq, Show)

listWindows :: SessionId -> IO (Either Text [Window])
listWindows (SessionId i) = fmap parseWindows <$> tmux ["list-windows", "-t", T.unpack i, "-F", format]
  where
    format = "#{window_id}:#{window_index}:#{window_active}:#{window_zoomed_flag}:#{window_panes}:#{window_name}"

parseWindows :: Text -> [Window]
parseWindows = mapMaybe (parse . T.splitOn ":") . T.lines
  where
    parse (i : n : a : z : p : rest) =
      Window <$> windowId i <*> number n <*> pure (a == "1") <*> pure (z == "1") <*> number p <*> pure (T.intercalate ":" rest)
    parse _ = Nothing
    number = readMaybe . T.unpack

performOnWindow :: SessionId -> WindowAction -> IO (Either Text ())
performOnWindow (SessionId session) = \case
  NewWindow -> run ("new-window" : here <> samePath)
  SelectWindow w -> run ("select-window" : at w)
  RenameWindow w rawName -> case validName rawName of
    Left problem -> pure (Left problem)
    Right new -> run ("rename-window" : at w <> ["--", T.unpack new])
  CloseWindow w -> run ("kill-window" : at w)
  SplitRight -> run (["split-window", "-h"] <> here <> samePath)
  SplitDown -> run (["split-window", "-v"] <> here <> samePath)
  NextPane -> run ["select-pane", "-t", T.unpack session <> ":.+"]
  ZoomPane -> run (["resize-pane", "-Z"] <> here)
  ClosePane -> run ("kill-pane" : here)
  where
    run = fmap void . tmux
    here = ["-t", T.unpack session <> ":"]
    at (WindowId w) = ["-t", T.unpack w]
    samePath = ["-c", "#{pane_current_path}"]

attachArguments :: SessionId -> [String]
attachArguments (SessionId i) = ["-u", "attach-session", "-t", T.unpack i]

tmuxVersion :: IO (Either Text Text)
tmuxVersion = fmap T.strip <$> tmux ["-V"]

-- | Without TMUX, so that the backend also works when started inside tmux.
tmuxEnvironment :: IO [(String, String)]
tmuxEnvironment = do
  inherited <- filter ((`notElem` ["TMUX", "TMUX_PANE", "TERM", "COLORTERM"]) . fst) <$> getEnvironment
  pure (("TERM", "xterm-256color") : ("COLORTERM", "truecolor") : inherited)

tmux :: [String] -> IO (Either Text Text)
tmux arguments = do
  environment <- tmuxEnvironment
  result <- try (readCreateProcessWithExitCode (proc "tmux" ("-u" : arguments)) {env = Just environment} "")
  pure $ first ("tmux: " <>) $ case result of
    Left e
      | isDoesNotExistError e -> Left "the program is not installed or not in PATH."
      | otherwise -> Left (T.pack (show (e :: IOException)))
    Right (ExitSuccess, out, _) -> Right (T.pack out)
    Right (ExitFailure _, _, err) -> Left (T.strip (T.pack err))
