package auth

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"database/sql"
	"errors"
	"math/big"
	"time"
)

const (
	// QRKindLogin identifies a phone-approved browser login request.
	QRKindLogin = "login"
	// QRKindEnroll identifies a phone-approved Node enrollment request.
	QRKindEnroll = "enroll"

	QRStatePending  = "pending"
	QRStateApproved = "approved"
	QRStateDenied   = "denied"

	// DefaultQRRequestLifetime is the TTL for a QR login or enrollment pairing.
	DefaultQRRequestLifetime = 5 * time.Minute
)

var (
	ErrQRRequestNotFound = errors.New("QR request not found")
	ErrQRRequestExpired  = errors.New("QR request expired")
	ErrQRRequestInvalid  = errors.New("invalid QR request")
)

// QRRequest represents a single-use pairing request approved on a logged-in phone.
// PollHash is never exposed outside the store.
type QRRequest struct {
	ID               string
	Kind             string
	VerificationCode string
	State            string
	Payload          string
	UserID           string
	Result           string
	ExpiresAt        time.Time
	CreatedAt        time.Time
}

const qrCodeAlphabet = "23456789ABCDEFGHJKMNPQRSTUVWXYZ"

func generateQRCode() (string, error) {
	out := make([]byte, 7)
	out[3] = '-'
	max := big.NewInt(int64(len(qrCodeAlphabet)))
	for i := 0; i < 7; i++ {
		if i == 3 {
			continue
		}
		n, err := rand.Int(rand.Reader, max)
		if err != nil {
			return "", err
		}
		out[i] = qrCodeAlphabet[n.Int64()]
	}
	return string(out), nil
}

// CreateQRRequest persists a pending pairing request and returns the secret poll
// handle once. Only the SHA-256 hash of pollSecret is stored.
func (s *Store) CreateQRRequest(kind, payload string, lifetime time.Duration) (*QRRequest, string, error) {
	if (kind != QRKindLogin && kind != QRKindEnroll) || lifetime <= 0 || lifetime > 15*time.Minute {
		return nil, "", ErrQRRequestInvalid
	}
	if payload == "" {
		payload = "{}"
	}
	id, err := randomToken(16)
	if err != nil {
		return nil, "", err
	}
	pollSecret, err := randomToken(32)
	if err != nil {
		return nil, "", err
	}
	code, err := generateQRCode()
	if err != nil {
		return nil, "", err
	}
	hash := sha256.Sum256([]byte(pollSecret))
	now := time.Now().UTC()
	expires := now.Add(lifetime)
	if _, err := s.db.ExecContext(context.Background(),
		`INSERT INTO qr_requests
		 (id, kind, poll_hash, verification_code, state, payload, user_id, result, expires_ms, created_ms)
		 VALUES (?, ?, ?, ?, ?, ?, NULL, '{}', ?, ?);`,
		id, kind, hash[:], code, QRStatePending, payload, msFromTime(expires), msFromTime(now)); err != nil {
		return nil, "", err
	}
	return &QRRequest{
		ID: id, Kind: kind, VerificationCode: code, State: QRStatePending,
		Payload: payload, Result: "{}", ExpiresAt: expires, CreatedAt: now,
	}, pollSecret, nil
}

// LookupQRRequest returns a non-expired pairing request for display on the phone.
func (s *Store) LookupQRRequest(id, kind string) (*QRRequest, error) {
	if id == "" || (kind != QRKindLogin && kind != QRKindEnroll) {
		return nil, ErrQRRequestNotFound
	}
	var req QRRequest
	var userID sql.NullString
	var expiresMs, createdMs int64
	err := s.db.QueryRowContext(context.Background(),
		`SELECT id, kind, verification_code, state, payload, user_id, result, expires_ms, created_ms
		 FROM qr_requests WHERE id = ? AND kind = ?;`, id, kind).
		Scan(&req.ID, &req.Kind, &req.VerificationCode, &req.State, &req.Payload,
			&userID, &req.Result, &expiresMs, &createdMs)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, ErrQRRequestNotFound
	}
	if err != nil {
		return nil, err
	}
	req.UserID = userID.String
	req.ExpiresAt = timeFromMs(expiresMs)
	req.CreatedAt = timeFromMs(createdMs)
	if !req.ExpiresAt.After(time.Now()) {
		_, _ = s.db.ExecContext(context.Background(), `DELETE FROM qr_requests WHERE id = ?;`, id)
		return nil, ErrQRRequestExpired
	}
	return &req, nil
}

