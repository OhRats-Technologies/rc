import Rc.FFI
import Rc.RealFFI
import Rc.Core
import Rc.Json
import Rc.WebAuthn
import Rc.WsRelay
import Rc.Enrollment
import Rc.GrantWire
import Rc.Lock
import Rc.LockChain
import Rc.Permit
import Rc.LiveMcp
import Rc.LiveImage
import Rc.NodePty
import Rc.NodeLockStore
import Rc.NonceStore

/-!
# Rc.NodeFrames: Verified Node frame handling (lock sync, grants, tools, PTY)

Every frame is verified against the Node-local RC Lock before any effect:
`Permit.verifyMcp` for tool frames, `Permit.verifyControl` for terminal grants,
pinned-server signature for lock sync. Unverified frames are dropped.
-/
namespace Rc.NodeFrames

abbrev LockRef := NodePty.LockRef
abbrev ActivePty := NodePty.ActivePty
abbrev PtyGrantRef := NodePty.PtyGrantRef

def closePty (p : ActivePty) : IO Unit := NodePty.closePty p

def mkProcEnv : IO LiveMcp.ProcEnv := do
  let dir ← Enrollment.configDir
  let stateDir := dir ++ "/state"
  Enrollment.ensureDir stateDir
  let rawLim := match ← IO.getEnv "RC_JOURNAL_LIMIT" with
    | some s =>
        let ds := s.toList.filter (fun c => '0' ≤ c && c ≤ '9')
        if ds.isEmpty then 262144 else ds.foldl (fun acc c => acc * 10 + (c.toNat - '0'.toNat)) 0
    | none => 262144
  let lim := max 1 rawLim
  pure { stateDir := stateDir, journalLimit := lim, hLim := by show 0 < max 1 rawLim; omega,
         readChunk := 65536, regRef := ← IO.mkRef Replay.Registry.empty,
         procsRef := ← IO.mkRef [] }

abbrev NodeCtx := Enrollment.Entry × LiveMcp.ProcEnv × LockRef ×
  IO.Ref (Option ActivePty) × PtyGrantRef × Permit.ClockPolicy × IO.Ref NonceStore.Registry

def sendMasked (h : UInt32) (op : WsRelay.WsOpcode) (payload : ByteArray) : IO Bool := do
  let mask ← FFI.freshBytes 4
  RealFFI.tlsWrite h (WsRelay.encodeClientFrame op payload mask)

def sendJson (h : UInt32) (v : Json.Value) : IO Unit := do
  let _ ← sendMasked h .text (Json.stringify v).toUTF8
  pure ()

def replyErr (h : UInt32) (typ reqId err : String) : IO Unit :=
  sendJson h (.obj [("type", .str typ), ("reqId", .str reqId), ("error", .str err)])

def replyResult (h : UInt32) (typ reqId : String) (result : Json.Value) : IO Unit :=
  sendJson h (.obj [("type", .str typ), ("reqId", .str reqId), ("result", result)])

def decodeChain (j : Json.Value) : Option (LockChain.WorkspaceChain × ByteArray) := do
  let initial ← (Json.lookup j "initial").bind LockWire.decSnapshot
  let wsId ← Json.getStr j "workspaceId"
  let origin ← Json.getStr j "origin"
  let rpId ← Json.getStr j "rpId"
  let trs ← (Json.getArr j "transitions").bind (fun xs => xs.mapM LockWire.decTransition)
  let sig ← (Json.getStr j "sig").bind GrantWire.hexDecode
  pure (⟨wsId, initial, origin, rpId, trs⟩, sig)

/-- Effective server pin: the durably pinned key, or — only when storage had
none — the frame-carried key from the configured server (TOFU, persisted via
`pinUplinkServerKey`, which never overwrites). `none` = no usable pin. -/
def effectiveServerPin (e : Enrollment.Entry) (j : Json.Value) : IO (Option ByteArray) := do
  if e.serverPubkeyHex.isEmpty then
    match (Json.getStr j "serverPubkey").bind GrantWire.hexDecode with
    | some pk =>
        if pk.size == 32 then do
          let _ ← Enrollment.pinUplinkServerKey e.url e.deviceId (hexEncode pk)
          pure (some pk)
        else pure none
    | none => pure none
  else match GrantWire.hexDecode e.serverPubkeyHex with
    | some pk => pure (if pk.size == 32 then some pk else none)
    | none => pure none

