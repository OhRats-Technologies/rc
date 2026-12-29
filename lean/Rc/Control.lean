import Rc.FFI
import Rc.Core

/-!
# Rc.Control: Parametric encrypted control session + fragmentation + bounds

Replaces `ControlSession.lean`, `ProtocolFrames.lean`, and `TransportBounds.lean`.
Zero heuristic constants: all frame/window/timeout limits live in `TransportConfig`
carrying its own consistency proofs (`0 < fragmentBytes`, `fragmentBytes ≤ wireLimit`,
`0 < idleTimeoutMs`).

Typestate `Session := open ActiveEndpoint | closed` drops the secret key and
reorder queue on close, making `closed_terminal` definitional (`rfl`).
Deadlines use `MonoMs` (monotonic clock — no backward-jump hacks).
-/
namespace Rc.Control

/-- Caller-supplied transport limits with consistency proofs. -/
structure TransportConfig where
  fragmentBytes : Nat
  wireLimit : Nat
  messageLimit : Nat
  maxFragments : Nat
  reorderWindow : Nat
  idleTimeout : MonoMs
  assemblyDeadline : MonoMs
  hFragPos : 0 < fragmentBytes
  hFragWire : fragmentBytes ≤ wireLimit
  hIdlePos : 0 < idleTimeout.ms
deriving DecidableEq

/-! ### Encrypted control session (X25519 + HKDF-SHA256 + AES-256-GCM) -/

inductive Direction where
  | c2n | n2c
deriving DecidableEq, Repr

def Direction.byte : Direction → UInt8
  | .c2n => 1 | .n2c => 2

def Direction.opp : Direction → Direction
  | .c2n => .n2c | .n2c => .c2n

def Direction.label : Direction → String
  | .c2n => "c2n" | .n2c => "n2c"

theorem Direction.opp_opp (d : Direction) : d.opp.opp = d := by cases d <;> rfl

/-- Architectural AES-256-GCM nonce: 12 bytes (`dirByte ‖ 0,0,0 ‖ be64 seq`). -/
def nonce (d : Direction) (seq : Nat) : ByteArray :=
  [d.byte, 0, 0, 0].toByteArray ++ be64 seq

/-- Domain-separated AAD via the single injective `Rc.encodeTagged` codec. -/
def aad (session : String) (seq : Nat) (d : Direction) : ByteArray :=
  encodeTagged "rc-frame-v1" [session.toUTF8, encodeNat seq, d.label.toUTF8]

theorem nonce_size (d : Direction) (s : Nat) : (nonce d s).size = 12 := by
  simp [nonce, ByteArray.size_append, be64_size, List.size_toByteArray]

theorem nonce_unique {d1 d2 : Direction} {s1 s2 : Nat}
    (h1 : s1 < 2 ^ 64) (h2 : s2 < 2 ^ 64) (h : nonce d1 s1 = nonce d2 s2) :
    d1 = d2 ∧ s1 = s2 := by
  have hl : [d1.byte, 0, 0, 0] ++ be64List s1 = [d2.byte, 0, 0, 0] ++ be64List s2 := by
    have h' := congrArg (fun x : ByteArray => x.data.toList) h
    simpa [nonce, be64] using h'
  have hhd := congrArg List.head? hl
  have hd : d1 = d2 := by cases d1 <;> cases d2 <;> simp [Direction.byte] at hhd ⊢
  subst hd
  have htl := List.append_inj_right hl rfl
  exact ⟨rfl, be64List_inj h1 h2 htl⟩

/-- Architectural AES-GCM 64-bit sequence bound (`2^64 - 1`). -/
def maxNonceSeq : Nat := 2 ^ 64 - 1

/-- Active (open) endpoint state. `closed` drops keys and queue entirely. -/
structure ActiveEndpoint where
  key : ByteArray
  session : String
  sendDir : Direction
  sendSeq : Nat
  recvSeq : Nat
  queue : List (Nat × ByteArray)

inductive Session where
  | openEp (ep : ActiveEndpoint)
  | closed

def newSession (key : ByteArray) (session : String) (sendDir : Direction) : Session :=
  .openEp ⟨key, session, sendDir, 1, 1, []⟩

def sealFrame : Session → Direction → ByteArray → Option (Session × ByteArray)
  | .closed, _, _ => none
  | .openEp ep, d, pt =>
      if d ≠ ep.sendDir || ep.sendSeq = 0 || maxNonceSeq ≤ ep.sendSeq then none
      else match FFI.aesGcmSeal ep.key (nonce d ep.sendSeq) (aad ep.session ep.sendSeq d) pt with
        | none => none
        | some ct => some (.openEp { ep with sendSeq := ep.sendSeq + 1 }, ct)

def openExact : Session → Nat → ByteArray → Session × List ByteArray
  | .closed, _, _ => (.closed, [])
  | .openEp ep, seq, ct =>
      if seq = ep.recvSeq then
        match FFI.aesGcmOpen ep.key (nonce ep.sendDir.opp ep.recvSeq)
            (aad ep.session ep.recvSeq ep.sendDir.opp) ct with
        | none => (.closed, [])
        | some pt => (.openEp { ep with recvSeq := ep.recvSeq + 1 }, [pt])
      else (.closed, [])

