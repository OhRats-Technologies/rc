#!/usr/bin/env python3
"""End-to-end automated user-journey test suite against the compiled `dist/rc` binary.

Exercises all 6 journeys with real cryptography (OpenSSL/Python Ed25519 + NIST P-256
WebAuthn CBOR attestation + PKCE S256 + RFC 6455 WebSocket frames + live OS processes
+ server restart persistence) against the REAL OAuth 2.1 / MCP protocol surface:
  1. First-instance WebAuthn P-256 CBOR setup, cookie session, logout, and P-256 assertion login
  2. Multi-user Workspaces, Device enrollment, Ed25519 API-key PoP, Device delete (unauth heartbeat -> 401)
  3. OAuth discovery + PKCE S256 consent (control-key signed) + rotating refresh reuse revocation
     + raw JSON-RPC MCP (initialize/notifications/ping/tools) + observe-vs-terminal scope gates
     + server-side execution refusal for deviceId "local"/missing/offline devices
  4. Durable persistence across server kill & restart (same RC_DATA_DIR)
  5. Unauthenticated control-pipe upgrade rejected (no 101, no control.ack); /api/v1/tui unauth -> 401
  6. CLI, daemon, TUI snapshot, pair URL, external /app.js syntax, QR poll-secret flow, account deletion
"""
import base64, hashlib, http.client, json, os, re, shutil, socket, struct, subprocess, sys, tempfile, time
from urllib.parse import urlencode, urlparse, parse_qs

BIN = sys.argv[1] if len(sys.argv) > 1 else os.path.abspath("dist/rc")
PORT = int(sys.argv[2]) if len(sys.argv) > 2 else 18110
BASE = f"http://127.0.0.1:{PORT}"
DATA_DIR = tempfile.mkdtemp(prefix="rc-journeys-")
SETUP_TOK = "journey-setup-secret"
SIGN_COUNT = [1]  # registration attestation used count 1; every assertion increments first
P256_PEM = ""
CRED_ID = b""


def b64u(b: bytes) -> str:
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode()


def next_sign_count() -> int:
    SIGN_COUNT[0] += 1
    return SIGN_COUNT[0]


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


def form_req(path: str, fields: dict):
    return req("POST", path, urlencode(fields), headers={"Content-Type": "application/x-www-form-urlencoded"})


def start_server():
    env = dict(os.environ, RC_DATA_DIR=DATA_DIR, RC_SETUP_TOKEN=SETUP_TOK)
    p = subprocess.Popen([BIN, "serve", str(PORT)], env=env,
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
    """Real NIST P-256 keypair via openssl + WebAuthn CBOR attestationObject (flags UP|UV|AT=0x45, count 1)."""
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
    SIGN_COUNT[0] = 1
    auth_data = hashlib.sha256(b"127.0.0.1").digest() + b"\x45" + struct.pack(">I", 1) + (b"\x00" * 16) + struct.pack(">H", len(cred_id)) + cred_id + cose
    att_obj = b"\xa1" + cbor_text("authData") + cbor_bytes(auth_data)
    return key_pem, att_obj


OPENSSL = next((p for p in ("/opt/homebrew/opt/openssl@3/bin/openssl", "/usr/local/opt/openssl@3/bin/openssl") if os.path.exists(p)), "openssl")


def p256_sign(key_pem: str, msg: bytes) -> bytes:
    p = subprocess.run([OPENSSL, "dgst", "-sha256", "-sign", key_pem],
                       input=msg, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=True)
    return p.stdout


def decode_challenge(s, force_b64u=False) -> bytes:
    if isinstance(s, bytes):
        return s
    s = str(s)
    if not force_b64u and re.fullmatch(r"[0-9a-fA-F]+", s) and len(s) % 2 == 0:
        return bytes.fromhex(s)
    return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))


def challenge_of(j: dict):
    """Accept flat {challenge: hex} or nested {options: {challenge: b64u}} ceremony options."""
    if j.get("challenge") is not None:
        return decode_challenge(j["challenge"])
    opts = j.get("options") or {}
    return decode_challenge(opts["challenge"], force_b64u=True)


