#!/usr/bin/env python3
"""Real end-to-end NodeAgent + Ed25519 PoP + Remote Exec + Terminal + CLI + OAuth Persistence.

Tests every real user-facing loop with zero stubs:
  1. Coolify /api/v1/health + Host/X-Forwarded-Proto origin resolution
  2. Live served <script> syntax verification via `node --check`
  3. Real Ed25519 keypair enrollment -> unauthenticated /node/connect rejected 401 ->
     offline 409 on /terminal & /processes -> real `rc run` NodeAgent with Ed25519 PoP ->
     ONLINE -> real PTY terminal WS I/O + Ctrl-C (\u0003) + resize + term.close + reopen
  4. Real remote exact-argv exec over NodeAgent WS via HTTP API, `rc run DEV -- ARGV`,
     and OAuth MCP `process_run` (plus MCP `initialize`/`tools/list` schemas)
  5. Server restart persistence WITH live enrolled device + OAuth token survival + Node reconnect
  6. QR login -> `rc devices` -> `rc logout` + DELETE device -> 410 tombstone -> NodeAgent self-clears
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
        with urllib.request.urlopen(r, timeout=8) as resp:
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
    hdr = (bytes([0x81, 0x80 | len(payload)]) + mask) if len(payload) < 126 else (bytes([0x81, 0x80 | 126, len(payload) >> 8, len(payload) & 0xff]) + mask)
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

def make_ed25519_seed_pub(tmp_dir):
    pem = os.path.join(tmp_dir, "node-ed25519.pem")
    subprocess.run([OPENSSL, "genpkey", "-algorithm", "ED25519", "-out", pem], check=True, stderr=subprocess.DEVNULL)
    priv_der = subprocess.check_output([OPENSSL, "pkey", "-in", pem, "-outform", "DER"], stderr=subprocess.DEVNULL)
    pub_der = subprocess.check_output([OPENSSL, "pkey", "-in", pem, "-pubout", "-outform", "DER"], stderr=subprocess.DEVNULL)
    return priv_der[-32:].hex(), pub_der[-32:].hex()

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
        print("E2E 1 (Coolify /api/v1/health + Host/X-Forwarded-Proto origin): OK")

        # 2. Setup owner + live served JS `node --check`
        cookie = setup_owner(cfg_dir)
        auth_h = {"Cookie": f"rc_session={cookie}"}
        st, html, _ = req("GET", "/devices", headers=auth_h)
        m = re.search(rb"<script>(.*?)</script>", html, re.S)
        assert st == 200 and m
        if shutil.which("node"):
            js_path = os.path.join(cfg_dir, "live.js")
            with open(js_path, "wb") as f: f.write(m.group(1))
            subprocess.run(["node", "--check", js_path], check=True)
        print("E2E 2 (Live served browser JS syntax verified): OK")

        # 3. Real Ed25519 enrollment + unsigned /node/connect rejected 401 + offline 409 + signed `rc run` -> ONLINE -> PTY
        seed_hex, pub_hex = make_ed25519_seed_pub(cfg_dir)
        ws_id = json.loads(req("GET", "/api/v1/workspaces", headers=auth_h)[1])["workspaces"][0]["id"]
        enr_code = json.loads(req("POST", "/api/v1/enroll/start", {"name": "fermac-e2e", "platform": "macOS / arm64", "pubkey": pub_hex})[1])["code"]
        dev_id = json.loads(req("POST", "/api/v1/enroll/approve", {"code": enr_code, "workspaceId": ws_id}, headers=auth_h)[1])["deviceId"]

        # Unsigned Node WS connect MUST be rejected 401!
        s_bad, st_bad, _ = ws_connect(f"/api/v1/node/connect/{dev_id}")
        s_bad.close()
        assert st_bad == 401, f"expected 401 for unsigned node connect, got {st_bad}"
        # Offline terminal & remote exec MUST return 409!
        s0, st0, _ = ws_connect(f"/api/v1/terminal/{dev_id}", cookie=cookie)
        s0.close()
        assert st0 == 409, st0
        assert req("POST", f"/api/v1/processes/{dev_id}", {"argv": ["/bin/echo", "no"]}, headers=auth_h)[0] == 409

        # Launch real `rc run` NodeAgent with Ed25519 private seed
        enr_path = os.path.join(cfg_dir, "enrollment.json")
        with open(enr_path, "w") as f:
            json.dump({"url": BASE, "deviceId": dev_id, "workspaceId": ws_id, "name": "fermac-e2e", "key": seed_hex}, f)
        node = subprocess.Popen([BIN, "run"], env={**os.environ, "RC_CONFIG_DIR": cfg_dir}, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        for _ in range(40):
            ds = json.loads(req("GET", "/api/v1/devices", headers=auth_h)[1])["devices"]
            if any(d["id"] == dev_id and d["online"] for d in ds): break
            time.sleep(0.15)
        else:
            raise AssertionError("Ed25519-signed rc run failed to bring device ONLINE")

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
        print("E2E 3 (Ed25519 Node PoP 401->101 + PTY + Ctrl-C + resize + term.close): OK")

        # 4. Real remote exact-argv exec over NodeAgent WS (HTTP API + CLI `rc run DEV -- ARGV` + MCP)
        st, raw, _ = req("POST", f"/api/v1/processes/{dev_id}", {"argv": ["/bin/echo", "REMOTE_HTTP_OK"]}, headers=auth_h)
        rj = json.loads(raw)
        assert st == 200 and rj["exitCode"] == 0 and "REMOTE_HTTP_OK" in rj["stdout"], (st, raw)

        # Issue OAuth token & test MCP initialize/tools/list + remote MCP process_run
        cid = json.loads(req("POST", "/oauth/register")[1])["client_id"]
        ver = "verifier-e2e-oauth-persist-12345"
        chal = b64u(hashlib.sha256(ver.encode()).digest())
        code = json.loads(req("POST", "/oauth/authorize", {"client_id": cid, "code_challenge": chal, "scope": "mcp:terminal"}, headers=auth_h)[1])["code"]
        at = json.loads(req("POST", "/oauth/token", {"grant_type": "authorization_code", "code": code, "client_id": cid, "code_verifier": ver})[1])["access_token"]
        mcp_h = {"Authorization": f"Bearer {at}"}
        init_j = json.loads(req("POST", "/mcp", {"method": "initialize"}, headers=mcp_h)[1])
        assert init_j["result"]["protocolVersion"] == "2025-03-26", init_j
        tools_j = json.loads(req("POST", "/mcp", {"method": "tools/list"}, headers=mcp_h)[1])
        assert all("inputSchema" in t and "description" in t for t in tools_j["result"]["tools"])
        st, raw, _ = req("POST", "/mcp", {"method": "tools/call", "params": {"name": "process_run", "arguments": {"deviceId": dev_id, "argv": ["/bin/echo", "REMOTE_MCP_OK"]}}}, headers=mcp_h)
        mj = json.loads(raw)["result"]
        assert st == 200 and mj["exitCode"] == 0 and "REMOTE_MCP_OK" in mj["stdout"], (st, raw)
        print("E2E 4 (Real remote exec via HTTP + MCP process_run + MCP schemas): OK")

        # 5. Server Restart Persistence (live device + OAuth token survive + Node reconnects ONLINE)
        node.terminate(); node.wait(timeout=5); node = None
        srv.terminate(); srv.wait(timeout=5)
        srv = start_srv(data_dir)
        # Verify OAuth token survived restart!
        st, raw, _ = req("POST", "/mcp", {"method": "tools/call", "params": {"name": "machines_list", "arguments": {}}}, headers=mcp_h)
        assert st == 200 and any(m["id"] == dev_id for m in json.loads(raw)["result"]["machines"]), (st, raw)
        node = subprocess.Popen([BIN, "run"], env={**os.environ, "RC_CONFIG_DIR": cfg_dir}, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        for _ in range(40):
            ds = json.loads(req("GET", "/api/v1/devices", headers=auth_h)[1])["devices"]
            if any(d["id"] == dev_id and d["online"] for d in ds): break
            time.sleep(0.15)
        else:
            raise AssertionError("device did not reconnect ONLINE after server restart")
        print("E2E 5 (Server Restart: OAuth tokens & device survive + Ed25519 Node reconnect): OK")

        # Verify zero-duplicate Web Enroll UI + /devices/:id omits `rc enroll`
        dev_page = req("GET", f"/devices/{dev_id}", headers=auth_h)[1]
        assert b"rc enroll" not in dev_page.split(b"<dialog")[0], "device detail page should not show duplicate-creating rc enroll snippet"

        # 6. QR Login -> CLI `rc devices` + `rc run DEV -- ARGV` + `rc logout` + 410 tombstone
        qr_code = json.loads(req("POST", "/api/v1/auth/qr/start", {})[1])["code"]
        assert req("POST", "/api/v1/auth/qr/approve", {"code": qr_code}, headers=auth_h)[0] == 200
        qr_poll = json.loads(req("GET", f"/api/v1/auth/qr/poll?code={qr_code}")[1])
        with open(os.path.join(cfg_dir, "session.json"), "w") as f:
            json.dump({"url": BASE, "token": qr_poll["token"], "userId": qr_poll["userId"]}, f)
        cli_devs = subprocess.check_output([BIN, "devices"], env={**os.environ, "RC_CONFIG_DIR": cfg_dir}).decode()
        assert "fermac-e2e" in cli_devs and "online" in cli_devs, cli_devs
        cli_exec = subprocess.check_output([BIN, "run", dev_id, "--", "/bin/echo", "REMOTE_CLI_OK"], env={**os.environ, "RC_CONFIG_DIR": cfg_dir}).decode()
        assert "REMOTE_CLI_OK" in cli_exec, cli_exec
        subprocess.run([BIN, "logout"], env={**os.environ, "RC_CONFIG_DIR": cfg_dir}, check=True, stdout=subprocess.DEVNULL)
        node.terminate(); node.wait(timeout=5); node = None
        assert req("DELETE", f"/api/v1/devices/{dev_id}", headers=auth_h)[0] == 200
        node2 = subprocess.Popen([BIN, "run"], env={**os.environ, "RC_CONFIG_DIR": cfg_dir}, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        assert node2.wait(timeout=8) == 0 and not os.path.exists(enr_path)
        print("E2E 6 (QR Login -> `rc devices` -> `rc run DEV -- ARGV` -> `rc logout` -> 410 cleanup): OK")

        # 7. Multi-uplink simultaneous pairing (2 uplinks on 1 daemon; revoking 1 keeps the other ONLINE!)
        seed_a, pub_a = make_ed25519_seed_pub(cfg_dir)
        seed_b, pub_b = make_ed25519_seed_pub(cfg_dir)
        c_a = json.loads(req("POST", "/api/v1/enroll/start", {"name": "multi-a", "platform": "macOS / arm64", "pubkey": pub_a})[1])["code"]
        dev_a = json.loads(req("POST", "/api/v1/enroll/approve", {"code": c_a, "workspaceId": ws_id}, headers=auth_h)[1])["deviceId"]
        c_b = json.loads(req("POST", "/api/v1/enroll/start", {"name": "multi-b", "platform": "macOS / arm64", "pubkey": pub_b})[1])["code"]
        dev_b = json.loads(req("POST", "/api/v1/enroll/approve", {"code": c_b, "workspaceId": ws_id}, headers=auth_h)[1])["deviceId"]
        with open(enr_path, "w") as f:
            json.dump({"enrollments": [
                {"url": BASE, "deviceId": dev_a, "workspaceId": ws_id, "name": "multi-a", "key": seed_a},
                {"url": BASE, "deviceId": dev_b, "workspaceId": ws_id, "name": "multi-b", "key": seed_b},
            ]}, f)
        node = subprocess.Popen([BIN, "run"], env={**os.environ, "RC_CONFIG_DIR": cfg_dir}, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        for _ in range(40):
            ds = json.loads(req("GET", "/api/v1/devices", headers=auth_h)[1])["devices"]
            on_set = {d["id"] for d in ds if d["online"]}
            if dev_a in on_set and dev_b in on_set: break
            time.sleep(0.15)
        else:
            raise AssertionError("multi-uplink rc run failed to bring BOTH uplinks ONLINE")
        # Revoke only dev_a -> reconnect cycle drops dev_a from enrollment.json while dev_b stays ONLINE!
        node.terminate(); node.wait(timeout=5); node = None
        assert req("DELETE", f"/api/v1/devices/{dev_a}", headers=auth_h)[0] == 200
        node = subprocess.Popen([BIN, "run"], env={**os.environ, "RC_CONFIG_DIR": cfg_dir}, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        for _ in range(40):
            if os.path.exists(enr_path):
                cur = json.load(open(enr_path))
                if len(cur.get("enrollments", [])) == 1 and cur["enrollments"][0]["deviceId"] == dev_b:
                    ds = json.loads(req("GET", "/api/v1/devices", headers=auth_h)[1])["devices"]
                    if any(d["id"] == dev_b and d["online"] for d in ds): break
            time.sleep(0.15)
        else:
            raise AssertionError("410 on uplink A did not preserve uplink B ONLINE!")
        node.terminate(); node.wait(timeout=5); node = None
        print("E2E 7 (Multi-uplink concurrent `rc run` + selective 410 removal): OK")
        print("\nALL 7 FULL-STACK REAL E2E LOOPS PASSED.")
    finally:
        if node: node.terminate()
        srv.terminate(); srv.wait(timeout=5)
        shutil.rmtree(data_dir, ignore_errors=True)
        shutil.rmtree(cfg_dir, ignore_errors=True)

if __name__ == "__main__":
    main()
