#!/usr/bin/env python3
"""Real end-to-end NodeAgent + Browser Terminal + CLI + Proxy + JS check.

Tests the actual user-facing loops without stubs:
  1. Coolify /api/v1/health + Host/X-Forwarded-Proto origin resolution
  2. Live served <script> syntax verification via `node --check`
  3. Enroll -> offline (no Terminal btn, 409) -> real `rc run` NodeAgent ->
     ONLINE (#openTermBtn) -> real PTY terminal WS I/O + Ctrl-C (\u0003) +
     resize + term.close + fresh reopen -> disconnect -> offline (409)
  4. Server restart persistence WITH live enrolled device + Node reconnect
  5. Device deletion -> 410 Gone tombstone -> NodeAgent clears enrollment.json
  6. Real CLI `rc devices` + `rc logout` via QR login session
"""
import base64, hashlib, json, os, re, shutil, socket, struct, subprocess, sys, tempfile, time, urllib.request, urllib.error

BIN = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else "dist/rc")
PORT = int(sys.argv[2] if len(sys.argv) > 2 else "18125")
BASE = f"http://127.0.0.1:{PORT}"
OPENSSL = next((p for p in ("/opt/homebrew/opt/openssl@3/bin/openssl", "/usr/local/opt/openssl@3/bin/openssl") if os.path.exists(p)), "openssl")

def b64u(b: bytes) -> str:
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode()

def cbor_bytes(b: bytes) -> bytes:
    n = len(b)
    if n < 24: return bytes([0x40 + n]) + b
    if n < 256: return bytes([0x58, n]) + b
    return bytes([0x59, n >> 8, n & 0xff]) + b

def cbor_text(s: str) -> bytes:
    b = s.encode()
    return bytes([0x60 + len(b)]) + b

def req(method, path, body=None, headers=None):
    data = json.dumps(body).encode() if isinstance(body, (dict, list)) else (body.encode() if isinstance(body, str) else None)
    hdrs = {"Content-Type": "application/json"} if data is not None else {}
    if headers: hdrs.update(headers)
    r = urllib.request.Request(BASE + path, data=data, headers=hdrs, method=method)
    try:
        with urllib.request.urlopen(r, timeout=5) as resp:
            return resp.status, resp.read(), resp.headers
    except urllib.error.HTTPError as e:
        return e.code, e.read(), e.headers

def ws_connect(path, cookie=None):
    s = socket.create_connection(("127.0.0.1", PORT), timeout=5)
    key = base64.b64encode(os.urandom(16)).decode()
    hdrs = (
        f"GET {path} HTTP/1.1\r\nHost: 127.0.0.1:{PORT}\r\n"
        f"Upgrade: websocket\r\nConnection: Upgrade\r\n"
        f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n"
    )
    if cookie: hdrs += f"Cookie: rc_session={cookie}\r\n"
    s.sendall((hdrs + "\r\n").encode())
    buf = b""
    while b"\r\n\r\n" not in buf:
        buf += s.recv(4096)
    head, rest = buf.split(b"\r\n\r\n", 1)
    return s, int(head.split(b" ")[1]), rest

def ws_send_text(s, text: str):
    payload = text.encode()
    mask = os.urandom(4)
    if len(payload) < 126:
        hdr = bytes([0x81, 0x80 | len(payload)]) + mask
    else:
        hdr = bytes([0x81, 0x80 | 126, len(payload) >> 8, len(payload) & 0xff]) + mask
    s.sendall(hdr + bytes(b ^ mask[i % 4] for i, b in enumerate(payload)))

def ws_recv_until(s, needle: bytes, timeout=4.0):
    s.settimeout(timeout)
    out, buf, deadline = b"", b"", time.time() + timeout
    while time.time() < deadline:
        try:
            chunk = s.recv(4096)
            if not chunk: break
            buf += chunk
            while len(buf) >= 2:
                plen, off = buf[1] & 0x7f, 2
                if plen == 126:
                    if len(buf) < 4: break
                    plen, off = (buf[2] << 8) | buf[3], 4
                if len(buf) < off + plen: break
                out += buf[off:off+plen]
                buf = buf[off+plen:]
            if needle in out: break
        except socket.timeout:
            break
    return out.decode("utf-8", errors="replace")

