#!/usr/bin/env python3
"""Exercise Live Calendar projection and MCP in a signed Bark with a disposable calendar."""
import argparse
from datetime import datetime, timedelta, timezone
from http.client import HTTPConnection
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import hashlib
import json
from pathlib import Path
import re
import runpy
import socket
import subprocess
import sys
import tempfile
import threading
import time
from uuid import uuid4

REPO = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO / "scripts"))
seed_profile = runpy.run_path(str(REPO / "scripts/bark-check.py"))["seed_profile"]
PAGE = b"""<!doctype html><meta charset=utf-8><title>Live Calendar verification</title>
<h1>Live Calendar verification</h1>
<script>requestAnimationFrame(() => requestAnimationFrame(() => fetch('/frame')))</script>"""
COUNTS = re.compile(r"Verification calendar rows: (\d+); in progress: (\d+)")


class PageHandler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/frame":
            self.server.frame_at = time.time()
            self.send_response(204)
            self.end_headers()
        else:
            self.send_response(200)
            self.send_header("Content-Type", "text/html")
            self.send_header("Content-Length", str(len(PAGE)))
            self.end_headers()
            self.wfile.write(PAGE)

    def log_message(self, *_):
        pass


def allocate_port():
    with socket.socket() as test:
        test.bind(("127.0.0.1", 0))
        return test.getsockname()[1]


def configure(root, profile, origin, port, enabled=True):
    seed_profile(root, profile, f"{origin}/source")
    domain = "ee.qdo.nook.chromium-verification." + hashlib.sha256(str(root).encode()).hexdigest()
    config = {"enabled": enabled, "lead": 2, "macOSCalendarIDs": ["fixture"], "macOSConnected": True}
    values = [
        ("settings.defaultBrowserPromptDismissedAt", "-float", str(time.time())),
        ("settings.developerMode", "-bool", "true"),
        ("settings.browserControlServer", "-bool", "true"),
        ("NookDevMCPPort", "-string", str(port)),
        ("settings.liveCalendar", "-data", json.dumps(config).encode().hex()),
    ]
    for key, kind, value in values:
        subprocess.run(["defaults", "write", domain, key, kind, value], check=True)
    return domain


def calendar_fixture(root):
    now = datetime.now(timezone.utc).replace(microsecond=0)
    def event(id, start, end):
        def date(offset):
            return (now + timedelta(seconds=offset)).isoformat().replace("+00:00", "Z")
        return {"id": id, "title": f"Verification {id}", "start": date(start), "end": date(end),
                "url": "https://meet.google.com/abc-defg-hij"}
    events = [
        event("ongoing-a", -4200, 900),
        event("ongoing-b", -4200, 900),
        event("lead", 420, 900),
        event("start-end", 55, 62),
        event("scheduled-appearance", 156, 300),
    ]
    (root / "live-calendar-fixture.json").write_text(json.dumps(events))
    return now


def request(port, root, method, params=None, authenticate=True):
    headers = {"Content-Type": "application/json"}
    if authenticate:
        token = (root / "App/DevMCP/token").read_text().strip()
        headers["Authorization"] = "Bearer " + token
    data = {"jsonrpc": "2.0", "id": 1, "method": method, "params": params or {}}
    connection = HTTPConnection("127.0.0.1", port, timeout=5)
    try:
        connection.request("POST", "/mcp", json.dumps(data), headers)
        response = connection.getresponse()
        return response.status, json.loads(response.read() or "{}")
    finally:
        connection.close()


def tool(port, root, name, args):
    status, body = request(port, root, "tools/call", {"name": name, "arguments": args})
    assert status == 200 and "result" in body, body
    result = body["result"]
    return None if result.get("isError") else json.loads(result["content"][0]["text"])


def wait_until(process, label, check, seconds=15):
    until = time.monotonic() + seconds
    while time.monotonic() < until:
        if process.poll() is not None:
            raise RuntimeError(f"Bark exited before {label}: {process.returncode}")
        value = check()
        if value is not None:
            return value
        time.sleep(0.1)
    raise RuntimeError(f"Timed out: {label}")


