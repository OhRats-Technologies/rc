package auth

import (
	"errors"
	"testing"
	"time"
)

func TestStepUpAndSessionDomainSeparation(t *testing.T) {
	store := openStore(t)
	alice, err := store.CreateUser("Alice")
	if err != nil {
		t.Fatal(err)
	}
	bob, err := store.CreateUser("Bob")
	if err != nil {
		t.Fatal(err)
	}

	sessToken, _, err := store.IssueSession(alice.ID, "1h")
	if err != nil {
		t.Fatal(err)
	}
	stepToken, _, err := store.IssueStepUpSession(alice.ID)
	if err != nil {
		t.Fatal(err)
	}

	if err := store.ConsumeStepUpSession(sessToken, alice.ID); !errors.Is(err, ErrSessionNotFound) {
		t.Fatalf("regular session accepted as step-up: %v", err)
	}
	if store.HasStepUpSession(sessToken, alice.ID) {
		t.Fatal("regular session reported as step-up")
	}
	if _, err := store.LookupSession(stepToken); !errors.Is(err, ErrSessionNotFound) {
		t.Fatalf("step-up token accepted as regular session: %v", err)
	}
	if store.HasStepUpSession(stepToken, bob.ID) {
		t.Fatal("alice step-up reported true for bob")
	}
	if err := store.ConsumeStepUpSession(stepToken, bob.ID); !errors.Is(err, ErrSessionNotFound) {
		t.Fatalf("bob consumed alice step-up: %v", err)
	}
	if err := store.ConsumeStepUpSession(stepToken, alice.ID); err != nil {
		t.Fatalf("alice could not consume own step-up: %v", err)
	}
	if err := store.ConsumeStepUpSession(stepToken, alice.ID); !errors.Is(err, ErrSessionNotFound) {
		t.Fatalf("step-up token was reusable: %v", err)
	}
}

func TestSessionLifetimeEnforcesMaximum(t *testing.T) {
	store := openStore(t)
	user, err := store.CreateUser("Alice")
	if err != nil {
		t.Fatal(err)
	}
	if _, _, err := store.IssueSession(user.ID, "876000h"); !errors.Is(err, ErrInvalidLifetime) {
		t.Fatalf("unbounded session lifetime allowed: %v", err)
	}
	if _, _, err := store.IssueSession(user.ID, "721h"); !errors.Is(err, ErrInvalidLifetime) {
		t.Fatalf("over-30d session lifetime allowed: %v", err)
	}
}

func TestDeleteAccountPreservesMultiOwnerWorkspace(t *testing.T) {
	store := openStore(t)
	alice, err := store.CreateUser("Alice")
	if err != nil {
		t.Fatal(err)
	}
	bob, err := store.CreateUser("Bob")
	if err != nil {
		t.Fatal(err)
	}
	shared, err := store.CreateWorkspace("Shared Owners", alice.ID)
	if err != nil {
		t.Fatal(err)
	}
	if err := store.SetWorkspaceMembership(shared.ID, bob.ID, "owner"); err != nil {
		t.Fatal(err)
	}
	dev := Device{
		ID: "dev_shared_owner", WorkspaceID: shared.ID, Name: "Shared Box",
		Hostname: "shared", Platform: "linux", Arch: "amd64", Version: "0.20.23",
		IdentityPublicKey: "id-shared-owner", TransportPublicKey: "tr-shared-owner",
		CreatedAt: time.Now().UTC(),
	}
	if err := store.InsertDevice(dev); err != nil {
		t.Fatal(err)
	}

	revoked, err := store.DeleteAccount(alice.ID)
	if err != nil {
		t.Fatal(err)
	}
	if len(revoked) != 0 {
		t.Fatalf("multi-owner workspace devices were revoked: %v", revoked)
	}
	if _, err := store.WorkspaceByID(shared.ID); err != nil {
		t.Fatalf("multi-owner workspace was deleted: %v", err)
	}
	if role, err := store.WorkspaceRole(bob.ID, shared.ID); err != nil || role != "owner" {
		t.Fatalf("surviving owner role = %q, %v", role, err)
	}
	if isRevoked, err := store.DeviceRevoked(dev.ID); err != nil || isRevoked {
		t.Fatalf("shared device revoked = %v, %v", isRevoked, err)
	}
}
