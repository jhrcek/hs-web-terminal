{-# LANGUAGE OverloadedStrings #-}

{- | One terminal session: a child process attached to a pseudo terminal (pty),
bridged to a single WebSocket connection.

Wire protocol (one WebSocket per session):

* server -> client: /binary/ frames with raw pty output bytes.
* client -> server: /binary/ frames with raw keyboard input bytes, and
  /text/ frames with JSON control messages, see 'ClientMessage'.

Output is sent as binary frames on purpose: the pty hands us arbitrary byte
chunks which may split a multi-byte UTF-8 character, and browsers abort the
connection on invalid UTF-8 in a text frame.
-}
module Wesh.Session
    ( Command (..)
    , TermSize (..)
    , mkTermSize
    , ClientMessage (..)
    , runSession
    ) where

import Control.Concurrent.Async (race)
import Control.Exception
import Control.Monad (forever, unless, void)
import Data.Aeson (FromJSON (..), eitherDecode, withObject, (.:))
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Network.WebSockets qualified as WS
import System.Environment (getEnvironment)
import System.Exit (ExitCode)
import System.Posix.Pty
import System.Posix.Signals (sigHUP, sigKILL, signalProcessGroup)
import System.Process (ProcessHandle, getPid, waitForProcess)
import System.Timeout (timeout)

-- | The program to run for every session.
data Command = Command
    { cmdPath :: FilePath
    -- ^ Executable, looked up in @PATH@.
    , cmdArgs :: [String]
    }
    deriving (Eq, Show)

-- | Terminal size in character cells.
data TermSize = TermSize
    { tsCols :: !Int
    , tsRows :: !Int
    }
    deriving (Eq, Show)

-- | Validate a terminal size (the kernel stores it as two @unsigned short@s).
mkTermSize :: Int -> Int -> Maybe TermSize
mkTermSize cols rows
    | valid cols && valid rows = Just (TermSize cols rows)
    | otherwise = Nothing
  where
    valid n = n >= 1 && n <= 1000

-- | Control messages sent by the browser as JSON text frames.
newtype ClientMessage
    = -- | @{"type": "resize", "cols": 120, "rows": 40}@
      Resize TermSize
    deriving (Eq, Show)

instance FromJSON ClientMessage where
    parseJSON = withObject "ClientMessage" $ \o -> do
        ty <- o .: "type"
        case ty :: Text of
            "resize" -> do
                cols <- o .: "cols"
                rows <- o .: "rows"
                maybe (fail "terminal size out of range") (pure . Resize) (mkTermSize cols rows)
            _ -> fail $ "unknown message type: " <> T.unpack ty

{- | Spawn the command in a fresh pty and pump bytes between it and the socket
until either side goes away. The child is always cleaned up on exit.
-}
runSession :: (String -> IO ()) -> Command -> TermSize -> WS.Connection -> IO ()
runSession logMsg Command{cmdPath, cmdArgs} TermSize{tsCols, tsRows} conn = do
    -- spawnWithPty replaces the whole environment when given one; we inherit
    -- ours but make sure TERM matches what xterm.js emulates.
    env <- Map.toList . Map.insert "TERM" "xterm-256color" . Map.fromList <$> getEnvironment
    bracket (spawnWithPty (Just env) True cmdPath cmdArgs (tsCols, tsRows)) cleanup $ \(pty, _) -> do
        logMsg $ "session started: " <> unwords (cmdPath : cmdArgs)
        result <- try $ race (ptyToSocket pty) (socketToPty pty)
        case result of
            -- The pty was closed: the process exited. Tell the client and do a clean
            -- WebSocket close handshake.
            Right (Left ()) -> do
                WS.sendClose conn ("process exited" :: Text)
                drainUntilClosed
            Right (Right ()) -> pure () -- unreachable: socketToPty loops until it throws
            -- Client went away (close frame, TCP reset, ...). Cancellation of this
            -- thread (async exceptions) is not ours to swallow.
            Left (e :: SomeException)
                | Just (_ :: SomeAsyncException) <- fromException e -> throwIO e
                | otherwise -> logMsg $ "connection ended: " <> displayException e
  where
    ptyToSocket :: Pty -> IO ()
    ptyToSocket pty = do
        -- Wait in the IO manager rather than blocking in read(2): a thread stuck
        -- in a foreign call cannot be cancelled by 'race'.
        threadWaitReadPty pty
        -- In packet mode the pty interleaves "control" packets with data; we
        -- don't need them. An IOException means the slave side is gone (EIO).
        r <- try (tryReadPty pty)
        case r of
            Left (_ :: IOException) -> pure ()
            Right (Left _controlCodes) -> ptyToSocket pty
            Right (Right bytes) -> do
                unless (BS.null bytes) $ WS.sendBinaryData conn bytes
                ptyToSocket pty

    socketToPty :: Pty -> IO ()
    socketToPty pty = forever $ do
        msg <- WS.receiveDataMessage conn
        case msg of
            -- If the child is already gone the write may fail with EIO; ptyToSocket
            -- notices that too and ends the session, so just drop the input.
            WS.Binary bytes -> ignoreErrors $ writePty pty (BL.toStrict bytes)
            WS.Text json _ -> case eitherDecode json of
                -- A failed resize is not worth killing the session over.
                Right (Resize TermSize{tsCols = c, tsRows = r}) ->
                    handle (\(e :: IOException) -> logMsg $ "resize failed: " <> show e) $
                        resizePty pty (c, r)
                Left err -> logMsg $ "ignoring bad control message: " <> err

    -- After we sent a close frame the client answers with its own; receiving
    -- it surfaces as an exception. Don't wait forever for a misbehaving client.
    drainUntilClosed =
        void . timeout 1_000_000 . handle (\(_ :: WS.ConnectionException) -> pure ()) $
            forever (WS.receiveDataMessage conn)

    cleanup :: (Pty, ProcessHandle) -> IO ()
    cleanup (pty, ph) = do
        -- The child is a session leader (forkpty does setsid), so its pid is
        -- also its process group id. SIGHUP is what a real terminal sends when
        -- it is closed; interactive shells ignore SIGTERM but not SIGHUP, and
        -- they forward it to their jobs.
        mpid <- getPid ph
        mapM_ (ignoreErrors . signalProcessGroup sigHUP) mpid
        closePty pty
        exited <- timeout 3_000_000 (waitForChild ph)
        code <- case exited of
            Just code -> pure code
            Nothing -> do
                mapM_ (ignoreErrors . signalProcessGroup sigKILL) mpid
                waitForChild ph
        logMsg $ "session ended: " <> either (const "killed by SIGINT") show code

    -- posix-pty creates the handle with delegate_ctlc, which makes
    -- waitForProcess throw UserInterrupt if the child died of SIGINT. Catch
    -- only that: a blanket catch would also swallow the Timeout exception
    -- that 'timeout' uses above, and the SIGKILL fallback would never run.
    waitForChild :: ProcessHandle -> IO (Either () ExitCode)
    waitForChild = tryJust (\e -> if e == UserInterrupt then Just () else Nothing) . waitForProcess

    ignoreErrors :: IO () -> IO ()
    ignoreErrors = handle (\(_ :: IOException) -> pure ())
