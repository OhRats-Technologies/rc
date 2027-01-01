#!/usr/bin/env python3
"""Real end-to-end NodeAgent + Ed25519 PoP + Remote Exec + Terminal + CLI + OAuth Persistence.

Tests every real user-facing loop with zero stubs:
  1. Coolify /api/v1/health + Host/X-Forwarded-Proto origin resolution
  2. Setup owner + live served /app.js syntax verification via `node --check`
  3. Real Ed25519 keypair enrollment -> unauthenticated /node/connect rejected 401 ->
     unsigned node heartbeat 401 / PoP-signed heartbeat 200 ->
     offline 409 on /terminal & /processes -> real `rc run` NodeAgent with Ed25519 PoP ->
     ONLINE -> real PTY terminal WS I/O + Ctrl-C (\\u0003) + resize + term.close + reopen
  4. Real remote exact-argv exec over NodeAgent WS via HTTP API, `rc run DEV -- ARGV`,
     MCP SDK discovery-only smoke (401 + metadata), real OAuth consent flow (control-key
     signed, terminal scope) -> official MCP SDK client: connect, listTools (6 + outputSchema),
     machines_list, process_run/input/status/cancel on the NodeAgent
  5. Server restart persistence WITH live enrolled device + OAuth token survival +
     refresh-token rotation/replay revocation after restart + Node reconnect
  6. QR login (poll-secret: wrong secret denied, stepped-up approve, consumed on second poll)
     -> `rc devices` -> `rc logout` + DELETE device -> PoP-signed heartbeat 410 tombstone
     -> NodeAgent self-clears
"""
import base64, hashlib, json, os, re, shutil, socket, struct, subprocess, sys, tempfile, time, urllib.request, urllib.error
from urllib.parse import urlencode, urlparse, parse_qs

BIN = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else "dist/rc")
PORT = int(sys.argv[2] if len(sys.argv) > 2 else "18125")
SETUP_TOK = "node-e2e-setup-secret"
BASE = f"http://127.0.0.1:{PORT}"
SDK_SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "mcp-sdk-e2e.mjs")
OPENSSL = next((p for p in ("/opt/homebrew/opt/openssl@3/bin/openssl", "/usr/local/opt/openssl@3/bin/openssl") if os.path.exists(p)), "openssl")
SIGN_COUNT = [1]  # registration attestation used count 1; every assertion increments first
P256_PEM = ""
CRED_ID = b"cred-node-e2e"

def b64u(b: bytes) -> str:
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode()

def next_sign_count() -> int:
    SIGN_COUNT[0] += 1
    return SIGN_COUNT[0]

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

class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None

def req_noredirect(method, path, body=None, headers=None):
    """Like req(), but returns 3xx responses instead of following them (OAuth authorize leg)."""
    data = json.dumps(body).encode() if isinstance(body, (dict, list)) else (body.encode() if isinstance(body, str) else None)
    hdrs = {"Content-Type": "application/json"} if data is not None else {}
    if headers: hdrs.update(headers)
    r = urllib.request.Request(BASE + path, data=data, headers=hdrs, method=method)
    opener = urllib.request.build_opener(_NoRedirect)
    try:
        with opener.open(r, timeout=8) as resp:
            return resp.status, resp.read(), resp.headers
    except urllib.error.HTTPError as e:
        return e.code, e.read(), e.headers

def form_req(path, fields):
    return req("POST", path, urlencode(fields), headers={"Content-Type": "application/x-www-form-urlencoded"})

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

def ed25519_pem_from_seed(seed_hex, pem_path):
    """Rebuild a PKCS#8 PEM from a raw Ed25519 seed (for signing heartbeat PoP)."""
    der = bytes.fromhex("302e020100300506032b657004220420") + bytes.fromhex(seed_hex)
    der_path = pem_path + ".der"
    with open(der_path, "wb") as f: f.write(der)
    subprocess.run([OPENSSL, "pkey", "-inform", "DER", "-in", der_path, "-out", pem_path],
                   check=True, stderr=subprocess.DEVNULL)
    return pem_path