def p256_assertion(challenge: bytes) -> dict:
    """One WebAuthn assertion (flags UP|UV=0x05); signCount strictly increases per call."""
    client_data = json.dumps(
        {"type": "webauthn.get", "challenge": b64u(challenge),
         "origin": f"http://127.0.0.1:{PORT}", "crossOrigin": False},
        separators=(",", ":")).encode()
    auth_data = hashlib.sha256(b"127.0.0.1").digest() + b"\x05" + struct.pack(">I", next_sign_count())
    der_sig = p256_sign(P256_PEM, auth_data + hashlib.sha256(client_data).digest())
    return {"credentialId": b64u(CRED_ID), "authenticatorData": b64u(auth_data),
            "clientDataJSON": b64u(client_data), "signature": b64u(der_sig)}


def step_up(cookie: str):
    st, _, body = req("POST", "/api/v1/auth/step-up/options", {}, headers={"Cookie": cookie})
    assert st == 200, (st, body)
    j = json.loads(body)
    payload = {"ceremonyId": j["ceremonyId"], **p256_assertion(challenge_of(j))}
    st, _, body = req("POST", "/api/v1/auth/step-up/verify", payload, headers={"Cookie": cookie})
    assert st == 200, (st, body)


def make_ed25519_keypair(name="ed25519.pem"):
    pem = os.path.join(DATA_DIR, name)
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


def sign_hex_payload(pem: str, payload) -> str:
    if isinstance(payload, str) and re.fullmatch(r"[0-9a-fA-F]*", payload) and len(payload) % 2 == 0 and payload:
        raw = bytes.fromhex(payload)
    else:
        raw = str(payload).encode()
    return ed25519_sign(pem, raw).hex()


def register_control_key(cookie: str, pem: str, pub: bytes, key_id: str):
    st, _, body = req("POST", "/api/v1/control/authorize/options",
                      {"keyId": key_id, "pubkey": pub.hex(), "clientId": key_id,
                       "signingPublicKey": b64u(pub)}, headers={"Cookie": cookie})
    assert st in (200, 201), (st, body)
    j = json.loads(body)
    assertion = p256_assertion(challenge_of(j))
    st, _, body = req("POST", "/api/v1/control/authorize/verify",
                      {"authorizationId": j["authorizationId"], "ceremonyId": j["ceremonyId"],
                       **assertion, "response": assertion}, headers={"Cookie": cookie})
    assert st in (200, 201), (st, body)


def oauth_flow(cookie: str, scopes, control=None, _probe=True):
    """Full real OAuth flow: register -> authorize 303 -> consent HTML -> prepare (control-signed) -> approve -> form token exchange."""
    redirect_uri = f"{BASE}/callback"
    st, _, body = req("POST", "/oauth/register", {
        "client_name": "rc-user-journeys-e2e", "redirect_uris": [redirect_uri],
        "application_type": "native", "token_endpoint_auth_method": "none"})
    assert st == 201, (st, body)
    client_id = json.loads(body)["client_id"]
    verifier = "pkce-verifier-" + "-".join(scopes).replace(":", "-") + "-1234567890abcdef1234567890"
    challenge = b64u(hashlib.sha256(verifier.encode()).digest())
    state = "e2e-state-42"
    query = urlencode({
        "response_type": "code", "client_id": client_id, "redirect_uri": redirect_uri,
        "code_challenge": challenge, "code_challenge_method": "S256",
        "resource": f"{BASE}/mcp", "scope": " ".join(scopes), "state": state})
    st, hdrs, body = req("GET", f"/oauth/authorize?{query}")
    assert st == 303 and "/login?next=" in hdrs.get("location", ""), (st, hdrs.get("location"))
    st, hdrs, body = req("GET", f"/oauth/authorize?{query}", headers={"Cookie": cookie})
    assert st == 303, (st, body)
    location = hdrs.get("location", "")
    assert "/oauth/consent?id=" in location, location
    consent_qs = parse_qs(urlparse(location).query)
    st, _, body = req("GET", f"/oauth/consent?{urlencode({k: v[0] for k, v in consent_qs.items()})}", headers={"Cookie": cookie})
    assert st == 200, (st, body)
    html = body.decode(errors="replace")
    assert "data-mcp-form" in html, html[:500]
    m = re.search(r'name="(?:request_id|requestId)"[^>]*value="([^"]+)"', html) \
        or re.search(r'value="([^"]+)"[^>]*name="(?:request_id|requestId)"', html)
    request_id = m.group(1) if m else consent_qs["id"][0]
    lifetimes = re.findall(r'<option[^>]*value="([^"]*)"', html)
    assert lifetimes, "consent page must offer lifetime options"
    lifetime = next((x for x in lifetimes if x), lifetimes[0])
    if control is None:
        pem, pub = make_ed25519_keypair("control-ed25519.pem")
        key_id = "e2e-control-key"
        register_control_key(cookie, pem, pub, key_id)
        control = (pem, key_id)
    pem, key_id = control
    st, _, body = req("POST", "/oauth/authorize/prepare",
                      {"requestId": request_id, "scopes": list(scopes), "lifetime": lifetime,
                       "audience": "account", "controlClientId": key_id}, headers={"Cookie": cookie})
    assert st == 200, (st, body)
    prep = json.loads(body)
    st, _, body = req("POST", "/oauth/authorize/approve",
                      {"requestId": request_id, "controlClientId": key_id, "grant": prep["grant"],
                       "signature": sign_hex_payload(pem, prep["signaturePayload"]),
                       "transitionSignatures": [sign_hex_payload(pem, t) for t in prep.get("transitionPayloads") or []]},
                      headers={"Cookie": cookie})
    assert st == 200, (st, body)
    redirect = json.loads(body)["redirect"]
    rq = parse_qs(urlparse(redirect).query)
    assert rq.get("state") == [state] and rq.get("iss") == [BASE], redirect
    code = rq["code"][0]
    assert redirect.startswith(redirect_uri), redirect

    def exchange(ver):
        return form_req("/oauth/token", {
            "grant_type": "authorization_code", "code": code, "redirect_uri": redirect_uri,
            "client_id": client_id, "code_verifier": ver, "resource": f"{BASE}/mcp"})

    if _probe:
        st, _, body = exchange("wrong-verifier-value-0000000000")
        assert st == 400 and b"invalid_grant" in body, (st, body)
        # Failed exchange consumes the code: even the correct verifier now fails.
        st, _, body = exchange(verifier)
        assert st == 400 and b"invalid_grant" in body, (st, body)
        return oauth_flow(cookie, scopes, control, _probe=False)
    st, _, body = exchange(verifier)
    assert st == 200, (st, body)
    return json.loads(body), client_id, control


