package server

import (
	"bytes"
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"strings"
	"testing"
)

func seedQRUser(t *testing.T, srv *Server) (string, string, *http.Cookie, *http.Cookie) {
	t.Helper()
	user, err := srv.auth.CreateUser("Alice")
	if err != nil {
		t.Fatal(err)
	}
	ws, err := srv.auth.CreateWorkspace("Home", user.ID)
	if err != nil {
		t.Fatal(err)
	}
	sessToken, _, err := srv.auth.IssueSession(user.ID, "1d")
	if err != nil {
		t.Fatal(err)
	}
	stepToken, _, err := srv.auth.IssueStepUpSession(user.ID)
	if err != nil {
		t.Fatal(err)
	}
	return user.ID, ws.ID,
		&http.Cookie{Name: sessionCookieName, Value: sessToken},
		&http.Cookie{Name: stepUpCookieName, Value: stepToken}
}

func TestQRLoginEndToEndAndSecurityChecks(t *testing.T) {
	srv, ts := newAuthServer(t)
	userID, _, sess, step := seedQRUser(t, srv)

	// Unauthenticated approval page redirects to /login?next=...
	noRedirect := &http.Client{CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	startBody, _ := json.Marshal(map[string]string{"lifetime": "7d"})
	res, raw := postJSONAuth(t, ts.URL+"/api/v1/auth/qr/start", startBody, nil, [2]string{})
	if res.StatusCode != http.StatusCreated {
		t.Fatalf("qr login start = %d: %s", res.StatusCode, raw)
	}
	var started struct {
		ID         string `json:"id"`
		Code       string `json:"code"`
		ApproveURL string `json:"approveUrl"`
		QRSvg      string `json:"qrSvg"`
		PollSecret string `json:"pollSecret"`
	}
	_ = json.Unmarshal([]byte(raw), &started)
	if !strings.Contains(started.QRSvg, "<svg ") || started.PollSecret == "" || started.ApproveURL != "https://rc.example.test/qr/login/"+started.ID {
		t.Fatalf("unexpected start payload: %+v", started)
	}

	redirRes, err := noRedirect.Get(ts.URL + "/qr/login/" + started.ID)
	if err != nil {
		t.Fatal(err)
	}
	if redirRes.StatusCode != http.StatusSeeOther || !strings.Contains(redirRes.Header.Get("Location"), "/login?next=%2Fqr%2Flogin%2F") {
		t.Fatalf("unauth approval page = %d %q", redirRes.StatusCode, redirRes.Header.Get("Location"))
	}
	redirRes.Body.Close()

	// Wrong poll secret rejected.
	wrongPoll, _ := json.Marshal(map[string]string{"id": started.ID, "pollSecret": "wrong"})
	res, _ = postJSONAuth(t, ts.URL+"/api/v1/auth/qr/poll", wrongPoll, nil, [2]string{})
	if res.StatusCode != http.StatusNotFound {
		t.Fatalf("wrong poll secret = %d", res.StatusCode)
	}

	// Still pending.
	pollBody, _ := json.Marshal(map[string]string{"id": started.ID, "pollSecret": started.PollSecret})
	res, raw = postJSONAuth(t, ts.URL+"/api/v1/auth/qr/poll", pollBody, nil, [2]string{})
	if res.StatusCode != http.StatusOK || !strings.Contains(string(raw), `"pending"`) {
		t.Fatalf("pending poll = %d: %s", res.StatusCode, raw)
	}

	// Approve without step-up cookie is rejected.
	approveBody, _ := json.Marshal(map[string]any{"code": started.Code})
	res, _ = postJSONAuth(t, ts.URL+"/api/v1/auth/qr/login/"+started.ID+"/approve", approveBody, sess, [2]string{})
	if res.StatusCode != http.StatusUnauthorized {
		t.Fatalf("approve without step-up = %d", res.StatusCode)
	}

	// Approve with wrong code is rejected.
	badApprove, _ := json.Marshal(map[string]any{"code": "BAD-COD"})
	res, _ = postJSONAuth(t, ts.URL+"/api/v1/auth/qr/login/"+started.ID+"/approve", badApprove, nil, [2]string{"Cookie", sess.Name + "=" + sess.Value + "; " + step.Name + "=" + step.Value})
	if res.StatusCode != http.StatusBadRequest {
		t.Fatalf("approve wrong code = %d", res.StatusCode)
	}

	// Fresh step-up + matching code approves.
	freshStep, _, _ := srv.auth.IssueStepUpSession(userID)
	res, raw = postJSONAuth(t, ts.URL+"/api/v1/auth/qr/login/"+started.ID+"/approve", approveBody, nil, [2]string{"Cookie", sess.Name + "=" + sess.Value + "; " + stepUpCookieName + "=" + freshStep})
	if res.StatusCode != http.StatusOK {
		t.Fatalf("approve = %d: %s", res.StatusCode, raw)
	}

	// Desktop polls and receives session cookie.
	res, raw = postJSONAuth(t, ts.URL+"/api/v1/auth/qr/poll", pollBody, nil, [2]string{})
	if res.StatusCode != http.StatusOK || !strings.Contains(string(raw), `"approved"`) {
		t.Fatalf("approved poll = %d: %s", res.StatusCode, raw)
	}
	claimedCookie := sessionCookie(t, res)
	if claimedCookie.Value == "" {
		t.Fatal("missing claimed session cookie")
	}

	// Claim is single-use: replay fails.
	res, _ = postJSONAuth(t, ts.URL+"/api/v1/auth/qr/poll", pollBody, nil, [2]string{})
	if res.StatusCode != http.StatusNotFound {
		t.Fatalf("replay poll = %d", res.StatusCode)
	}
}

func TestQREnrollEndToEndLeavesNoAdminSession(t *testing.T) {
	srv, ts := newAuthServer(t)
	userID, wsID, sess, step := seedQRUser(t, srv)

	pub, _, err := ed25519.GenerateKey(nil)
	if err != nil {
		t.Fatal(err)
	}
	transport := bytes.Repeat([]byte{7}, 32)
	startBody, _ := json.Marshal(map[string]any{
		"name":               "studio-box",
		"hostname":           "studio-box.local",
		"platform":           "linux",
		"arch":               "amd64",
		"version":            "0.20.19",
		"capabilities":       []string{"shell", "pty"},
		"identityPublicKey":  base64.RawURLEncoding.EncodeToString(pub),
		"transportPublicKey": base64.RawURLEncoding.EncodeToString(transport),
	})
	res, raw := postJSONAuth(t, ts.URL+"/api/v1/node/enroll/qr/start", startBody, nil, [2]string{})
	if res.StatusCode != http.StatusCreated {
		t.Fatalf("qr enroll start = %d: %s", res.StatusCode, raw)
	}
	var started struct {
		ID         string `json:"id"`
		Code       string `json:"code"`
		PollSecret string `json:"pollSecret"`
	}
	_ = json.Unmarshal([]byte(raw), &started)

	// Approve page renders for logged-in owner.
	req, _ := http.NewRequest(http.MethodGet, ts.URL+"/qr/enroll/"+started.ID, nil)
	req.AddCookie(sess)
	pageRes, err := http.DefaultClient.Do(req)
	if err != nil || pageRes.StatusCode != http.StatusOK {
		t.Fatalf("enroll approve page = %v %d", err, pageRes.StatusCode)
	}
	pageRes.Body.Close()

	// Approve with fresh step-up.
	approveBody, _ := json.Marshal(map[string]string{
		"code":        started.Code,
		"workspaceId": wsID,
		"name":        "Studio Mac",
	})
	res, raw = postJSONAuth(t, ts.URL+"/api/v1/node/enroll/qr/"+started.ID+"/approve", approveBody, nil, [2]string{"Cookie", sess.Name + "=" + sess.Value + "; " + step.Name + "=" + step.Value})
	if res.StatusCode != http.StatusCreated {
		t.Fatalf("qr enroll approve = %d: %s", res.StatusCode, raw)
	}
	var approved struct {
		DeviceID string `json:"deviceId"`
	}
	_ = json.Unmarshal([]byte(raw), &approved)
	if approved.DeviceID == "" {
		t.Fatal("missing deviceId")
	}

	// CLI poll receives deviceId and NO session cookie!
	pollBody, _ := json.Marshal(map[string]string{"id": started.ID, "pollSecret": started.PollSecret})
	res, raw = postJSONAuth(t, ts.URL+"/api/v1/node/enroll/qr/poll", pollBody, nil, [2]string{})
	if res.StatusCode != http.StatusOK || !strings.Contains(string(raw), approved.DeviceID) {
		t.Fatalf("enroll poll = %d: %s", res.StatusCode, raw)
	}
	for _, c := range res.Cookies() {
		if c.Name == sessionCookieName {
			t.Fatal("QR enrollment must never issue a human session cookie")
		}
	}

	// Device is durable and duplicate identity key is rejected.
	dev, ok := srv.registry.Get(approved.DeviceID)
	if !ok || dev.Name != "Studio Mac" || dev.WorkspaceID != wsID {
		t.Fatalf("unexpected enrolled device: %+v (%v)", dev, ok)
	}
	res, _ = postJSONAuth(t, ts.URL+"/api/v1/node/enroll/qr/start", startBody, nil, [2]string{})
	if res.StatusCode != http.StatusConflict {
		t.Fatalf("duplicate identity start = %d", res.StatusCode)
	}
	_ = userID
}