def node_pop_headers(seed_hex, tmp_dir, method, path, body=b""):
    pem = ed25519_pem_from_seed(seed_hex, os.path.join(tmp_dir, "hb-ed25519.pem"))
    ts = int(time.time() * 1000)
    nonce = f"hb-{ts}-{os.urandom(4).hex()}"
    import struct as _struct
    def _enc_tagged(tag, fields):
        atoms = [tag.encode()] + list(fields)
        out = _struct.pack(">Q", len(atoms))
        for a in atoms:
            out += _struct.pack(">Q", len(a)) + a
        return out
    payload = _enc_tagged("rc-api-pop-v1", [method.encode(), path.encode(), _struct.pack(">Q", ts), nonce.encode(), hashlib.sha256(body).digest()])
    msg_path = os.path.join(tmp_dir, "hb-msg.bin")
    with open(msg_path, "wb") as f: f.write(payload)
    sig = subprocess.check_output([OPENSSL, "pkeyutl", "-sign", "-inkey", pem, "-rawin", "-in", msg_path],
                                  stderr=subprocess.DEVNULL)
    return {"X-RC-Timestamp": str(ts), "X-RC-Nonce": nonce, "X-RC-Signature": sig.hex()}

def decode_challenge(s, force_b64u=False) -> bytes:
    if isinstance(s, bytes): return s
    s = str(s)
    if not force_b64u and re.fullmatch(r"[0-9a-fA-F]+", s) and len(s) % 2 == 0:
        return bytes.fromhex(s)
    return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))

def challenge_of(j):
    if j.get("challenge") is not None: return decode_challenge(j["challenge"])
    return decode_challenge((j.get("options") or {})["challenge"], force_b64u=True)

def p256_sign(msg: bytes) -> bytes:
    return subprocess.run([OPENSSL, "dgst", "-sha256", "-sign", P256_PEM],
                          input=msg, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=True).stdout

def p256_assertion(challenge: bytes) -> dict:
    """One WebAuthn assertion (flags UP|UV=0x05); signCount strictly increases per call."""
    client_data = json.dumps(
        {"type": "webauthn.get", "challenge": b64u(challenge),
         "origin": f"http://127.0.0.1:{PORT}", "crossOrigin": False},
        separators=(",", ":")).encode()
    auth_data = hashlib.sha256(b"127.0.0.1").digest() + b"\x05" + struct.pack(">I", next_sign_count())
    der_sig = p256_sign(auth_data + hashlib.sha256(client_data).digest())
    return {"credentialId": b64u(CRED_ID), "authenticatorData": b64u(auth_data),
            "clientDataJSON": b64u(client_data), "signature": b64u(der_sig)}

def cookie_h(cookie):
    return {"Cookie": f"rc_session={cookie}"}

def step_up(cookie):
    st, raw, _ = req("POST", "/api/v1/auth/step-up/options", {}, headers=cookie_h(cookie))
    assert st == 200, (st, raw)
    j = json.loads(raw)
    st, raw, _ = req("POST", "/api/v1/auth/step-up/verify",
                     {"ceremonyId": j["ceremonyId"], **p256_assertion(challenge_of(j))}, headers=cookie_h(cookie))
    assert st == 200, (st, raw)

def setup_owner(tmp_dir):
    global P256_PEM
    st, raw, _ = req("POST", "/api/v1/auth/setup/options", {"displayName": "Owner"}, headers={"X-RC-Setup-Token": SETUP_TOK})
    assert st == 200, (st, raw)
    opt = json.loads(raw)
    pem = os.path.join(tmp_dir, "p256.pem")
    P256_PEM = pem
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
    cose = b"\xa5\x01\x02\x03\x26\x20\x01\x21" + cbor_bytes(x) + b"\x22" + cbor_bytes(y)
    SIGN_COUNT[0] = 1
    auth_data = hashlib.sha256(b"127.0.0.1").digest() + b"\x45" + struct.pack(">I", 1) + b"\x00"*16 + struct.pack(">H", len(CRED_ID)) + CRED_ID + cose
    att = b"\xa1" + cbor_text("authData") + cbor_bytes(auth_data)
    _setup_cd = json.dumps(
        {"type": "webauthn.create", "challenge": b64u(bytes.fromhex(opt["challenge"])),
         "origin": BASE, "crossOrigin": False}, separators=(",", ":")).encode()
    st, raw, hdrs = req("POST", "/api/v1/auth/setup/verify", {
        "ceremonyId": opt["ceremonyId"], "displayName": "Owner",
        "credentialId": b64u(CRED_ID), "attestationObject": b64u(att),
        "clientDataJSON": b64u(_setup_cd)
    })
    assert st == 200, (st, raw)
    return hdrs.get("Set-Cookie", "").split("rc_session=")[1].split(";")[0]

