-- | Puts the files from @frontend/@ into the single @worker.js@ that is pasted
-- into the Cloudflare dashboard.
module RemoteTerminal.Bundle (bundle) where

import Crypto.Hash (Digest, SHA256, hash)
import Data.Aeson (object, (.=))
import Data.Aeson.Key qualified as Key
import Data.Aeson.Text (encodeToLazyText)
import Data.ByteString qualified as B
import Data.ByteString.Base64 qualified as Base64
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding (decodeUtf8)
import Data.Text.Lazy qualified as TL
import System.FilePath ((</>))

data Encoding = Plain | Base64
  deriving (Eq)

assets :: [(Text, FilePath, Text, Encoding)]
assets =
  [ ("/", "index.html", "text/html; charset=utf-8", Plain)
  , ("/style.css", "style.css", "text/css; charset=utf-8", Plain)
  , ("/app.js", "app.js", "text/javascript; charset=utf-8", Plain)
  , ("/icon.svg", "icon.svg", "image/svg+xml", Plain)
  , ("/dm-sans.woff2", "dm-sans.woff2", "font/woff2", Base64)
  ]

-- | The text of @worker.js@. @__VERSION__@ in the page becomes a hash of all
-- files, so browsers never mix versions from their cache.
bundle :: FilePath -> IO Text
bundle frontend = do
  template <- decodeUtf8 <$> B.readFile (frontend </> "worker.template.js")
  files <- mapM (\(_, file, _, _) -> B.readFile (frontend </> file)) assets
  let version = T.take 10 (T.pack (show (hash (B.concat files) :: Digest SHA256)))
      entry (route, _, contentType, encoding) bytes =
        Key.fromText route
          .= object
            [ "type" .= contentType
            , "base64" .= (encoding == Base64)
            , "body" .= case encoding of
                Plain -> T.replace "__VERSION__" version (decodeUtf8 bytes)
                Base64 -> decodeUtf8 (Base64.encode bytes)
            ]
      json = TL.toStrict (encodeToLazyText (object (zipWith entry assets files)))
  pure (T.replace "__ASSETS__" json template)
