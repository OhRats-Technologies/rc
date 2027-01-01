import Rc.FFI
import Rc.Core
import Rc.Json
import Rc.GrantWire
import Rc.Enrollment
import Rc.NodePty
import Rc.NonceStore
import Rc.Upgrade

/-!
# Rc.NodeUpgrade: Server-requested Node self-upgrade (`node.upgrade` frame)

The hosted server (device page “Update”, step-up gated) signs a short-lived
payload with its pinned Ed25519 key; the Node verifies pin + expiry + nonce
claim before touching its own binary. The upgrade itself reuses
`Rc.Upgrade` (GitHub latest release, SHA256SUMS verification, self-check,
atomic replace). On successful replacement the Node replies, flushes, and
exits nonzero so launchd (`SuccessfulExit=false`) / systemd
(`Restart=on-failure`) restart it on the new binary.
-/
namespace Rc.NodeUpgrade

def upgradePayload (deviceId nonce : String) (expiresAtMs : Nat) : ByteArray :=
  encodeTagged "rc-node-upgrade-v1"
    [deviceId.toUTF8, nonce.toUTF8, encodeNat expiresAtMs]

def handleUpgrade (e : Enrollment.Entry) (nonceRef : IO.Ref NonceStore.Registry)
    (tx : NodePty.TxQueue) (j : Json.Value) : IO Unit := do
  let reqId := (Json.getStr j "reqId").getD ""
  let nonce := (Json.getStr j "nonce").getD ""
  let expiresAt := (Json.getNat j "expiresAt").getD 0
  let now : WallMs := ⟨← FFI.nowMs⟩
  match ← NodePty.effectiveServerPin e j,
        (Json.getStr j "serverSig").bind GrantWire.hexDecode with
  | some pk, some sig =>
      let sigOk := pk.size == 32 && !nonce.isEmpty && now.ms < expiresAt &&
        FFI.ed25519Verify pk (upgradePayload e.deviceId nonce expiresAt) sig
      if sigOk && (← NonceStore.claimIO nonceRef now.ms (expiresAt - now.ms) "node-upgrade" nonce) then
        match ← Upgrade.upgradeToLatest with
        | .error er =>
            NodePty.replyErr tx "node.upgradeResult" reqId er
        | .ok ver =>
            let replaced := ver != Upgrade.currentVersion
            NodePty.replyResult tx "node.upgradeResult" reqId (.obj [
              ("ok", .bool true), ("version", .str ver), ("replaced", .bool replaced)])
            if replaced then do
              IO.eprintln s!"rc-node [{e.deviceId}]: upgraded to v{ver}; exiting for service restart on new binary"
              IO.sleep 300
              IO.Process.exit 1
      else NodePty.replyErr tx "node.upgradeResult" reqId "server_signature_invalid"
  | _, _ => NodePty.replyErr tx "node.upgradeResult" reqId "server_signature_invalid"

end Rc.NodeUpgrade
