package server

import (
	"encoding/json"
	"net/http"
	"strings"
	"testing"
)

func TestSecurityHardeningServerChecks(t *testing.T) {
	srv, ts := newAuthServer(t)
	alice, err := srv.auth.CreateUser("Alice")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := srv.auth.AddPasskey(alice.ID, "Key", []byte("cred-secret-id-1234"), []byte("pub"), -7); err != nil {
		t.Fatal(err)
	}
	ws, err := srv.auth.CreateWorkspace("Private", alice.ID)
	if err != nil {
		t.Fatal(err)
	}
	sessToken, _, err := srv.auth.IssueSession(alice.ID, "1h")
	if err != nil {
		t.Fatal(err)
	}
	sessCookie := &http.Cookie{Name: sessionCookieName, Value: sessToken}

	// 1. Login options must not enumerate passkey credential IDs and must set security headers.
	res, raw := postJSONAuth(t, ts.URL+"/api/v1/auth/login/options", []byte(`{}`), nil, [2]string{})
	if res.StatusCode != http.StatusOK {
		t.Fatalf("login options = %d: %s", res.StatusCode, raw)
	}
	if strings.Contains(string(raw), "Y3JlZC1zZWNyZXQ") {
		t.Fatalf("login options leaked passkey credential ID: %s", raw)
	}
	if res.Header.Get("X-Frame-Options") != "DENY" ||
		res.Header.Get("Referrer-Policy") != "no-referrer" ||
		res.Header.Get("Content-Security-Policy") == "" {
		t.Fatalf("missing security headers: %+v", res.Header)
	}

	// 2. Reusing rc_session as rc_stepup must be rejected.
	req, _ := http.NewRequest(http.MethodPost, ts.URL+"/account/delete", nil)
	req.AddCookie(sessCookie)
	req.AddCookie(&http.Cookie{Name: stepUpCookieName, Value: sessToken})
	res, _ = oauthDo(t, http.DefaultClient, req)
	if res.StatusCode != http.StatusUnauthorized {
		t.Fatalf("session reused as step-up = %d, want 401", res.StatusCode)
	}

	// 3. Cross-origin and sibling-subdomain cookie mutations must be rejected.
	for _, tc := range []struct {
		name      string
		origin    string
		fetchSite string
	}{
		{"cross-site-origin", "https://evil.example", "cross-site"},
		{"sibling-subdomain", "https://other.rc.example.test", "same-site"},
		{"null-origin", "null", "cross-site"},
	} {
		req, _ := http.NewRequest(http.MethodPost, ts.URL+"/api/v1/workspaces", strings.NewReader(`{"name":"X"}`))
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("Origin", tc.origin)
		req.Header.Set("Sec-Fetch-Site", tc.fetchSite)
		req.AddCookie(sessCookie)
		res, _ := oauthDo(t, http.DefaultClient, req)
		if res.StatusCode != http.StatusForbidden {
			t.Fatalf("CSRF %s = %d, want 403", tc.name, res.StatusCode)
		}
	}

	// Same-origin mutation is allowed.
	req, _ = http.NewRequest(http.MethodPost, ts.URL+"/api/v1/workspaces", strings.NewReader(`{"name":"Allowed"}`))
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Origin", ts.URL)
	req.Header.Set("Sec-Fetch-Site", "same-origin")
	req.AddCookie(sessCookie)
	res, _ = oauthDo(t, http.DefaultClient, req)
	if res.StatusCode != http.StatusCreated {
		t.Fatalf("same-origin workspace create = %d, want 201", res.StatusCode)
	}

	// Same-origin HTML form POST under Referrer-Policy: no-referrer sends Origin: null + Sec-Fetch-Site: same-origin.
	req, _ = http.NewRequest(http.MethodPost, ts.URL+"/api/v1/workspaces", strings.NewReader(`{"name":"FormPost"}`))
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Origin", "null")
	req.Header.Set("Sec-Fetch-Site", "same-origin")
	req.AddCookie(sessCookie)
	res, _ = oauthDo(t, http.DefaultClient, req)
	if res.StatusCode != http.StatusCreated {
		t.Fatalf("same-origin no-referrer form post = %d, want 201", res.StatusCode)
	}

	// Origin: null without Sec-Fetch-Site: same-origin must still be rejected.
	req, _ = http.NewRequest(http.MethodPost, ts.URL+"/api/v1/workspaces", strings.NewReader(`{"name":"NullNoFetch"}`))
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Origin", "null")
	req.AddCookie(sessCookie)
	res, _ = oauthDo(t, http.DefaultClient, req)
	if res.StatusCode != http.StatusForbidden {
		t.Fatalf("null origin without fetch metadata = %d, want 403", res.StatusCode)
	}

	// 4. Invalid invite roles must return 400 rather than coercing to operator.
	res, _ = postJSONAuth(t, ts.URL+"/api/v1/workspaces/"+ws.ID+"/invites", []byte(`{"role":"owner"}`), sessCookie, [2]string{})
	if res.StatusCode != http.StatusBadRequest {
		t.Fatalf("owner invite role = %d, want 400", res.StatusCode)
	}

	// 5. QR deny requires matching verification code.
	res, raw = postJSONAuth(t, ts.URL+"/api/v1/auth/qr/start", []byte(`{"lifetime":"1h"}`), nil, [2]string{})
	if res.StatusCode != http.StatusCreated {
		t.Fatalf("qr start = %d: %s", res.StatusCode, raw)
	}
	var qrStart struct {
		ID   string `json:"id"`
		Code string `json:"code"`
	}
	_ = json.Unmarshal(raw, &qrStart)
	res, _ = postJSONAuth(t, ts.URL+"/api/v1/auth/qr/login/"+qrStart.ID+"/deny", []byte(`{}`), sessCookie, [2]string{})
	if res.StatusCode != http.StatusBadRequest {
		t.Fatalf("qr deny without code = %d, want 400", res.StatusCode)
	}
	denyBody, _ := json.Marshal(map[string]string{"code": qrStart.Code})
	res, _ = postJSONAuth(t, ts.URL+"/api/v1/auth/qr/login/"+qrStart.ID+"/deny", denyBody, sessCookie, [2]string{})
	if res.StatusCode != http.StatusOK {
		t.Fatalf("qr deny with code = %d, want 200", res.StatusCode)
	}
}
