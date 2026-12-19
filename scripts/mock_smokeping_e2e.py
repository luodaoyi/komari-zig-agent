"""Exercise concurrent SmokePing targets through the real agent and plugin routes."""

import json
import sys
import threading
from http.server import BaseHTTPRequestHandler
from urllib.parse import urlsplit

from mock_komari_v2_e2e import (
    QuietThreadingHTTPServer, jsonrpc_success, run_agent, send_json, terminate,
)


def run(agent):
    names = ("slow", "fast1", "fast2", "fast3")
    results = {}
    fast_done = threading.Event()
    finished = threading.Event()
    lock = threading.Lock()

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_GET(self):
            path = urlsplit(self.path).path
            if path == "/api/plugin/smokeping/targets":
                targets = [
                    dict(id=name, host=f"http://127.0.0.1/{name}", port=port,
                         probe_type="http", pings=3, ping_interval_ms=20,
                         timeout_ms=5000, step_sec=3600)
                    for name in names
                ]
                send_json(self, {"ok": True, "targets": targets})
            elif path[1:] in names:
                if self.headers.get("Host") != f"127.0.0.1:{port}":
                    return  # An invalid authority must count as a lost probe.
                # Hold one slot until all other targets have reported. Serial
                # execution will time out here and fail the loss assertion.
                if path == "/slow" and not fast_done.wait(4):
                    return
                send_json(self, {})
            else:
                self.send_error(404)

        def do_POST(self):
            body = self.rfile.read(int(self.headers["Content-Length"]))
            if urlsplit(self.path).path != "/api/plugin/smokeping/ingest":
                send_json(self, jsonrpc_success())
                return
            report = json.loads(body)
            name = report["target_id"]
            send_json(self, {"ok": True, "accepted": [name]})
            with lock:
                results[name] = report
                if all(key in results for key in names[1:]):
                    fast_done.set()
                if len(results) == len(names):
                    finished.set()

    with QuietThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        port = server.server_port
        threading.Thread(target=server.serve_forever, daemon=True).start()
        proc, output, _ = run_agent(agent, f"http://127.0.0.1:{port}", "mock", 20, 2, True, True)
        try:
            if not finished.wait(20):
                raise RuntimeError(f"Missing SmokePing reports: {results}, {output[-10:]}")
            for name in names:
                report = results[name]
                if report["pings"] != 3 or report["loss"] or len(report["rtts"]) != 3:
                    raise AssertionError(report)
        finally:
            fast_done.set()
            terminate(proc)
            server.shutdown()
    print("SmokePing concurrent HTTP probes and ingest passed")


if __name__ == "__main__":
    run(sys.argv[1])
