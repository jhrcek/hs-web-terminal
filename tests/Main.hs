{-# LANGUAGE OverloadedStrings #-}

module Main (main) where

import Control.Concurrent (threadDelay)
import Control.Exception (IOException, SomeException, try)
import Data.Aeson (decode)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BS8
import Data.Maybe (isJust)
import Network.Wai.Handler.Warp qualified as Warp
import Network.WebSockets qualified as WS
import System.Posix.Signals (nullSignal, signalProcess)
import System.Posix.Types (ProcessID)
import System.Timeout (timeout)
import Test.Hspec

import Wesh.Server
import Wesh.Session

main :: IO ()
main = hspec $ do
    describe "ClientMessage" $ do
        it "parses resize" $
            decode "{\"type\":\"resize\",\"cols\":120,\"rows\":40}"
                `shouldBe` Just (Resize (TermSize 120 40))
        it "rejects out of range sizes" $
            (decode "{\"type\":\"resize\",\"cols\":0,\"rows\":40}" :: Maybe ClientMessage)
                `shouldBe` Nothing
        it "rejects unknown types" $
            (decode "{\"type\":\"nope\"}" :: Maybe ClientMessage) `shouldBe` Nothing

    describe "parseTermSize" $ do
        it "reads cols and rows" $ parseTermSize "?cols=100&rows=30" `shouldBe` TermSize 100 30
        it "falls back to 80x24" $ do
            parseTermSize "" `shouldBe` TermSize 80 24
            parseTermSize "?cols=abc&rows=30" `shouldBe` TermSize 80 24
            parseTermSize "?cols=99999&rows=30" `shouldBe` TermSize 80 24

    describe "originAllowed" $ do
        let host = ("Host", "localhost:3000")
        it "allows clients without Origin" $ originAllowed [] [host] `shouldBe` True
        it "allows same origin" $
            originAllowed [] [host, ("Origin", "http://localhost:3000")] `shouldBe` True
        it "rejects other origins" $
            originAllowed [] [host, ("Origin", "https://evil.example")] `shouldBe` False
        it "allows configured origins" $
            originAllowed ["https://app.example"] [host, ("Origin", "https://app.example")]
                `shouldBe` True

    describe "session (end to end)" $ do
        -- Commands are chosen so that the echo of the typed input never matches
        -- what we wait for in the output.
        it "runs a shell with the requested size and follows resizes" $ withServer $ \port ->
            WS.runClient "127.0.0.1" port "/ws?cols=100&rows=30" $ \conn -> do
                WS.sendBinaryData conn ("stty size\n" :: ByteString)
                _ <- readUntil conn ("30 100" `BS.isInfixOf`)
                WS.sendTextData conn ("{\"type\":\"resize\",\"cols\":120,\"rows\":40}" :: ByteString)
                WS.sendBinaryData conn ("stty size\n" :: ByteString)
                _ <- readUntil conn ("40 120" `BS.isInfixOf`)
                pure ()

        it "gives the shell a controlling terminal" $ withServer $ \port ->
            WS.runClient "127.0.0.1" port "/ws" $ \conn -> do
                -- prints e.g. "pts/3", or "?" if the process has no controlling tty
                WS.sendBinaryData conn ("ps -o tty= -p $$\n" :: ByteString)
                _ <- readUntil conn ("pts/" `BS.isInfixOf`)
                pure ()

        it "closes the socket cleanly when the process exits" $ withServer $ \port ->
            WS.runClient "127.0.0.1" port "/ws" $ \conn -> do
                WS.sendBinaryData conn ("exit 3\n" :: ByteString)
                r <- timeout 5_000_000 (drain conn)
                case r of
                    Just (WS.CloseRequest 1000 reason) -> reason `shouldBe` "process exited"
                    other -> expectationFailure $ "expected close frame, got " <> show other

        it "kills the shell when the client disconnects" $ withServer $ \port -> do
            pid <- WS.runClient "127.0.0.1" port "/ws" $ \conn -> do
                WS.sendBinaryData conn ("echo P\"ID=$$\"\n" :: ByteString)
                out <- readUntil conn (isJust . findPid)
                -- Close like a browser does (close frame + wait for the reply). An
                -- abrupt TCP close is handled by the server too, but can't be tested
                -- in-process: the spawned shell inherits this client's socket, so the
                -- kernel would never send FIN.
                WS.sendClose conn ("bye" :: ByteString)
                _ <- timeout 5_000_000 (drain conn)
                maybe (fail "unreachable") pure (findPid out)
            gone <- waitUntilGone pid 50
            gone `shouldBe` True

        it "SIGKILLs a process that ignores SIGHUP" $
            withServerRunning (Command "sh" ["-c", "trap '' HUP; echo P\"ID=$$\"; sleep 1000"]) $ \port -> do
                pid <- WS.runClient "127.0.0.1" port "/ws" $ \conn -> do
                    out <- readUntil conn (isJust . findPid)
                    WS.sendClose conn ("bye" :: ByteString)
                    _ <- timeout 5_000_000 (drain conn)
                    maybe (fail "unreachable") pure (findPid out)
                -- cleanup waits 3s for SIGHUP to work before it sends SIGKILL
                gone <- waitUntilGone pid 60
                gone `shouldBe` True

        it "ends the session cleanly when the process dies of Ctrl-C" $
            withServerRunning (Command "cat" []) $ \port ->
                WS.runClient "127.0.0.1" port "/ws" $ \conn -> do
                    -- Give the child time to exec: a ^C that arrives between fork and
                    -- exec hits the GHC RTS signal handler inherited by the child and
                    -- is lost (see OVERVIEW.md, known issues).
                    threadDelay 300_000
                    WS.sendBinaryData conn ("\ETX" :: ByteString)
                    -- \^C, the tty turns it into SIGINT
                    r <- timeout 5_000_000 (drain conn)
                    case r of
                        Just (WS.CloseRequest 1000 _) -> pure ()
                        other -> expectationFailure $ "expected close frame, got " <> show other

        it "rejects a foreign Origin" $ withServer $ \port -> do
            r <-
                try $
                    WS.runClientWith "127.0.0.1" port "/ws" WS.defaultConnectionOptions [("Origin", "https://evil.example")] $
                        \_ -> pure ()
            case r of
                Left (_ :: SomeException) -> pure ()
                Right () -> expectationFailure "connection was accepted"

withServer :: (Int -> IO a) -> IO a
-- --norc/--noprofile: don't depend on the user's dotfiles
withServer = withServerRunning (Command "bash" ["--norc", "--noprofile"])

withServerRunning :: Command -> (Int -> IO a) -> IO a
withServerRunning command = Warp.testWithApplication (pure (app cfg))
  where
    cfg =
        Config
            { cfgCommand = command
            , cfgStaticDir = "static"
            , cfgAllowedOrigins = []
            , cfgLog = const (pure ())
            }

-- | Read output until the accumulated bytes satisfy the predicate.
readUntil :: WS.Connection -> (ByteString -> Bool) -> IO ByteString
readUntil conn done = timeout 5_000_000 (go "") >>= maybe (fail "timed out reading output") pure
  where
    go acc = do
        chunk <- WS.receiveData conn
        let acc' = acc <> chunk
        if done acc' then pure acc' else go acc'

-- | "PID=1234" followed by a line break.
findPid :: ByteString -> Maybe ProcessID
findPid out = case BS8.readInt (BS.drop 4 rest) of
    Just (n, r) | "\r" `BS.isPrefixOf` r -> Just (fromIntegral n)
    _ -> Nothing
  where
    rest = snd (BS.breakSubstring "PID=" out)

drain :: WS.Connection -> IO WS.ConnectionException
drain conn = do
    r <- try (WS.receiveDataMessage conn)
    case r of
        Left e -> pure e
        Right _ -> drain conn

waitUntilGone :: ProcessID -> Int -> IO Bool
waitUntilGone _ 0 = pure False
waitUntilGone pid n = do
    r <- try (signalProcess nullSignal pid)
    case r of
        Left (_ :: IOException) -> pure True
        Right () -> threadDelay 100_000 >> waitUntilGone pid (n - 1)
