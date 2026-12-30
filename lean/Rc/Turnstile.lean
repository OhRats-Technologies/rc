import Rc.Core
import Rc.Json
import Rc.HttpClient
import Rc.Form

/-!
# Rc.Turnstile: Cloudflare Turnstile siteverify client

Fail-closed verification for public signup: `proofFromJson` requires the
`success` field to be exactly `true` before constructing a proof, and
`verifyTurnstile` returns `none` on any network, HTTP, or parse error.
-/
namespace Rc.Turnstile

structure TurnstileProof where
  hostname : String
  action : String
  verified : Bool
deriving DecidableEq

/-- Construct a verified proof. Only call after the siteverify `success` field
has been checked to be `true`. -/
def mkVerified (hostname action : String) : TurnstileProof :=
  ⟨hostname, action, true⟩

def proofFromJson (v : Json.Value) : Option TurnstileProof :=
  match Json.getBool v "success" with
  | some true =>
      some (mkVerified
        ((Json.getStr v "hostname").getD "")
        ((Json.getStr v "action").getD ""))
  | _ => none

theorem proofFromJson_rejects_failure :
    proofFromJson (.obj [("success", .bool false)]) = none := by
  simp [proofFromJson, Json.getBool, Json.lookup]

theorem proofFromJson_verified {v : Json.Value} {p : TurnstileProof}
    (h : proofFromJson v = some p) : p.verified = true := by
  unfold proofFromJson at h
  split at h
  · cases h
    rfl
  · cases h

/-- Verify a Turnstile token against the Cloudflare siteverify endpoint.
Fails closed (`none`) on empty secret/token, transport error, non-2xx, or a
response whose `success` field is not `true`. -/
def verifyTurnstile (secret token remoteIp : String) : IO (Option TurnstileProof) := do
  if secret.isEmpty || token.isEmpty then return none
  let pairs : List (String × String) :=
    [("secret", secret), ("response", token)] ++
      (if remoteIp.isEmpty then [] else [("remoteip", remoteIp)])
  let body := String.intercalate "&" (pairs.map Form.encodePair)
  match ← HttpClient.requestText "POST"
      "https://challenges.cloudflare.com/turnstile/v0/siteverify" body
      [("Content-Type", "application/x-www-form-urlencoded")] with
  | .error _ => pure none
  | .ok txt => pure (Json.parse txt >>= proofFromJson)

end Rc.Turnstile