// ApproveQRRequest atomically transitions a pending request to approved.
func (s *Store) ApproveQRRequest(id, kind, userID, result string) error {
	if id == "" || userID == "" || (kind != QRKindLogin && kind != QRKindEnroll) {
		return ErrQRRequestInvalid
	}
	if result == "" {
		result = "{}"
	}
	res, err := s.db.ExecContext(context.Background(),
		`UPDATE qr_requests SET state = ?, user_id = ?, result = ?
		 WHERE id = ? AND kind = ? AND state = ? AND expires_ms > ?;`,
		QRStateApproved, userID, result, id, kind, QRStatePending, nowMs())
	if err != nil {
		return err
	}
	affected, err := res.RowsAffected()
	if err != nil {
		return err
	}
	if affected != 1 {
		return ErrQRRequestNotFound
	}
	return nil
}

// DenyQRRequest atomically transitions a pending request to denied.
func (s *Store) DenyQRRequest(id, kind string) error {
	if id == "" || (kind != QRKindLogin && kind != QRKindEnroll) {
		return ErrQRRequestInvalid
	}
	res, err := s.db.ExecContext(context.Background(),
		`UPDATE qr_requests SET state = ?
		 WHERE id = ? AND kind = ? AND state = ? AND expires_ms > ?;`,
		QRStateDenied, id, kind, QRStatePending, nowMs())
	if err != nil {
		return err
	}
	affected, err := res.RowsAffected()
	if err != nil {
		return err
	}
	if affected != 1 {
		return ErrQRRequestNotFound
	}
	return nil
}

// DeleteQRRequest removes a pairing request regardless of state (used to roll
// back an approved enrollment if device persistence fails).
func (s *Store) DeleteQRRequest(id string) error {
	if id == "" {
		return nil
	}
	_, err := s.db.ExecContext(context.Background(), `DELETE FROM qr_requests WHERE id = ?;`, id)
	return err
}

// PollQRRequest checks the status of a pairing request for its initiator.
// Approved and denied rows are atomically deleted on delivery so each decision
// can be claimed at most once.
func (s *Store) PollQRRequest(id, kind, pollSecret string) (string, string, string, error) {
	if id == "" || pollSecret == "" || (kind != QRKindLogin && kind != QRKindEnroll) {
		return "", "", "", ErrQRRequestNotFound
	}
	provided := sha256.Sum256([]byte(pollSecret))
	var storedHash []byte
	var state, result string
	var userID sql.NullString
	var expiresMs int64
	err := s.db.QueryRowContext(context.Background(),
		`SELECT poll_hash, state, user_id, result, expires_ms
		 FROM qr_requests WHERE id = ? AND kind = ?;`, id, kind).
		Scan(&storedHash, &state, &userID, &result, &expiresMs)
	if errors.Is(err, sql.ErrNoRows) {
		return "", "", "", ErrQRRequestNotFound
	}
	if err != nil {
		return "", "", "", err
	}
	if len(storedHash) != len(provided) || subtle.ConstantTimeCompare(storedHash, provided[:]) != 1 {
		return "", "", "", ErrQRRequestNotFound
	}
	if expiresMs <= nowMs() {
		_, _ = s.db.ExecContext(context.Background(), `DELETE FROM qr_requests WHERE id = ?;`, id)
		return "", "", "", ErrQRRequestExpired
	}
	if state == QRStatePending {
		return QRStatePending, "", "", nil
	}
	var claimedUser sql.NullString
	var claimedState, claimedResult string
	err = s.db.QueryRowContext(context.Background(),
		`DELETE FROM qr_requests WHERE id = ? AND kind = ? AND poll_hash = ? AND state = ?
		 RETURNING state, user_id, result;`,
		id, kind, provided[:], state).Scan(&claimedState, &claimedUser, &claimedResult)
	if errors.Is(err, sql.ErrNoRows) {
		return "", "", "", ErrQRRequestNotFound
	}
	if err != nil {
		return "", "", "", err
	}
	return claimedState, claimedUser.String, claimedResult, nil
}
