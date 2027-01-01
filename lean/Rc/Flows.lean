import Rc.Core
import Rc.Auth
import Rc.AuthControl
import Rc.Domain
import Rc.QrEncode

/-!
# Rc.Flows: Pure cross-device QR/CLI login & real Node enrollment state machines

- QR login binds polling to an independent `pollSecret` (stored only as SHA-256 hash)
  that is returned solely to the initiator at `qr/start`, never placed in the QR URL.
- Approving a QR code requires proof-carrying `AuthControl.StepUpSession` evidence
  (human session + fresh passkey step-up). Session user is taken from the evidence.
- The polled session token is single-use (`consumed` on first authorized poll).
-/
namespace Rc.Flows

inductive LoginCodeStatus where
  | pending
  | approved (userId sessionToken : String)
  | consumed
deriving DecidableEq

structure LoginCode where
  code : String
  pollHash : ByteArray
  label : String
  controlKeyId : String
  controlPubkey : ByteArray
  expiresAt : WallMs
  status : LoginCodeStatus
deriving DecidableEq

inductive EnrollStatus where
  | pending
  | approved (deviceId workspaceId : String)
deriving DecidableEq

structure EnrollTicket where
  code : String
  name : String
  platform : String
  pubkeyEd25519 : ByteArray
  expiresAt : WallMs
  status : EnrollStatus
deriving DecidableEq

structure FlowState where
  loginCodes : List LoginCode
  enrollTickets : List EnrollTicket
deriving DecidableEq

def FlowState.empty : FlowState := ⟨[], []⟩

def startLoginCode (st : FlowState) (now : WallMs) (ttl : MonoMs) (maxPending : Nat) (code : String)
    (pollHash : ByteArray) (label controlKeyId : String) (controlPubkey : ByteArray) : FlowState :=
  let active := st.loginCodes.filter fun c =>
    decide (now.ms < c.expiresAt.ms) && decide (c.status ≠ .consumed)
  let item : LoginCode := ⟨code, pollHash, label, controlKeyId, controlPubkey, ⟨now.ms + ttl.ms⟩, .pending⟩
  { st with loginCodes := (item :: active).take maxPending }

def approveLoginCode (pol : Auth.AuthPolicy) (auth : Auth.AuthState) (fl : FlowState)
    (now : WallMs) (code sessionTok approverTok : String)
    (ev : AuthControl.StepUpSession auth now approverTok) :
    Except String (Auth.AuthState × FlowState) :=
  match fl.loginCodes.find? fun c => decide (c.code = code) with
  | none => .error "unknown_code"
  | some lc =>
      if lc.expiresAt.ms ≤ now.ms then .error "code_expired"
      else match lc.status with
      | .pending =>
          let uid := ev.toHuman.sess.userId
          let sess : Auth.Session := ⟨Auth.hashToken sessionTok, uid, ⟨now.ms + pol.sessionTtl.ms⟩,
            some ⟨now.ms + pol.stepUpTtl.ms⟩⟩
          let cks := if !lc.controlKeyId.isEmpty && lc.controlPubkey.size = 32 then
              let ck : Auth.ControlKey := ⟨lc.controlKeyId, uid, lc.controlPubkey, ⟨now.ms + pol.controlKeyTtl.ms⟩⟩
              ck :: auth.controlKeys.filter (fun c => !(c.keyId = ck.keyId && c.userId = uid))
            else auth.controlKeys
          let auth' := { auth with sessions := sess :: auth.sessions, controlKeys := cks }
          let fl' := { fl with loginCodes := fl.loginCodes.map fun c =>
            if c.code = code then { c with status := .approved uid sessionTok } else c }
          .ok (auth', fl')
      | _ => .error "code_already_used"

inductive PollLoginResult where
  | pending
  | approved (userId sessionToken : String)
  | expired
  | denied
deriving DecidableEq

