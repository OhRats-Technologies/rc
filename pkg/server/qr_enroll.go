package server

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"strings"
	"time"

	authstore "github.com/OhRats-Technologies/rc/pkg/auth"
	"github.com/OhRats-Technologies/rc/pkg/node"
	"github.com/OhRats-Technologies/rc/pkg/qr"
)

type qrEnrollPayload struct {
	Name               string   `json:"name"`
	Hostname           string   `json:"hostname"`
	Platform           string   `json:"platform"`
	Arch               string   `json:"arch"`
	Version            string   `json:"version"`
	Capabilities       []string `json:"capabilities"`
	IdentityPublicKey  string   `json:"identityPublicKey"`
	TransportPublicKey string   `json:"transportPublicKey"`
}

type qrEnrollResult struct {
	DeviceID    string `json:"deviceId"`
	WorkspaceID string `json:"workspaceId"`
}

func (s *Server) handleQREnrollStart(w http.ResponseWriter, req *http.Request) {
	if s.auth == nil || s.userCount() == 0 {
		writeError(w, http.StatusNotFound, "QR enrollment is unavailable")
		return
	}
	if !s.qrStartLim.Allow(req, s.cfg.TrustProxy) {
		writeError(w, http.StatusTooManyRequests, "too many QR enrollment requests")
		return
	}
	var input qrEnrollPayload
	if err := decodeJSON(req, &input); err != nil {
		writeError(w, http.StatusBadRequest, "invalid request")
		return
	}
	input.Name = cleanDeviceName(input.Name)
	input.Hostname = cleanMetaField(input.Hostname, 128)
	input.Platform = cleanMetaField(input.Platform, 32)
	input.Arch = cleanMetaField(input.Arch, 32)
	input.Version = cleanMetaField(input.Version, 64)
	if input.Name == "" {
		input.Name = input.Hostname
	}
	if input.Name == "" {
		input.Name = "New device"
	}
	check := node.EnrollRequest{
		Token:              "qr-pending",
		Name:               input.Name,
		Hostname:           input.Hostname,
		Platform:           input.Platform,
		Arch:               input.Arch,
		Version:            input.Version,
		Capabilities:       input.Capabilities,
		IdentityPublicKey:  input.IdentityPublicKey,
		TransportPublicKey: input.TransportPublicKey,
	}
	if err := validateEnrollRequest(&check); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	if s.registry.hasIdentityKey(input.IdentityPublicKey) {
		writeError(w, http.StatusConflict, "this device identity is already enrolled")
		return
	}
	rp, err := s.relyingParty(req)
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	payloadBytes, _ := json.Marshal(input)
	pairing, pollSecret, err := s.auth.CreateQRRequest(authstore.QRKindEnroll, string(payloadBytes), authstore.DefaultQRRequestLifetime)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "QR enrollment could not be created")
		return
	}
	approveURL := strings.TrimRight(rp.Origin, "/") + "/qr/enroll/" + pairing.ID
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