def register_control_key(cookie, pem, pub_bytes, key_id):
    st, raw, _ = req("POST", "/api/v1/control/authorize/options",
                     {"keyId": key_id, "pubkey": pub_bytes.hex(), "clientId": key_id,
                      "signingPublicKey": b64u(pub_bytes)}, headers=cookie_h(cookie))
    assert st in (200, 201), (st, raw)
    j = json.loads(raw)
    assertion = p256_assertion(challenge_of(j))
    st, raw, _ = req("POST", "/api/v1/control/authorize/verify",
                     {"authorizationId": j["authorizationId"], "ceremonyId": j["ceremonyId"],
                      **assertion, "response": assertion}, headers=cookie_h(cookie))
    assert st in (200, 201), (st, raw)

def sign_hex_payload(pem, payload) -> str:
    if isinstance(payload, str) and re.fullmatch(r"[0-9a-fA-F]*", payload) and len(payload) % 2 == 0 and payload:
        raw = bytes.fromhex(payload)
    else:
        raw = str(payload).encode()
    tmp = pem + ".msg"
    with open(tmp, "wb") as f: f.write(raw)
    return subprocess.check_output([OPENSSL, "pkeyutl", "-sign", "-inkey", pem, "-rawin", "-in", tmp],
                                   stderr=subprocess.DEVNULL).hex()

def oauth_flow(cookie, scopes, cfg_dir, control=None, _probe=True):
    """Real OAuth flow: register -> authorize 303 -> consent HTML -> control-signed prepare/approve -> form token exchange."""
    redirect_uri = f"{BASE}/callback"
    st, raw, _ = req("POST", "/oauth/register", {
        "client_name": "rc-node-e2e", "redirect_uris": [redirect_uri],
        "application_type": "native", "token_endpoint_auth_method": "none"})
    assert st == 201, (st, raw)
    client_id = json.loads(raw)["client_id"]
    verifier = "verifier-e2e-oauth-persist-1234567890abcdef1234567890"
    chal = b64u(hashlib.sha256(verifier.encode()).digest())
    state = "e2e-state-42"
    query = urlencode({
        "response_type": "code", "client_id": client_id, "redirect_uri": redirect_uri,
        "code_challenge": chal, "code_challenge_method": "S256",
        "resource": f"{BASE}/mcp", "scope": " ".join(scopes), "state": state})
    st, _, hdrs = req_noredirect("GET", f"/oauth/authorize?{query}")
    assert st == 303 and "/login?next=" in (hdrs.get("Location") or ""), (st, hdrs.get("Location"))
    st, raw, hdrs = req_noredirect("GET", f"/oauth/authorize?{query}", headers=cookie_h(cookie))
    assert st == 303, (st, raw)
    location = hdrs.get("Location") or ""
    assert "/oauth/consent?id=" in location, location
    parsed = urlparse(location)
    consent_path = parsed.path + ("?" + parsed.query if parsed.query else "")
    st, raw, _ = req("GET", consent_path, headers=cookie_h(cookie))
    assert st == 200, (st, raw)
    html = raw.decode(errors="replace")
    assert "data-mcp-form" in html, html[:500]
    m = re.search(r'name="(?:request_id|requestId)"[^>]*value="([^"]+)"', html) \
        or re.search(r'value="([^"]+)"[^>]*name="(?:request_id|requestId)"', html)
    request_id = m.group(1) if m else parse_qs(parsed.query)["id"][0]
    lifetimes = re.findall(r'<option[^>]*value="([^"]*)"', html)
    assert lifetimes, "consent page must offer lifetime options"
    lifetime = next((x for x in lifetimes if x), lifetimes[0])
    if control is None:
        pem = os.path.join(cfg_dir, "control-ed25519.pem")
        subprocess.run([OPENSSL, "genpkey", "-algorithm", "ED25519", "-out", pem], check=True, stderr=subprocess.DEVNULL)
        der = subprocess.check_output([OPENSSL, "pkey", "-in", pem, "-pubout", "-outform", "DER"], stderr=subprocess.DEVNULL)
        key_id = "e2e-control-key"
        register_control_key(cookie, pem, der[-32:], key_id)
        control = (pem, key_id)
    pem, key_id = control
    st, raw, _ = req("POST", "/oauth/authorize/prepare",
                     {"requestId": request_id, "scopes": list(scopes), "lifetime": lifetime,
                      "audience": "account", "controlClientId": key_id}, headers=cookie_h(cookie))
    assert st == 200, (st, raw)
    prep = json.loads(raw)
    st, raw, _ = req("POST", "/oauth/authorize/approve",
                     {"requestId": request_id, "controlClientId": key_id, "grant": prep["grant"],
                      "signature": sign_hex_payload(pem, prep["signaturePayload"]),
                      "transitionSignatures": [sign_hex_payload(pem, t) for t in prep.get("transitionPayloads") or []]},
                     headers=cookie_h(cookie))
    assert st == 200, (st, raw)
    redirect = json.loads(raw)["redirect"]
    rq = parse_qs(urlparse(redirect).query)
    assert rq.get("state") == [state] and rq.get("iss") == [BASE], redirect
    code = rq["code"][0]
    if _probe:
        st, raw, _ = form_req("/oauth/token", {
            "grant_type": "authorization_code", "code": code, "redirect_uri": redirect_uri,
            "client_id": client_id, "code_verifier": "wrong-verifier-value-0000000000",
            "resource": f"{BASE}/mcp"})
        assert st == 400 and b"invalid_grant" in raw, (st, raw)
        # Failed exchange consumes the code; retrying with the correct verifier must fail.
        st, raw, _ = form_req("/oauth/token", {
            "grant_type": "authorization_code", "code": code, "redirect_uri": redirect_uri,
            "client_id": client_id, "code_verifier": verifier, "resource": f"{BASE}/mcp"})
        assert st == 400 and b"invalid_grant" in raw, (st, raw)
        return oauth_flow(cookie, scopes, cfg_dir, control, _probe=False)
    st, raw, _ = form_req("/oauth/token", {
        "grant_type": "authorization_code", "code": code, "redirect_uri": redirect_uri,
        "client_id": client_id, "code_verifier": verifier, "resource": f"{BASE}/mcp"})
    assert st == 200, (st, raw)
    return json.loads(raw), client_id, control

