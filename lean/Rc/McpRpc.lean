import Rc.Core
import Rc.Json
import Rc.Http
import Rc.Version

/-!
# Rc.McpRpc: JSON-RPC 2.0 and MCP Streamable HTTP envelopes

Typestate `Envelope` distinguishes requests (carry `id`) from notifications (no `id`
by construction). Tool results separate success (`structuredContent` always present)
from execution errors (`isError: true` and no `structuredContent`, so SDK output-schema
validation never mis-validates error payloads).
-/

namespace Rc.McpRpc

/-- MCP protocol revisions supported by this server (newest first). -/
def supportedVersions : List String :=
  ["2026-07-28", "2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

/-- Fallback protocol revision for unknown client versions. -/
def fallbackVersion : String := "2025-06-18"

def supportedVersion (v : String) : Bool :=
  supportedVersions.contains v

def negotiateVersion (clientV : String) : String :=
  if supportedVersion clientV then clientV else fallbackVersion

/-- Streamable HTTP `MCP-Protocol-Version` header policy. -/
def validateProtocolHeader (headerVal : Option String) (isInitialize : Bool) : Bool :=
  if isInitialize then true
  else
    match headerVal with
    | none => true
    | some raw =>
        let t := Http.trimWs raw
        if t.isEmpty then true else supportedVersion t

/-- JSON-RPC 2.0 envelope: notifications never carry an `id` field. -/
inductive Envelope where
  | request (id : Json.Value) (method : String) (params : Json.Value)
  | notification (method : String) (params : Json.Value)
deriving Repr

/-- MCP `params` may be omitted, `null`, an object, or a positional array. -/
private def parseParams (j : Json.Value) : Option Json.Value :=
  match Json.lookup j "params" with
  | none => some (.obj [])
  | some .null => some (.obj [])
  | some (.obj ps) => some (.obj ps)
  | some (.arr xs) => some (.arr xs)
  | _ => none

/-- Strict MCP request id: string or integer number; `null`/bool/object/array rejected. -/
private def finishEnvelope (j : Json.Value) (m : String) (params : Json.Value) : Except String Envelope :=
  match Json.lookup j "id" with
  | none => .ok (.notification m params)
  | some idVal@(.str _) => .ok (.request idVal m params)
  | some idVal@(.num _) => .ok (.request idVal m params)
  | some _ => .error "invalid_request"

private def parseObjEnvelope (j : Json.Value) : Except String Envelope :=
  match Json.getStr j "jsonrpc" with
  | some "2.0" =>
      match Json.getStr j "method" with
      | some m =>
          if m.trimAscii.isEmpty then .error "invalid_request"
          else
            match parseParams j with
            | some params => finishEnvelope j m params
            | none => .error "invalid_request"
      | none => .error "invalid_request"
  | _ => .error "invalid_request"

/-- Parse a JSON-RPC 2.0 request or notification body (no length caps; semantic checks only). -/
def parseEnvelope (body : String) : Except String Envelope :=
  match Json.parse body with
  | some j@(.obj _) => parseObjEnvelope j
  | some _ => .error "invalid_request"
  | none => .error "parse_error"

def rpcSuccessValue (id : Json.Value) (result : Json.Value) : Json.Value :=
  .obj [("jsonrpc", .str "2.0"), ("id", id), ("result", result)]

def rpcErrorValue (id : Json.Value) (code : Int) (message : String) : Json.Value :=
  .obj [("jsonrpc", .str "2.0"), ("id", id),
        ("error", .obj [("code", .num code), ("message", .str message)])]

def jsonResponse (status : Nat) (v : Json.Value) : Http.Response :=
  Http.jsonResponse status (Json.stringify v)

def initializeResult (protocolVersion : String) : Json.Value :=
  .obj [ ("protocolVersion", .str protocolVersion)
       , ("capabilities", .obj [("tools", .obj [])])
       , ("serverInfo", .obj [("name", .str "RC"), ("version", .str Version.rcVersion)])
       , ("instructions", .str "Use only the machines and capabilities explicitly granted by the user.") ]

def pingResult : Json.Value := .obj []

def discoverResult (supported : List String) : Json.Value :=
  .obj [ ("resultType", .str "complete")
       , ("supportedVersions", .arr (supported.map Json.Value.str))
       , ("capabilities", .obj [("tools", .obj [])])
       , ("instructions", .str "Use only the machines and capabilities explicitly granted by the user.") ]

/-- MCP text content block. -/
def textBlock (text : String) : Json.Value :=
  .obj [("type", .str "text"), ("text", .str text)]

/-- Successful tool result: always carries `structuredContent` matching `outputSchema`. -/
def callToolOk (blocks : List Json.Value) (structured : Json.Value) : Json.Value :=
  .obj [("content", .arr blocks), ("structuredContent", structured), ("isError", .bool false)]

/-- Successful tool result with a single text content block plus exact `structuredContent`. -/
def callToolTextOk (text : String) (structured : Json.Value) : Json.Value :=
  callToolOk [textBlock text] structured

/-- Execution-error tool result: `isError: true` with NO `structuredContent` (SDK-safe). -/
def callToolErr (text : String) : Json.Value :=
  .obj [("content", .arr [textBlock text]), ("isError", .bool true)]

def notificationAccepted : Http.Response :=
  Http.mkResponse 202 [] ""

def methodNotAllowed : Http.Response :=
  Http.mkResponse 405 [("Allow", "POST"), ("Content-Type", "application/json")]
    "{\"error\":\"method_not_allowed\"}"

theorem fallbackVersion_supported : supportedVersion fallbackVersion = true := by
  decide

theorem negotiateVersion_supported (v : String) : supportedVersion (negotiateVersion v) = true := by
  unfold negotiateVersion
  split
  · assumption
  · exact fallbackVersion_supported

theorem negotiateVersion_echoes (v : String) (h : supportedVersion v = true) :
    negotiateVersion v = v := by
  simp [negotiateVersion, h]

theorem validateProtocolHeader_unsupported_bad (hVal : Option String)
    (h : hVal = some "1999-01-01") : validateProtocolHeader hVal false = false := by
  subst hVal
  decide

theorem notificationAccepted_status_and_body :
    notificationAccepted.status = 202 ∧ notificationAccepted.body = "" := ⟨rfl, rfl⟩

theorem methodNotAllowed_allow_header :
    ("Allow", "POST") ∈ methodNotAllowed.headers := by
  simp [methodNotAllowed, Http.mkResponse]

theorem rpcSuccess_id (id : Json.Value) (r : Json.Value) :
    Json.lookup (rpcSuccessValue id r) "id" = some id := by
  simp [rpcSuccessValue, Json.lookup]

theorem rpcSuccess_jsonrpc (id r : Json.Value) :
    Json.getStr (rpcSuccessValue id r) "jsonrpc" = some "2.0" := by
  simp [rpcSuccessValue, Json.getStr, Json.lookup]

theorem rpcError_id (id : Json.Value) (code : Int) (message : String) :
    Json.lookup (rpcErrorValue id code message) "id" = some id := by
  simp [rpcErrorValue, Json.lookup]

theorem rpcError_jsonrpc (id : Json.Value) (code : Int) (message : String) :
    Json.getStr (rpcErrorValue id code message) "jsonrpc" = some "2.0" := by
  simp [rpcErrorValue, Json.getStr, Json.lookup]

theorem callToolOk_has_structuredContent (bs : List Json.Value) (s : Json.Value) :
    Json.lookup (callToolOk bs s) "structuredContent" = some s := by
  simp [callToolOk, Json.lookup]

theorem callToolErr_no_structuredContent (m : String) :
    Json.lookup (callToolErr m) "structuredContent" = none := by
  simp [callToolErr, Json.lookup]

theorem callToolErr_isError (m : String) :
    Json.getBool (callToolErr m) "isError" = some true := by
  simp [callToolErr, Json.getBool, Json.lookup]

theorem callToolOk_isError (bs : List Json.Value) (s : Json.Value) :
    Json.getBool (callToolOk bs s) "isError" = some false := by
  simp [callToolOk, Json.getBool, Json.lookup]

#guard match parseEnvelope "{\"jsonrpc\":\"2.0\",\"method\":\"ping\"}" with
  | .ok (.notification "ping" _) => true
  | _ => false

#guard match parseEnvelope "{\"jsonrpc\":\"2.0\",\"id\":null,\"method\":\"ping\"}" with
  | .error "invalid_request" => true
  | _ => false

#guard match parseEnvelope "not json" with
  | .error "parse_error" => true
  | _ => false

#guard match parseEnvelope "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}" with
  | .ok (.request (.num 1) "initialize" _) => true
  | _ => false

end Rc.McpRpc
