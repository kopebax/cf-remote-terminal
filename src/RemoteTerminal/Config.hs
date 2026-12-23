-- | The configuration file and its validation.
module RemoteTerminal.Config
  ( Config (..)
  , defaultConfigPath
  , loadConfig
  , parseConfig
  ) where

import Data.Aeson (FromJSON (..), eitherDecodeStrict, withObject, (.!=), (.:), (.:?))
import Data.Bifunctor (first)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.Char (isAsciiLower, isDigit)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Network.URI (URI (..), URIAuth (..), parseURI)
import System.Directory (XdgDirectory (XdgConfig), doesDirectoryExist, doesFileExist, getHomeDirectory, getXdgDirectory)

data Config = Config
  { port :: Int
  , teamDomain :: Text
  -- ^ For example @myteam.cloudflareaccess.com@.
  , audience :: Text
  -- ^ The AUD tag of the Access application.
  , allowedOrigins :: [Text]
  , directory :: FilePath
  -- ^ Where new sessions start.
  , command :: Maybe Text
  -- ^ What new sessions run; the tmux default shell when absent.
  , mouse :: Bool
  -- ^ Turn on the tmux mouse mode in sessions created from the browser.
  }
  deriving (Eq, Show)

instance FromJSON Config where
  parseJSON = withObject "configuration" $ \o ->
    Config
      <$> o .:? "port" .!= 8787
      <*> (cleanDomain <$> o .: "accessTeamDomain")
      <*> (T.strip <$> o .: "accessAudience")
      <*> o .: "allowedOrigins"
      <*> o .:? "directory" .!= "~"
      <*> o .:? "command"
      <*> o .:? "mouse" .!= True
    where
      cleanDomain = T.dropWhileEnd (== '/') . stripScheme . T.toLower . T.strip
      stripScheme t = fromMaybe t (T.stripPrefix "https://" t)

defaultConfigPath :: IO FilePath
defaultConfigPath = getXdgDirectory XdgConfig "cf-remote-terminal/config.json"

-- | Reads and validates the file, expands @~@ and checks the start directory.
loadConfig :: FilePath -> IO (Either Text Config)
loadConfig path =
  doesFileExist path >>= \case
    False -> pure (Left ("There is no configuration file at " <> T.pack path <> "."))
    True ->
      parseConfig <$> B.readFile path >>= \case
        Left problem -> pure (Left (T.pack path <> ": " <> problem))
        Right config -> do
          home <- getHomeDirectory
          let expanded = case directory config of
                "~" -> home
                '~' : '/' : rest -> home <> "/" <> rest
                other -> other
          exists <- doesDirectoryExist expanded
          pure $
            if exists
              then Right config {directory = expanded}
              else Left ("directory does not exist: " <> T.pack expanded)

parseConfig :: ByteString -> Either Text Config
parseConfig bytes = do
  config <- first T.pack (eitherDecodeStrict bytes)
  check (port config > 0 && port config < 65536) "port must be between 1 and 65535."
  check (validTeam (teamDomain config)) "accessTeamDomain must look like myteam.cloudflareaccess.com."
  check (not (T.null (audience config))) "accessAudience must be the AUD tag of your Access application."
  check (not (null (allowedOrigins config))) "allowedOrigins must contain the address of your Worker."
  origins <- traverse origin (allowedOrigins config)
  pure config {allowedOrigins = origins}
  where
    check ok problem = if ok then Right () else Left problem
    validTeam domain = case T.stripSuffix ".cloudflareaccess.com" domain of
      Just team -> not (T.null team) && T.all (\c -> isAsciiLower c || isDigit c || c == '-') team
      Nothing -> False

-- | Browsers send origins in lower case and without a path.
origin :: Text -> Either Text Text
origin value = case parseURI (T.unpack value) of
  Just (URI scheme (Just (URIAuth "" host uriPort)) path "" "")
    | path `elem` ["", "/"]
    , not (null host)
    , scheme == "https:" || (scheme == "http:" && host `elem` ["localhost", "127.0.0.1"]) ->
        Right (T.toLower (T.pack (scheme <> "//" <> host <> uriPort)))
  _ -> Left ("allowedOrigins: " <> value <> " is not an origin such as https://console.example.com.")
