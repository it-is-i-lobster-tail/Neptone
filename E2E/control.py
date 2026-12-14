#!/usr/bin/env python3
"""Host-side helper for the iOS end-to-end suite (started by E2E/run.sh).

Two jobs, one process:

* A TCP relay in front of the NeptoneD API (the enrollment codes advertise the relay's
  port, so every app connection goes through it). It records each connection's TLS
  ClientHello offer and the ServerHello's chosen group (both are cleartext in TLS 1.3), and
  it can be cut: the "airplane mode" for offline scenarios.
* A small plain-HTTP control API on loopback that the UI tests call for operator actions:
  enrollment codes, grants, revoke, disable/enable, API stop/start/restart, a server-side
  read of listening progress (through a probe device of the same account), relay evidence,
  and a classical-TLS enrollment endpoint for the weak-server scenario.

Only the current run’s neptone-iose2e project is touched. Standard library only.
"""
import argparse
import asyncio
import json
import re
import os
import pathlib
import shutil
import signal
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = pathlib.Path(__file__).resolve().parent
STACK = HERE / "stack.sh"

GROUPS = {0x001D: "X25519", 0x0017: "secp256r1", 0x0018: "secp384r1", 0x11EC: "X25519MLKEM768",
          0x0200: "MLKEM512", 0x0201: "MLKEM768", 0x0202: "MLKEM1024", 0x6399: "X25519Kyber768Draft00"}
SIGALGS = {0x0904: "mldsa44", 0x0905: "mldsa65", 0x0906: "mldsa87", 0x0603: "ecdsa_secp521r1_sha512", 0x0403: "ecdsa_secp256r1_sha256",
           0x0503: "ecdsa_secp384r1_sha384", 0x0804: "rsa_pss_rsae_sha256", 0x0807: "ed25519",
           0x0401: "rsa_pkcs1_sha256", 0x0805: "rsa_pss_rsae_sha384", 0x0806: "rsa_pss_rsae_sha512"}


def name(table, code):
    return table.get(code, "0x%04x" % code)


def parse_hello(record):
    """Extensions of a ClientHello/ServerHello in the first TLS record (None if not one)."""
    if len(record) < 9 or record[0] != 0x16:
        return None
    body = record[5:]
    kind = body[0]
    if kind not in (1, 2):
        return None
    p = 4 + 2 + 32  # handshake header, version, random
    try:
        sid = body[p]; p += 1 + sid
        if kind == 1:
            suites = int.from_bytes(body[p:p + 2], "big"); p += 2 + suites
            comp = body[p]; p += 1 + comp
        else:
            p += 2 + 1  # cipher suite, compression
        end = p + 2 + int.from_bytes(body[p:p + 2], "big"); p += 2
        out = {"type": "client_hello" if kind == 1 else "server_hello"}
        while p + 4 <= end:
            ext = int.from_bytes(body[p:p + 2], "big"); n = int.from_bytes(body[p + 2:p + 4], "big")
            data = body[p + 4:p + 4 + n]; p += 4 + n
            if ext == 0x000A and kind == 1:  # supported_groups
                out["supported_groups"] = [name(GROUPS, int.from_bytes(data[i:i + 2], "big")) for i in range(2, len(data), 2)]
            elif ext == 0x000D and kind == 1:  # signature_algorithms
                out["signature_algorithms"] = [name(SIGALGS, int.from_bytes(data[i:i + 2], "big")) for i in range(2, len(data), 2)]
            elif ext == 0x0033:  # key_share
                if kind == 2:
                    out["selected_group"] = name(GROUPS, int.from_bytes(data[0:2], "big"))
                else:
                    shares, i = [], 2
                    while i + 4 <= len(data):
                        g = int.from_bytes(data[i:i + 2], "big"); l = int.from_bytes(data[i + 2:i + 4], "big")
                        shares.append(name(GROUPS, g)); i += 4 + l
                    out["key_shares"] = shares
            elif ext == 0x002B:
                out["supported_versions"] = data.hex()
        return out
    except IndexError:
        return None


