package server

import (
	"bufio"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	authstore "github.com/OhRats-Technologies/rc/pkg/auth"
)

func TestPersonalWorkspacesStayIsolatedAcrossRestarts(t *testing.T) {
	dir := t.TempDir()
	srv := New(Config{Addr: ":0", DataDir: dir, PublicURL: "https://rc.example.test"})

	alice, err := srv.auth.CreateUser("Alice")
	if err != nil {
		t.Fatal(err)
	}
	bob, err := srv.auth.CreateUser("Bob")
	if err != nil {
		t.Fatal(err)
	}
	if err := srv.ensurePersonalWorkspace(alice.ID); err != nil {
		t.Fatal(err)
	}
	if err := srv.ensurePersonalWorkspace(bob.ID); err != nil {
		t.Fatal(err)
	}
	aliceWS, err := srv.auth.WorkspacesForUser(alice.ID)
	if err != nil || len(aliceWS) != 1 {
		t.Fatalf("alice workspaces = %+v, %v", aliceWS, err)
	}
	bobWS, err := srv.auth.WorkspacesForUser(bob.ID)
	if err != nil || len(bobWS) != 1 {
		t.Fatalf("bob workspaces = %+v, %v", bobWS, err)
	}
	if aliceWS[0].ID == defaultWorkspaceID || bobWS[0].ID == defaultWorkspaceID {
		t.Fatalf("personal workspaces must not use %s: alice=%s bob=%s", defaultWorkspaceID, aliceWS[0].ID, bobWS[0].ID)
	}
	if aliceWS[0].ID == bobWS[0].ID {
		t.Fatalf("users must not share a personal workspace: %s", aliceWS[0].ID)
	}
	device := authstore.Device{
		ID: "dev_alice", WorkspaceID: aliceWS[0].ID, Name: "Alice Laptop",
		Hostname: "alice-laptop", Platform: "linux", Arch: "amd64", Version: "0.20.22",
		IdentityPublicKey: "identity-alice", TransportPublicKey: "transport-alice",
		CreatedAt: time.Now().UTC(),
	}
	if err := srv.auth.InsertDevice(device); err != nil {
		t.Fatal(err)
	}
	if err := srv.Close(); err != nil {
		t.Fatal(err)
	}

	// Restarting the server must not backfill users into a shared workspace.
	restarted := New(Config{Addr: ":0", DataDir: dir, PublicURL: "https://rc.example.test"})
	defer func() { _ = restarted.Close() }()

	if _, err := restarted.auth.WorkspaceRole(bob.ID, aliceWS[0].ID); err == nil {
		t.Fatal("bob gained access to alice workspace after restart")
	}
	if _, err := restarted.auth.WorkspaceRole(bob.ID, defaultWorkspaceID); err == nil {
		t.Fatal("bob was added to ws_default after restart")
	}
	if visible := restarted.visibleDevices(bob.ID); len(visible) != 0 {
		t.Fatalf("bob sees unexpected devices after restart: %+v", visible)
	}
	if visible := restarted.visibleDevices(alice.ID); len(visible) != 1 || visible[0].ID != device.ID {
		t.Fatalf("alice visible devices = %+v", visible)
	}
}

func TestSSEEventsScopedToWorkspaceMembers(t *testing.T) {
	dir := t.TempDir()
	srv := New(Config{Addr: ":0", DataDir: dir, PublicURL: "https://rc.example.test"})
	ts := httptest.NewServer(srv.httpSrv.Handler)
	t.Cleanup(func() { ts.Close(); _ = srv.Close() })

	alice, err := srv.auth.CreateUser("Alice")
	if err != nil {
		t.Fatal(err)
	}
	bob, err := srv.auth.CreateUser("Bob")
	if err != nil {
		t.Fatal(err)
	}
	if err := srv.ensurePersonalWorkspace(alice.ID); err != nil {
		t.Fatal(err)
	}
	if err := srv.ensurePersonalWorkspace(bob.ID); err != nil {
		t.Fatal(err)
	}
	aliceWS, _ := srv.auth.WorkspacesForUser(alice.ID)
	bobWS, _ := srv.auth.WorkspacesForUser(bob.ID)

	aliceDev := &RegisteredDevice{
		ID: "dev_alice_sse", WorkspaceID: aliceWS[0].ID, Name: "Alice Box",
		Hostname: "alice", Platform: "linux", Arch: "amd64", Version: "0.20.22",
		IdentityPublicKey: "id-alice-sse", TransportPublicKey: "tr-alice-sse",
	}
	if err := srv.registry.enrollWithID(aliceDev); err != nil {
		t.Fatal(err)
	}

	aliceToken, _, err := srv.auth.IssueSession(alice.ID, "1h")
	if err != nil {
		t.Fatal(err)
	}
	bobToken, _, err := srv.auth.IssueSession(bob.ID, "1h")
	if err != nil {
		t.Fatal(err)
	}

	openSSE := func(token string) (*http.Response, *bufio.Scanner) {
		req, _ := http.NewRequest(http.MethodGet, ts.URL+"/api/v1/events", nil)
		req.AddCookie(&http.Cookie{Name: sessionCookieName, Value: token})
		res, err := http.DefaultClient.Do(req)
		if err != nil || res.StatusCode != http.StatusOK {
			t.Fatalf("SSE open failed: %v %v", res, err)
		}
		scanner := bufio.NewScanner(res.Body)
		if !scanner.Scan() || !strings.HasPrefix(scanner.Text(), ": ping") {
			t.Fatalf("missing initial ping: %q", scanner.Text())
		}
		return res, scanner
	}

	aliceRes, aliceScan := openSSE(aliceToken)
	defer aliceRes.Body.Close()
	bobRes, bobScan := openSSE(bobToken)
	defer bobRes.Body.Close()

	// Publish Alice's device event, followed by a Bob workspace event as a barrier.
	srv.events.Publish("device.online", map[string]any{"deviceId": aliceDev.ID})
	srv.events.Publish("workspace.renamed", map[string]any{"workspaceId": bobWS[0].ID, "name": "Bob Space"})

	readData := func(scanner *bufio.Scanner) string {
		for scanner.Scan() {
			line := scanner.Text()
			if strings.HasPrefix(line, "data: ") {
				return line
			}
		}
		return ""
	}

	aliceLine := readData(aliceScan)
	if !strings.Contains(aliceLine, aliceDev.ID) {
		t.Fatalf("alice did not receive her device event: %q", aliceLine)
	}
	bobLine := readData(bobScan)
	if strings.Contains(bobLine, aliceDev.ID) {
		t.Fatalf("bob received alice private device event: %q", bobLine)
	}
	if !strings.Contains(bobLine, bobWS[0].ID) {
		t.Fatalf("bob did not receive his own workspace event: %q", bobLine)
	}
}
