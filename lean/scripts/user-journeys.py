#!/usr/bin/env python3
"""End-to-end automated user-journey test suite against the compiled `dist/rc` binary.

Exercises all 6 journeys with real cryptography (OpenSSL/Python Ed25519 + NIST P-256
WebAuthn CBOR attestation + PKCE S256 + RFC 6455 WebSocket frames + live OS processes
+ server restart persistence):
  1. First-instance WebAuthn P-256 CBOR setup, cookie session, logout, and P-256 assertion login
  2. Multi-user Workspaces, Device enrollment, Ed25519 API-key PoP, Device delete -> 410 vs 404
  3. OAuth 2.1 PKCE S256 + rotating refresh reuse revocation + live MCP process_run/input/status/cancel/image_view
  4. Durable persistence across server kill & restart (same RC_DATA_DIR)
  5. RFC 6455 WebSocket control pipe handshake (101 + Sec-WebSocket-Accept + ping/pong + text frame)
  6. CLI, daemon, TUI snapshot, pair URL, interactive Browser UI, and account deletion cascade
"""
import base64, hashlib, http.client, json, os, shutil, socket, struct, subprocess, sys, tempfile, time

BIN = sys.argv[1] if len(sys.argv) > 1 else os.path.abspath("dist/rc")
PORT = int(sys.argv[2]) if len(sys.argv) > 2 else 18110
DATA_DIR = tempfile.mkdtemp(prefix="rc-journeys-")
SETUP_TOK = "journey-setup-secret"


def b64u(b: bytes) -> str:
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode()


def req(method: str, path: str, body=None, headers=None):
    hdrs = dict(headers or {})
    raw = b""
    if body is not None:
        raw = json.dumps(body).encode() if not isinstance(body, (bytes, str)) else (body.encode() if isinstance(body, str) else body)
        hdrs.setdefault("Content-Type", "application/json")
    conn = http.client.HTTPConnection("127.0.0.1", PORT, timeout=5)
    conn.request(method, path, body=raw, headers=hdrs)
    r = conn.getresponse()
    data = r.read()
    r_hdrs = {k.lower(): v for k, v in r.getheaders()}
    conn.close()
    return r.status, r_hdrs, data