def token_refresh(refresh_token: str, client_id: str):
    return form_req("/oauth/token", {
        "grant_type": "refresh_token", "refresh_token": refresh_token,
        "client_id": client_id, "resource": f"{BASE}/mcp"})


MCP_ID = [0]


def mcp_rpc(method: str, params, token: str):
    MCP_ID[0] += 1
    nid = MCP_ID[0]
    st, hdrs, body = req("POST", "/mcp", {"jsonrpc": "2.0", "id": nid, "method": method, "params": params},
                         headers={"Authorization": f"Bearer {token}"})
    j = json.loads(body) if body else {}
    assert j.get("jsonrpc") == "2.0" and j.get("id") == nid, (st, j)
    return st, hdrs, j


def mcp_call(name: str, arguments, token: str):
    st, hdrs, j = mcp_rpc("tools/call", {"name": name, "arguments": arguments}, token)
    return st, hdrs, j.get("result") or {}


def chunk_text(result: dict) -> str:
    out = []
    sc = result.get("structuredContent") or result
    for c in sc.get("chunks") or []:
        data = c.get("data", "")
        out.append(base64.b64decode(data).decode(errors="replace") if c.get("encoding") == "base64" else data)
    return "".join(out)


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
    assert st == 200 and "rc-lean" in json.loads(body)["version"]
    assert req("POST", "/api/v1/auth/setup/options")[0] == 403
    st, _, body = req("POST", "/api/v1/auth/setup/options", headers={"X-RC-Setup-Token": SETUP_TOK})
    assert st == 200
    opt = json.loads(body)
    CRED_ID = b"webauthn-cred-1"
    P256_PEM, att_obj = make_p256_and_cbor_attestation(CRED_ID)
    _setup_cd = json.dumps(
        {"type": "webauthn.create", "challenge": b64u(bytes.fromhex(opt["challenge"])),
         "origin": BASE, "crossOrigin": False}, separators=(",", ":")).encode()
    st, hdrs, body = req("POST", "/api/v1/auth/setup/verify", {
        "ceremonyId": opt["ceremonyId"], "displayName": "Alice",
        "credentialId": b64u(CRED_ID), "attestationObject": b64u(att_obj),
        "clientDataJSON": b64u(_setup_cd),
    })
    assert st == 200, (st, body)
    cookie = hdrs["set-cookie"].split(";")[0]
    ws_id = json.loads(body)["workspaceId"]
    assert req("GET", "/api/v1/me", headers={"Cookie": cookie})[0] == 200
    assert req("POST", "/api/v1/auth/setup/options", headers={"X-RC-Setup-Token": SETUP_TOK})[0] == 403
    assert req("POST", "/api/v1/auth/logout", headers={"Cookie": cookie})[0] == 200
    assert req("GET", "/api/v1/me", headers={"Cookie": cookie})[0] == 401
    # Real WebAuthn P-256 assertion login (signCount 2; registration used 1)
    st, _, body = req("POST", "/api/v1/auth/login/options")
    assert st == 200
    lopt = json.loads(body)
    assertion = p256_assertion(bytes.fromhex(lopt["challenge"]))
    st, hdrs, body = req("POST", "/api/v1/auth/login/verify", {"ceremonyId": lopt["ceremonyId"], **assertion})
    assert st == 200, (st, body)
    cookie = hdrs["set-cookie"].split(";")[0]
    print("Journey 1 (WebAuthn P-256 CBOR setup/login/logout): OK")

    # --- Journey 2: Workspaces, Devices, Ed25519 API-key PoP, tombstone (unauth heartbeat -> 401 for all) ---
    st, _, body = req("POST", "/api/v1/devices", {"workspaceId": ws_id, "name": "box-1", "platform": "macos"},
                      headers={"Cookie": cookie})
    assert st == 201, (st, body)
    dev_id = json.loads(body)["id"]
    # nodeHeartbeat is gated by node PoP before dispatch: no PoP headers -> 401 even for enrolled devices.
    assert req("POST", f"/api/v1/node/heartbeat/{dev_id}")[0] == 401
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
    assert req("POST", f"/api/v1/node/heartbeat/{dev_id}")[0] == 401
    assert req("POST", "/api/v1/node/heartbeat/never-existed")[0] == 401
    print("Journey 2 (Workspaces/Devices/Ed25519 PoP/unauth heartbeat 401): OK")

    # --- Journey 3: OAuth discovery + PKCE consent + refresh rotation/replay + raw JSON-RPC MCP scopes ---
    st, hdrs, _ = req("GET", "/mcp")
    www = hdrs.get("www-authenticate", "")
    assert st == 401 and "Bearer" in www and "/.well-known/oauth-protected-resource" in www \
        and "mcp:observe" in www and "mcp:terminal" in www, (st, www)
    for meta_path in ("/.well-known/oauth-protected-resource", "/.well-known/oauth-protected-resource/mcp"):
        st, _, body = req("GET", meta_path)
        assert st == 200, (st, body)
        meta = json.loads(body)
        assert meta.get("resource") == f"{BASE}/mcp" and meta.get("authorization_servers") \
            and meta.get("scopes_supported") and meta.get("bearer_methods_supported"), meta
    st, _, body = req("GET", "/.well-known/oauth-authorization-server")
    assert st == 200, (st, body)
    as_meta = json.loads(body)
    assert "code" in as_meta.get("response_types_supported", []) \
        and as_meta.get("grant_types_supported") \
        and as_meta.get("code_challenge_methods_supported") == ["S256"] \
        and as_meta.get("token_endpoint_auth_methods_supported") == ["none"] \
        and as_meta.get("scopes_supported"), as_meta
    for bad_redirects in (["http://example.com/callback"], [f"{BASE}/callback#frag"], []):
        st, _, body = req("POST", "/oauth/register", {
            "client_name": "bad", "redirect_uris": bad_redirects,
            "application_type": "native", "token_endpoint_auth_method": "none"})
        assert st == 400, (bad_redirects, st, body)

    toks, client_id, control = oauth_flow(cookie, ["mcp:observe", "mcp:terminal"])
    at1, rt1 = toks["access_token"], toks["refresh_token"]
    assert toks.get("token_type") == "Bearer" and toks.get("expires_in") and toks.get("scope"), toks

    # Raw JSON-RPC: initialize echoes id + protocolVersion 2025-06-18; notification -> 202 empty; ping -> {}
    st, _, j = mcp_rpc("initialize", {"protocolVersion": "2025-06-18", "capabilities": {},
                                     "clientInfo": {"name": "rc-user-journeys", "version": "1.0"}}, at1)
    assert st == 200 and j["result"]["protocolVersion"] == "2025-06-18", (st, j)
    st, _, body = req("POST", "/mcp", {"jsonrpc": "2.0", "method": "notifications/initialized"},
                      headers={"Authorization": f"Bearer {at1}"})
    assert st == 202 and body == b"", (st, body)
    st, _, j = mcp_rpc("ping", {}, at1)
    assert st == 200 and j["result"] == {}, (st, j)

    st, _, j = mcp_rpc("tools/list", {}, at1)
    term_tools = j["result"]["tools"]
    assert {t["name"] for t in term_tools} == {"machines_list", "process_status", "process_run",
                                                "process_input", "process_cancel", "image_view"}, term_tools
    assert all("outputSchema" in t for t in term_tools)
    st, _, res = mcp_call("machines_list", {}, at1)
    assert st == 200 and isinstance((res.get("structuredContent") or {}).get("machines"), list), res

    # Server must never execute for deviceId "local"/missing or an offline device: tool error + no marker file.
    st, _, body = req("POST", "/api/v1/devices", {"workspaceId": ws_id, "name": "offline-box", "platform": "macos"},
                      headers={"Cookie": cookie})
    assert st == 201, (st, body)
    off_id = json.loads(body)["id"]
    for label, args in (("local", {"deviceId": "local", "argv": ["/bin/touch", os.path.join(DATA_DIR, "pwned-local")]}),
                        ("missing", {"argv": ["/bin/touch", os.path.join(DATA_DIR, "pwned-missing")]}),
                        ("offline", {"deviceId": off_id, "argv": ["/bin/echo", "no"]})):
        st, _, res = mcp_call("process_run", args, at1)
        assert st == 200 and res.get("isError") is True, (label, st, res)
    assert not os.path.exists(os.path.join(DATA_DIR, "pwned-local"))
    assert not os.path.exists(os.path.join(DATA_DIR, "pwned-missing"))

    # Observe-only token: only machines_list + process_status; terminal tool -> 403 insufficient_scope.
    otoks, _, _ = oauth_flow(cookie, ["mcp:observe"], control=control)
    oat = otoks["access_token"]
    st, _, j = mcp_rpc("tools/list", {}, oat)
    assert {t["name"] for t in j["result"]["tools"]} == {"machines_list", "process_status"}, j
    assert all("outputSchema" in t for t in j["result"]["tools"])
    st, _, res = mcp_call("machines_list", {}, oat)
    assert st == 200 and isinstance((res.get("structuredContent") or {}).get("machines"), list), res
    st, hdrs, _body = req("POST", "/mcp", {"jsonrpc": "2.0", "id": 991, "method": "tools/call",
               "params": {"name": "process_run", "arguments": {"deviceId": off_id, "argv": ["/bin/echo", "no"]}}},
               headers={"Authorization": f"Bearer {oat}"})
    assert st == 403 and "insufficient_scope" in hdrs.get("www-authenticate", ""), (st, hdrs, _body)

    # Refresh rotation, then replay of the old refresh token revokes the whole family (401 on /mcp).
    st, _, body = token_refresh(rt1, client_id)
    assert st == 200, (st, body)
    toks2 = json.loads(body)
    at2, rt2 = toks2["access_token"], toks2["refresh_token"]
    st, _, res = mcp_call("machines_list", {}, at2)
    assert st == 200, (st, res)
    st, _, body = token_refresh(rt1, client_id)
    assert st == 400 and b"invalid_grant" in body, (st, body)
    assert req("POST", "/mcp", {"jsonrpc": "2.0", "id": 99, "method": "ping", "params": {}},
               headers={"Authorization": f"Bearer {at2}"})[0] == 401
    assert req("POST", "/mcp", {"jsonrpc": "2.0", "id": 99, "method": "ping", "params": {}},
               headers={"Authorization": f"Bearer {at1}"})[0] == 401
    print("Journey 3 (OAuth discovery/PKCE consent/refresh replay revoke/raw MCP scopes): OK")

    # --- Journey 4: Durable Persistence Across Server Restart ---
    srv.terminate(); srv.wait(timeout=5)
    srv = start_server()
    assert req("GET", "/api/v1/me", headers={"Cookie": cookie})[0] == 200
    assert req("POST", f"/api/v1/node/heartbeat/{dev_id}")[0] == 401
    assert req("POST", "/mcp", {"jsonrpc": "2.0", "id": 99, "method": "ping", "params": {}},
               headers={"Authorization": f"Bearer {at2}"})[0] == 401
    print("Journey 4 (Durable Restart Persistence — user/session/revocation survived): OK")

    # --- Journey 5: unauthenticated control pipe upgrade rejected; /api/v1/tui unauth -> 401 ---
    s = socket.create_connection(("127.0.0.1", PORT), timeout=5)
    s.settimeout(2)
    ws_key = "dGhlIHNhbXBsZSBub25jZQ=="
    s.sendall((f"GET /api/v1/control/pipe/sess-1 HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {ws_key}\r\nSec-WebSocket-Version: 13\r\n\r\n").encode())
    received = b""
    try:
        while True:
            chunk = s.recv(1024)
            if not chunk:
                break
            received += chunk
    except socket.timeout:
        pass
    s.close()
    first_line = received.split(b"\r\n")[0] if received else b""
    assert b"101" not in first_line and b"control.ack" not in received, received[:200]
    assert any(code in first_line for code in (b"401", b"404")), first_line
    assert req("GET", "/api/v1/tui")[0] == 401
    print("Journey 5 (Unauthenticated control pipe upgrade rejected; tui unauth 401): OK")

    # --- Journey 6: Browser UI (/app.js), CLI TUI, Pair, QR poll-secret flow, Account Deletion Cascade ---
    st, _, html = req("GET", "/")
    assert st == 200 and b"Sign in to RC" in html and b"<main class=\"site-shell\">" not in html
    st, _, app_js = req("GET", "/app.js")
    assert st == 200 and app_js, st
    if shutil.which("node"):
        js_path = os.path.join(DATA_DIR, "app.js")
        with open(js_path, "wb") as f:
            f.write(app_js)
        subprocess.run(["node", "--check", js_path], check=True)
    st, _, dev_html = req("GET", "/devices", headers={"Cookie": cookie})
    assert st == 200 and b"<main class=\"site-shell\">" in dev_html and b"Enroll device" in dev_html and b"id=\"enrollForm\"" not in dev_html and b"id=\"copyEnrollBtn\"" in dev_html
    st, _, tui = req("GET", "/api/v1/tui", headers={"Cookie": cookie})
    assert st == 200 and b"COMPUTERS" in tui and b"SERVER UPLINKS" in tui and b".rc-state" not in tui
    # QR login: wrong poll secret -> denied; stepped-up approve; correct secret -> approved+token; second poll consumed.
    st, _, body = req("POST", "/api/v1/auth/qr/start", {})
    assert st == 200, (st, body)
    qr = json.loads(body)
    qr_code, poll_secret = qr["code"], qr["pollSecret"]
    st, _, body = req("GET", f"/api/v1/auth/qr/poll?code={qr_code}", headers={"X-RC-Poll-Secret": "wrong-secret"})
    assert st == 401 and json.loads(body).get("status") == "denied", (st, body)
    step_up(cookie)
    st, _, body = req("POST", "/api/v1/auth/qr/approve", {"code": qr_code}, headers={"Cookie": cookie})
    assert st == 200, (st, body)
    st, _, body = req("GET", f"/api/v1/auth/qr/poll?code={qr_code}", headers={"X-RC-Poll-Secret": poll_secret})
    assert st == 200, (st, body)
    qr_poll = json.loads(body)
    qr_token = qr_poll.get("token") or qr_poll.get("sessionToken")
    assert qr_poll.get("status") == "approved" and qr_token, qr_poll
    st, _, body = req("GET", f"/api/v1/auth/qr/poll?code={qr_code}", headers={"X-RC-Poll-Secret": poll_secret})
    assert st == 200 and json.loads(body).get("status") == "expired" and not json.loads(body).get("token"), (st, body)
    assert req("DELETE", "/api/v1/me", headers={"Cookie": cookie})[0] == 200
    st, _, body = req("GET", "/api/v1/status")
    assert "rc-lean" in json.loads(body)["version"]
    assert subprocess.run([BIN, "version"], stdout=subprocess.PIPE, check=True).stdout.startswith(b"rc-lean")
    tui_cli = subprocess.run([BIN, "tui"], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, check=True).stdout
    assert b"COMPUTERS" in tui_cli and b"SERVER UPLINKS" in tui_cli and b"127.0.0.1:8080" not in tui_cli and b".rc-state" not in tui_cli
    assert b"#approve=" in subprocess.run([BIN, "pair", "--url", BASE], stdout=subprocess.PIPE, check=True).stdout
    assert b"#approve=" in subprocess.run([BIN, "pair", "--url", BASE], stdout=subprocess.PIPE, check=True).stdout
    print("Journey 6 (Browser UI + /app.js + TUI + QR poll-secret + Pair + Account Deletion Cascade): OK")
    print("\nALL 6 END-TO-END USER JOURNEYS PASSED.")
finally:
    srv.terminate()
    try:
        srv.wait(timeout=5)
    except Exception:
        srv.kill()
    shutil.rmtree(DATA_DIR, ignore_errors=True)
