"""Minimal fake of the GLPI legacy REST API, for the end-to-end tests of both agents.

Usage: python fake_glpi.py <requests.jsonl> <port-file>
Listens on 127.0.0.1 only (random port, written to <port-file>). Tokens: App-Token "app",
user_token "user". Every request is appended to <requests.jsonl>. Tickets live in memory.
Test hook: POST /_admin/ticket/<id>/status/<n> changes a ticket's status (a technician solving it).
"""
import json
import os
import re
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

LOG, PORT_FILE = sys.argv[1], sys.argv[2]
SESSION = "sess"
tickets = {}          # id -> {"status": int, "input": dict}
counters = {"ticket": 0, "doc": 0, "followup": 0}


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):  # keep test output clean
        pass

    def reply(self, code, data):
        body = json.dumps(data).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def handle_any(self, method):
        url = urlsplit(self.path)
        path = url.path.removeprefix("/apirest.php").strip("/")
        raw = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        text = raw.decode("utf-8", "replace")
        entry = {"method": method, "path": path, "query": parse_qs(url.query), "body": text[:20000]}
        with open(LOG, "a", encoding="utf-8") as f:
            f.write(json.dumps(entry) + "\n")

        m = re.fullmatch(r"_admin/ticket/(\d+)/status/(\d+)", path)
        if m:
            tickets[int(m[1])]["status"] = int(m[2])
            return self.reply(200, {})
        if self.headers.get("App-Token") != "app":
            return self.reply(400, ["ERROR_WRONG_APP_TOKEN_PARAMETER", ""])
        if path == "initSession":
            if self.headers.get("Authorization") != "user_token user":
                return self.reply(401, ["ERROR_GLPI_LOGIN_USER_TOKEN", ""])
            return self.reply(200, {"session_token": SESSION})
        if self.headers.get("Session-Token") != SESSION:
            return self.reply(401, ["ERROR_SESSION_TOKEN_INVALID", ""])

        if method == "GET" and path == "killSession":
            return self.reply(200, {})
        if method == "GET" and path == "Computer":
            name = (entry["query"].get("searchText[name]") or [""])[0]
            return self.reply(200, [] if name == "unknown-pc" else [{"id": 12, "name": name}])
        m = re.fullmatch(r"Ticket/(\d+)", path)
        if method == "GET" and m:
            t = tickets.get(int(m[1]))
            return self.reply(200, {"id": int(m[1]), "status": t["status"]}) if t else self.reply(404, ["ERROR_ITEM_NOT_FOUND", ""])
        if method == "POST" and path == "Ticket":
            counters["ticket"] += 1
            tickets[counters["ticket"]] = {"status": 1, "input": json.loads(text)["input"]}
            return self.reply(201, {"id": counters["ticket"], "message": ""})
        if method == "POST" and path == "Document":
            counters["doc"] += 1
            return self.reply(201, {"id": counters["doc"], "message": ""})
        if method == "POST" and path == "ITILFollowup":
            counters["followup"] += 1
            return self.reply(201, {"id": counters["followup"], "message": ""})
        return self.reply(400, ["ERROR_RESOURCE_NOT_FOUND_NOR_COMMONDBTM", path])

    def do_GET(self):
        self.handle_any("GET")

    def do_POST(self):
        self.handle_any("POST")


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
with open(PORT_FILE + ".tmp", "w") as f:
    f.write(str(server.server_address[1]))
os.replace(PORT_FILE + ".tmp", PORT_FILE)  # atomic: clients never read a half-written port
server.serve_forever()