def run_sdk(env_extra):
    node = shutil.which("node")
    assert node, "node is required for lean/scripts/mcp-sdk-e2e.mjs"
    env = {**os.environ, "RC_MCP_URL": f"{BASE}/mcp", **env_extra}
    r = subprocess.run([node, SDK_SCRIPT], env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=90)
    assert r.returncode == 0, r.stdout
    return r.stdout

def start_srv(data_dir):
    p = subprocess.Popen([BIN, "serve", str(PORT)], env={**os.environ, "RC_DATA_DIR": data_dir, "RC_SETUP_TOKEN": SETUP_TOK}, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    for _ in range(50):
        try:
            if req("GET", "/api/v1/health")[0] == 200: return p
        except Exception:
            time.sleep(0.1)
    raise RuntimeError("server failed to start")

def main():
    assert shutil.which("node"), "node is required for node-e2e (SDK + app.js legs)"
    data_dir = tempfile.mkdtemp(prefix="rc-ne2e-srv-")
    cfg_dir = tempfile.mkdtemp(prefix="rc-ne2e-cfg-")
    srv = start_srv(data_dir)
    node = None
    try:
        # 1. Proxy origin resolution + /api/v1/health
        assert req("GET", "/api/v1/health")[0] == 200
        st, raw, _ = req("POST", "/api/v1/auth/qr/start", {}, headers={"Host": "rc.ohrats.party", "X-Forwarded-Proto": "https"})
        qr1 = json.loads(raw)
        approve_url = qr1.get("url") or qr1.get("approveUrl") or ""
        assert st == 200 and qr1.get("code") and qr1.get("pollSecret") and approve_url.startswith("https://rc.ohrats.party/#approve="), raw
        print("E2E 1 (Coolify /api/v1/health + Host/X-Forwarded-Proto origin): OK")

        # 2. Setup owner + live served /app.js `node --check`
        cookie = setup_owner(cfg_dir)
        auth_h = {"Cookie": f"rc_session={cookie}"}
        assert req("GET", "/devices", headers=auth_h)[0] == 200
        st, app_js, _ = req("GET", "/app.js")
        assert st == 200 and app_js, st
        js_path = os.path.join(cfg_dir, "live.js")
        with open(js_path, "wb") as f: f.write(app_js)
        subprocess.run(["node", "--check", js_path], check=True)
        print("E2E 2 (Setup owner + live served /app.js syntax verified): OK")

        # 3. Real Ed25519 enrollment + unsigned /node/connect rejected 401 + unsigned heartbeat 401 /
        #    PoP-signed heartbeat 200 + offline 409 + signed `rc run` -> ONLINE -> PTY
        seed_hex, pub_hex = make_ed25519_seed_pub(cfg_dir)
        ws_id = json.loads(req("GET", "/api/v1/workspaces", headers=auth_h)[1])["workspaces"][0]["id"]
        enr_code = json.loads(req("POST", "/api/v1/enroll/start", {"name": "fermac-e2e", "platform": "macOS / arm64", "pubkey": pub_hex})[1])["code"]
        dev_id = json.loads(req("POST", "/api/v1/enroll/approve", {"code": enr_code, "workspaceId": ws_id}, headers=auth_h)[1])["deviceId"]

        # Unsigned Node WS connect MUST be rejected 401!
        s_bad, st_bad, _ = ws_connect(f"/api/v1/node/connect/{dev_id}")
        s_bad.close()
        assert st_bad == 401, f"expected 401 for unsigned node connect, got {st_bad}"
        # Unsigned heartbeat MUST be 401; Ed25519 PoP-signed heartbeat MUST be 200.
        assert req("POST", f"/api/v1/node/heartbeat/{dev_id}")[0] == 401
        hb_path = f"/api/v1/node/heartbeat/{dev_id}"
        assert req("POST", hb_path, None, headers=node_pop_headers(seed_hex, cfg_dir, "POST", hb_path))[0] == 200
        # Offline terminal & remote exec MUST return 409!
        s0, st0, _ = ws_connect(f"/api/v1/terminal/{dev_id}", cookie=cookie)
        s0.close()
        assert st0 == 409, st0
        assert req("POST", f"/api/v1/processes/{dev_id}", {"argv": ["/bin/echo", "no"]}, headers=auth_h)[0] == 409

        # Real OAuth consent BEFORE node launch: creates the workspace RC Lock chain
        # (snapshot includes this device + the owner control key) for terminal/MCP.
        toks, client_id, _control = oauth_flow(cookie, ["mcp:observe", "mcp:terminal"], cfg_dir)
        at1, rt1 = toks["access_token"], toks["refresh_token"]
        mcp_h = {"Authorization": f"Bearer {at1}"}
        _poll = json.loads(req("GET", f"/api/v1/enroll/poll?code={enr_code}")[1])
        server_pub = _poll.get("serverPubkey") or ""
        assert server_pub, _poll
        # Launch real `rc run` NodeAgent with Ed25519 private seed + pinned server key
        enr_path = os.path.join(cfg_dir, "enrollment.json")
        # Deliberately omit serverPubkey: pre-pinning enrollments (like fermac's)
        # must TOFU-pin from the first lock.sync frame and still verify grants.
        with open(enr_path, "w") as f:
            json.dump({"url": BASE, "deviceId": dev_id, "workspaceId": ws_id, "name": "fermac-e2e", "key": seed_hex}, f)
        node = subprocess.Popen([BIN, "run"], env={**os.environ, "RC_CONFIG_DIR": cfg_dir}, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        for _ in range(40):
            ds = json.loads(req("GET", "/api/v1/devices", headers=auth_h)[1])["devices"]
            if any(d["id"] == dev_id and d["online"] for d in ds): break
            time.sleep(0.15)
        else:
            raise AssertionError("Ed25519-signed rc run failed to bring device ONLINE")

        step_up(cookie)
        _cpem, _ckey = _control
        st, raw, _ = req("POST", "/api/v1/control/grant/prepare", {"deviceId": dev_id, "keyId": _ckey}, headers=auth_h)
        assert st == 200, (st, raw)
        _prep = json.loads(raw)
        st, raw, _ = req("POST", "/api/v1/control/open",
                         {"deviceId": dev_id, "keyId": _ckey, "grant": _prep["grant"],
                          "signature": sign_hex_payload(_cpem, _prep["signaturePayload"])}, headers=auth_h)
        assert st == 200, (st, raw)
        _ticket = json.loads(raw)["ticket"]
        ws, st_ws, _ = ws_connect(f"/api/v1/terminal/{dev_id}?ticket={_ticket}", cookie=cookie)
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
        print("E2E 3 (Ed25519 Node PoP 401->101 + signed heartbeat + PTY + Ctrl-C + resize + term.close): OK")

        # Node version reporting via WS connect header -> devices API + page identity storage.
        bin_ver = subprocess.check_output([BIN, "version"]).decode().split()[1]
        _devs = json.loads(req("GET", "/api/v1/devices", headers=auth_h)[1])["devices"]
        _mine = [d for d in _devs if d["id"] == dev_id][0]
        assert _mine.get("version") == bin_ver, _mine
        print(f"E2E 3b (node version reported + stored: {_mine.get('version')}): OK")

        # Web-triggered upgrade endpoint guards: unauthenticated 401; offline device 409.
        assert req("POST", f"/api/v1/devices/{dev_id}/upgrade", {})[0] == 401
        _off_code = json.loads(req("POST", "/api/v1/enroll/start", {"name": "never-online", "platform": "Linux / amd64", "pubkey": pub_hex})[1])["code"]
        _off_id = json.loads(req("POST", "/api/v1/enroll/approve", {"code": _off_code, "workspaceId": ws_id}, headers=auth_h)[1])["deviceId"]
        assert req("POST", f"/api/v1/devices/{_off_id}/upgrade", {}, headers=auth_h)[0] == 409
        print("E2E 3c (upgrade endpoint guards: unauth 401, offline 409): OK")

        # Live signed node.upgrade frame when the running binary is already latest:
        # node verifies pin+expiry+nonce, replies ok without replacing/exiting.
        _chk = subprocess.run([BIN, "upgrade", "--check"], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        if "up to date" in _chk.stdout:
            st, raw, _ = req("POST", f"/api/v1/devices/{dev_id}/upgrade", {}, headers=auth_h)
            _up = json.loads(raw)
            assert st == 200 and _up.get("ok") is True and _up.get("replaced") is False, (st, raw)
            assert node.poll() is None, "node exited after already-latest upgrade"
            print("E2E 3d (signed node.upgrade already-latest round-trip, node survives): OK")
        else:
            print(f"E2E 3d (signed node.upgrade live leg skipped: upgrade --check says: {_chk.stdout.strip()[:120]})")

        # 4. Real remote exact-argv exec over NodeAgent WS (HTTP API + CLI `rc run DEV -- ARGV` +
        #    MCP SDK discovery-only smoke + real OAuth consent flow + official SDK Client session)
        st, raw, _ = req("POST", f"/api/v1/processes/{dev_id}", {"argv": ["/bin/echo", "REMOTE_HTTP_OK"]}, headers=auth_h)
        rj = json.loads(raw)
        assert st == 200 and rj["exitCode"] == 0 and "REMOTE_HTTP_OK" in rj["stdout"], (st, raw)

        # Discovery-only SDK smoke BEFORE any token exists: unauthenticated connect must 401,
        # then protected-resource + authorization-server metadata must be fetchable/public.
        disc = run_sdk({"RC_MCP_DISCOVER_ONLY": "1"})
        assert "PASS discovery" in disc, disc
        print("E2E 4a (MCP SDK discovery-only: 401 UnauthorizedError + metadata): OK")

        # OAuth flow was completed in section 3 (chain created before Node launch).
        st, raw, _ = req("POST", "/mcp", {"jsonrpc": "2.0", "id": 7, "method": "initialize",
                                          "params": {"protocolVersion": "2025-06-18", "capabilities": {},
                                                     "clientInfo": {"name": "rc-node-e2e-raw", "version": "1.0"}}},
                         headers=mcp_h)
        init_j = json.loads(raw)
        assert st == 200 and init_j["id"] == 7 and init_j["result"]["protocolVersion"] == "2025-06-18", init_j

        token_file = os.path.join(cfg_dir, "mcp-token.json")
        with open(token_file, "w") as f:
            json.dump({"access_token": at1, "refresh_token": rt1, "token_type": "Bearer",
                       "client_id": client_id, "scope": toks.get("scope", "")}, f)
        sdk_out = run_sdk({"RC_MCP_TOKEN_FILE": token_file, "RC_MCP_DEVICE_ID": dev_id,
                           "RC_MCP_CLIENT_ID": client_id})
        assert "PASS sdk process_cancel" in sdk_out, sdk_out
        print("E2E 4b (MCP SDK Client: connect/listTools/machines_list/process_run+input+status+cancel): OK")
        # E2E 4c: Concurrent MCP calls must not head-of-line block behind a slow waitSeconds process_run.
        import concurrent.futures as _cf
        def _mcp_run(argv, ws, rid):
            t0 = time.monotonic()
            st_c, raw_c, _ = req("POST", "/mcp", {"jsonrpc": "2.0", "id": rid, "method": "tools/call",
                "params": {"name": "process_run", "arguments": {"deviceId": dev_id, "argv": argv, "waitSeconds": ws}}}, headers=mcp_h)
            return time.monotonic() - t0, st_c, json.loads(raw_c)
        with _cf.ThreadPoolExecutor(max_workers=6) as _ex:
            slow_fut = _ex.submit(_mcp_run, ["sleep", "3"], 5, 400)
            time.sleep(0.15)
            fast_futs = [_ex.submit(_mcp_run, ["echo", f"conc-{i}"], 5, 401 + i) for i in range(5)]
            for i, ff in enumerate(fast_futs):
                dt, st_c, body_c = ff.result(timeout=10)
                sc = body_c["result"].get("structuredContent") or body_c["result"]
                assert st_c == 200 and sc.get("exitCode") == 0, (i, dt, st_c, body_c)
                assert any(f"conc-{i}" in c.get("data", "") for c in sc.get("chunks", [])), (i, sc)
                assert dt < 2.0, f"head-of-line blocked: fast call {i} took {dt:.2f}s"
            dt_s, st_s, body_s = slow_fut.result(timeout=10)
            sc_s = body_s["result"].get("structuredContent") or body_s["result"]
            assert st_s == 200 and sc_s.get("exitCode") == 0, (dt_s, st_s, body_s)
        print("E2E 4c (Concurrent MCP: 5 fast calls finish <2s during slow 3s process_run): OK")
        print("E2E 4 (Real remote exec via HTTP + real OAuth MCP + MCP schemas): OK")

        # 5. Server Restart Persistence (live device + OAuth token survive + refresh rotation
        #    after restart + replay revokes family + Node reconnects ONLINE)
        node.terminate(); node.wait(timeout=5); node = None
        srv.terminate(); srv.wait(timeout=5)
        srv = start_srv(data_dir)
        # Verify OAuth access token survived restart (raw JSON-RPC machines_list)!
        st, raw, _ = req("POST", "/mcp", {"jsonrpc": "2.0", "id": 3, "method": "tools/call",
                                          "params": {"name": "machines_list", "arguments": {}}}, headers=mcp_h)
        res5 = json.loads(raw)["result"]
        assert st == 200 and any(m["id"] == dev_id for m in (res5.get("structuredContent") or res5)["machines"]), (st, raw)
        # Refresh-token rotation after restart works; replaying the old refresh token revokes the family.
        st, raw, _ = form_req("/oauth/token", {"grant_type": "refresh_token", "refresh_token": rt1,
                                                "client_id": client_id, "resource": f"{BASE}/mcp"})
        assert st == 200, (st, raw)
        toks2 = json.loads(raw)
        at2 = toks2["access_token"]
        st, raw, _ = req("POST", "/mcp", {"jsonrpc": "2.0", "id": 4, "method": "tools/call",
                                          "params": {"name": "machines_list", "arguments": {}}},
                         headers={"Authorization": f"Bearer {at2}"})
        assert st == 200, (st, raw)
        st, raw, _ = form_req("/oauth/token", {"grant_type": "refresh_token", "refresh_token": rt1,
                                                "client_id": client_id, "resource": f"{BASE}/mcp"})
        assert st == 400 and b"invalid_grant" in raw, (st, raw)
        st, raw, _ = req("POST", "/mcp", {"jsonrpc": "2.0", "id": 5, "method": "ping", "params": {}},
                         headers={"Authorization": f"Bearer {at2}"})
        assert st == 401, (st, raw)
        node = subprocess.Popen([BIN, "run"], env={**os.environ, "RC_CONFIG_DIR": cfg_dir}, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        for _ in range(40):
            ds = json.loads(req("GET", "/api/v1/devices", headers=auth_h)[1])["devices"]
            if any(d["id"] == dev_id and d["online"] for d in ds): break
            time.sleep(0.15)
        else:
            raise AssertionError("device did not reconnect ONLINE after server restart")
        print("E2E 5 (Server Restart: OAuth tokens survive + refresh rotation + replay revoke + Node reconnect): OK")

        # Verify zero-duplicate Web Enroll UI + /devices/:id omits `rc enroll`
        dev_page = req("GET", f"/devices/{dev_id}", headers=auth_h)[1]
        assert b"rc enroll" not in dev_page.split(b"<dialog")[0], "device detail page should not show duplicate-creating rc enroll snippet"

        # 6. QR Login (poll-secret) -> CLI `rc devices` + `rc run DEV -- ARGV` + `rc logout`
        #    + DELETE device -> PoP-signed heartbeat 410 tombstone -> NodeAgent self-clears
        st, raw, _ = req("POST", "/api/v1/auth/qr/start", {})
        qr = json.loads(raw)
        qr_code, poll_secret = qr["code"], qr["pollSecret"]
        st, raw, _ = req("GET", f"/api/v1/auth/qr/poll?code={qr_code}", headers={"X-RC-Poll-Secret": "wrong-secret"})
        assert st == 401 and json.loads(raw).get("status") == "denied", (st, raw)
        step_up(cookie)
        assert req("POST", "/api/v1/auth/qr/approve", {"code": qr_code}, headers=auth_h)[0] == 200
        st, raw, _ = req("GET", f"/api/v1/auth/qr/poll?code={qr_code}", headers={"X-RC-Poll-Secret": poll_secret})
        assert st == 200, (st, raw)
        qr_poll = json.loads(raw)
        qr_token = qr_poll.get("token") or qr_poll.get("sessionToken")
        assert qr_poll.get("status") == "approved" and qr_token, qr_poll
        st, raw, _ = req("GET", f"/api/v1/auth/qr/poll?code={qr_code}", headers={"X-RC-Poll-Secret": poll_secret})
        assert st == 200 and json.loads(raw).get("status") == "expired" and not json.loads(raw).get("token"), (st, raw)
        with open(os.path.join(cfg_dir, "session.json"), "w") as f:
            json.dump({"url": BASE, "token": qr_token, "userId": qr_poll.get("userId", "")}, f)
        cli_devs = subprocess.check_output([BIN, "devices"], env={**os.environ, "RC_CONFIG_DIR": cfg_dir}).decode()
        assert "fermac-e2e" in cli_devs and "online" in cli_devs, cli_devs
        cli_exec = subprocess.check_output([BIN, "run", dev_id, "--", "/bin/echo", "REMOTE_CLI_OK"], env={**os.environ, "RC_CONFIG_DIR": cfg_dir}).decode()
        assert "REMOTE_CLI_OK" in cli_exec, cli_exec
        subprocess.run([BIN, "logout"], env={**os.environ, "RC_CONFIG_DIR": cfg_dir}, check=True, stdout=subprocess.DEVNULL)
        node.terminate(); node.wait(timeout=5); node = None
        assert req("DELETE", f"/api/v1/devices/{dev_id}", headers=auth_h)[0] == 200
        # PoP-signed heartbeat against the tombstone -> 410; unknown device -> 401/404 (no key to verify).
        hb_path = f"/api/v1/node/heartbeat/{dev_id}"
        assert req("POST", hb_path, None, headers=node_pop_headers(seed_hex, cfg_dir, "POST", hb_path))[0] == 410
        unk_path = "/api/v1/node/heartbeat/never-existed"
        assert req("POST", unk_path, None, headers=node_pop_headers(seed_hex, cfg_dir, "POST", unk_path))[0] in (401, 404)
        node2 = subprocess.Popen([BIN, "run"], env={**os.environ, "RC_CONFIG_DIR": cfg_dir}, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        assert node2.wait(timeout=8) == 0 and not os.path.exists(enr_path)
        print("E2E 6 (QR poll-secret Login -> `rc devices` -> `rc run DEV -- ARGV` -> `rc logout` -> 410 cleanup): OK")

        # 7. Multi-uplink simultaneous pairing (2 uplinks on 1 daemon; revoking 1 keeps the other ONLINE!)
        seed_a, pub_a = make_ed25519_seed_pub(cfg_dir)
        seed_b, pub_b = make_ed25519_seed_pub(cfg_dir)
        c_a = json.loads(req("POST", "/api/v1/enroll/start", {"name": "multi-a", "platform": "macOS / arm64", "pubkey": pub_a})[1])["code"]
        dev_a = json.loads(req("POST", "/api/v1/enroll/approve", {"code": c_a, "workspaceId": ws_id}, headers=auth_h)[1])["deviceId"]
        c_b = json.loads(req("POST", "/api/v1/enroll/start", {"name": "multi-b", "platform": "macOS / arm64", "pubkey": pub_b})[1])["code"]
        dev_b = json.loads(req("POST", "/api/v1/enroll/approve", {"code": c_b, "workspaceId": ws_id}, headers=auth_h)[1])["deviceId"]
        _pk_a = json.loads(req("GET", f"/api/v1/enroll/poll?code={c_a}")[1]).get("serverPubkey", "")
        _pk_b = json.loads(req("GET", f"/api/v1/enroll/poll?code={c_b}")[1]).get("serverPubkey", "")
        assert _pk_a and _pk_b, "enroll poll must return pinned serverPubkey"
        with open(enr_path, "w") as f:
            json.dump({"enrollments": [
                {"url": BASE, "deviceId": dev_a, "workspaceId": ws_id, "name": "multi-a", "key": seed_a, "serverPubkey": _pk_a},
                {"url": BASE, "deviceId": dev_b, "workspaceId": ws_id, "name": "multi-b", "key": seed_b, "serverPubkey": _pk_b},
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
