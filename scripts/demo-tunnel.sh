#!/usr/bin/env bash
# Signed-in access to the AWS app without sending passwords over plain HTTP: serves http://localhost:18000 with
# /api/* going to an api-gateway port-forward and everything else to a frontend port-forward. localhost is a secure
# context in browsers. Port-forwards restart if a pod is replaced. Stop with Ctrl-C.
#
#   scripts/demo-tunnel.sh            # then open http://localhost:18000
set -uo pipefail
command -v node >/dev/null || { echo "node is required" >&2; exit 1; }
API=18080; WEB=18081; PORT="${DEMO_PORT:-18000}"
pids=()
cleanup() { kill "${pids[@]}" 2>/dev/null; exit 0; }
trap cleanup INT TERM EXIT
pf() { while true; do kubectl -n swiftdrop port-forward "svc/$1" "$2:8080" --address 127.0.0.1 >/dev/null 2>&1; sleep 2; done; }
pf api-gateway $API & pids+=($!)
pf frontend $WEB & pids+=($!)
node -e '
const http = require("node:http");
const [API, WEB, PORT] = process.argv.slice(1).map(Number);
http.createServer((req, res) => {
  const port = req.url.startsWith("/api/") ? API : WEB;   // keeps Host: the gateway sees a same-origin request
  const up = http.request({ host: "127.0.0.1", port, method: req.method, path: req.url, headers: req.headers }, (r) => {
    res.writeHead(r.statusCode, r.headers); r.pipe(res);    // streamed: SSE works
  });
  // The browser left (navigation, closed tab, cancelled fetch): close upstream too. Otherwise an SSE
  // stream stays open on tracking-service (heartbeats keep reaching this proxy) and counts against
  // the 5-streams-per-user limit until its 30-minute timeout.
  res.on("close", () => { if (!res.writableFinished) up.destroy(); });
  up.on("error", (e) => { if (!res.headersSent) res.writeHead(502, { "content-type": "text/plain" }); res.end("tunnel: " + e.code); });
  req.pipe(up);
}).listen(PORT, "127.0.0.1", () => console.log("SwiftDrop on http://localhost:" + PORT + " (Ctrl-C to stop)"));
' $API $WEB $PORT & pids+=($!)
wait