def pollLoginCode (fl : FlowState) (now : WallMs) (code pollSecret : String) :
    FlowState × PollLoginResult :=
  match fl.loginCodes.find? fun c => decide (c.code = code) with
  | none => (fl, .expired)
  | some lc =>
      if lc.expiresAt.ms ≤ now.ms then (fl, .expired)
      else if Auth.hashToken pollSecret ≠ lc.pollHash then (fl, .denied)
      else match lc.status with
      | .pending => (fl, .pending)
      | .approved uid tok =>
          let fl' := { fl with loginCodes := fl.loginCodes.map fun c =>
            if c.code = code then { c with status := .consumed } else c }
          (fl', .approved uid tok)
      | .consumed => (fl, .expired)

def startEnroll (fl : FlowState) (now : WallMs) (ttl : MonoMs) (maxPending : Nat)
    (code name platform : String) (pubkey : ByteArray) : Except String FlowState :=
  if name.isEmpty || pubkey.size ≠ 32 then .error "invalid_enrollment"
  else
    let active := fl.enrollTickets.filter fun t => decide (now.ms < t.expiresAt.ms)
    let tk : EnrollTicket := ⟨code, name, platform, pubkey, ⟨now.ms + ttl.ms⟩, .pending⟩
    .ok { fl with enrollTickets := (tk :: active).take maxPending }

def approveEnroll {auth : Auth.AuthState} (dom : Domain.DomainState) (fl : FlowState) (now : WallMs)
    (code approverTok wsId newDevId : String) (ev : AuthControl.StepUpSession auth now approverTok) :
    Except String (Domain.DomainState × FlowState × Domain.Device) :=
  match fl.enrollTickets.find? fun t => decide (t.code = code) with
  | none => .error "unknown_code"
  | some tk =>
      if tk.expiresAt.ms ≤ now.ms then .error "code_expired"
      else match tk.status with
      | .pending =>
          let actor := ev.toHuman.sess.userId
          let dev : Domain.Device := ⟨newDevId, wsId, tk.name, tk.platform, tk.pubkeyEd25519, 0, ""⟩
          match Domain.enrollDevice dom actor dev with
          | .error e => .error e
          | .ok dom' =>
              let fl' := { fl with enrollTickets := fl.enrollTickets.map fun t =>
                if t.code = code then { t with status := .approved newDevId wsId } else t }
              .ok (dom', fl', dev)
      | .approved .. => .error "code_already_used"

def renderQrSvg (text : String) : String :=
  match QrEncode.encodeMatrix text with
  | none => ""
  | some (sz, mods) =>
      let q := 2
      let total := sz + 2 * q
      let rects := (List.range sz).foldl (fun acc y =>
        (List.range sz).foldl (fun a x =>
          if mods.getD (y * sz + x) false then
            a ++ s!"<rect x=\"{x + q}\" y=\"{y + q}\" width=\"1\" height=\"1\"/>"
          else a) acc) ""
      s!"<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 {total} {total}\" width=\"200\" height=\"200\" shape-rendering=\"crispEdges\">" ++
      s!"<rect width=\"{total}\" height=\"{total}\" fill=\"#efede5\"/><g fill=\"#161514\">{rects}</g></svg>"

private def trimRightSlash (s : String) : String :=
  if s.endsWith "/" then (s.dropEnd 1).toString else s

private def cleanHostHeader (h : String) : Bool :=
  !h.isEmpty && !(h.toList.any (fun c => c.toNat ≤ 32 || c == '@' || c == ',' || c == '/' || c == '\\'))