def applyLockSync (e : Enrollment.Entry) (lockRef : LockRef) (j : Json.Value) (pk : ByteArray) : IO Unit := do
  match decodeChain j with
  | none => IO.eprintln s!"rc-node [{e.deviceId}]: malformed lock.sync ignored"
  | some (chain, sig) =>
      let cur ← lockRef.get
      match NodeLockStore.applySync cur chain e.deviceId e.workspaceId pk sig with
      | .error err => IO.eprintln s!"rc-node [{e.deviceId}]: lock.sync rejected: {err}"
      | .ok (vs, o, r, g) =>
          match NodeLockStore.lockPath (← Enrollment.configDir) e.deviceId with
          | none => IO.eprintln s!"rc-node [{e.deviceId}]: unsafe device id, lock not persisted"
          | some path =>
              let ok ← NodeLockStore.saveLock path vs o r g
              if ok then lockRef.set (some (vs, o, r, g))
              else IO.eprintln s!"rc-node [{e.deviceId}]: lock persist failed, sync not adopted"

def handleLockSync (e : Enrollment.Entry) (lockRef : LockRef) (j : Json.Value) : IO Unit := do
  match ← effectiveServerPin e j with
  | some pk => applyLockSync e lockRef j pk
  | none => IO.eprintln s!"rc-node [{e.deviceId}]: lock.sync ignored (no valid pinned server key; re-enroll)"

def frameGrant (j : Json.Value) :
    Option (Permit.McpGrant × ByteArray × ByteArray × String × String × String) := do
  let grant ← (Json.lookup j "grant").bind GrantWire.decMcpGrant
  let ck ← (Json.getStr j "controlKey").bind GrantWire.hexDecode
  let sig ← (Json.getStr j "sig").bind GrantWire.hexDecode
  let uid ← Json.getStr j "ownerUser"
  let cid ← Json.getStr j "clientId"
  let nonce ← Json.getStr j "nonce"
  pure (grant, ck, sig, uid, cid, nonce)

def verifyGrantFrame (e : Enrollment.Entry) (lockRef : LockRef) (nonceRef : IO.Ref NonceStore.Registry)
    (clk : Permit.ClockPolicy) (now : WallMs) (j : Json.Value) (reqCap : Cap) :
    IO (Option (LiveMcp.ProcOwner × String)) := do
  match ← lockRef.get, frameGrant j with
  | some (vs, _, _, _), some (grant, ck, sig, uid, cid, nonce) =>
      if uid == grant.userId && !cid.isEmpty &&
         Permit.verifyMcp clk now vs.val ck grant sig e.deviceId reqCap then
        if ← NonceStore.claimIO nonceRef now.ms clk.maxFutureSkew.ms ("grant:" ++ grant.id) nonce then
          pure (some (⟨uid, cid, grant.id⟩, nonce))
        else pure none
      else pure none
  | _, _ => pure none

def resultTypeOf : String → String
  | "exec.run" => "exec.result"
  | "image.view" => "image.result"
  | _ => "process.result"

