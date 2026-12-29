package server

import (
	"crypto/subtle"
	"encoding/json"
	"errors"
	"net/http"
	"strings"
	"time"

	authstore "github.com/OhRats-Technologies/rc/pkg/auth"
	"github.com/OhRats-Technologies/rc/pkg/qr"
)

func (s *Server) registerQRRoutes(mux *http.ServeMux) {
	mux.HandleFunc("POST /api/v1/auth/qr/start", s.handleQRLoginStart)
	mux.HandleFunc("POST /api/v1/auth/qr/poll", s.handleQRLoginPoll)
	mux.HandleFunc("POST /api/v1/auth/qr/login/{id}/approve", s.handleQRLoginApprove)
	mux.HandleFunc("POST /api/v1/auth/qr/login/{id}/deny", s.handleQRLoginDeny)
	mux.HandleFunc("POST /api/v1/node/enroll/qr/start", s.handleQREnrollStart)
	mux.HandleFunc("POST /api/v1/node/enroll/qr/poll", s.handleQREnrollPoll)
	mux.HandleFunc("POST /api/v1/node/enroll/qr/{id}/approve", s.handleQREnrollApprove)
	mux.HandleFunc("POST /api/v1/node/enroll/qr/{id}/deny", s.handleQREnrollDeny)
	mux.HandleFunc("GET /qr/login/{id}", s.handleQRLoginPage)
	mux.HandleFunc("GET /qr/enroll/{id}", s.handleQREnrollPage)
}

type qrLoginPayload struct {
	Lifetime                string `json:"lifetime"`
	UserAgentHint           string `json:"userAgentHint,omitempty"`
	ControlClientID         string `json:"controlClientId,omitempty"`
	ControlSigningPublicKey string `json:"controlSigningPublicKey,omitempty"`
}

type qrLoginResult struct {
	Lifetime          string `json:"lifetime"`
	ControlAuthorized bool   `json:"controlAuthorized,omitempty"`
}

func (s *Server) handleQRLoginStart(w http.ResponseWriter, req *http.Request) {
	if s.auth == nil || s.userCount() == 0 {
		writeError(w, http.StatusNotFound, "QR sign-in is unavailable")
		return
	}
	if !s.qrStartLim.Allow(req, s.cfg.TrustProxy) {
		writeError(w, http.StatusTooManyRequests, "too many QR sign-in requests")
		return
	}
	var input struct {
		Lifetime                string `json:"lifetime"`
		ControlClientID         string `json:"controlClientId"`
		ControlSigningPublicKey string `json:"controlSigningPublicKey"`
	}
	if err := decodeJSON(req, &input); err != nil {
		writeError(w, http.StatusBadRequest, "invalid request")
		return
	}
	lifetime := normalizeQRLoginLifetime(input.Lifetime)
	if lifetime == "" {
		writeError(w, http.StatusBadRequest, "invalid session lifetime")
		return
	}
	controlID := strings.TrimSpace(input.ControlClientID)
	controlKey := strings.TrimSpace(input.ControlSigningPublicKey)
	if controlID != "" || controlKey != "" {
		if !validControlClientID(controlID, "browser") || !validControlPublicKey(controlKey) {
			writeError(w, http.StatusBadRequest, "invalid control client")
			return
		}
	}
	rp, err := s.relyingParty(req)
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	payloadBytes, _ := json.Marshal(qrLoginPayload{
		Lifetime:                lifetime,
		UserAgentHint:           summarizeUserAgent(req.UserAgent()),
		ControlClientID:         controlID,
		ControlSigningPublicKey: controlKey,
	})
	pairing, pollSecret, err := s.auth.CreateQRRequest(authstore.QRKindLogin, string(payloadBytes), authstore.DefaultQRRequestLifetime)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "QR sign-in could not be created")
		return
	}
	approveURL := strings.TrimRight(rp.Origin, "/") + "/qr/login/" + pairing.ID
	code, err := qr.Encode(approveURL)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "QR code could not be generated")
		return
	}
	writeJSON(w, http.StatusCreated, map[string]any{
		"id":         pairing.ID,
		"code":       pairing.VerificationCode,
		"approveUrl": approveURL,
		"qrSvg":      code.RenderSVG(4),
		"expiresAt":  pairing.ExpiresAt.UnixMilli(),
		"pollSecret": pollSecret,
	})
}

func (s *Server) handleQRLoginPoll(w http.ResponseWriter, req *http.Request) {
	if s.auth == nil {
		writeError(w, http.StatusServiceUnavailable, "account store is unavailable")
		return
	}
	var input struct {
		ID         string `json:"id"`
		PollSecret string `json:"pollSecret"`
	}
	if err := decodeJSON(req, &input); err != nil || input.ID == "" || input.PollSecret == "" {
		writeError(w, http.StatusBadRequest, "invalid request")
		return
	}
	state, userID, rawResult, err := s.auth.PollQRRequest(input.ID, authstore.QRKindLogin, input.PollSecret)
	if errors.Is(err, authstore.ErrQRRequestExpired) {
		writeJSON(w, http.StatusGone, map[string]string{"status": "expired", "error": "QR code expired"})
		return
	}
	if err != nil {
		writeJSON(w, http.StatusNotFound, map[string]string{"status": "not_found", "error": "QR request not found"})
		return
	}
	if state == authstore.QRStatePending || state == authstore.QRStateDenied {
		writeJSON(w, http.StatusOK, map[string]string{"status": state})
		return
	}
	var result qrLoginResult
	_ = json.Unmarshal([]byte(rawResult), &result)
	lifetime := normalizeQRLoginLifetime(result.Lifetime)
	if lifetime == "" {
		lifetime = "1d"
	}
	rp, err := s.relyingParty(req)
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	token, expires, err := s.auth.IssueSession(userID, lifetime)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "session could not be created")
		return
	}
	s.setSessionCookie(w, sessionCookieName, token, expires, rp.Secure)
	writeJSON(w, http.StatusOK, map[string]any{
		"status":            "approved",
		"userId":            userID,
		"controlAuthorized": result.ControlAuthorized,
		"expiresAt":         expires.UnixMilli(),
	})
}