/-- Canonical origin resolution: a configured HTTPS public origin always wins over
untrusted `Host` / `X-Forwarded-Proto` headers (M12). Only local dev without a
configured HTTPS public URL falls back to a sanitized `Host` header. -/
private def configuredIsNonLoopbackHttp (configured : String) : Bool :=
  match stripScheme configured with
  | some rest =>
      let auth := String.ofList (rest.toList.takeWhile fun c => c ≠ '/' && c ≠ '?')
      let host := if auth.startsWith "[" then
          String.ofList (((auth.splitOn "]").headD "").toList.drop 1)
        else String.ofList (auth.toList.takeWhile fun c => c ≠ ':')
      !(host == "127.0.0.1" || host == "localhost" || host == "::1")
  | none => false
where
  stripScheme (u : String) : Option String :=
    match u.splitOn "://" with
    | ["http", rest] => some rest
    | _ => none

def resolveConfiguredOrigin (configured : String) (hostOpt protoOpt : Option String) : String :=
  if configured.startsWith "https://" then trimRightSlash configured
  else if configuredIsNonLoopbackHttp configured then trimRightSlash configured
  else
    match hostOpt with
    | some h =>
        if cleanHostHeader h then
          let isLoop := h.startsWith "127.0.0.1" || h.startsWith "localhost" || h.startsWith "[::1]"
          let proto := match protoOpt with
            | some "https" => if isLoop then "http" else "https"
            | some "http" => "http"
            | _ => if isLoop then "http" else "https"
          s!"{proto}://{h}"
        else trimRightSlash configured
    | none => trimRightSlash configured

/-! ### Theorems -/

theorem configured_https_ignores_host (cfg : String) (ho : Option String) (po : Option String)
    (h : cfg.startsWith "https://" = true) :
    resolveConfiguredOrigin cfg ho po = trimRightSlash cfg := by
  simp [resolveConfiguredOrigin, h]

theorem wrong_poll_secret_preserves_state (fl : FlowState) (now : WallMs) (code secret : String) (lc : LoginCode)
    (hfind : fl.loginCodes.find? (fun c => decide (c.code = code)) = some lc)
    (hnotexp : now.ms < lc.expiresAt.ms) (hhash : Auth.hashToken secret ≠ lc.pollHash) :
    pollLoginCode fl now code secret = (fl, .denied) := by
  simp [pollLoginCode, hfind, hnotexp, hhash]

theorem expired_login_never_approved {pol : Auth.AuthPolicy} {auth : Auth.AuthState}
    {fl : FlowState} {now : WallMs} {code sessTok apprTok : String} {lc : LoginCode}
    (ev : AuthControl.StepUpSession auth now apprTok)
    (hfind : fl.loginCodes.find? (fun c => decide (c.code = code)) = some lc)
    (hexp : lc.expiresAt.ms ≤ now.ms) :
    approveLoginCode pol auth fl now code sessTok apprTok ev = .error "code_expired" := by
  simp [approveLoginCode, hfind, hexp]

theorem consumed_login_never_reused {fl : FlowState} {now : WallMs} {code secret : String}
    (lc : LoginCode) (hfind : fl.loginCodes.find? (fun c => decide (c.code = code)) = some lc)
    (hcons : lc.status = .consumed) (hsecret : Auth.hashToken secret = lc.pollHash) :
    (pollLoginCode fl now code secret).2 = .expired := by
  simp [pollLoginCode, hfind, hcons, hsecret]

theorem startLoginCode_len_le (st : FlowState) (now : WallMs) (ttl : MonoMs) (cap : Nat)
    (code : String) (ph : ByteArray) (lbl ckid : String) (cpk : ByteArray) :
    (startLoginCode st now ttl cap code ph lbl ckid cpk).loginCodes.length ≤ cap := by
  simp [startLoginCode]; omega

theorem startEnroll_len_le {fl fl' : FlowState} {now : WallMs} {ttl : MonoMs} {cap : Nat}
    {code name plat : String} {pk : ByteArray}
    (h : startEnroll fl now ttl cap code name plat pk = .ok fl') :
    fl'.enrollTickets.length ≤ cap := by
  unfold startEnroll at h
  split at h
  · simp at h
  · cases h; simp; omega

end Rc.Flows
