package server

import (
	"encoding/json"
	"net/http"
	"net/url"
	"strings"

	authstore "github.com/OhRats-Technologies/rc/pkg/auth"
	"github.com/OhRats-Technologies/rc/pkg/server/pages"
)

func (s *Server) handleQRLoginPage(w http.ResponseWriter, req *http.Request) {
	user, _, err := s.currentSession(req)
	if err != nil {
		http.Redirect(w, req, "/login?next="+url.QueryEscape(req.URL.Path), http.StatusSeeOther)
		return
	}
	id := req.PathValue("id")
	pairing, err := s.auth.LookupQRRequest(id, authstore.QRKindLogin)
	if err != nil || pairing.State != authstore.QRStatePending {
		content := `<p class="muted">This QR sign-in request has expired or was already used.</p>` +
			`<a class="or-button" href="/devices">Back to devices</a>`
		s.writePage(w, http.StatusGone, pages.Centered("Sign-in expired", content, nil, s.assetsVersion()), "no-store")
		return
	}
	var payload qrLoginPayload
	_ = json.Unmarshal([]byte(pairing.Payload), &payload)
	hint := payload.UserAgentHint
	if hint == "" {
		hint = "Unknown browser"
	}
	lifetime := normalizeQRLoginLifetime(payload.Lifetime)
	if lifetime == "" {
		lifetime = "1d"
	}
	controlToggle := ""
	if payload.ControlClientID != "" && payload.ControlSigningPublicKey != "" {
		controlToggle = `<label class="qr-check-row"><input type="checkbox" name="authorizeControl">` +
			`<span>Also allow this browser to open encrypted terminals</span></label>`
	}
	content := `<p class="muted">Confirm this code matches the screen you are signing in on, then verify with your passkey.</p>` +
		`<div class="qr-approve-card" data-qr-approve="login" data-qr-id="` + escape(pairing.ID) +
		`" data-qr-code="` + escape(pairing.VerificationCode) +
		`" data-qr-control-id="` + escape(payload.ControlClientID) +
		`" data-qr-control-key="` + escape(payload.ControlSigningPublicKey) +
		`" data-qr-lifetime="` + escape(lifetime) + `">` +
		`<div class="qr-code-meta"><span class="eyebrow">MATCHING CODE</span><strong class="qr-verify-code">` + escape(pairing.VerificationCode) + `</strong></div>` +
		`<dl class="qr-facts"><div><dt>ACCOUNT</dt><dd>` + escape(user.Name) + `</dd></div>` +
		`<div><dt>DEVICE</dt><dd>` + escape(hint) + `</dd></div>` +
		`<div><dt>SESSION</dt><dd>` + escape(formatLifetimeLabel(lifetime)) + `</dd></div></dl>` +
		`<form class="auth-form" data-qr-approve-form>` + controlToggle +
		`<div class="qr-actions"><button class="or-button" type="submit">APPROVE SIGN-IN</button>` +
		`<button class="or-button secondary" type="button" data-qr-deny>DENY</button></div></form>` +
		`<p class="meta" data-qr-approve-state></p><p class="error" role="alert" data-qr-approve-error></p></div>`
	s.writePage(w, http.StatusOK, pages.Centered("Approve sign-in", content, []string{"qr-approve"}, s.assetsVersion()), "no-store")
}

func (s *Server) handleQREnrollPage(w http.ResponseWriter, req *http.Request) {
	user, _, err := s.currentSession(req)
	if err != nil {
		http.Redirect(w, req, "/login?next="+url.QueryEscape(req.URL.Path), http.StatusSeeOther)
		return
	}
	id := req.PathValue("id")
	pairing, err := s.auth.LookupQRRequest(id, authstore.QRKindEnroll)
	if err != nil || pairing.State != authstore.QRStatePending {
		content := `<p class="muted">This QR enrollment request has expired or was already used.</p>` +
			`<a class="or-button" href="/devices">Back to devices</a>`
		s.writePage(w, http.StatusGone, pages.Centered("Enrollment expired", content, nil, s.assetsVersion()), "no-store")
		return
	}
	var payload qrEnrollPayload
	_ = json.Unmarshal([]byte(pairing.Payload), &payload)
	workspaces, _ := s.auth.WorkspacesForUser(user.ID)
	var options strings.Builder
	for _, ws := range workspaces {
		if ws.Role != "owner" {
			continue
		}
		options.WriteString(`<option value="` + escape(ws.ID) + `">` + escape(ws.Name) + `</option>`)
	}
	if options.Len() == 0 {
		content := `<p class="muted">You must own a workspace to enroll a new device.</p>` +
			`<a class="or-button" href="/devices">Back to devices</a>`
		s.writePage(w, http.StatusForbidden, pages.Centered("Cannot enroll device", content, nil, s.assetsVersion()), "no-store")
		return
	}
	platformLabel := formatPlatform(payload.Platform, payload.Arch)
	if platformLabel == "" {
		platformLabel = "Unknown platform"
	}
	host := payload.Hostname
	if host == "" {
		host = "Unknown host"
	}
	content := `<p class="muted">Confirm this code matches the terminal waiting to enroll. No admin session will be stored on the machine.</p>` +
		`<div class="qr-approve-card" data-qr-approve="enroll" data-qr-id="` + escape(pairing.ID) +
		`" data-qr-code="` + escape(pairing.VerificationCode) + `">` +
		`<div class="qr-code-meta"><span class="eyebrow">MATCHING CODE</span><strong class="qr-verify-code">` + escape(pairing.VerificationCode) + `</strong></div>` +
		`<dl class="qr-facts"><div><dt>HOST</dt><dd>` + escape(host) + `</dd></div>` +
		`<div><dt>PLATFORM</dt><dd>` + escape(platformLabel) + `</dd></div>` +
		`<div><dt>NODE VERSION</dt><dd>` + escape(payload.Version) + `</dd></div></dl>` +
		`<form class="auth-form" data-qr-approve-form>` +
		`<label>Workspace<select name="workspaceId">` + options.String() + `</select></label>` +
		`<label>Device name<input name="name" value="` + escape(payload.Name) + `" required maxlength="120"></label>` +
		`<div class="qr-actions"><button class="or-button" type="submit">APPROVE &amp; ENROLL</button>` +
		`<button class="or-button secondary" type="button" data-qr-deny>DENY</button></div></form>` +
		`<p class="meta" data-qr-approve-state></p><p class="error" role="alert" data-qr-approve-error></p></div>`
	s.writePage(w, http.StatusOK, pages.Centered("Enroll device", content, []string{"qr-approve"}, s.assetsVersion()), "no-store")
}

func formatLifetimeLabel(value string) string {
	switch value {
	case "1h":
		return "1 hour"
	case "1d":
		return "1 day"
	case "7d":
		return "7 days"
	case "30d":
		return "30 days"
	default:
		return value
	}
}
