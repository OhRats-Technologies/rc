package cli

import (
	"testing"
)

func TestSplitEnrollTokenWithQRFlag(t *testing.T) {
	token, rest := splitEnrollToken([]string{"--qr", "--url", "https://example.test", "--name", "box"})
	if token != "" {
		t.Fatalf("expected empty token with --qr, got %q", token)
	}
	if len(rest) != 5 || rest[0] != "--qr" {
		t.Fatalf("unexpected remaining args: %v", rest)
	}
	token, rest = splitEnrollToken([]string{"-dash-prefixed-token", "--url", "https://example.test"})
	if token != "-dash-prefixed-token" || len(rest) != 2 {
		t.Fatalf("dash-prefixed token split failed: token=%q rest=%v", token, rest)
	}
}
