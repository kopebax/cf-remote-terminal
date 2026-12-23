-- | Control messages between the browser and the backend. They travel as JSON in
-- text frames; binary frames carry terminal input and output.
module RemoteTerminal.Protocol
  ( Reply (..)
  , Request (..)
  ) where

import Data.Aeson (FromJSON (..), ToJSON (..), object, withObject, (.:), (.=))
import Data.Text (Text)
import RemoteTerminal.Tmux (Session, SessionId, Size (..), Window, WindowAction (..), sessionId, windowId)

data Request
  = List
  | Attach SessionId Size
  | Create Text Size
  | Rename SessionId Text
  | Kill SessionId
  | Detach
  | Resize Size
  | ListWindows
  | OnWindow WindowAction
  deriving (Eq, Show)

instance FromJSON Request where
  parseJSON = withObject "request" $ \o -> do
    let target = o .: "id" >>= maybe (fail "invalid session id") pure . sessionId
        targetWindow = o .: "id" >>= maybe (fail "invalid window id") pure . windowId
        size = Size <$> (o .: "cols" >>= within 2 500) <*> (o .: "rows" >>= within 2 300)
    o .: "type" >>= \case
      "list" -> pure List
      "attach" -> Attach <$> target <*> size
      "create" -> Create <$> o .: "name" <*> size
      "rename" -> Rename <$> target <*> o .: "name"
      "kill" -> Kill <$> target
      "detach" -> pure Detach
      "resize" -> Resize <$> size
      "windows" -> pure ListWindows
      "new-window" -> pure (OnWindow NewWindow)
      "select-window" -> OnWindow . SelectWindow <$> targetWindow
      "rename-window" -> OnWindow <$> (RenameWindow <$> targetWindow <*> o .: "name")
      "close-window" -> OnWindow . CloseWindow <$> targetWindow
      "split-right" -> pure (OnWindow SplitRight)
      "split-down" -> pure (OnWindow SplitDown)
      "next-pane" -> pure (OnWindow NextPane)
      "zoom-pane" -> pure (OnWindow ZoomPane)
      "close-pane" -> pure (OnWindow ClosePane)
      other -> fail ("unknown request " <> show (other :: Text))
    where
      within low high n
        | n >= low && n <= high = pure (n :: Int)
        | otherwise = fail "terminal size out of range"

data Reply
  = Sessions [Session]
  | Windows [Window]
  | Attached Session
  | Detached
  | Problem Text

instance ToJSON Reply where
  toJSON = \case
    Sessions list -> object ["type" .= t "sessions", "sessions" .= list]
    Windows list -> object ["type" .= t "windows", "windows" .= list]
    Attached session -> object ["type" .= t "attached", "session" .= session]
    Detached -> object ["type" .= t "detached"]
    Problem message -> object ["type" .= t "error", "message" .= message]
    where
      t = id :: Text -> Text
