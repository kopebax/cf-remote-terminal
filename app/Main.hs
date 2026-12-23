module Main (main) where

import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as T
import Data.Version (showVersion)
import GHC.IO.Encoding (setLocaleEncoding, utf8)
import Options.Applicative
import Paths_cf_remote_terminal (version)
import RemoteTerminal.Access (Policy (..), fetchKeys, newKeyStore, verifyWith)
import RemoteTerminal.Bundle (bundle)
import RemoteTerminal.Config (Config (audience, teamDomain), defaultConfigPath, loadConfig)
import RemoteTerminal.Server (serve)
import RemoteTerminal.Tmux (tmuxVersion)
import System.Exit (exitFailure)
import System.IO (BufferMode (LineBuffering), hSetBuffering, stderr, stdout)

data Command
  = Serve (Maybe FilePath)
  | Check (Maybe FilePath)
  | Bundle

main :: IO ()
main = do
  setLocaleEncoding utf8
  hSetBuffering stdout LineBuffering
  execParser (info (commands <**> simpleVersioner (showVersion version) <**> helper) description) >>= \case
    Serve path -> do
      config <- load path
      _ <- tmuxVersion >>= orExit
      keys <- newKeyStore (fetchKeys (teamDomain config))
      serve config (verifyWith keys (policy config))
    Check path -> do
      config <- load path
      T.putStrLn "Configuration: ok"
      tmuxVersion >>= orExit >>= T.putStrLn . ("tmux: " <>)
      keys <- fetchKeys (teamDomain config)
      T.putStrLn ("Access signing keys: " <> T.pack (show (length keys)))
    Bundle -> do
      bundle "frontend" >>= T.writeFile "worker.js"
      T.putStrLn "Wrote worker.js"
  where
    description = fullDesc <> progDesc "Your tmux sessions in a browser, behind Cloudflare Access"
    policy config = Policy {issuer = "https://" <> teamDomain config, expectedAudience = audience config}

commands :: Parser Command
commands =
  hsubparser
    ( command' "serve" (Serve <$> configOption) "Run the backend"
        <> command' "check" (Check <$> configOption) "Check the configuration, tmux and the Access keys"
        <> command' "bundle" (pure Bundle) "Rebuild worker.js from frontend/ (run in the repository)"
    )
  where
    command' name parser text = Options.Applicative.command name (info parser (progDesc text))
    configOption =
      optional . strOption $
        long "config" <> metavar "FILE" <> help "Default: ~/.config/cf-remote-terminal/config.json"

load :: Maybe FilePath -> IO Config
load path = maybe defaultConfigPath pure path >>= loadConfig >>= orExit

orExit :: Either Text a -> IO a
orExit = either (\problem -> T.hPutStrLn stderr problem >> exitFailure) pure