func (s *Server) handleQRLoginApprove(w http.ResponseWriter, req *http.Request) {
	user, _, err := s.currentSession(req)
	if err != nil || s.auth == nil {
		writeError(w, http.StatusUnauthorized, "authentication required")
		return
	}
	if err := s.consumeStepUp(req, user.ID); err != nil {
		writeError(w, http.StatusUnauthorized, "fresh passkey verification required")
		return
	}
	var input struct {
		Code             string `json:"code"`
		AuthorizeControl bool   `json:"authorizeControl"`
	}
	if err := decodeJSON(req, &input); err != nil {
		writeError(w, http.StatusBadRequest, "invalid request")
		return
	}
	id := req.PathValue("id")
	pairing, err := s.auth.LookupQRRequest(id, authstore.QRKindLogin)
	if err != nil || pairing.State != authstore.QRStatePending {
		writeError(w, http.StatusGone, "QR sign-in request expired or already used")
		return
	}
	if !qrCodeMatches(pairing.VerificationCode, input.Code) {
		writeError(w, http.StatusBadRequest, "verification code does not match")
		return
	}
	var payload qrLoginPayload
	_ = json.Unmarshal([]byte(pairing.Payload), &payload)
	controlAuthorized := false
	if input.AuthorizeControl && payload.ControlClientID != "" {
		if _, err := s.freshControlProof(user.ID, payload.ControlClientID, 2*time.Minute); err == nil {
			controlAuthorized = true
		}
	}
	resultBytes, _ := json.Marshal(qrLoginResult{
		Lifetime:          normalizeQRLoginLifetime(payload.Lifetime),
		ControlAuthorized: controlAuthorized,
	})
	if err := s.auth.ApproveQRRequest(id, authstore.QRKindLogin, user.ID, string(resultBytes)); err != nil {
		writeError(w, http.StatusGone, "QR sign-in request expired or already used")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "controlAuthorized": controlAuthorized})
}

func (s *Server) handleQRLoginDeny(w http.ResponseWriter, req *http.Request) {
	if _, _, err := s.currentSession(req); err != nil || s.auth == nil {
		writeError(w, http.StatusUnauthorized, "authentication required")
		return
	}
	var input struct {
		Code string `json:"code"`
	}
	if err := decodeJSON(req, &input); err != nil {
		writeError(w, http.StatusBadRequest, "invalid request")
		return
	}
	id := req.PathValue("id")
	pairing, err := s.auth.LookupQRRequest(id, authstore.QRKindLogin)
	if err != nil || pairing.State != authstore.QRStatePending {
		writeError(w, http.StatusGone, "QR sign-in request expired or already used")
		return
	}
	if !qrCodeMatches(pairing.VerificationCode, input.Code) {
		writeError(w, http.StatusBadRequest, "verification code does not match")
		return
	}
	if err := s.auth.DenyQRRequest(id, authstore.QRKindLogin); err != nil {
		writeError(w, http.StatusGone, "QR sign-in request expired or already used")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func normalizeQRLoginLifetime(value string) string {
	switch strings.TrimSpace(value) {
	case "", "1d":
		return "1d"
	case "7d":
		return "7d"
	case "30d":
		return "30d"
	case "1h":
		return "1h"
	default:
		return ""
	}
}

func qrCodeMatches(expected, provided string) bool {
	normalize := func(v string) string {
		v = strings.ToUpper(strings.TrimSpace(v))
		return strings.ReplaceAll(strings.ReplaceAll(v, "-", ""), " ", "")
	}
	a := []byte(normalize(expected))
	b := []byte(normalize(provided))
	return len(a) > 0 && len(a) == len(b) && subtle.ConstantTimeCompare(a, b) == 1
}

func summarizeUserAgent(ua string) string {
	lower := strings.ToLower(ua)
	browser := "Browser"
	switch {
	case strings.Contains(lower, "edg/"):
		browser = "Edge"
	case strings.Contains(lower, "chrome/") || strings.Contains(lower, "chromium/"):
		browser = "Chrome"
	case strings.Contains(lower, "firefox/"):
		browser = "Firefox"
	case strings.Contains(lower, "safari/"):
		browser = "Safari"
	}
	osName := ""
	switch {
	case strings.Contains(lower, "mac os x") || strings.Contains(lower, "macintosh"):
		osName = "macOS"
	case strings.Contains(lower, "windows"):
		osName = "Windows"
	case strings.Contains(lower, "android"):
		osName = "Android"
	case strings.Contains(lower, "iphone") || strings.Contains(lower, "ipad"):
		osName = "iOS"
	case strings.Contains(lower, "linux"):
		osName = "Linux"
	}
	if osName == "" {
		return browser
	}
	return browser + " on " + osName
}