func (s *Server) handleQREnrollPoll(w http.ResponseWriter, req *http.Request) {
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
	state, _, rawResult, err := s.auth.PollQRRequest(input.ID, authstore.QRKindEnroll, input.PollSecret)
	if errors.Is(err, authstore.ErrQRRequestExpired) {
		writeJSON(w, http.StatusGone, map[string]string{"status": "expired", "error": "QR enrollment expired"})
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
	var result qrEnrollResult
	_ = json.Unmarshal([]byte(rawResult), &result)
	writeJSON(w, http.StatusOK, map[string]any{
		"status":      "approved",
		"deviceId":    result.DeviceID,
		"workspaceId": result.WorkspaceID,
	})
}

func (s *Server) handleQREnrollApprove(w http.ResponseWriter, req *http.Request) {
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
		Code        string `json:"code"`
		WorkspaceID string `json:"workspaceId"`
		Name        string `json:"name"`
	}
	if err := decodeJSON(req, &input); err != nil {
		writeError(w, http.StatusBadRequest, "invalid request")
		return
	}
	workspaceID := strings.TrimSpace(input.WorkspaceID)
	if workspaceID == "" || len(workspaceID) > 128 {
		writeError(w, http.StatusBadRequest, "invalid workspace")
		return
	}
	role, err := s.auth.WorkspaceRole(user.ID, workspaceID)
	if err != nil {
		writeError(w, http.StatusNotFound, "workspace not found")
		return
	}
	if role != "owner" {
		writeError(w, http.StatusForbidden, "owner access required")
		return
	}
	id := req.PathValue("id")
	pairing, err := s.auth.LookupQRRequest(id, authstore.QRKindEnroll)
	if err != nil || pairing.State != authstore.QRStatePending {
		writeError(w, http.StatusGone, "QR enrollment request expired or already used")
		return
	}
	if !qrCodeMatches(pairing.VerificationCode, input.Code) {
		writeError(w, http.StatusBadRequest, "verification code does not match")
		return
	}
	var payload qrEnrollPayload
	if err := json.Unmarshal([]byte(pairing.Payload), &payload); err != nil {
		writeError(w, http.StatusBadRequest, "enrollment request is corrupted")
		return
	}
	if s.registry.hasIdentityKey(payload.IdentityPublicKey) {
		writeError(w, http.StatusConflict, "this device identity is already enrolled")
		return
	}
	deviceName := cleanDeviceName(input.Name)
	if deviceName == "" {
		deviceName = payload.Name
	}
	if len(deviceName) > 128 {
		writeError(w, http.StatusBadRequest, "device name exceeds 128 bytes")
		return
	}
	randBytes := make([]byte, 8)
	_, _ = rand.Read(randBytes)
	deviceID := fmt.Sprintf("dev_%s", hex.EncodeToString(randBytes))
	resultBytes, _ := json.Marshal(qrEnrollResult{DeviceID: deviceID, WorkspaceID: workspaceID})
	if err := s.auth.ApproveQRRequest(id, authstore.QRKindEnroll, user.ID, string(resultBytes)); err != nil {
		writeError(w, http.StatusGone, "QR enrollment request expired or already used")
		return
	}
	dev := &RegisteredDevice{
		ID:                 deviceID,
		WorkspaceID:        workspaceID,
		Name:               deviceName,
		Hostname:           payload.Hostname,
		Platform:           payload.Platform,
		Arch:               payload.Arch,
		Version:            payload.Version,
		Capabilities:       payload.Capabilities,
		IdentityPublicKey:  payload.IdentityPublicKey,
		TransportPublicKey: payload.TransportPublicKey,
		Online:             false,
		LastSeen:           time.Now(),
	}
	if err := s.registry.enrollWithID(dev); err != nil {
		// Remove the pairing row so the initiator sees failure rather than a ghost device ID.
		_ = s.auth.DeleteQRRequest(id)
		writeError(w, http.StatusConflict, "device could not be enrolled")
		return
	}
	s.events.Publish("device.enrolled", map[string]any{
		"deviceId": dev.ID, "workspaceId": workspaceID, "name": dev.Name,
	})
	s.publishAudit(workspaceID, user.ID, dev.ID, "device.enrolled", map[string]any{
		"name": dev.Name, "method": "qr",
	})
	writeJSON(w, http.StatusCreated, map[string]any{
		"ok": true, "deviceId": dev.ID, "workspaceId": workspaceID, "name": dev.Name,
	})
}

func (s *Server) handleQREnrollDeny(w http.ResponseWriter, req *http.Request) {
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
	pairing, err := s.auth.LookupQRRequest(id, authstore.QRKindEnroll)
	if err != nil || pairing.State != authstore.QRStatePending {
		writeError(w, http.StatusGone, "QR enrollment request expired or already used")
		return
	}
	if !qrCodeMatches(pairing.VerificationCode, input.Code) {
		writeError(w, http.StatusBadRequest, "verification code does not match")
		return
	}
	if err := s.auth.DenyQRRequest(id, authstore.QRKindEnroll); err != nil {
		writeError(w, http.StatusGone, "QR enrollment request expired or already used")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func cleanDeviceName(value string) string {
	value = strings.TrimSpace(value)
	if len(value) > 128 {
		value = value[:128]
	}
	return strings.TrimSpace(value)
}

func cleanMetaField(value string, maxLen int) string {
	value = strings.TrimSpace(value)
	if len(value) > maxLen {
		value = value[:maxLen]
	}
	return strings.TrimSpace(value)
}
