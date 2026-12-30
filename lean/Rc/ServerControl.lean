import Rc.Core
import Rc.Http
import Rc.Json
import Rc.Auth
import Rc.AuthControl
import Rc.Domain
import Rc.GrantWire
import Rc.Permit
import Rc.LockChain
import Rc.ServerTypes
import Rc.ServerWeb
import Rc.RealFFI
import Rc.LockWire
import Rc.NodeLockStore
import Rc.FFI

/-!
# Rc.ServerControl: Browser/CLI control-grant prepare/open and ticket parsing

The browser signs `Permit.controlChallenge grant` with its passkey-authorized
Ed25519 control key. `/control/open` verifies signature + RC Lock membership and
mints a self-describing ticket (grant JSON hex + signature hex) that the terminal
WS upgrade re-verifies before sending `term.grant` to the Node.
-/
namespace Rc.ServerControl

def errJson := ServerWeb.errJson

def headSnapOf (st : ServerTypes.FullState) (wsId : String) : Option Lock.Snapshot :=
  match ServerTypes.findChain st wsId with
  | none => none
  | some c => match LockChain.chainHead c with
    | .locked vs _ _ _ => some vs.val
    | _ => none

def handleControlGrantPrepare (st : ServerTypes.FullState) (authPol : Auth.AuthPolicy) (now : WallMs)
    (req : Http.Request) (tok : String)
    (ev : AuthControl.StepUpSession st.auth now tok) : Http.Response :=
  let j := (Json.parse req.body).getD (.obj [])
  let deviceId := (Json.getStr j "deviceId").getD ""
  let keyId := (Json.getStr j "keyId").getD ""
  let uid := ev.toHuman.sess.userId
  match Domain.findDevice st.domain deviceId, AuthControl.findActiveControlKey st.auth now uid keyId with
  | some dev, some ck =>
      match headSnapOf st dev.workspaceId with
      | some snap =>
          let grant : Permit.ControlGrant :=
            ⟨1, keyId, uid, keyId, ck.pubkey, Cap.mcpTerminal, now, some ⟨now.ms + authPol.stepUpTtl.ms⟩⟩
          let capOk := (Permit.memberCap snap uid).any fun mc => Cap.leB Cap.mcpTerminal (Cap.meet mc grant.cap)
          if decide (deviceId ∈ snap.devices) && Permit.memberHasControlKey snap uid ck.pubkey && capOk then
            Http.jsonResponse 200 (Json.stringify (.obj [
              ("grant", GrantWire.encControlGrant grant),
              ("signaturePayload", .str (hexEncode (Permit.controlChallenge grant))),
              ("expiresAt", .num ((now.ms + authPol.stepUpTtl.ms : Nat) : Int))]))
          else errJson 403 "control_grant_not_authorized"
      | none => errJson 403 "lock_not_available"
  | _, _ => errJson 403 "control_grant_not_authorized"

def handleControlOpen (st : ServerTypes.FullState) (now : WallMs) (clk : Permit.ClockPolicy)
    (req : Http.Request) (tok : String)
    (ev : AuthControl.StepUpSession st.auth now tok) : Http.Response :=
  let j := (Json.parse req.body).getD (.obj [])
  let deviceId := (Json.getStr j "deviceId").getD ""
  let keyId := (Json.getStr j "keyId").getD ""
  let uid := ev.toHuman.sess.userId
  match Domain.findDevice st.domain deviceId,
        (Json.lookup j "grant").bind GrantWire.decControlGrant,
        (Json.getStr j "signature").bind ServerWeb.hexDecode with
  | some dev, some grant, some sig =>
      match headSnapOf st dev.workspaceId with
      | some snap =>
          if decide (grant.userId = uid) && decide (grant.clientId = keyId) &&
             decide (deviceId ∈ snap.devices) && Permit.memberHasControlKey snap uid grant.signingPubkey &&
             Permit.verifyControl clk now snap grant sig Cap.mcpTerminal then
            let ticket := hexEncode (Json.stringify (GrantWire.encControlGrant grant)).toUTF8 ++
              "." ++ hexEncode sig
            Http.jsonResponse 200 (Json.stringify (.obj [
              ("ticket", .str ticket), ("sessionId", .str grant.clientId)]))
          else errJson 403 "control_grant_invalid"
      | none => errJson 403 "lock_not_available"
  | _, _, _ => errJson 400 "invalid_control_open"

def parseControlTicket (ticket : String) (st : ServerTypes.FullState) (now : WallMs) (clk : Permit.ClockPolicy)
    (uid deviceId : String) : Option (Permit.ControlGrant × ByteArray) := do
  match ticket.splitOn "." with
  | [gHex, sHex] =>
      let grantJson ← (ServerWeb.hexDecode gHex).bind String.fromUTF8?
      let grant ← (Json.parse grantJson).bind GrantWire.decControlGrant
      let sig ← ServerWeb.hexDecode sHex
      let dev ← Domain.findDevice st.domain deviceId
      let snap ← headSnapOf st dev.workspaceId
      if decide (grant.userId = uid) && decide (deviceId ∈ snap.devices) &&
         Permit.verifyControl clk now snap grant sig Cap.mcpTerminal then
        some (grant, sig)
      else none
  | _ => none

def lockSyncFrame (st : ServerTypes.FullState) (seed : ByteArray) (wsId : String) : Option String := do
  let chain ← ServerTypes.findChain st wsId
  let head ← match LockChain.chainHead chain with
    | .locked vs _ _ _ => some vs
    | _ => none
  let gen := (LockChain.headGenOf (LockChain.chainHead chain)).getD 0
  let sig ← FFI.ed25519Sign seed (NodeLockStore.syncPayload chain.origin chain.rpId head.val gen)
  pure (Json.stringify (.obj [
    ("type", .str "lock.sync"), ("workspaceId", .str wsId),
    ("origin", .str chain.origin), ("rpId", .str chain.rpId),
    ("initial", LockWire.encSnapshot chain.initial),
    ("transitions", .arr (chain.transitions.map LockWire.encTransition)),
    ("sig", .str (hexEncode sig)),
    ("serverPubkey", .str (hexEncode (FFI.ed25519Pub seed)))]))


end Rc.ServerControl