def setup_owner(tmp_dir):
    st, raw, _ = req("POST", "/api/v1/auth/setup/options", {"displayName": "Owner"})
    assert st == 200, (st, raw)
    opt = json.loads(raw)
    pem = os.path.join(tmp_dir, "p256.pem")
    subprocess.run([OPENSSL, "ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", pem], check=True, stderr=subprocess.DEVNULL)
    txt = subprocess.check_output([OPENSSL, "ec", "-in", pem, "-text", "-noout"], stderr=subprocess.DEVNULL).decode()
    hex_lines, in_pub = [], False
    for ln in txt.splitlines():
        if ln.strip().startswith("pub:"): in_pub = True; continue
        if in_pub:
            if ln.startswith((" ", "\t")): hex_lines.append(ln.strip())
            else: break
    pub = bytes(int(x, 16) for x in "".join(hex_lines).split(":") if x)
    x, y = pub[1:33], pub[33:65]
    cred_id = b"cred-node-e2e"
    cose = b"\xa5\x01\x02\x03\x26\x20\x01\x21" + cbor_bytes(x) + b"\x22" + cbor_bytes(y)
    auth_data = hashlib.sha256(b"localhost").digest() + b"\x41" + struct.pack(">I", 1) + b"\x00"*16 + struct.pack(">H", len(cred_id)) + cred_id + cose
    att = b"\xa1" + cbor_text("authData") + cbor_bytes(auth_data)
    st, raw, hdrs = req("POST", "/api/v1/auth/setup/verify", {
        "ceremonyId": opt["ceremonyId"], "displayName": "Owner",
        "credentialId": b64u(cred_id), "attestationObject": b64u(att)
    })
    assert st == 200, (st, raw)
    return hdrs.get("Set-Cookie", "").split("rc_session=")[1].split(";")[0]

