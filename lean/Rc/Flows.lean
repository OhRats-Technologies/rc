import Rc.Core
import Rc.Auth
import Rc.Domain
import Rc.QrEncode

/-!
# Rc.Flows: Pure cross-device QR/CLI login & real Node enrollment state machines
-/
namespace Rc.Flows

inductive LoginCodeStatus where
  | pending
  | approved (userId sessionToken : String)
  | consumed
deriving DecidableEq

structure LoginCode where
  code : String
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

def FlowState.empty : FlowState := ⟨[], []⟩

def startLoginCode (st : FlowState) (now : WallMs) (ttl : MonoMs) (code : String) : FlowState :=
  let active := st.loginCodes.filter fun c => decide (now.ms < c.expiresAt.ms)
  { st with loginCodes := ⟨code, ⟨now.ms + ttl.ms⟩, .pending⟩ :: active }

def approveLoginCode (pol : Auth.AuthPolicy) (auth : Auth.AuthState) (fl : FlowState)
    (now : WallMs) (code userId sessionTok : String) :
    Except String (Auth.AuthState × FlowState) :=
  match fl.loginCodes.find? fun c => decide (c.code = code) with
  | none => .error "unknown_code"
  | some lc =>
      if lc.expiresAt.ms ≤ now.ms then .error "code_expired"
      else match lc.status with
      | .pending =>
          let sess : Auth.Session := ⟨Auth.hashToken sessionTok, userId, ⟨now.ms + pol.sessionTtl.ms⟩, none⟩
          let auth' := { auth with sessions := sess :: auth.sessions }
          let fl' := { fl with loginCodes := fl.loginCodes.map fun c =>
            if c.code = code then { c with status := .approved userId sessionTok } else c }
          .ok (auth', fl')
      | _ => .error "code_already_used"

inductive PollLoginResult where
  | pending
  | approved (userId sessionToken : String)
  | expired
deriving DecidableEq

def pollLoginCode (fl : FlowState) (now : WallMs) (code : String) : FlowState × PollLoginResult :=
  match fl.loginCodes.find? fun c => decide (c.code = code) with
  | none => (fl, .expired)
  | some lc =>
      if lc.expiresAt.ms ≤ now.ms then (fl, .expired)
      else match lc.status with
      | .pending => (fl, .pending)
      | .approved uid tok =>
          let fl' := { fl with loginCodes := fl.loginCodes.map fun c =>
            if c.code = code then { c with status := .consumed } else c }
          (fl', .approved uid tok)
      | .consumed => (fl, .expired)

def startEnroll (fl : FlowState) (now : WallMs) (ttl : MonoMs)
    (code name platform : String) (pubkey : ByteArray) : Except String FlowState :=
  if name.isEmpty || pubkey.size ≠ 32 then .error "invalid_enrollment"
  else
    let active := fl.enrollTickets.filter fun t => decide (now.ms < t.expiresAt.ms)
    let tk : EnrollTicket := ⟨code, name, platform, pubkey, ⟨now.ms + ttl.ms⟩, .pending⟩
    .ok { fl with enrollTickets := tk :: active }

def approveEnroll (dom : Domain.DomainState) (fl : FlowState) (now : WallMs)
    (code actor wsId newDevId : String) : Except String (Domain.DomainState × FlowState × Domain.Device) :=
  match fl.enrollTickets.find? fun t => decide (t.code = code) with
  | none => .error "unknown_code"
  | some tk =>
      if tk.expiresAt.ms ≤ now.ms then .error "code_expired"
      else match tk.status with
      | .pending =>
          let dev : Domain.Device := ⟨newDevId, wsId, tk.name, tk.platform, tk.pubkeyEd25519, false, 0⟩
          match Domain.enrollDevice dom actor dev with
          | .error e => .error e
          | .ok dom' =>
              let fl' := { fl with enrollTickets := fl.enrollTickets.map fun t =>
                if t.code = code then { t with status := .approved newDevId wsId } else t }
              .ok (dom', fl', dev)
      | .approved .. => .error "code_already_used"

/-- Render an ISO 18004 QR code as a crisp inline SVG for browser QR sign-in. -/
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

/-- Resolve canonical public origin from incoming `Host` / `X-Forwarded-Proto` headers,
never leaking a loopback fallback when a public `Host` header is present. -/
def resolveOrigin (hostOpt protoOpt : Option String) (fallback : String) : String :=
  match hostOpt with
  | some h =>
      if h.isEmpty then fallback
      else
        let proto := protoOpt.getD
          (if h.startsWith "127.0.0.1" || h.startsWith "localhost" then "http" else "https")
        s!"{proto}://{h}"
  | none => fallback

/-! ### Theorems -/

theorem expired_login_never_approved {pol : Auth.AuthPolicy} {auth : Auth.AuthState}
    {fl : FlowState} {now : WallMs} {code uid tok : String} {lc : LoginCode}
    (hfind : fl.loginCodes.find? (fun c => decide (c.code = code)) = some lc)
    (hexp : lc.expiresAt.ms ≤ now.ms) :
    approveLoginCode pol auth fl now code uid tok = .error "code_expired" := by
  unfold approveLoginCode
  simp [hfind, hexp]

theorem consumed_login_never_reused {fl : FlowState} {now : WallMs} {code : String}
    {lc : LoginCode}
    (hfind : fl.loginCodes.find? (fun c => decide (c.code = code)) = some lc)
    (hcons : lc.status = .consumed) :
    (pollLoginCode fl now code).2 = .expired := by
  unfold pollLoginCode
  simp only [hfind]
  split
  · rfl
  · simp [hcons]

theorem host_overrides_fallback {h : String} {protoOpt : Option String} {fb : String}
    (hne : h.isEmpty = false) :
    resolveOrigin (some h) protoOpt fb =
      s!"{protoOpt.getD (if h.startsWith "127.0.0.1" || h.startsWith "localhost" then "http" else "https")}://{h}" := by
  simp [resolveOrigin, hne]

end Rc.Flows