class Relay:
    def __init__(self, listen_port, target_port, log_path):
        self.listen_port, self.target_port = listen_port, target_port
        self.log_path = log_path
        self.cut = False
        self.connections = set()
        self.evidence = []
        self.lock = threading.Lock()
        self.loop = None

    async def read_record(self, reader, sink):
        head = await reader.readexactly(5)
        rest = await reader.readexactly(int.from_bytes(head[3:5], "big"))
        sink.write(head + rest)
        return head + rest

    async def pipe(self, reader, writer):
        try:
            while data := await reader.read(65536):
                writer.write(data)
                await writer.drain()
        except (ConnectionError, asyncio.IncompleteReadError, OSError):
            pass
        finally:
            try:
                writer.close()
            except Exception:
                pass

    async def handle(self, creader, cwriter):
        if self.cut:
            cwriter.close()
            return
        entry = {"time": time.time(), "peer": cwriter.get_extra_info("peername")[1]}
        try:
            sreader, swriter = await asyncio.open_connection("127.0.0.1", self.target_port)
        except OSError as e:
            entry["error"] = "upstream: %s" % e
            self.record(entry)
            cwriter.close()
            return
        pair = (cwriter, swriter)
        self.connections.add(pair)
        try:
            hello = await self.read_record(creader, swriter)
            entry["client"] = parse_hello(hello)
            await swriter.drain()
            reply = await self.read_record(sreader, cwriter)
            entry["server"] = parse_hello(reply)
            await cwriter.drain()
            self.record(entry)
            await asyncio.gather(self.pipe(creader, swriter), self.pipe(sreader, cwriter))
        except (asyncio.IncompleteReadError, ConnectionError, OSError) as e:
            entry.setdefault("error", type(e).__name__)
            if "server" not in entry:
                self.record(entry)
        finally:
            self.connections.discard(pair)
            for w in pair:
                try:
                    w.close()
                except Exception:
                    pass

    def record(self, entry):
        with self.lock:
            self.evidence.append(entry)
            with open(self.log_path, "a") as f:
                f.write(json.dumps(entry) + "\n")

    def set_cut(self, cut):
        self.cut = cut
        if cut and self.loop:
            def close_all():
                for pair in list(self.connections):
                    for w in pair:
                        try:
                            w.transport.abort()
                        except Exception:
                            pass
            self.loop.call_soon_threadsafe(close_all)

    def run(self):
        self.loop = asyncio.new_event_loop()
        asyncio.set_event_loop(self.loop)
        server = self.loop.run_until_complete(asyncio.start_server(self.handle, "127.0.0.1", self.listen_port))
        self.loop.run_until_complete(server.serve_forever())


class WeakServer:
    """A conventional-TLS (ECDSA P-256 + X25519) listener posing as an enrollment endpoint.
    Counts handshakes and any application bytes that arrive after one."""

    def __init__(self, workdir):
        self.handshakes = 0
        self.attempts = 0
        self.app_bytes = 0
        key, cert = workdir / "weak-key.pem", workdir / "weak-cert.pem"
        subprocess.run(["openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1",
                        "-nodes", "-keyout", str(key), "-out", str(cert), "-days", "2", "-subj", "/CN=localhost",
                        "-addext", "subjectAltName=DNS:localhost"], check=True, capture_output=True)
        self.context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        self.context.load_cert_chain(str(cert), str(key))
        import socket
        self.sock = socket.socket()
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(16)
        self.port = self.sock.getsockname()[1]
        threading.Thread(target=self.serve, daemon=True).start()

    def serve(self):
        while True:
            conn, _ = self.sock.accept()
            self.attempts += 1
            threading.Thread(target=self.one, args=(conn,), daemon=True).start()

    def one(self, conn):
        try:
            conn.settimeout(5)
            tls = self.context.wrap_socket(conn, server_side=True)
            self.handshakes += 1
            data = tls.recv(65536)
            self.app_bytes += len(data)
            tls.close()
        except Exception:
            conn.close()