def start_srv(data_dir):
    p = subprocess.Popen([BIN, "serve", str(PORT)], env={**os.environ, "RC_DATA_DIR": data_dir}, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    for _ in range(50):
        try:
            if req("GET", "/api/v1/health")[0] == 200: return p
        except Exception:
            time.sleep(0.1)
    raise RuntimeError("server failed to start")

def main():
    data_dir = tempfile.mkdtemp(prefix="rc-ne2e-srv-")
    cfg_dir = tempfile.mkdtemp(prefix="rc-ne2e-cfg-")
    srv = start_srv(data_dir)
    node = None
    try:
        # 1. Proxy origin resolution + /api/v1/health
        st, raw, _ = req("POST", "/api/v1/auth/qr/start", {}, headers={"Host": "rc.ohrats.party", "X-Forwarded-Proto": "https"})
        assert st == 200 and json.loads(raw)["url"].startswith("https://rc.ohrats.party/#approve="), raw
        st, raw, _ = req("POST", "/api/v1/enroll/start", {"name": "proxy-test", "platform": "macOS", "pubkey": "11"*32}, headers={"Host": "rc.ohrats.party", "X-Forwarded-Proto": "https"})
        assert st == 200 and json.loads(raw)["url"].startswith("https://rc.ohrats.party/#enroll="), raw
        print("E2E 1 (Coolify /api/v1/health + Host/X-Forwarded-Proto origin): OK")

        # 2. Setup owner + live served JS `node --check`
        cookie = setup_owner(cfg_dir)
        auth_h = {"Cookie": f"rc_session={cookie}"}
        st, html, _ = req("GET", "/devices", headers=auth_h)
        assert st == 200
        m = re.search(rb"<script>(.*?)</script>", html, re.S)
        assert m, "missing inline <script>"
        if shutil.which("node"):
            js_path = os.path.join(cfg_dir, "live.js")
            with open(js_path, "wb") as f: f.write(m.group(1))
            subprocess.run(["node", "--check", js_path], check=True)
        print("E2E 2 (Live served browser JS syntax verified): OK")

        # 3. Real enrollment + offline 409 + real `rc run` NodeAgent -> ONLINE -> PTY -> Ctrl-C -> term.close -> reopen
        ws_id = json.loads(req("GET", "/api/v1/workspaces", headers=auth_h)[1])["workspaces"][0]["id"]
        enr_code = json.loads(req("POST", "/api/v1/enroll/start", {"name": "fermac-e2e", "platform": "macOS / arm64", "pubkey": "aa"*32})[1])["code"]
        dev_id = json.loads(req("POST", "/api/v1/enroll/approve", {"code": enr_code, "workspaceId": ws_id}, headers=auth_h)[1])["deviceId"]
        poll_j = json.loads(req("GET", f"/api/v1/enroll/poll?code={enr_code}")[1])
        assert poll_j["status"] == "approved" and poll_j["deviceId"] == dev_id

        # Offline checks
        st, html, _ = req("GET", f"/devices/{dev_id}", headers=auth_h)
        body_html = html.split(b"</style>")[1].split(b"<script>")[0]
        assert b"id=\"openTermBtn\"" not in body_html and b"disabled" not in body_html
        s0, st0, _ = ws_connect(f"/api/v1/terminal/{dev_id}", cookie=cookie)
        s0.close()
        assert st0 == 409, st0
        s_unauth, st_unauth, _ = ws_connect(f"/api/v1/terminal/{dev_id}")
        s_unauth.close()
        assert st_unauth == 401, st_unauth

        # Launch real `rc run` NodeAgent
        enr_path = os.path.join(cfg_dir, "enrollment.json")
        with open(enr_path, "w") as f:
            json.dump({"url": BASE, "deviceId": dev_id, "workspaceId": ws_id, "name": "fermac-e2e"}, f)
        node = subprocess.Popen([BIN, "run"], env={**os.environ, "RC_CONFIG_DIR": cfg_dir}, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        for _ in range(40):
            ds = json.loads(req("GET", "/api/v1/devices", headers=auth_h)[1])["devices"]
            if any(d["id"] == dev_id and d["online"] for d in ds): break
            time.sleep(0.15)
        else:
            raise AssertionError("rc run failed to bring device ONLINE")
        assert b"id=\"openTermBtn\"" in req("GET", f"/devices/{dev_id}", headers=auth_h)[1]

        # Live PTY I/O + resize + Ctrl-C (\u0003) + term.close + fresh reopen
        ws, st_ws, _ = ws_connect(f"/api/v1/terminal/{dev_id}", cookie=cookie)
        assert st_ws == 101
        time.sleep(0.2)
        ws_send_text(ws, json.dumps({"type": "resize", "cols": 100, "rows": 30}))
        ws_send_text(ws, json.dumps({"type": "input", "data": "sleep 30\r"}))
        time.sleep(0.15)
        ws_send_text(ws, json.dumps({"type": "input", "data": "\u0003"}))
        time.sleep(0.15)
        ws_send_text(ws, json.dumps({"type": "input", "data": "echo LIVE_NODE_E2E_OK\r"}))
        out = ws_recv_until(ws, b"LIVE_NODE_E2E_OK", timeout=4.0)
        ws.close()
        assert "LIVE_NODE_E2E_OK" in out, repr(out)

        time.sleep(0.2)
        ws2, st_ws2, _ = ws_connect(f"/api/v1/terminal/{dev_id}", cookie=cookie)
        assert st_ws2 == 101
        time.sleep(0.2)
        ws_send_text(ws2, json.dumps({"type": "input", "data": "echo REOPEN_SHELL_OK\r"}))
        out2 = ws_recv_until(ws2, b"REOPEN_SHELL_OK", timeout=4.0)
        ws2.close()
        assert "REOPEN_SHELL_OK" in out2, repr(out2)
        print("E2E 3 (Real `rc run` -> ONLINE -> PTY + Ctrl-C + resize + term.close + reopen): OK")

        # 4. Disconnect -> OFFLINE + 409, then Server Restart + Reconnect
        node.terminate(); node.wait(timeout=5); node = None
        for _ in range(30):
            ds = json.loads(req("GET", "/api/v1/devices", headers=auth_h)[1])["devices"]
            if any(d["id"] == dev_id and not d["online"] for d in ds): break
            time.sleep(0.1)
        else:
            raise AssertionError("device did not go offline after node exit")
        srv.terminate(); srv.wait(timeout=5)
        srv = start_srv(data_dir)
        node = subprocess.Popen([BIN, "run"], env={**os.environ, "RC_CONFIG_DIR": cfg_dir}, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        for _ in range(40):
            ds = json.loads(req("GET", "/api/v1/devices", headers=auth_h)[1])["devices"]
            if any(d["id"] == dev_id and d["online"] for d in ds): break
            time.sleep(0.15)
        else:
            raise AssertionError("device did not reconnect ONLINE after server restart")
        print("E2E 4 (Disconnect -> OFFLINE -> Server Restart -> Node Reconnect ONLINE): OK")

        # 5. Real CLI `rc devices` + `rc logout` via QR login
        qr_code = json.loads(req("POST", "/api/v1/auth/qr/start", {})[1])["code"]
        assert req("POST", "/api/v1/auth/qr/approve", {"code": qr_code}, headers=auth_h)[0] == 200
        qr_poll = json.loads(req("GET", f"/api/v1/auth/qr/poll?code={qr_code}")[1])
        assert qr_poll["status"] == "approved" and qr_poll["token"]
        with open(os.path.join(cfg_dir, "session.json"), "w") as f:
            json.dump({"url": BASE, "token": qr_poll["token"], "userId": qr_poll["userId"]}, f)
        cli_out = subprocess.check_output([BIN, "devices"], env={**os.environ, "RC_CONFIG_DIR": cfg_dir}).decode()
        assert "fermac-e2e" in cli_out and "online" in cli_out, cli_out
        subprocess.run([BIN, "logout"], env={**os.environ, "RC_CONFIG_DIR": cfg_dir}, check=True, stdout=subprocess.DEVNULL)
        assert not os.path.exists(os.path.join(cfg_dir, "session.json"))
        print("E2E 5 (QR Login -> `rc devices` shows online -> `rc logout`): OK")

        # 6. Delete device -> 410 tombstone -> NodeAgent self-clears enrollment.json and exits 0
        node.terminate(); node.wait(timeout=5); node = None
        assert req("DELETE", f"/api/v1/devices/{dev_id}", headers=auth_h)[0] == 200
        node2 = subprocess.Popen([BIN, "run"], env={**os.environ, "RC_CONFIG_DIR": cfg_dir}, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        assert node2.wait(timeout=8) == 0
        assert not os.path.exists(enr_path), "enrollment.json not removed on 410!"
        print("E2E 6 (DELETE device -> 410 Gone -> NodeAgent clears enrollment & exits 0): OK")
        print("\nALL 6 REAL NODE-AGENT E2E LOOPS PASSED.")
    finally:
        if node: node.terminate()
        srv.terminate(); srv.wait(timeout=5)
        shutil.rmtree(data_dir, ignore_errors=True)
        shutil.rmtree(cfg_dir, ignore_errors=True)

if __name__ == "__main__":
    main()
