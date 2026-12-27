package auth

import (
	"errors"
	"strings"
	"testing"
	"time"
)

func TestQRRequestLifecycleAndReplayProtection(t *testing.T) {
	store := openStore(t)
	user, err := store.CreateUser("Alice")
	if err != nil {
		t.Fatalf("create user: %v", err)
	}
	req, secret, err := store.CreateQRRequest(QRKindLogin, `{"lifetime":"7d"}`, DefaultQRRequestLifetime)
	if err != nil {
		t.Fatalf("create QR request: %v", err)
	}
	if len(req.VerificationCode) != 7 || !strings.Contains(req.VerificationCode, "-") {
		t.Fatalf("unexpected verification code: %q", req.VerificationCode)
	}
	// Wrong poll secret is indistinguishable from not found.
	if _, _, _, err := store.PollQRRequest(req.ID, QRKindLogin, "wrong-secret"); !errors.Is(err, ErrQRRequestNotFound) {
		t.Fatalf("wrong secret err = %v", err)
	}
	// Kind mismatch is rejected.
	if _, err := store.LookupQRRequest(req.ID, QRKindEnroll); !errors.Is(err, ErrQRRequestNotFound) {
		t.Fatalf("kind mismatch err = %v", err)
	}
	state, _, _, err := store.PollQRRequest(req.ID, QRKindLogin, secret)
	if err != nil || state != QRStatePending {
		t.Fatalf("pending poll = %q, %v", state, err)
	}
	if err := store.ApproveQRRequest(req.ID, QRKindLogin, user.ID, `{"lifetime":"7d"}`); err != nil {
		t.Fatalf("approve: %v", err)
	}
	// Second approve fails because state is no longer pending.
	if err := store.ApproveQRRequest(req.ID, QRKindLogin, user.ID, `{}`); !errors.Is(err, ErrQRRequestNotFound) {
		t.Fatalf("double approve err = %v", err)
	}
	state, uid, result, err := store.PollQRRequest(req.ID, QRKindLogin, secret)
	if err != nil || state != QRStateApproved || uid != user.ID || result != `{"lifetime":"7d"}` {
		t.Fatalf("approved poll = %q %q %q %v", state, uid, result, err)
	}
	// Claim is single-use: second poll fails.
	if _, _, _, err := store.PollQRRequest(req.ID, QRKindLogin, secret); !errors.Is(err, ErrQRRequestNotFound) {
		t.Fatalf("replay poll err = %v", err)
	}
}

func TestQRRequestDenyAndExpiry(t *testing.T) {
	store := openStore(t)
	req, secret, err := store.CreateQRRequest(QRKindEnroll, `{"hostname":"box"}`, 10*time.Millisecond)
	if err != nil {
		t.Fatalf("create: %v", err)
	}
	time.Sleep(20 * time.Millisecond)
	if _, err := store.LookupQRRequest(req.ID, QRKindEnroll); !errors.Is(err, ErrQRRequestExpired) {
		t.Fatalf("expired lookup err = %v", err)
	}
	req2, secret2, err := store.CreateQRRequest(QRKindEnroll, `{}`, DefaultQRRequestLifetime)
	if err != nil {
		t.Fatalf("create 2: %v", err)
	}
	if err := store.DenyQRRequest(req2.ID, QRKindEnroll); err != nil {
		t.Fatalf("deny: %v", err)
	}
	state, _, _, err := store.PollQRRequest(req2.ID, QRKindEnroll, secret2)
	if err != nil || state != QRStateDenied {
		t.Fatalf("denied poll = %q %v", state, err)
	}
	if _, _, _, err := store.PollQRRequest(req2.ID, QRKindEnroll, secret2); !errors.Is(err, ErrQRRequestNotFound) {
		t.Fatalf("replay after deny err = %v", err)
	}
	_ = secret
}