class Control:
    def __init__(self, args, relay, weak, workdir):
        self.args, self.relay, self.weak, self.workdir = args, relay, weak, workdir
        self.dev = pathlib.Path(args.dev_out)
        self.probes = {}

    def player(self, identity, *argv, stdin=None):
        cmd = [str(self.dev / "neptone-player"), "-tls", str(identity), "-name", "localhost",
               "-endpoint", "127.0.0.1:%d" % self.args.api_port, *argv]
        out = subprocess.run(cmd, input=stdin, capture_output=True, text=True, timeout=60)
        if out.returncode != 0:
            raise RuntimeError("%s: %s" % (" ".join(argv), out.stderr.strip() or out.stdout.strip()))
        text = out.stdout
        # neptone-player prints an ETag line before some bodies.
        lines = [l for l in text.splitlines() if not l.startswith("ETag:")]
        body = "\n".join(lines).strip()
        return json.loads(body) if body.startswith(("{", "[")) else body

    def operator(self, *argv, stdin=None):
        return self.player(self.dev / "devices" / "operator", *argv, stdin=stdin)

    def stack(self, *argv, timeout=180):
        out = subprocess.run([str(STACK), *argv], capture_output=True, text=True, timeout=timeout)
        if out.returncode != 0:
            raise RuntimeError("stack.sh %s: %s" % (" ".join(argv), out.stderr[-2000:]))
        return out.stdout

    def ensure_account(self, account, grants=None):
        accounts = self.operator("get", "/v1/admin/accounts").get("accounts", [])
        if not any(a.get("id") == account for a in accounts):
            self.operator("post", "/v1/admin/accounts", stdin=json.dumps({"id": account, "display_name": account}))
        if grants is not None:
            self.operator("put", "/v1/admin/accounts/%s/grants" % account, stdin=json.dumps({"libraries": grants}))

    def enroll(self, account, device, grants=None):
        self.ensure_account(account, grants)
        out = self.stack("enroll-code", account, device)
        qr = next(l for l in out.splitlines() if l.startswith("neptone://enroll?"))
        if grants is not None:  # enroll-code may (re)grant everything to a new account
            self.operator("put", "/v1/admin/accounts/%s/grants" % account, stdin=json.dumps({"libraries": grants}))
        return qr

    def devices(self, account):
        return self.operator("get", "/v1/admin/devices?account_id=%s" % account).get("devices", [])

    def revoke(self, account, device_uri=None, keep_probe=True):
        revoked = []
        probe = self.probes.get(account, {}).get("uri")
        for d in self.devices(account):
            if not d.get("active", True) or (keep_probe and d.get("uri") == probe):
                continue
            if device_uri and d.get("uri") != device_uri:
                continue
            self.operator("delete", "/v1/admin/devices/%s" % d["id"])
            revoked.append(d.get("uri") or d["id"])
        return revoked

    def probe(self, account):
        """A device of `account` owned by this script, for server-side reads."""
        if account in self.probes:
            return self.probes[account]["dir"]
        d = self.workdir / ("probe-" + account)
        shutil.rmtree(d, ignore_errors=True)
        qr = self.enroll(account, "e2e-probe-%d" % int(time.time()))
        out = subprocess.run([str(self.dev / "neptone-pki"), "redeem", "-qr", qr, "-dir", str(d),
                              "-client-ca", str(self.dev / "listener-ca.pem")], capture_output=True, text=True, timeout=60)
        if out.returncode != 0:
            raise RuntimeError("probe redeem: " + out.stderr)
        me = self.player(d, "get", "/v1/me")
        self.probes[account] = {"dir": d, "uri": me.get("device", {}).get("uri")}
        return d

    def api(self, action):
        if action not in ("stop", "start", "restart"):
            raise ValueError(action)
        args = [action, "api"] if action != "start" else ["up", "-d", "--wait", "--wait-timeout", "120", "api"]
        self.stack("compose", *args, timeout=240)
        return {"ok": True}


