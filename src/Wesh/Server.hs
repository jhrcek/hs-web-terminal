{-# LANGUAGE OverloadedStrings #-}

{- | The WAI application: static files for the browser plus a WebSocket
endpoint at @/ws@ that starts a terminal session per connection.
-}
module Wesh.Server
    ( Config (..)
    , app
    , originAllowed
    , parseTermSize
    ) where

import Control.Monad (join)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BS8
import Data.Maybe (fromMaybe)
import Network.HTTP.Types (parseQuery)
import Network.Wai (Application)
import Network.Wai.Application.Static (defaultFileServerSettings, staticApp)
import Network.Wai.Handler.WebSockets (websocketsOr)
import Network.WebSockets qualified as WS

import Wesh.Session

data Config = Config
    { cfgCommand :: Command
    -- ^ What to run for each session.
    , cfgStaticDir :: FilePath
    -- ^ Directory with index.html and friends.
    , cfgAllowedOrigins :: [ByteString]
    {- ^ Extra origins (e.g. @https://app.example.com@) allowed to open a
    session, in addition to the server's own origin.
    -}
    , cfgLog :: String -> IO ()
    }

app :: Config -> Application
app cfg = websocketsOr connOptions (wsApp cfg) (staticApp (defaultFileServerSettings (cfgStaticDir cfg)))
  where
    connOptions =
        WS.defaultConnectionOptions
            { -- Input is keystrokes and pastes; there is no reason to buffer huge
              -- messages in memory.
              WS.connectionMessageDataSizeLimit = WS.SizeLimit (1024 * 1024)
            }

wsApp :: Config -> WS.ServerApp
wsApp Config{cfgCommand, cfgAllowedOrigins, cfgLog} pending
    | path /= "/ws" = WS.rejectRequestWith pending notFound
    | not (originAllowed cfgAllowedOrigins headers) = do
        cfgLog $ "rejected websocket from origin " <> show (lookup "Origin" headers)
        WS.rejectRequestWith pending forbidden
    | otherwise = do
        conn <- WS.acceptRequest pending
        -- Periodic pings keep idle sessions alive behind proxies and load
        -- balancers, which tend to drop silent connections after ~60s.
        WS.withPingThread conn 30 (pure ()) $
            runSession cfgLog cfgCommand (parseTermSize query) conn
  where
    request = WS.pendingRequest pending
    headers = WS.requestHeaders request
    (path, query) = BS.break (== 0x3f) (WS.requestPath request) -- '?'
    notFound = WS.defaultRejectRequest{WS.rejectCode = 404, WS.rejectMessage = "Not Found"}
    forbidden = WS.defaultRejectRequest{WS.rejectCode = 403, WS.rejectMessage = "Forbidden origin"}

{- | Initial terminal size from @?cols=..&rows=..@, so the process starts with
the right size instead of being resized right after it started drawing.
-}
parseTermSize :: ByteString -> TermSize
parseTermSize query =
    fromMaybe (TermSize 80 24) $ do
        cols <- param "cols"
        rows <- param "rows"
        mkTermSize cols rows
  where
    param key = readInt =<< join (lookup key (parseQuery query))
    readInt bs = case BS8.readInt bs of
        Just (n, rest) | BS.null rest -> Just n
        _ -> Nothing

{- | Browsers always send an @Origin@ header on WebSocket handshakes, and the
WebSocket protocol is not subject to CORS. Without this check any web page
the user visits could open a shell on their behalf (cross-site WebSocket
hijacking). Non-browser clients send no Origin and are let through.
-}
originAllowed :: [ByteString] -> WS.Headers -> Bool
originAllowed extra headers = case lookup "Origin" headers of
    Nothing -> True
    Just origin ->
        origin `elem` extra
            || Just (stripScheme origin) == lookup "Host" headers
  where
    stripScheme o = case BS.breakSubstring "://" o of
        (_, rest) | not (BS.null rest) -> BS.drop 3 rest
        _ -> o
