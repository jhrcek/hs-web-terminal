// Browser side of hs-web-terminal: an xterm.js terminal bridged to the server over one
// WebSocket. See OVERVIEW.md for the protocol.
//
//   server -> browser : binary frames, raw pty output
//   browser -> server : binary frames, raw keyboard input
//                       text frames, JSON control messages ({"type": "resize", ...})

(function () {
  "use strict";

  const container = document.getElementById("terminal");
  const term = new Terminal({ cursorBlink: true, scrollback: 100 });
  const fitAddon = new FitAddon.FitAddon();
  term.loadAddon(fitAddon);
  term.open(container);
  window.wesh = term; // handy for debugging from the devtools console
  fitAddon.fit();

  // Start the session with the right size so the shell does not draw for 80x24 first.
  const scheme = location.protocol === "https:" ? "wss:" : "ws:";
  const url = `${scheme}//${location.host}/ws?cols=${term.cols}&rows=${term.rows}`;
  const ws = new WebSocket(url);
  ws.binaryType = "arraybuffer";

  const encoder = new TextEncoder();

  ws.onopen = () => term.focus();

  // Output arrives as raw bytes; write(Uint8Array) lets xterm.js do streaming
  // UTF-8 decoding, so characters split across frames are handled correctly.
  ws.onmessage = (e) => term.write(new Uint8Array(e.data));

  // Close explicitly when the page goes away: with the back/forward cache a
  // frozen page may otherwise keep the socket (and the shell) alive.
  window.addEventListener("pagehide", () => ws.close());

  ws.onclose = (e) => {
    const reason = e.reason ? `: ${e.reason}` : "";
    term.write(`\r\n\x1b[2m[connection closed${reason}]\x1b[0m\r\n`);
  };

  // Keyboard input (onData) and binary input such as some mouse reports (onBinary).
  term.onData((data) => send(encoder.encode(data)));
  term.onBinary((data) => send(Uint8Array.from(data, (c) => c.charCodeAt(0))));

  term.onResize(({ cols, rows }) => send(JSON.stringify({ type: "resize", cols, rows })));
  new ResizeObserver(() => fitAddon.fit()).observe(container);

  function send(data) {
    if (ws.readyState === WebSocket.OPEN) ws.send(data);
  }
})();