theorem closed_terminal (d : Direction) (pt : ByteArray) (seq : Nat) (ct : ByteArray) :
    sealFrame .closed d pt = none ∧ openExact .closed seq ct = (.closed, []) :=
  ⟨rfl, rfl⟩

/-- Session key derivation: HKDF-SHA256 over static‖ephemeral X25519 (32 bytes). -/
def deriveKey (privStatic peerStaticPub privEphem peerEphemPub challenge info : ByteArray) :
    ByteArray :=
  FFI.hkdfSha256 (FFI.sha256 challenge)
    (FFI.x25519 privStatic peerStaticPub ++ FFI.x25519 privEphem peerEphemPub) info 32

theorem key_agreement (cs ns ce ne chal info : ByteArray) :
    deriveKey cs (FFI.x25519Pub ns) ce (FFI.x25519Pub ne) chal info =
    deriveKey ns (FFI.x25519Pub cs) ne (FFI.x25519Pub ce) chal info := by
  simp only [deriveKey]; rw [FFI.dh_agree cs ns, FFI.dh_agree ce ne]

theorem seal_open_roundtrip {cep nep : ActiveEndpoint} {pt ct : ByteArray}
    {cs' : Session} (hkey : nep.key = cep.key) (hsess : nep.session = cep.session)
    (hdir : nep.sendDir = cep.sendDir.opp) (hseq : nep.recvSeq = cep.sendSeq)
    (hseal : sealFrame (.openEp cep) cep.sendDir pt = some (cs', ct)) :
    openExact (.openEp nep) cep.sendSeq ct =
      (.openEp { nep with recvSeq := nep.recvSeq + 1 }, [pt]) := by
  simp only [sealFrame] at hseal
  split at hseal
  · cases hseal
  · cases hs : FFI.aesGcmSeal cep.key (nonce cep.sendDir cep.sendSeq)
        (aad cep.session cep.sendSeq cep.sendDir) pt with
    | none => simp [hs] at hseal
    | some ct' =>
      simp [hs] at hseal
      obtain ⟨-, rfl⟩ := hseal
      have hopen := FFI.aead_corr hs
      simp [openExact, hseq, hkey, hsess, hdir, Direction.opp_opp, hopen]

/-! ### Parametric fragmentation & monotonic transport bounds -/

structure Fragment where
  payload : ByteArray
  last : Bool
deriving DecidableEq

inductive DecodeStep where
  | incomplete (pending : ByteArray)
  | complete (message : ByteArray)
  | error

def acceptFragment (cfg : TransportConfig) (pending : ByteArray) (f : Fragment) : DecodeStep :=
  if cfg.wireLimit < f.payload.size then .error
  else if cfg.messageLimit < pending.size + f.payload.size then .error
  else if f.last then .complete (pending ++ f.payload)
  else .incomplete (pending ++ f.payload)

def encodeAux (cfg : TransportConfig) (m : ByteArray) : List Fragment :=
  if _h : m.size ≤ cfg.fragmentBytes then [{ payload := m, last := true }]
  else
    { payload := m.extract 0 cfg.fragmentBytes, last := false } ::
      encodeAux cfg (m.extract cfg.fragmentBytes m.size)
termination_by m.size
decreasing_by
  have hpos := cfg.hFragPos
  simp only [ByteArray.size_extract, Nat.min_self]
  omega

def encodeMessage (cfg : TransportConfig) (m : ByteArray) : Option (List Fragment) :=
  if cfg.messageLimit < m.size then none else some (encodeAux cfg m)

/-- Typestate connection bounds (idle + assembly deadlines in `MonoMs`). -/
inductive ConnBounds where
  | idle     (lastActivity : MonoMs)
  | pending  (pendingSince lastActivity : MonoMs) (fragCount : Nat)
  | closed
deriving DecidableEq, Repr

def timedOut (cfg : TransportConfig) (now : MonoMs) : ConnBounds → Bool
  | .closed => true
  | .idle last => decide (last + cfg.idleTimeout < now)
  | .pending since last _ =>
      decide (since + cfg.assemblyDeadline < now) || decide (last + cfg.idleTimeout < now)

def onFrame (cfg : TransportConfig) (now : MonoMs) (rawSize : Nat) : ConnBounds → ConnBounds
  | .closed => .closed
  | b =>
      if cfg.wireLimit < rawSize || timedOut cfg now b then .closed
      else match b with
        | .idle _ => if cfg.maxFragments < 1 then .closed else .pending now now 1
        | .pending since _ cnt =>
            if cfg.maxFragments < cnt + 1 then .closed else .pending since now (cnt + 1)
        | .closed => .closed

def onTick (cfg : TransportConfig) (now : MonoMs) : ConnBounds → ConnBounds
  | .closed => .closed
  | b => if timedOut cfg now b then .closed else b

theorem oversize_closes (cfg : TransportConfig) (now : MonoMs) (rawSize : Nat)
    (b : ConnBounds) (h : cfg.wireLimit < rawSize) :
    onFrame cfg now rawSize b = .closed := by
  cases b <;> simp [onFrame, h]

theorem timeout_closes (cfg : TransportConfig) (now : MonoMs) (b : ConnBounds)
    (h : timedOut cfg now b = true) :
    onTick cfg now b = .closed := by
  cases b <;> simp [onTick, h]

end Rc.Control