def make_handler(control):
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, fmt, *a):
            sys.stderr.write("control: " + (fmt % a) + "\n")

        def reply(self, status, obj):
            body = json.dumps(obj).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def route(self, method):
            url = urllib.parse.urlsplit(self.path)
            q = {k: v[0] for k, v in urllib.parse.parse_qs(url.query).items()}
            length = int(self.headers.get("Content-Length") or 0)
            body = json.loads(self.rfile.read(length) or b"{}") if length else {}
            c = control
            try:
                if method == "POST" and url.path == "/enroll":
                    qr = c.enroll(body["account"], body.get("device", "sim-%d" % int(time.time())), body.get("grants"))
                    return self.reply(200, {"qr": qr})
                if method == "POST" and url.path == "/weak-enroll":
                    qr = c.enroll(body["account"], "weak-%d" % int(time.time()))
                    # Swap only the enrollment address; the rest stays byte-exact (the app
                    # parses the canonical form strictly).
                    weak = re.sub(r"([?&]e=)[^&]*", lambda m: m.group(1) + "localhost:%d" % c.weak.port, qr, count=1)
                    return self.reply(200, {"qr": weak, "port": c.weak.port})
                if method == "GET" and url.path == "/weak-hits":
                    return self.reply(200, {"attempts": c.weak.attempts, "handshakes": c.weak.handshakes, "app_bytes": c.weak.app_bytes})
                if method == "POST" and url.path == "/grants":
                    c.ensure_account(body["account"], body["grants"])
                    return self.reply(200, {"ok": True})
                if method == "POST" and url.path == "/revoke":
                    return self.reply(200, {"revoked": c.revoke(body["account"], body.get("device_uri"))})
                if method == "POST" and url.path == "/account":
                    c.operator("patch", "/v1/admin/accounts/%s" % body["account"], stdin=json.dumps({"disabled": bool(body["disabled"])}))
                    return self.reply(200, {"ok": True})
                if method == "GET" and url.path == "/devices":
                    return self.reply(200, {"devices": c.devices(q["account"])})
                if method == "POST" and url.path == "/api":
                    return self.reply(200, c.api(body["action"]))
                if method == "POST" and url.path == "/relay":
                    c.relay.set_cut(bool(body["cut"]))
                    return self.reply(200, {"cut": c.relay.cut})
                if method == "GET" and url.path == "/evidence":
                    return self.reply(200, {"connections": c.relay.evidence[-int(q.get("last", "200")):]})
                if method == "GET" and url.path == "/server":
                    # A server-side read as the account: /v1/me/progress/{id}, /v1/me/queue, ...
                    return self.reply(200, {"body": c.player(c.probe(q["account"]), "get", q["path"])})
                if method == "POST" and url.path == "/progress":
                    # Another device moves the book: replace the server position (If-Match).
                    d = c.probe(body["account"])
                    current = c.player(d, "get", "/v1/me/progress/%s" % body["book_id"])
                    update = {"track_id": current["track_id"], "position_ms": int(body["position_ms"]),
                              "media_revision": current["media_revision"], "completed": False}
                    saved = c.player(d, "-if-match", '"%s"' % current["revision"], "put",
                                     "/v1/me/progress/%s" % body["book_id"], stdin=json.dumps(update))
                    return self.reply(200, {"body": saved})
                if method == "GET" and url.path == "/health":
                    return self.reply(200, {"ok": True})
                return self.reply(404, {"error": "no route"})
            except Exception as e:  # reported to the test, which fails with the message
                return self.reply(500, {"error": "%s: %s" % (type(e).__name__, e)})

        def do_GET(self):
            self.route("GET")

        def do_POST(self):
            self.route("POST")

    return Handler


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--control-port", type=int, default=58446)
    ap.add_argument("--relay-port", type=int, default=58447)
    ap.add_argument("--api-port", type=int, default=58443)
    ap.add_argument("--dev-out", required=True)
    ap.add_argument("--log-dir", required=True)
    args = ap.parse_args()
    log_dir = pathlib.Path(args.log_dir)
    log_dir.mkdir(parents=True, exist_ok=True)
    # run.sh stops us with SIGTERM. Unwind the context so the probe device
    # and temporary TLS private keys are deleted on shutdown and startup failure.
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    with tempfile.TemporaryDirectory(prefix="control-", dir=HERE / ".build") as temp:
        workdir = pathlib.Path(temp)
        relay = Relay(args.relay_port, args.api_port, log_dir / "tls-evidence.jsonl")
        threading.Thread(target=relay.run, daemon=True).start()
        weak = WeakServer(workdir)
        control = Control(args, relay, weak, workdir)
        server = ThreadingHTTPServer(("127.0.0.1", args.control_port), make_handler(control))
        print("control: http://127.0.0.1:%d relay :%d -> :%d weak :%d" % (args.control_port, args.relay_port, args.api_port, weak.port), flush=True)
        with server:
            server.serve_forever()


if __name__ == "__main__":
    main()