def run(app, output, root, server, profile, port, start_disabled):
    log_path = output / "calendar.log"
    with log_path.open("wb") as stream, (output / "app.log").open("wb") as app_log:
        logger = subprocess.Popen(
            ["/usr/bin/log", "stream", "--level", "info", "--style", "compact",
             "--predicate", 'subsystem == "ee.qdo.nook" AND category == "LiveActivities"'],
            stdout=stream, stderr=subprocess.STDOUT,
        )
        process = None
        try:
            time.sleep(0.4)
            now = calendar_fixture(root)
            process = subprocess.Popen([
                str(app / "Contents/MacOS/Bark"),
                f"--barc-app-data-dir={root}", f"--barc-app-profile={profile}"
            ], stdout=app_log, stderr=subprocess.STDOUT)
            pid = process.pid
            records = []
            cursor = 0

            def lines():
                return [line for line in log_path.read_text().splitlines() if f"Bark[{pid}:" in line]

            def expect(label, count, in_progress, seconds=12):
                nonlocal cursor
                def find():
                    for offset, line in enumerate(lines()[cursor:], start=cursor):
                        match = COUNTS.search(line)
                        if match and tuple(map(int, match.groups())) == (count, in_progress):
                            return offset, line
                    return None
                cursor, line = wait_until(process, label, find, seconds)
                cursor += 1
                records.append({"scenario": label, "rows": count, "ongoing": in_progress, "log": line})

            getter, setter = "get_live_calendar_settings", "set_live_calendar_settings"
            if start_disabled:
                wait_until(process, "first browser frame", lambda: server.frame_at, seconds=30)
                time.sleep(0.5)
                assert not any("First usable browser surface" in line or "Calendar source read" in line
                               for line in lines())
                original = tool(port, root, getter, {})
                assert original == {"enabled": False, "leadMinutes": 2, "connectionStatus": "connected"}
                assert tool(port, root, setter, {"enabled": True})["enabled"]
                expect("enable after starting without calendar demand", 3, 2)
            else:
                expect("cold start with two concurrent ongoing events", 3, 2, seconds=30)
            startup = lines()
            gate = next(i for i, line in enumerate(startup) if "First usable browser surface" in line)
            read = next(i for i, line in enumerate(startup) if "Calendar source read" in line)
            assert gate < read and server.frame_at is not None
            records.append({"scenario": "page frame and first calendar read", "pageFrameUTC":
                            datetime.fromtimestamp(server.frame_at, timezone.utc).isoformat(),
                            "gate": startup[gate], "read": startup[read]})

            assert request(port, root, "tools/list", authenticate=False)[0] == 401
            original = tool(port, root, getter, {})
            for invalid in [None, [], "bad", {"leadMinutes": True, "enabled": False}, {"extra": 1}, {"leadMinutes": 2.5}]:
                name = getter if not isinstance(invalid, dict) else setter
                assert tool(port, root, name, invalid) is None
                assert tool(port, root, getter, {}) == original
            assert original == {"enabled": True, "leadMinutes": 2, "connectionStatus": "connected"}

            assert tool(port, root, setter, {"leadMinutes": 10})["leadMinutes"] == 10
            expect("MCP 2 to 10", 5, 2)
            assert tool(port, root, setter, {"leadMinutes": 2})["leadMinutes"] == 2
            expect("MCP 10 to 2", 3, 2)
            assert sum("Calendar source read" in line for line in lines()) == 1

            assert not tool(port, root, setter, {"enabled": False})["enabled"]
            expect("disable", 0, 0)
            assert tool(port, root, setter, {"enabled": True})["enabled"]
            expect("enable", 3, 2)

            if not start_disabled:
                expect("timer appearance", 4, 2, seconds=45)
                expect("timer start", 4, 3, seconds=30)
                expect("timer end", 3, 2)
            reads = sum("Calendar source read" in line for line in lines())
            assert reads == 2, reads
            result = {"app": str(app), "calendarEpochUTC": now.isoformat(), "calendarReads": reads, "checks": records}
            (output / "result.json").write_text(json.dumps(result, indent=2) + "\n")
            print(json.dumps(result, indent=2))
        finally:
            if process is not None and process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()
            logger.terminate()
            logger.wait(timeout=10)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--start-disabled", action="store_true")
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=False)
    with tempfile.TemporaryDirectory(prefix="bark-live-calendar-walk-", dir="/private/tmp") as folder:
        root = Path(folder)
        profile = str(uuid4()).upper()
        port = allocate_port()
        with ThreadingHTTPServer(("127.0.0.1", 0), PageHandler) as server:
            server.frame_at = None
            origin = f"http://127.0.0.1:{server.server_port}"
            domain = configure(root, profile, origin, port, enabled=not args.start_disabled)
            worker = threading.Thread(target=server.serve_forever, daemon=True)
            worker.start()
            try:
                run(args.app.resolve(), args.output.resolve(), root, server, profile, port, args.start_disabled)
            finally:
                server.shutdown()
                worker.join()
                subprocess.run(["defaults", "delete", domain], check=True)


if __name__ == "__main__":
    main()
