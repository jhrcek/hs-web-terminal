module Main (main) where

import Data.ByteString.Char8 qualified as BS8
import Data.String (fromString)
import Network.Wai.Handler.Warp qualified as Warp
import Options.Applicative
import System.IO (BufferMode (LineBuffering), hPutStrLn, hSetBuffering, stderr)

import Wesh.Server
import Wesh.Session

data Options = Options
    { optPort :: Int
    , optHost :: String
    , optStatic :: FilePath
    , optOrigins :: [String]
    , optCommand :: [String]
    }

optionsParser :: Parser Options
optionsParser =
    Options
        <$> option auto (long "port" <> short 'p' <> metavar "PORT" <> value 3000 <> showDefault <> help "Port to listen on")
        <*> strOption (long "host" <> metavar "HOST" <> value "127.0.0.1" <> showDefault <> help "Interface to bind to")
        <*> strOption (long "static" <> metavar "DIR" <> value "static" <> showDefault <> help "Directory with the browser files")
        <*> many
            ( strOption
                ( long "allow-origin"
                    <> metavar "ORIGIN"
                    <> help "Additional origin (e.g. https://app.example.com) allowed to open sessions; repeatable"
                )
            )
        <*> many (strArgument (metavar "-- COMMAND [ARG...]" <> help "Command to run per session (default: bash)"))

main :: IO ()
main = do
    opts <-
        execParser $
            info
                (optionsParser <**> helper)
                ( fullDesc
                    <> header "wesh - web shell"
                    <> progDesc "Serve a browser terminal; each WebSocket connection runs COMMAND in a fresh pty."
                    <> noIntersperse
                )
    hSetBuffering stderr LineBuffering
    let logMsg = hPutStrLn stderr . ("[wesh] " <>)
        cmd = case optCommand opts of
            [] -> Command "bash" []
            c : args -> Command c args
        cfg =
            Config
                { cfgCommand = cmd
                , cfgStaticDir = optStatic opts
                , cfgAllowedOrigins = map BS8.pack (optOrigins opts)
                , cfgLog = logMsg
                }
        settings =
            Warp.setPort (optPort opts) $
                Warp.setHost (fromString (optHost opts)) $
                    Warp.setBeforeMainLoop
                        (logMsg $ "listening on http://" <> optHost opts <> ":" <> show (optPort opts))
                        Warp.defaultSettings
    Warp.runSettings settings (app cfg)
