{-# LANGUAGE CApiFFI #-}

-- | A program running in its own pseudo-terminal.
module RemoteTerminal.Pty
  ( Pty
  , close
  , open
  , readOutput
  , resize
  , writeInput
  ) where

import Control.Exception (IOException, try)
import Control.Monad (void)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Foreign.C.Error (throwErrnoIfMinus1_)
import Foreign.C.Types (CInt (..), CULong (..), CUShort)
import Foreign.Marshal.Array (withArray)
import Foreign.Ptr (Ptr)
import RemoteTerminal.Tmux (Size (..))
import System.IO (BufferMode (NoBuffering), Handle, hClose, hSetBinaryMode, hSetBuffering)
import System.Posix.IO (FdOption (CloseOnExec), dup, fdToHandle, setFdOption)
import System.Posix.Terminal (openPseudoTerminal)
import System.Posix.Types (Fd (..))
import System.Process (CreateProcess (..), ProcessHandle, StdStream (UseHandle), createProcess, proc, terminateProcess, waitForProcess)

data Pty = Pty
  { descriptor :: Fd
  -- ^ Owned by 'output'.
  , output :: Handle
  , input :: Handle
  , process :: ProcessHandle
  }

-- | setsid makes the terminal the controlling one, which is what delivers
-- window size changes to the program.
open :: [(String, String)] -> Size -> FilePath -> [String] -> IO Pty
open environment size program arguments = do
  (master, slave) <- openPseudoTerminal
  writer <- dup master
  mapM_ (\fd -> setFdOption fd CloseOnExec True) [master, writer]
  setSize master size
  terminal <- fdToHandle slave
  (_, _, _, handle) <-
    createProcess
      (proc "setsid" ("--ctty" : program : arguments))
        { std_in = UseHandle terminal
        , std_out = UseHandle terminal
        , std_err = UseHandle terminal
        , env = Just environment
        , close_fds = True
        }
  Pty master <$> raw master <*> raw writer <*> pure handle
  where
    raw fd = do
      h <- fdToHandle fd
      hSetBinaryMode h True
      hSetBuffering h NoBuffering
      pure h

-- | Waits for output. Empty once the program has ended.
readOutput :: Pty -> IO ByteString
readOutput pty = either ended id <$> try (B.hGetSome (output pty) 32768)
  where
    -- Linux reports EIO when the other side of the terminal is gone.
    ended :: IOException -> ByteString
    ended _ = B.empty

writeInput :: Pty -> ByteString -> IO ()
writeInput pty = ignoringErrors . B.hPut (input pty)

-- | Must not run at the same time as, or after, 'close'.
resize :: Pty -> Size -> IO ()
resize pty = ignoringErrors . setSize (descriptor pty)

-- | Ends the program. The given action runs between the end of the program and
-- closing the terminal; use it to wait for the thread that calls 'readOutput'.
close :: Pty -> IO () -> IO ()
close pty waitForReader = do
  terminateProcess (process pty)
  void (waitForProcess (process pty))
  waitForReader
  ignoringErrors (hClose (input pty))
  ignoringErrors (hClose (output pty))

ignoringErrors :: IO () -> IO ()
ignoringErrors action = void (try action :: IO (Either IOException ()))

setSize :: Fd -> Size -> IO ()
setSize (Fd fd) size =
  withArray [fromIntegral (rows size), fromIntegral (columns size), 0, 0] $
    throwErrnoIfMinus1_ "TIOCSWINSZ" . ioctl fd setWindowSize

foreign import capi "sys/ioctl.h ioctl"
  ioctl :: CInt -> CULong -> Ptr CUShort -> IO CInt

foreign import capi "sys/ioctl.h value TIOCSWINSZ"
  setWindowSize :: CULong
