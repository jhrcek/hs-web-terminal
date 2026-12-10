# hs-web-terminal – how it works

hs-web-terminal puts a real terminal in the browser. A small Haskell server starts a
program (by default `bash`) attached to a **pseudo terminal (pty)** and connects
it to an [xterm.js](https://xtermjs.org/) terminal in the page over **one
WebSocket**.

```
┌──────────── browser ────────────┐            ┌────────────── wesh server ──────────────┐
│                                 │            │                                         │
│  xterm.js  ── keystrokes ──────────binary───▶│  socketToPty ──write──▶ pty master      │
│  (render)  ◀── output bytes ───────binary────│  ptyToSocket ◀──read─── pty master      │
│  FitAddon  ── {"type":"resize"} ───text─────▶│  resizePty (TIOCSWINSZ → SIGWINCH)      │
│                                 │            │                           │             │
└─────────────────────────────────┘            │                       pty slave         │
                                               │                           │             │
                                               │          child process (bash, docker …) │
                                               └─────────────────────────────────────────┘
```

## Files

| Path | What it is |
| --- | --- |
| `app/Main.hs` | CLI (port, host, static dir, allowed origins, command), starts Warp. |
| `src/Wesh/Server.hs` | The WAI app: static files, `/ws` upgrade, **Origin check**, initial size from the query string. |
| `src/Wesh/Session.hs` | One session: spawn the command in a pty, pump bytes both ways, handle resize, clean up the process. Also defines the control-message JSON. |
| `static/index.html`, `static/wesh.js`, `static/wesh.css` | The browser client: xterm.js and its fit addon from a CDN (pinned, with SRI hashes) plus ~60 lines of glue. |
| `tests/Main.hs` | Unit tests (protocol, origin check) and end-to-end tests that run the real server, a WebSocket client and a real `bash` in a pty. |

Dependencies are deliberately few: `warp`/`wai`, `wai-websockets`/`websockets`,
`wai-app-static`, `posix-pty`, `aeson`, `async`, `optparse-applicative`.

## The protocol

There is a single endpoint, `GET /ws?cols=<n>&rows=<n>` (WebSocket upgrade).

| Direction | Frame type | Content |
| --- | --- | --- |
| server → browser | binary | Raw bytes read from the pty (program output, escape sequences). |
| browser → server | binary | Raw bytes to write to the pty (keystrokes, pastes, mouse reports), UTF-8 encoded. |
| browser → server | text | JSON control message. The only one is `{"type": "resize", "cols": 120, "rows": 40}`. |
| server → browser | close | Code 1000 with reason `process exited` when the program ends. |

Why binary frames for output: the pty hands over arbitrary chunks (up to 1 KiB
here), which often split a multi-byte UTF-8 character. A WebSocket *text* frame
must contain valid UTF-8, and browsers drop the connection when it doesn't.
xterm.js decodes UTF-8 across `write(Uint8Array)` calls, so binary output is
both correct and simple.

The initial size travels in the query string, so the program starts at the
right size rather than drawing at 80×24 and immediately getting a resize.

## Lifecycle of a session

1. **Page load.** `index.html` loads xterm.js and `wesh.js`. The fit addon
   computes how many columns and rows fit the window, then the script opens
   `ws(s)://<host>/ws?cols=…&rows=…`.
2. **Handshake.** `Wesh.Server` accepts only path `/ws`, and only if the
   `Origin` header matches the `Host` header or one of the `--allow-origin`
   values (see Security). It then starts a ping every 30 s so proxies don't
   close idle sessions.
3. **Spawn.** `Wesh.Session.runSession` calls `posix-pty`'s `spawnWithPty`,
   which uses `forkpty(3)`. The child becomes a session leader with the pty
   slave as its **controlling terminal**, so job control, `^C`/`^Z` and
   `SIGWINCH` all work. The child inherits the server's environment with
   `TERM=xterm-256color`.
4. **Bridging.** Two threads run under `race`:
   * `ptyToSocket` waits for the pty to become readable (in GHC's IO manager,
     so the thread stays cancellable), reads a chunk and sends it as a binary
     frame. If the socket is slow, the send blocks and the program blocks
     writing to its terminal. That is natural back-pressure.
   * `socketToPty` receives frames. Binary frames are written to the pty;
     resize messages call `resizePty` (an `ioctl(TIOCSWINSZ)`), and the kernel
     sends `SIGWINCH` to the foreground program.
5. **End.** Whichever happens first:
   * *The program exits.* Reading the pty fails with `EIO`. The server sends
     a close frame (`process exited`) and waits briefly for the client's close
     reply. The browser prints `[connection closed: process exited]`.
   * *The browser goes away* (tab closed, navigation, network drop). Receiving
     throws, and the session ends. `wesh.js` closes the socket on `pagehide`,
     because otherwise a page kept in the back/forward cache can hold the
     socket, and the shell, open.
6. **Cleanup** (always, through `bracket`). Send `SIGHUP` to the child's
   process group, which is what closing a real terminal does: interactive
   shells ignore `SIGTERM` but not `SIGHUP`, and pass it on to their jobs.
   Then close the pty master and wait up to 3 s for the child to exit. If it
   doesn't, send `SIGKILL` to the group and reap it.

## Running it

```sh
cabal build
cabal run wesh                                         # bash on http://127.0.0.1:3000
cabal run wesh -- --port 8080 -- bash -l               # options, then the command after --
cabal run wesh -- -- docker exec -it my-container sh   # a shell inside a container
cabal test                                             # unit + end-to-end tests
```

Run it from the repository root (or pass `--static DIR`) so it finds `static/`.

## Security model (read this before exposing it anywhere)

* **No authentication.** Anyone who can reach the port and pass the Origin
  check gets a shell as the server's user. By default the server binds to
  `127.0.0.1`.
* **Origin check.** Browsers don't apply CORS to WebSockets. Without this
  check, any web page you visit could open `ws://localhost:3000/ws` and run
  commands as you (cross-site WebSocket hijacking). Connections whose `Origin`
  differs from the server's own (or the `--allow-origin` list) get a 403.
  Clients that send no `Origin` header (non-browsers) are allowed; real access
  control is authentication's job.
* **Limits.** Incoming messages are capped at 1 MiB. Terminal sizes are
  validated to 1–1000.

## Using this as the basis for per-user Docker consoles

Spawning `docker exec -it <container> sh` through wesh works today: the shell
runs in the container, and resizes propagate through the docker CLI (verified
from 30×109 to 40×154 in a browser). Before building on it, take into account:

1. **`docker exec` leaks processes on disconnect.** wesh kills the docker CLI
   correctly, but Docker does **not** end an exec session when its client
   dies. The shell inside the container (and anything running in it) stays
   alive as an orphan. This was reproduced: after closing the browser tab, `sh`
   and `sleep 1000` were still running in the container. Options:
   * Talk to the **Docker Engine API** instead of running the CLI (recommended):
     `POST /containers/{id}/exec` with `Tty: true`, then `POST /exec/{id}/start`
     with a hijacked (upgraded) connection carrying the raw stream, and
     `POST /exec/{id}/resize?h=…&w=…` for resizes. On disconnect, look up the
     process with `GET /exec/{id}/json` (`Pid`) and kill it. This also removes
     the local pty and one CLI process per session; `Wesh.Session` would swap
     the pty for that stream, and the protocol and frontend stay the same.
   * Stopgap with the CLI: have the exec'd command record its pid
     (`sh -c 'echo $$ > /tmp/wesh-<id>.pid; exec bash -l'`). On disconnect,
     run `docker exec <c> sh -c 'kill -HUP $(cat /tmp/wesh-<id>.pid)'`.
   * If users should be able to reconnect to a running session, run
     `tmux new -A -s main` (or `dtach`) as the exec'd command and still clean
     up stale clients.
2. **Choose the container per connection, on the server.** Today the command is
   fixed at startup (`cfgCommand`). For per-user projects, change it to a
   function of the WebSocket request (e.g. `RequestHead -> IO (Maybe Command)`)
   that authenticates the request and maps *user + project* to a container id.
   Never accept a container id or command from the client unchecked.
3. **Authentication.** A browser can't set custom headers on a WebSocket. Use
   the app's session cookie (same site) or a short-lived, single-use ticket in
   the query string, issued by your backend right before connecting. Keep the
   Origin check, with `--allow-origin` set to your app's origin.
4. **The Docker socket is root on the host.** Whatever talks to it (wesh with
   `docker exec`, or an Engine API client) can take over the machine. Run the
   gateway isolated, and consider a Docker socket proxy that allows only
   `exec` on containers carrying your label. On Kubernetes, the pod `exec` API
   with RBAC plays the same role.
5. **Container hardening** (per-user isolation is the point): run as a non-root
   user, no `--privileged`, `--cap-drop ALL`, set pids/memory/CPU limits,
   restrict network access, use user namespaces or a sandboxed runtime (gVisor,
   Kata) if users are untrusted, and use a read-only root filesystem where
   possible.
6. **Operations.** Add idle and maximum session timeouts, cap sessions per
   user, and log session start and end (and input/output if your compliance
   rules require session recording).
7. **Frontend.** In the real app, install `@xterm/xterm` and `@xterm/addon-fit`
   from npm instead of the CDN. `static/wesh.js` shows all the glue that's
   needed.

## Known issues and limitations

* **posix-pty** (last released 2020) does the `forkpty` part, and it works
  with GHC 9.12. But:
  * The child inherits a pipe from the GHC runtime (fds 4/5), because nothing
    closes non-standard fds before `exec`. Sockets are not inherited: they are
    close-on-exec.
  * A signal (e.g. `^C`) that arrives between `fork` and `exec` hits the GHC
    runtime's inherited handler and is lost. This only matters in the first
    milliseconds of a session.
  * If `exec` fails, the child calls `exit()` instead of `_exit()`.

  None of this matters with the Engine API approach. Otherwise, a ~40-line C
  helper (`forkpty`, `closefrom(3)`, reset signal handlers, `execvp`,
  `_exit`) would fix all three.
* **No reconnect.** Closing the tab ends the shell. Use tmux/dtach (see above)
  if sessions should survive.
* **Background holders.** If the shell exits while a background job still holds
  the terminal open, the session stays open until that job exits or the client
  disconnects.
* xterm.js and its fit addon come from jsDelivr (pinned versions, SRI hashes).
  An offline deployment needs a vendored or bundled copy.

## Changes from the original (2019) version, and issues found in it

The original was a showcase for the `rio` library, using Yesod, Stack LTS
12.26 (GHC 8.4) and Google's hterm. It was rewritten rather than ported,
because most of the code was unused or was the cause of the problems below.

**Bugs and security issues found:**

1. *Cross-site WebSocket hijacking.* There was no Origin check, so any web page
   could open `ws://localhost:3000/terminal/anything` and get a shell. → Origin
   check.
2. *The token was not access control.* `/terminal/<token>` accepted any string.
   The token only keyed a global map used by the resize endpoint, so anyone who
   knew a token could resize someone else's terminal. Two sessions with the same
   token overwrote each other's entry, and the first one to close deleted it for
   both. → Gone: resize travels over the session's own socket, and there is no
   global state.
3. *Output was sent as WebSocket text frames*, with pty chunks that can split
   UTF-8 characters, which makes browsers drop the connection. → Binary frames;
   tested by streaming 3000 emoji and accented strings with no corruption.
4. *Shell not killed on disconnect.* Cleanup sent `SIGTERM` (typed-process
   `stopProcess`) and waited, but interactive bash ignores `SIGTERM` (checked).
   The pty master, whose closing would have sent `SIGHUP`, was only closed after
   that wait, so the cleanup could block and leak the shell and pty. →
   `SIGHUP`, then close the pty, then `SIGKILL` after a timeout. Covered by tests,
   including a child that ignores `SIGHUP`.
5. *Initial size race.* Resizing was a separate `POST /resize/<token>`, sent when
   the page loaded, often before the WebSocket session had registered its token.
   That first resize failed, and the error was ignored too (`failure:` is not a
   jQuery ajax option; `error:` is). The pty was created without a size (0×0).
   → Size in the connect URL, resizes over the socket.
6. *Unresolved TODO* in `Wesh/Terminal.hs`: "implement lenient resizing with
   proper error logging". A failing `ioctl` threw out of the request handler.
   → A resize failure is logged and the session continues.
7. `-h` was claimed by both `--host` and `--help`.
8. `TERM` was not set for the child; it inherited whatever the server had (often
   nothing under a service manager), which breaks full-screen programs. → Set to
   `xterm-256color`.

**Removed as unused or unnecessary:** Yesod and its Template Haskell routes;
the SQLite pool and the `persistent` `User` entity (never migrated or used);
`cryptonite` (deprecated, only used for the token); jQuery (one AJAX call,
loaded without SRI); `rio`/`rio-orphans` and the `Has*` classes for the
removed global state; the C `ioctl` helper (posix-pty has `resizePty`); the
~900-line partial xterm control-sequence parser and its test (only used for
debug logging, and it parsed arbitrary chunk boundaries, so it warned about
every escape sequence split across reads); the `\ESC[?25h` "turn on cursor"
hack; the vendored 650 KB 2019 hterm build (replaced by xterm.js 6);
`Setup.hs` and `stack.yaml` (plain cabal with GHC 9.12.4 now).