def handleToolFrame (e : Enrollment.Entry) (env : LiveMcp.ProcEnv) (lockRef : LockRef)
    (nonceRef : IO.Ref NonceStore.Registry)
    (clk : Permit.ClockPolicy) (h : UInt32) (j : Json.Value) (typ : String) : IO Unit := do
  let reqId := (Json.getStr j "reqId").getD ""
  let now : WallMs := ⟨← FFI.nowMs⟩
  let reqCap := if typ == "process.status" then Cap.mcpObserve else Cap.mcpTerminal
  match ← verifyGrantFrame e lockRef nonceRef clk now j reqCap with
  | none => replyErr h (resultTypeOf typ) reqId "grant_not_recognized"
  | some (owner, nonce) =>
      if typ == "exec.run" then
        let argv := Json.getStrs j "argv"
        let cwd := (Json.getStr j "cwd").getD ""
        let idem := (Json.getStr j "idempotency_key").bind fun s => if s.isEmpty then none else some s
        match ← LiveMcp.runProcessOwned env owner e.deviceId argv cwd idem with
        | .error er => replyErr h "exec.result" reqId er
        | .ok proc =>
            let waitMs := min ((Json.getNat j "waitSeconds").getD 0) 60 * 1000
            if waitMs > 0 then LiveMcp.waitForProc env owner e.deviceId proc.id waitMs else pure ()
            match ← LiveMcp.readStatusOwned env owner e.deviceId proc.id 0 65536 with
            | .error er => replyErr h "exec.result" reqId er
            | .ok obj => replyResult h "exec.result" reqId obj
      else if typ == "process.status" then
        let pid := (Json.getStr j "processId").getD ""
        let waitMs := min ((Json.getNat j "waitSeconds").getD 0) 60 * 1000
        if waitMs > 0 then LiveMcp.waitForProc env owner e.deviceId pid waitMs else pure ()
        match ← LiveMcp.readStatusOwned env owner e.deviceId pid
            ((Json.getNat j "cursor").getD 0) ((Json.getNat j "maxBytes").getD 65536) with
        | .error er => replyErr h "process.result" reqId er
        | .ok obj => replyResult h "process.result" reqId obj
      else if typ == "process_input" then
        let pid := (Json.getStr j "processId").getD ""
        let dataStr := (Json.getStr j "data").getD ""
        let bytes := if (Json.getStr j "encoding").getD "text" == "base64" then
            (WebAuthn.decodeBase64 dataStr).getD ByteArray.empty else dataStr.toUTF8
        match ← LiveMcp.writeInputOwned env owner e.deviceId pid bytes
            ((Json.getBool j "eof").getD false) nonce with
        | .error er => replyErr h "process.result" reqId er
        | .ok n => replyResult h "process.result" reqId (.obj [
            ("deviceId", .str e.deviceId), ("processId", .str pid),
            ("acceptedBytes", .num (n : Int)), ("stdinClosed", .bool ((Json.getBool j "eof").getD false))])
      else if typ == "process_cancel" then
        let pid := (Json.getStr j "processId").getD ""
        let sigName := (Json.getStr j "signal").getD "TERM"
        match ← LiveMcp.cancelOwned env owner e.deviceId pid sigName nonce with
        | .error er => replyErr h "process.result" reqId er
        | .ok _ => replyResult h "process.result" reqId (.obj [
            ("processId", .str pid), ("signal", .str sigName), ("accepted", .bool true)])
      else if typ == "image.view" then
        let path := (Json.getStr j "path").getD ""
        let home := (← IO.getEnv "HOME").getD "."
        match ← LiveImage.viewImageFile home path 8388608 with
        | .error er => replyErr h "image.result" reqId er
        | .ok (mime, bytes, size) =>
            let structured : Json.Value := .obj [("deviceId", .str e.deviceId), ("path", .str path),
              ("mimeType", .str mime), ("sizeBytes", .num (size : Int))]
            let b64 := WebAuthn.encodeBase64Std bytes
            sendJson h (.obj [("type", .str "image.result"), ("reqId", .str reqId),
              ("result", structured),
              ("content", .arr [.obj [("type", .str "image"), ("data", .str b64), ("mimeType", .str mime)]])])
      else replyErr h (resultTypeOf typ) reqId "unknown_frame"

/-- Canonical payload signed by the pinned server key for HTTP API/CLI exec frames.
Binds device, nonce, owner, expiry, and argv/cwd hash. Node verifies signature,
expiry, nonce claim, and local-lock operator authority before spawning. -/
def serverExecPayload (deviceId nonce ownerUser : String) (expiresAtMs : Nat) (argv : List String) (cwd : String) : ByteArray :=
  encodeTagged "rc-server-exec-v2"
    [deviceId.toUTF8, nonce.toUTF8, ownerUser.toUTF8, encodeNat expiresAtMs,
     FFI.sha256 (Json.stringify (.obj [("argv", .arr (argv.map Json.Value.str)), ("cwd", .str cwd)])).toUTF8]

