# hs-web-terminal

A web shell in Haskell: a terminal in the browser ([xterm.js](https://xtermjs.org/)),
backed by a real pseudo terminal on the server, connected over a single WebSocket.

```sh
cabal run wesh                                         # bash on http://127.0.0.1:3000
cabal run wesh -- -- docker exec -it my-container sh   # any command after --
cabal test
```

Requires GHC 9.12 (tested with 9.12.4) and cabal. Run from the repository root
so the server finds `static/` (or pass `--static DIR`).

**There is no authentication.** Read the security section of
[OVERVIEW.md](OVERVIEW.md) before exposing it beyond localhost.

See [OVERVIEW.md](OVERVIEW.md) for how it works, the wire protocol, known
issues, and notes on using it for per-user Docker consoles.

Losely inspired by [haskell-webshell](https://github.com/lehins/haskell-webshell).
