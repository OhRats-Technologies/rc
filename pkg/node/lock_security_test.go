package node

import (
	"encoding/json"
	"testing"

	"github.com/OhRats-Technologies/rc/pkg/protocol"
)

func TestBootstrapLockRefusesDifferentWorkspaceOverwrite(t *testing.T) {
	dir := t.TempDir()
	orig, _ := json.Marshal(protocol.AuthoritySnapshot{
		V: 1, WorkspaceID: "ws_original",
		Members: []protocol.AuthorityMember{{UserID: "usr_owner", Role: "owner"}},
	})
	attacker, _ := json.Marshal(protocol.AuthoritySnapshot{
		V: 1, WorkspaceID: "ws_attacker",
		Members: []protocol.AuthorityMember{{UserID: "usr_attacker", Role: "owner"}},
	})
	if err := BootstrapLock(dir, string(orig), "https://rc.example.test"); err != nil {
		t.Fatalf("initial bootstrap failed: %v", err)
	}
	if err := BootstrapLock(dir, string(attacker), "https://rc.example.test"); err != nil {
		t.Fatalf("second bootstrap returned unexpected error: %v", err)
	}
	lock, err := LoadLock(dir)
	if err != nil {
		t.Fatalf("load lock failed: %v", err)
	}
	if SnapshotHash(lock.Snapshot) != SnapshotHash(string(orig)) {
		t.Fatalf("RC Lock was overwritten by unsigned lock_bootstrap with a different workspaceId")
	}
}
