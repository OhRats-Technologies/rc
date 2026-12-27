package node

import (
	"context"
	"crypto/ecdh"
	"crypto/ed25519"
	"crypto/rand"
	"errors"
	"strings"
	"time"

	"github.com/OhRats-Technologies/rc/pkg/apiclient"
)

// PendingQREnrollment holds locally generated Node keys and server pairing
// metadata while waiting for phone approval. Private keys never leave memory.
type PendingQREnrollment struct {
	ID         string
	Code       string
	ApproveURL string
	ExpiresAt  time.Time
	PollSecret string
	state      *NodeState
}

// QREnrollPollResult represents one poll response from /api/v1/node/enroll/qr/poll.
type QREnrollPollResult struct {
	Status      string `json:"status"`
	DeviceID    string `json:"deviceId,omitempty"`
	WorkspaceID string `json:"workspaceId,omitempty"`
	Error       string `json:"error,omitempty"`
}

// StartQREnrollment generates local Node keys and registers a pending QR pairing
// request with the server using only the public keys and host metadata.
func StartQREnrollment(ctx context.Context, server, displayName, version string) (*PendingQREnrollment, error) {
	_, priv, err := ed25519.GenerateKey(nil)
	if err != nil {
		return nil, err
	}
	identityPub := b64URL.EncodeToString(priv.Public().(ed25519.PublicKey))

	transportBytes := make([]byte, 32)
	if _, err := rand.Read(transportBytes); err != nil {
		return nil, err
	}
	k, err := ecdh.X25519().NewPrivateKey(transportBytes)
	if err != nil {
		return nil, err
	}
	transportPub := b64URL.EncodeToString(k.PublicKey().Bytes())

	host := getHostname()
	name := strings.TrimSpace(displayName)
	if name == "" {
		name = host
	}

	req := struct {
		Name               string   `json:"name"`
		Hostname           string   `json:"hostname"`
		Platform           string   `json:"platform"`
		Arch               string   `json:"arch"`
		Version            string   `json:"version"`
		Capabilities       []string `json:"capabilities"`
		IdentityPublicKey  string   `json:"identityPublicKey"`
		TransportPublicKey string   `json:"transportPublicKey"`
	}{
		Name:               name,
		Hostname:           host,
		Platform:           getPlatform(),
		Arch:               getArch(),
		Version:            version,
		Capabilities:       NodeCapabilities,
		IdentityPublicKey:  identityPub,
		TransportPublicKey: transportPub,
	}

	var resp struct {
		ID         string `json:"id"`
		Code       string `json:"code"`
		ApproveURL string `json:"approveUrl"`
		ExpiresAt  int64  `json:"expiresAt"`
		PollSecret string `json:"pollSecret"`
	}
	if err := apiclient.PublicPost(ctx, server, "/api/v1/node/enroll/qr/start", req, &resp); err != nil {
		return nil, err
	}
	if resp.ID == "" || resp.PollSecret == "" || resp.ApproveURL == "" {
		return nil, errors.New("server returned an incomplete QR enrollment response")
	}
	return &PendingQREnrollment{
		ID:         resp.ID,
		Code:       resp.Code,
		ApproveURL: resp.ApproveURL,
		ExpiresAt:  time.UnixMilli(resp.ExpiresAt),
		PollSecret: resp.PollSecret,
		state: &NodeState{
			V:               StateVersion,
			IdentitySeed:    b64URL.EncodeToString(priv.Seed()),
			TransportSecret: b64URL.EncodeToString(transportBytes),
		},
	}, nil
}

// PollQREnrollment checks whether the pending enrollment has been approved.
func (p *PendingQREnrollment) Poll(ctx context.Context, server string) (*QREnrollPollResult, error) {
	body := map[string]string{"id": p.ID, "pollSecret": p.PollSecret}
	var resp QREnrollPollResult
	if err := apiclient.PublicPost(ctx, server, "/api/v1/node/enroll/qr/poll", body, &resp); err != nil {
		return nil, err
	}
	return &resp, nil
}

// Finalize attaches the server-assigned device ID to the local Node state.
func (p *PendingQREnrollment) Finalize(deviceID string) (*NodeState, error) {
	if strings.TrimSpace(deviceID) == "" {
		return nil, errors.New("device ID required")
	}
	out := *p.state
	out.DeviceID = deviceID
	return &out, nil
}
