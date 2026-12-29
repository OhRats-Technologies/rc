package auth

import (
	"context"
	"database/sql"
	"errors"
	"time"
)

const (
	// DefaultSessionLifetime is used when no lifetime is requested.
	DefaultSessionLifetime = 30 * 24 * time.Hour
	MaxSessionLifetime     = 30 * 24 * time.Hour
	StepUpSessionLifetime  = 5 * time.Minute

	sessionKindRegular = "session"
	sessionKindStepUp  = "stepup"
)

// IssueSession creates a browser session and returns the plaintext token with
// its expiry. Only the SHA-256 hash of the token is stored.
func (s *Store) IssueSession(userID string, lifetime string) (string, time.Time, error) {
	duration, err := sessionLifetime(lifetime)
	if err != nil {
		return "", time.Time{}, err
	}
	return s.issueSessionWithKind(userID, sessionKindRegular, duration)
}

// IssueStepUpSession creates a short-lived single-use passkey step-up token
// that cannot be used as a regular browser session.
func (s *Store) IssueStepUpSession(userID string) (string, time.Time, error) {
	return s.issueSessionWithKind(userID, sessionKindStepUp, StepUpSessionLifetime)
}

func (s *Store) issueSessionWithKind(userID, kind string, duration time.Duration) (string, time.Time, error) {
	if userID == "" {
		return "", time.Time{}, ErrUserNotFound
	}
	token, err := randomToken(SessionTokenBytes)
	if err != nil {
		return "", time.Time{}, err
	}
	hash, err := tokenHash(token)
	if err != nil {
		return "", time.Time{}, err
	}
	expiresAt := time.Now().Add(duration).UTC()
	_, err = s.db.ExecContext(
		context.Background(),
		`INSERT INTO sessions (token_hash, user_id, kind, expires_ms) VALUES (?, ?, ?, ?);`,
		hash,
		userID,
		kind,
		msFromTime(expiresAt),
	)
	if err != nil {
		if isConstraint(err, sqliteConstraintForeignKey) {
			return "", time.Time{}, ErrUserNotFound
		}
		return "", time.Time{}, err
	}
	return token, expiresAt, nil
}

// LookupSession resolves a regular browser session token to its account.
// Step-up tokens are rejected here and expired sessions are removed.
func (s *Store) LookupSession(token string) (*Session, error) {
	hash, err := tokenHash(token)
	if err != nil {
		return nil, err
	}
	var userID string
	var expiresMs int64
	err = s.db.QueryRowContext(
		context.Background(),
		`SELECT user_id, expires_ms FROM sessions WHERE token_hash = ? AND kind = ?;`,
		hash,
		sessionKindRegular,
	).Scan(&userID, &expiresMs)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, ErrSessionNotFound
	}
	if err != nil {
		return nil, err
	}
	expiresAt := timeFromMs(expiresMs)
	if !expiresAt.After(time.Now()) {
		_, _ = s.db.ExecContext(
			context.Background(),
			`DELETE FROM sessions WHERE token_hash = ?;`,
			hash,
		)
		return nil, ErrSessionExpired
	}
	return &Session{UserID: userID, ExpiresAt: expiresAt}, nil
}

// HasStepUpSession reports whether token is a live step-up token for userID.
func (s *Store) HasStepUpSession(token, userID string) bool {
	if userID == "" {
		return false
	}
	hash, err := tokenHash(token)
	if err != nil {
		return false
	}
	var expiresMs int64
	err = s.db.QueryRowContext(
		context.Background(),
		`SELECT expires_ms FROM sessions WHERE token_hash = ? AND user_id = ? AND kind = ?;`,
		hash,
		userID,
		sessionKindStepUp,
	).Scan(&expiresMs)
	if err != nil {
		return false
	}
	if expiresMs <= nowMs() {
		_, _ = s.db.ExecContext(context.Background(), `DELETE FROM sessions WHERE token_hash = ?;`, hash)
		return false
	}
	return true
}

// ConsumeStepUpSession atomically verifies and deletes a single-use step-up
// token bound to userID. Regular sessions are never accepted.
func (s *Store) ConsumeStepUpSession(token, userID string) error {
	if userID == "" {
		return ErrSessionNotFound
	}
	hash, err := tokenHash(token)
	if err != nil {
		return err
	}
	var owner string
	err = s.db.QueryRowContext(
		context.Background(),
		`DELETE FROM sessions WHERE token_hash = ? AND user_id = ? AND kind = ? AND expires_ms > ? RETURNING user_id;`,
		hash,
		userID,
		sessionKindStepUp,
		nowMs(),
	).Scan(&owner)
	if errors.Is(err, sql.ErrNoRows) {
		return ErrSessionNotFound
	}
	return err
}

// RevokeSession deletes a session. Revoking an unknown or malformed token is
// not an error, so logout stays idempotent.
func (s *Store) RevokeSession(token string) error {
	hash, err := tokenHash(token)
	if err != nil {
		return nil
	}
	_, err = s.db.ExecContext(
		context.Background(),
		`DELETE FROM sessions WHERE token_hash = ?;`,
		hash,
	)
	return err
}

// PruneExpired removes expired ceremonies, sessions, OAuth consent requests,
// OAuth codes, and OAuth token families.
func (s *Store) PruneExpired(now time.Time) (int, error) {
	ctx := context.Background()
	cutoff := msFromTime(now)
	removed := 0
	for _, statement := range []string{
		`DELETE FROM ceremonies WHERE expires_ms <= ?;`,
		`DELETE FROM sessions WHERE expires_ms <= ?;`,
		`DELETE FROM oauth_codes WHERE expires_ms <= ?;`,
		`DELETE FROM oauth_requests WHERE expires_ms <= ?;`,
		`DELETE FROM oauth_tokens WHERE refresh_expires_ms <= ?;`,
		`DELETE FROM request_nonces WHERE expires_ms <= ?;`,
		`DELETE FROM workspace_invites WHERE expires_ms <= ?;`,
		`DELETE FROM qr_requests WHERE expires_ms <= ?;`,
	} {
		result, err := s.db.ExecContext(ctx, statement, cutoff)
		if err != nil {
			return removed, err
		}
		affected, err := result.RowsAffected()
		if err != nil {
			return removed, err
		}
		removed += int(affected)
	}
	return removed, nil
}

func sessionLifetime(value string) (time.Duration, error) {
	switch value {
	case "":
		return DefaultSessionLifetime, nil
	case "30d":
		return 30 * 24 * time.Hour, nil
	case "7d":
		return 7 * 24 * time.Hour, nil
	case "1d":
		return 24 * time.Hour, nil
	case "1h":
		return time.Hour, nil
	}
	duration, err := time.ParseDuration(value)
	if err != nil || duration <= 0 || duration > MaxSessionLifetime {
		return 0, ErrInvalidLifetime
	}
	return duration, nil
}