def handleServerExec (e : Enrollment.Entry) (env : LiveMcp.ProcEnv) (lockRef : LockRef)
    (nonceRef : IO.Ref NonceStore.Registry) (h : UInt32) (j : Json.Value) : IO Unit := do
  let reqId := (Json.getStr j "reqId").getD ""
  let argv := Json.getStrs j "argv"
  let cwd := (Json.getStr j "cwd").getD ""
  let nonce := (Json.getStr j "nonce").getD ""
  let ownerUser := (Json.getStr j "ownerUser").getD ""
  let expiresAt := (Json.getNat j "expiresAt").getD 0
  let now : WallMs := ⟨← FFI.nowMs⟩
  match ← effectiveServerPin e j, (Json.getStr j "serverSig").bind GrantWire.hexDecode,
        ← lockRef.get with
  | some pk, some sig, some (vs, _, _, _) =>
      let sigOk := pk.size = 32 && !nonce.isEmpty && !ownerUser.isEmpty && now.ms < expiresAt &&
        FFI.ed25519Verify pk (serverExecPayload e.deviceId nonce ownerUser expiresAt argv cwd) sig
      let lockOk := Permit.verifyLocalOp vs.val ownerUser e.deviceId Cap.operator
      if sigOk && lockOk && (← NonceStore.claimIO nonceRef now.ms (expiresAt - now.ms) "server-exec" nonce) then
        let owner : LiveMcp.ProcOwner := ⟨ownerUser, "api", "server-exec"⟩
        match ← LiveMcp.runProcessOwned env owner e.deviceId argv cwd none with
        | .error er => replyErr h "exec.result" reqId er
        | .ok proc =>
            let waitMs := min ((Json.getNat j "waitSeconds").getD 0) 60 * 1000
            if waitMs > 0 then LiveMcp.waitForProc env owner e.deviceId proc.id waitMs else pure ()
            match ← LiveMcp.readStatusOwned env owner e.deviceId proc.id 0 65536 with
            | .error er => replyErr h "exec.result" reqId er
            | .ok obj => replyResult h "exec.result" reqId obj
      else replyErr h "exec.result" reqId "server_signature_invalid"
  | _, _, _ => replyErr h "exec.result" reqId "server_signature_invalid"

def handleTextMsg (ctx : NodeCtx) (h : UInt32) (txt : String) : IO Unit := do
  let (e, env, lockRef, ptyRef, ptyGrantRef, clk, nonceRef) := ctx
  match Json.parse txt with
  | none => pure ()
  | some j =>
      match (Json.getStr j "type").getD "" with
      | "lock.sync" => do
          handleLockSync e lockRef j
          let _ ← NodePty.revalidatePty e lockRef ptyRef ptyGrantRef clk
          pure ()
      | "term.grant" => NodePty.handleTermGrant e lockRef ptyGrantRef clk j
      | "term.open" =>
          match ← NodePty.revalidatePty e lockRef ptyRef ptyGrantRef clk with
          | some grant => let _ ← NodePty.ensurePtyFor ptyRef grant.userId; pure ()
          | none => pure ()
      | "term.close" =>
          (match ← ptyRef.get with
           | some p => NodePty.closePty p
           | none => pure ())
          ptyRef.set none
          ptyGrantRef.set none
      | "input" =>
          let data := (Json.getStr j "data").getD ""
          if !data.isEmpty then
            match ← NodePty.revalidatePty e lockRef ptyRef ptyGrantRef clk, ← ptyRef.get with
            | some grant, some p =>
                if p.ownerUser == grant.userId then
                  let _ ← RealFFI.socketWrite p.fd data.toUTF8; pure ()
                else pure ()
            | _, _ => pure ()
      | "resize" =>
          match ← NodePty.revalidatePty e lockRef ptyRef ptyGrantRef clk, ← ptyRef.get with
          | some grant, some p =>
              if p.ownerUser == grant.userId then
                let cols := (Json.getNat j "cols").getD 80
                let rows := (Json.getNat j "rows").getD 24
                if cols > 0 && rows > 0 then let _ ← RealFFI.ptyResize p.pid cols.toUInt32 rows.toUInt32; pure () else pure ()
              else pure ()
          | _, _ => pure ()
      | "exec.server" => handleServerExec e env lockRef nonceRef h j
      | "exec.run" | "process.status" | "process_input" | "process_cancel" | "image.view" =>
          handleToolFrame e env lockRef nonceRef clk h j ((Json.getStr j "type").getD "")
      | _ => pure ()

end Rc.NodeFrames
