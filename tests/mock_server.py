"""Local stand-in for Kimi Code's usage API and for GitHub release downloads, used by
run-tests.ps1. Writes the port it listens on to PORTFILE.

    python -I mock_server.py PORTFILE FILEDIR

GET /coding/v1/usages  -> a usage report (needs "Authorization: Bearer test-token");
                          /weekly/coding/v1/usages: the week only;
                          /now/coding/v1/usages: the 5-hour window resets this second;
                          /legacy/coding/v1/usages: without "usages" (the older fields only);
                          /usages/coding/v1/usages: "usages" only, with a monthly limit;
                          /monthly/coding/v1/usages: no weekly limit, but still the older
                          field for it
POST /coding/v1/client_configs {"name": ...}
                       -> a client config: the prompt-cache rules (no token needed)
GET /download/<name>   -> FILEDIR/<name>
"""
import datetime
import http.server
import json
import os
import sys

TOKEN = "test-token"
PORTFILE, FILES = sys.argv[1], sys.argv[2]


def iso(dt):
    return dt.strftime("%Y-%m-%dT%H:%M:%S.000Z")


def iso_s(dt):   # as "usages" has it: no fraction
    return dt.strftime("%Y-%m-%dT%H:%M:%SZ")


def usages(variant):
    # The real server's shape (early 2026-12): "usages", a used_ratio per window, which Kimi
    # Code's own /usage and statusline.sh read, next to the older fields: the 5-hour window
    # in limits[], the week in usage. "monthly" is its shape since the weekly limit was
    # dropped (2026-12-31): no limit_7d, but "usage" still there, as an unused week.
    now = datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0)
    five = now + (datetime.timedelta(0) if variant == "now" else datetime.timedelta(hours=2))
    week = now + datetime.timedelta(days=3)
    report = {
        "usage": {"limit": "100", "used": "52", "remaining": "48", "resetTime": iso(week)},
        "limits": [{"window": {"duration": 300, "timeUnit": "TIME_UNIT_MINUTE"},
                    "detail": {"limit": "100", "used": "5", "remaining": "95",
                               "resetTime": iso(five)}}],
        "usages": {"limit_5h": {"used_ratio": 0.05, "reset_time": iso_s(five)},
                   "limit_7d": {"used_ratio": 0.52, "reset_time": iso_s(week)}},
    }
    if variant == "weekly":
        del report["limits"]
        del report["usages"]["limit_5h"]
    elif variant == "legacy":
        del report["usages"]
    elif variant == "usages":
        month = {"used_ratio": 0.12, "reset_time": iso_s(now + datetime.timedelta(days=20))}
        report = {"usages": dict(report["usages"], limit_month_total=month,
                                 limit_month_code={"used_ratio": 0.08})}
    elif variant == "monthly":
        month = {"used_ratio": 0.1234, "reset_time": iso_s(now + datetime.timedelta(days=20))}
        report["usage"] = {"limit": "100", "remaining": "100", "resetTime": iso(week)}
        report["usages"] = {"limit_5h": report["usages"]["limit_5h"],
                            "limit_month_total": month, "limit_month_code": month}
    return report


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        for variant in ("", "weekly", "now", "legacy", "usages", "monthly"):
            if self.path == ("/" + variant if variant else "") + "/coding/v1/usages":
                if self.headers.get("Authorization") != "Bearer " + TOKEN:
                    return self.reply(401, b'{"error":"unauthorized"}')
                return self.reply(200, json.dumps(usages(variant)).encode())
        if self.path.startswith("/download/"):
            path = os.path.join(FILES, os.path.basename(self.path))
            if os.path.isfile(path):
                with open(path, "rb") as f:
                    return self.reply(200, f.read(), "application/octet-stream")
        self.reply(404, b"not found", "text/plain")

    def do_POST(self):
        if self.path == "/coding/v1/client_configs":
            body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
            try:
                name = json.loads(body).get("name")
            except (ValueError, AttributeError):
                return self.reply(400, b'{"error":"bad request"}')
            config = {}
            if name == "estimated_cache_duration":
                config = {"version": 1, "config": {
                    "k3": {"min_tokens_to_hint": 200000, "cache_duration": 1800},
                    "kimi-for-coding": {"min_tokens_to_hint": 200000, "cache_duration": 3600}}}
            return self.reply(200, json.dumps({"name": name, "config": config}).encode())
        self.reply(404, b"not found", "text/plain")

    def reply(self, code, body, ctype="application/json"):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
with open(PORTFILE + ".tmp", "w") as f:
    f.write(str(server.server_port))
os.replace(PORTFILE + ".tmp", PORTFILE)
server.serve_forever()