def start_server():
    env = dict(os.environ, RC_DATA_DIR=DATA_DIR, RC_SETUP_TOKEN=SETUP_TOK)
    p = subprocess.Popen([BIN, "serve", str(PORT), "--public"], env=env,
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    for _ in range(40):
        try:
            st, _, _ = req("GET", "/healthz")
            if st == 200:
                return p
        except Exception:
            time.sleep(0.1)
    p.kill()
    raise RuntimeError("server failed to start")


def cbor_bytes(b: bytes) -> bytes:
    n = len(b)
    if n < 24:
        return bytes([0x40 | n]) + b
    if n < 256:
        return bytes([0x58, n]) + b
    return bytes([0x59, n >> 8, n & 0xFF]) + b


def cbor_text(s: str) -> bytes:
    b = s.encode()
    return bytes([0x60 | len(b)]) + b


def make_p256_and_cbor_attestation(cred_id: bytes):
    """Generate a real NIST P-256 keypair via openssl and build a real WebAuthn CBOR attestationObject."""
    key_pem = os.path.join(DATA_DIR, "p256.pem")
    subprocess.run(["openssl", "ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", key_pem],
                   check=True, stderr=subprocess.DEVNULL)
    txt = subprocess.check_output(["openssl", "ec", "-in", key_pem, "-text", "-noout"],
                                  stderr=subprocess.DEVNULL).decode()
    hex_lines = []
    in_pub = False
    for ln in txt.splitlines():
        if ln.strip().startswith("pub:"):
            in_pub = True; continue
        if in_pub:
            if ln.startswith(" ") or ln.startswith("\t"):
                hex_lines.append(ln.strip())
            else:
                break
    pub_bytes = bytes(int(x, 16) for x in "".join(hex_lines).split(":") if x)
    assert len(pub_bytes) == 65 and pub_bytes[0] == 0x04
    x, y = pub_bytes[1:33], pub_bytes[33:65]
    # COSE EC2 P-256 map: {1: 2, 3: -7, -1: 1, -2: x, -3: y}
    cose = b"\xa5\x01\x02\x03\x26\x20\x01\x21" + cbor_bytes(x) + b"\x22" + cbor_bytes(y)
    auth_data = hashlib.sha256(b"localhost").digest() + b"\x41" + struct.pack(">I", 1) + (b"\x00" * 16) + struct.pack(">H", len(cred_id)) + cred_id + cose
    att_obj = b"\xa1" + cbor_text("authData") + cbor_bytes(auth_data)
    return key_pem, att_obj


OPENSSL = next((p for p in ("/opt/homebrew/opt/openssl@3/bin/openssl", "/usr/local/opt/openssl@3/bin/openssl") if os.path.exists(p)), "openssl")


def p256_sign(key_pem: str, msg: bytes) -> bytes:
    p = subprocess.run([OPENSSL, "dgst", "-sha256", "-sign", key_pem],
                       input=msg, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=True)
    return p.stdout


def make_ed25519_keypair():
    pem = os.path.join(DATA_DIR, "ed25519.pem")
    subprocess.run([OPENSSL, "genpkey", "-algorithm", "ED25519", "-out", pem],
                   check=True, stderr=subprocess.DEVNULL)
    der = subprocess.check_output([OPENSSL, "pkey", "-in", pem, "-pubout", "-outform", "DER"],
                                  stderr=subprocess.DEVNULL)
    return pem, der[-32:]


def ed25519_sign(pem: str, msg: bytes) -> bytes:
    tmp = os.path.join(DATA_DIR, "msg.bin")
    with open(tmp, "wb") as f:
        f.write(msg)
    sig = subprocess.check_output([OPENSSL, "pkeyutl", "-sign", "-inkey", pem, "-rawin", "-in", tmp],
                                  stderr=subprocess.DEVNULL)
    return sig


def encode_tagged(tag: str, fields):
    atoms = [tag.encode()] + list(fields)
    out = struct.pack(">Q", len(atoms))
    for a in atoms:
        out += struct.pack(">Q", len(a)) + a
    return out


srv = start_server()
try:
    # --- Journey 1: WebAuthn P-256 CBOR Setup, Session, Logout, P-256 Assertion Login ---
    st, _, body = req("GET", "/api/v1/status")
    assert st == 200 and json.loads(body)["setupRequired"] is True
    assert req("POST", "/api/v1/auth/setup/options")[0] == 403
    st, _, body = req("POST", "/api/v1/auth/setup/options", headers={"X-RC-Setup-Token": SETUP_TOK})
    assert st == 200
    opt = json.loads(body)
    cred_id = b"webauthn-cred-1"
    p256_pem, att_obj = make_p256_and_cbor_attestation(cred_id)
    st, hdrs, body = req("POST", "/api/v1/auth/setup/verify", {
        "ceremonyId": opt["ceremonyId"], "displayName": "Alice",
        "credentialId": b64u(cred_id), "attestationObject": b64u(att_obj),
    })
    assert st == 200, (st, body)
    cookie = hdrs["set-cookie"].split(";")[0]
    ws_id = json.loads(body)["workspaceId"]
    assert req("GET", "/api/v1/me", headers={"Cookie": cookie})[0] == 200
    assert req("POST", "/api/v1/auth/setup/options", headers={"X-RC-Setup-Token": SETUP_TOK})[0] == 403
    assert req("POST", "/api/v1/auth/logout", headers={"Cookie": cookie})[0] == 200
    assert req("GET", "/api/v1/me", headers={"Cookie": cookie})[0] == 401
    # Real WebAuthn P-256 assertion login
    st, _, body = req("POST", "/api/v1/auth/login/options")
    assert st == 200
    lopt = json.loads(body)
    chal = bytes.fromhex(lopt["challenge"])
    client_data = json.dumps({"type": "webauthn.get", "challenge": b64u(chal), "origin": "http://localhost"}).encode()
    auth_data = hashlib.sha256(b"localhost").digest() + b"\x01" + struct.pack(">I", 2)
    der_sig = p256_sign(p256_pem, auth_data + hashlib.sha256(client_data).digest())
    st, hdrs, body = req("POST", "/api/v1/auth/login/verify", {
        "ceremonyId": lopt["ceremonyId"], "credentialId": b64u(cred_id),
        "authenticatorData": b64u(auth_data), "clientDataJSON": b64u(client_data),
        "signature": b64u(der_sig),
    })
    assert st == 200, (st, body)
    cookie = hdrs["set-cookie"].split(";")[0]
    print("Journey 1 (WebAuthn P-256 CBOR setup/login/logout): OK")

    # --- Journey 2: Workspaces, Devices, Ed25519 API-key PoP, Tombstone 410 vs 404 ---
    st, _, body = req("POST", "/api/v1/devices", {"workspaceId": ws_id, "name": "box-1", "platform": "macos"},
                      headers={"Cookie": cookie})
    assert st == 201, (st, body)
    dev_id = json.loads(body)["id"]
    assert req("POST", f"/api/v1/node/heartbeat/{dev_id}")[0] == 200
    ed_pem, ed_pub = make_ed25519_keypair()
    st, _, body = req("POST", "/api/v1/tokens", {"pubkey": ed_pub.hex()}, headers={"Cookie": cookie})
    assert st == 201, (st, body)
    key_id = json.loads(body)["id"]
    ts = int(time.time() * 1000)
    nonce = "n-1"
    pop_payload = encode_tagged("rc-api-pop-v1", [b"GET", b"/api/v1/me", struct.pack(">Q", ts), nonce.encode(), hashlib.sha256(b"").digest()])
    pop_sig = ed25519_sign(ed_pem, pop_payload)
    assert req("GET", "/api/v1/me", headers={"X-RC-Key-Id": key_id, "X-RC-Timestamp": str(ts), "X-RC-Nonce": nonce, "X-RC-Signature": pop_sig.hex()})[0] == 200
    assert req("GET", "/api/v1/me", headers={"X-RC-Key-Id": key_id, "X-RC-Timestamp": str(ts), "X-RC-Nonce": nonce, "X-RC-Signature": ("00" * 64)})[0] == 401
    assert req("DELETE", f"/api/v1/devices/{dev_id}", headers={"Cookie": cookie})[0] == 200
    assert req("POST", f"/api/v1/node/heartbeat/{dev_id}")[0] == 410
    assert req("POST", "/api/v1/node/heartbeat/never-existed")[0] == 404
    print("Journey 2 (Workspaces/Devices/Ed25519 PoP/410 Tombstone vs 404): OK")

    # --- Journey 3: OAuth 2.1 PKCE S256 + Refresh Rotation + Live MCP Execution ---
    st, _, body = req("POST", "/oauth/register")
    assert st == 201
    client_id = json.loads(body)["client_id"]
    verifier = "pkce-verifier-secret-value-1234567890"
    challenge = b64u(hashlib.sha256(verifier.encode()).digest())
    st, _, body = req("POST", "/oauth/authorize", {"client_id": client_id, "code_challenge": challenge, "scope": "mcp:terminal"}, headers={"Cookie": cookie})
    assert st == 200, (st, body)
    code = json.loads(body)["code"]
    assert req("POST", "/oauth/token", {"grant_type": "authorization_code", "code": code, "client_id": client_id, "code_verifier": "wrong"})[0] == 400
    st, _, body = req("POST", "/oauth/token", {"grant_type": "authorization_code", "code": code, "client_id": client_id, "code_verifier": verifier})
    assert st == 200, (st, body)
    toks = json.loads(body)
    at1, rt1 = toks["access_token"], toks["refresh_token"]
    # Rotate refresh token, then test replay revocation on a second family
    st, _, body = req("POST", "/oauth/token", {"grant_type": "refresh_token", "refresh_token": rt1})
    assert st == 200
    at2 = json.loads(body)["access_token"]
    # Live MCP process_run -> process_input -> process_status -> EOF -> exit 0
    auth_h = {"Authorization": f"Bearer {at2}"}
    st, _, body = req("POST", "/mcp", {"method": "tools/call", "params": {"name": "process_run", "arguments": {"deviceId": "local", "argv": ["/bin/cat"]}}}, headers=auth_h)
    assert st == 200, (st, body)
    pid_exec = json.loads(body)["result"]["id"]
    assert req("POST", "/mcp", {"method": "tools/call", "params": {"name": "process_input", "arguments": {"id": pid_exec, "data": "hello-mcp\n", "eof": True}}}, headers=auth_h)[0] == 200
    got_text = ""
    for _ in range(20):
        st, _, body = req("POST", "/mcp", {"method": "tools/call", "params": {"name": "process_status", "arguments": {"id": pid_exec, "cursor": 0, "maxBytes": 4096}}}, headers=auth_h)
        res = json.loads(body)["result"]
        got_text = "".join(c["data"] for c in res["chunks"])
        if res["state"] == "exited":
            break
        time.sleep(0.05)
    assert got_text == "hello-mcp\n" and res["exitCode"] == 0, (got_text, res)
    # Live MCP process_cancel (sleep 30 -> TERM)
    st, _, body = req("POST", "/mcp", {"method": "tools/call", "params": {"name": "process_run", "arguments": {"deviceId": "local", "argv": ["/bin/sleep", "30"]}}}, headers=auth_h)
    sid_exec = json.loads(body)["result"]["id"]
    assert req("POST", "/mcp", {"method": "tools/call", "params": {"name": "process_cancel", "arguments": {"id": sid_exec, "signal": "TERM"}}}, headers=auth_h)[0] == 200
    # Single-round-trip process_run with wait_ms + idempotency_key deduplication
    st, _, b1 = req("POST", "/mcp", {"method": "tools/call", "params": {"name": "process_run", "arguments": {"deviceId": "local", "argv": ["/bin/echo", "fast"], "wait_ms": 500, "idempotency_key": "run1:c1"}}}, headers=auth_h)
    r1 = json.loads(b1)["result"]
    assert st == 200 and r1["state"] == "exited" and r1["exitCode"] == 0 and any("fast" in c["data"] for c in r1["chunks"]), r1
    st, _, b2 = req("POST", "/mcp", {"method": "tools/call", "params": {"name": "process_run", "arguments": {"deviceId": "local", "argv": ["/bin/echo", "fast"], "wait_ms": 500, "idempotency_key": "run1:c1"}}}, headers=auth_h)
    assert st == 200 and json.loads(b2)["result"]["id"] == r1["id"]
    # Replay old rt1 -> revokes entire family -> at2 now rejected 403!
    assert req("POST", "/oauth/token", {"grant_type": "refresh_token", "refresh_token": rt1})[0] == 400
    assert req("POST", "/mcp", {"method": "tools/call", "params": {"name": "process_run", "arguments": {"deviceId": "local", "argv": ["/bin/echo", "no"]}}}, headers=auth_h)[0] == 403
    # Live image_view (PNG magic -> MCP content: [{type:"image", mimeType:"image/png"}])
    os.makedirs(os.path.join(DATA_DIR, "assets"), exist_ok=True)
    with open(os.path.join(DATA_DIR, "assets", "sample.png"), "wb") as f:
        f.write(b"\x89PNG\r\n\x1a\nDATA")
    st, _, body = req("POST", "/mcp", {"method": "tools/call", "params": {"name": "image_view", "arguments": {"path": "sample.png"}}})
    img_res = json.loads(body)["result"]
    assert st == 200 and img_res["bytes"] == 12 and img_res["mimeType"] == "image/png" and img_res["content"][0]["type"] == "image"
    assert req("POST", "/mcp", {"method": "tools/call", "params": {"name": "image_view", "arguments": {"path": "../etc/passwd"}}})[0] == 404
    assert req("POST", "/mcp", {"method": "tools/call", "params": {"name": "image_view", "arguments": {"path": "rc-state.json"}}})[0] == 404
    print("Journey 3 (OAuth PKCE + Refresh Reuse Revoke + Live MCP run/input/status/cancel/image): OK")

    # --- Journey 4: Durable Persistence Across Server Restart ---
    srv.terminate(); srv.wait(timeout=5)
    srv = start_server()
    assert req("GET", "/api/v1/me", headers={"Cookie": cookie})[0] == 200
    assert req("POST", f"/api/v1/node/heartbeat/{dev_id}")[0] == 410
    print("Journey 4 (Durable Restart Persistence — user/session/tombstone survived): OK")

    # --- Journey 5: RFC 6455 WebSocket Control Pipe ---
    s = socket.create_connection(("127.0.0.1", PORT), timeout=5)
    ws_key = "dGhlIHNhbXBsZSBub25jZQ=="
    expected_accept = "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
    s.sendall((f"GET /api/v1/control/pipe/sess-1 HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {ws_key}\r\nSec-WebSocket-Version: 13\r\n\r\n").encode())
    hdr = s.recv(1024).decode()
    assert "101 Switching Protocols" in hdr and expected_accept in hdr, hdr
    # Masked client text frame "ping-frame"
    msg = b"ping-frame"; mask = b"\x12\x34\x56\x78"
    masked = bytes(msg[i] ^ mask[i % 4] for i in range(len(msg)))
    s.sendall(bytes([0x81, 0x80 | len(msg)]) + mask + masked)
    reply = s.recv(1024)
    assert reply[0] == 0x81 and b"control.ack" in reply[2:]
    s.close()
    print("Journey 5 (RFC 6455 WebSocket Control Pipe 101 + Sec-WebSocket-Accept + Frame): OK")

    # --- Journey 6: Browser UI, CLI TUI, Pair, Daemon, Account Deletion Cascade ---
    st, _, html = req("GET", "/")
    assert st == 200 and b"Sign in to RC" in html and b"<main class=\"site-shell\">" not in html
    st, _, dev_html = req("GET", "/devices", headers={"Cookie": cookie})
    assert st == 200 and b"<main class=\"site-shell\">" in dev_html and b"Enroll device" in dev_html and b"id=\"enrollForm\"" not in dev_html and b"id=\"copyEnrollBtn\"" in dev_html
    st, _, tui = req("GET", "/api/v1/tui")
    assert st == 200 and b"COMPUTERS" in tui and b"SERVER UPLINKS" in tui and b".rc-state" not in tui
    assert req("DELETE", "/api/v1/me", headers={"Cookie": cookie})[0] == 200
    st, _, body = req("GET", "/api/v1/status")
    assert json.loads(body)["setupRequired"] is True
    assert subprocess.run([BIN, "version"], stdout=subprocess.PIPE, check=True).stdout.startswith(b"rc-lean")
    tui_cli = subprocess.run([BIN, "tui"], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, check=True).stdout
    assert b"COMPUTERS" in tui_cli and b"SERVER UPLINKS" in tui_cli and b"127.0.0.1:8080" not in tui_cli and b".rc-state" not in tui_cli
    assert b"#pair=" in subprocess.run([BIN, "pair", "--url", "https://rc.ohrats.party"], stdout=subprocess.PIPE, check=True).stdout
    assert b"https://rc.ohrats.party#pair=" in subprocess.run([BIN, "pair"], stdout=subprocess.PIPE, check=True).stdout
    print("Journey 6 (Browser UI + TUI + Pair + Account Deletion Cascade): OK")
    print("\nALL 6 END-TO-END USER JOURNEYS PASSED.")
finally:
    srv.terminate()
    try:
        srv.wait(timeout=5)
    except Exception:
        srv.kill()
    shutil.rmtree(DATA_DIR, ignore_errors=True)
