import Rc.HttpAuthz

/-!
# Total HTTP request parsing and path routing

Shim-split input → `Method × RequestTarget × headers × bodySize` → coarse `Route`. No lenient fallthrough: malformed is `none`, unmatched is `Route.NotFound` (404), never a guessed handler.

Deliberate choices (divergences from Go `net/http` parsing/mux):

- Methods are exact uppercase: `"get"` is a parse error, not normalized GET.
- Percent-decoding is byte-level then UTF-8-validated (`String.fromUTF8?`): bad hex (`/%zz`), truncated escapes (`/%4`), invalid UTF-8 (`/%FF`) are `none`; `%C3%A9` decodes to `é`. `+` is space **in the query only**.
- Decoding precedes segmentation, so decoded `%2F` acts as a separator (Go's mux keeps it escaped). Mitigation: captures nonempty; `staticAsset` rejects `""`/`"."`/`".."` segments. TODO(unification): shim routing on raw escapes?
- Query: first `?` only; pairs on `&`; key/value on first `=`. Key alone → `none`; `key=` → `some ""`. Empty `&`-segments (`&&`, trailing `&`) and empty keys (`=v`) are **rejected**, not skipped; bare trailing `?` is `[]`. Raw `#`/space/control in target rejected (`%23` → data `#`). Beyond structure, capacity is the shim's wire-size boundary, not invented here.
- Headers: names ASCII-lowercased, then nonempty `[a-z0-9-]` (≤64); values OWS-trimmed (space/tab), no CR/LF, ≤8192; ≤100 headers. Duplicates kept in order; `getHeader` returns the **first** match (lookup name lowercased first).
- `route` is path-only/coarse: method dispatch/authorization is `Rc.HttpAuthz.decideRoute`'s job (`GET /oauth/token` routes, authz/handler rejects). Routes outside the enum (workspaces, auth, `/api/v1/status`, `node/self`, control-close, well-known, `oauth/revoke`) are `NotFound` until unification widens it — fail-closed. Collapses: `/oauth/authorize/*` → `OAuthAuthorize`; `/api/v1/tokens/{id}` → `ApiTokens`; `/`, `/docs[/{topic}]`, `/login`, `/signup` → `PublicPage <path>`; `/healthz`, `/api/v1/health` → `Health`.

Unification: imports `Rc.HttpAuthz` (verified building when written; no `Route` enum there, so `Route` is local), reuses its `segments`; `toRouteKind` maps overlapping API routes onto `Rc.HttpAuthz.RouteKind` (rest → `none`). Authz takes raw paths with empty captures; here decoded paths, nonempty captures — stricter. No `Rc.FFI` axiom used; body bytes stay at the shim (`HttpRequest` carries only `bodySize`).

TODO proofs: route-table completeness vs `pkg/server/server.go`; full `route`↔`classifyRoute` agreement (only `toRouteKind` spot checks).
-/
namespace Rc.HttpParse

/-! ### Method -/
inductive Method where
  | GET | POST | PATCH | DELETE | PUT | HEAD | OPTIONS
deriving DecidableEq, Repr

/-- Exact-uppercase method parse; anything else (incl. lowercase) fails. -/
def parseMethod : String → Option Method
  | "GET" => some .GET | "POST" => some .POST | "PATCH" => some .PATCH
  | "DELETE" => some .DELETE | "PUT" => some .PUT | "HEAD" => some .HEAD
  | "OPTIONS" => some .OPTIONS | _ => none

def methodName : Method → String
  | .GET => "GET" | .POST => "POST" | .PATCH => "PATCH" | .DELETE => "DELETE"
  | .PUT => "PUT" | .HEAD => "HEAD" | .OPTIONS => "OPTIONS"

theorem method_case_sensitive : parseMethod "get" = none := rfl
theorem parseMethod_methodName (m : Method) :
    parseMethod (methodName m) = some m := by cases m <;> rfl

/-! ### Percent-decoding (bytes, UTF-8-validated) -/
def hexVal (c : Char) : Option Nat :=
  if '0'.toNat ≤ c.toNat ∧ c.toNat ≤ '9'.toNat then some (c.toNat - '0'.toNat)
  else if 'a'.toNat ≤ c.toNat ∧ c.toNat ≤ 'f'.toNat then some (c.toNat - 'a'.toNat + 10)
  else if 'A'.toNat ≤ c.toNat ∧ c.toNat ≤ 'F'.toNat then some (c.toNat - 'A'.toNat + 10)
  else none

/-- UTF-8 bytes of one char (raw chars re-encoded; whole component then
UTF-8-validated by `pctDecode`). -/
def charUtf8 (c : Char) : List UInt8 :=
  let n := c.toNat
  if n < 128 then [UInt8.ofNat n]
  else if n < 2048 then [UInt8.ofNat (192 + n / 64), UInt8.ofNat (128 + n % 64)]
  else if n < 65536 then [UInt8.ofNat (224 + n / 4096), UInt8.ofNat (128 + (n / 64) % 64), UInt8.ofNat (128 + n % 64)]
  else [UInt8.ofNat (240 + n / 262144), UInt8.ofNat (128 + (n / 4096) % 64), UInt8.ofNat (128 + (n / 64) % 64), UInt8.ofNat (128 + n % 64)]

/-- `%XX` → byte, `+` → space iff `plusAsSpace` (query only); bad/truncated
escape is `none`. Total: structural on the char list. -/
def pctBytes : Bool → List Char → Option (List UInt8)
  | _, [] => some []
  | q, '%' :: a :: b :: rest => match hexVal a, hexVal b with
      | some hi, some lo => (pctBytes q rest).map fun bs => UInt8.ofNat (hi * 16 + lo) :: bs
      | _, _ => none
  | _, '%' :: _ => none
  | q, '+' :: rest => (pctBytes q rest).map fun bs => (if q then 32 else 43 : UInt8) :: bs
  | q, c :: rest => (pctBytes q rest).map fun bs => charUtf8 c ++ bs

def pctDecode (plusAsSpace : Bool) (s : String) : Option String :=
  (pctBytes plusAsSpace s.toList).bind fun bs => String.fromUTF8? (ByteArray.mk bs.toArray)

/-! ### Request target -/
structure RequestTarget where
  path : String
  query : List (String × Option String)
deriving DecidableEq, Repr

/-- Split on the first `sep` only; `none` tail if absent. -/
def splitFirstChar (sep : Char) : List Char → List Char × Option (List Char)
  | [] => ([], none)
  | c :: rest => if c = sep then ([], some rest)
    else let p := splitFirstChar sep rest; (c :: p.1, p.2)

/-- Structural split on one char (cf. `Rc.HttpAuthz.splitSegsAux`). -/
def splitOnCharAux (sep : Char) : List Char → List Char → List String
  | [], cur => [String.ofList cur.reverse]
  | c :: rest, cur => if c = sep then (String.ofList cur.reverse) :: splitOnCharAux sep rest []
    else splitOnCharAux sep rest (c :: cur)

def splitOnChar (sep : Char) (s : String) : List String := splitOnCharAux sep s.toList []

def hasForbiddenTargetChar (c : Char) : Bool := decide (c.toNat ≤ 32 ∨ c.toNat = 127 ∨ c = '#')

def parseQueryPair (seg : String) : Option (String × Option String) :=
  if seg.isEmpty then none
  else let p := splitFirstChar '=' seg.toList
    if p.1.isEmpty then none
    else match pctDecode true (String.ofList p.1) with
      | none => none
      | some k => match p.2 with
        | none => some (k, none)
        | some vs => (pctDecode true (String.ofList vs)).map fun v => (k, some v)

/-- Empty query → `[]`; any empty `&`-segment is rejected via `parseQueryPair`. -/
def parseQuery (q : String) : Option (List (String × Option String)) :=
  if q.isEmpty then some [] else (splitOnChar '&' q).mapM parseQueryPair

/-- Origin-form target: raw path must start `/`; query `+` is space,
path `+` is literal. -/
def parseRequestTarget (s : String) : Option RequestTarget :=
  if s.toList.any hasForbiddenTargetChar then none
  else let p := splitFirstChar '?' s.toList
    match p.1 with
    | '/' :: _ => match pctDecode false (String.ofList p.1) with
        | none => none
        | some path => match p.2 with
          | none => some ⟨path, []⟩
          | some q => (parseQuery (String.ofList q)).map fun query => ⟨path, query⟩
    | _ => none

theorem parseTarget_total (s : String) :
    parseRequestTarget s = none ∨ ∃ t, parseRequestTarget s = some t := by
  cases h : parseRequestTarget s with
  | none => exact Or.inl rfl
  | some t => exact Or.inr ⟨t, rfl⟩
theorem pct_bad_rejected : parseRequestTarget "/%zz" = none := rfl
theorem pct_utf8_decoded : parseRequestTarget "/%C3%A9" = some ⟨"/é", []⟩ := by decide
theorem path_must_start_slash : parseRequestTarget "abc" = none := rfl
theorem query_shape :
    parseRequestTarget "/devices?a=1&b&c=" =
      some ⟨"/devices", [("a", some "1"), ("b", none), ("c", some "")]⟩ := rfl
theorem query_plus_is_space :
    parseRequestTarget "/s?q=a+b" = some ⟨"/s", [("q", some "a b")]⟩ := rfl
theorem query_double_amp_rejected : parseRequestTarget "/s?a=1&&b=2" = none := rfl

/-! ### Headers -/
structure Header where
  name : String
  value : String
deriving DecidableEq, Repr

def asciiLowerChar (c : Char) : Char :=
  if 'A'.toNat ≤ c.toNat ∧ c.toNat ≤ 'Z'.toNat then Char.ofNat (c.toNat + 32) else c

def asciiLower (s : String) : String := String.ofList (s.toList.map asciiLowerChar)

/-- Lowercase A–Z; accept `[a-z0-9-]` after lowering; reject the rest. -/
def headerNameChar (c : Char) : Option Char :=
  if 'A'.toNat ≤ c.toNat ∧ c.toNat ≤ 'Z'.toNat then some (asciiLowerChar c)
  else if ('a'.toNat ≤ c.toNat ∧ c.toNat ≤ 'z'.toNat) ∨ ('0'.toNat ≤ c.toNat ∧ c.toNat ≤ '9'.toNat) ∨ c = '-' then some c
  else none

def normalizeHeaderName (s : String) : Option String :=
  (s.toList.mapM headerNameChar).map String.ofList

def isOWS (c : Char) : Bool := decide (c = ' ' ∨ c = '\t')

def dropEndWhile (p : Char → Bool) (xs : List Char) : List Char :=
  (xs.reverse.dropWhile p).reverse

def trimOWS (s : String) : String :=
  String.ofList (dropEndWhile isOWS (s.toList.dropWhile isOWS))

def parseHeader (rawName rawValue : String) : Option Header :=
  match normalizeHeaderName rawName with
  | none => none
  | some name =>
      let v := trimOWS rawValue
      if name.isEmpty || 64 < name.toList.length || 8192 < v.toList.length ||
          rawValue.toList.any (fun c => decide (c = '\r' ∨ c = '\n'))
      then none else some ⟨name, v⟩

/-- At most 100 headers; duplicates kept in wire order. -/
def parseHeaders (raws : List (String × String)) : Option (List Header) :=
  if 100 < raws.length then none else raws.mapM fun p => parseHeader p.1 p.2

/-- First match wins; lookup name ASCII-lowercased first. -/
def getHeader (hs : List Header) (name : String) : Option String :=
  (hs.find? fun h => decide (h.name = asciiLower name)).map Header.value

theorem header_lowercases :
    parseHeaders [("Content-Type", "  text/html\t")] = some [⟨"content-type", "text/html"⟩] := rfl
theorem header_bad_name_rejected : parseHeaders [("Bad Name", "v")] = none := rfl
theorem header_crlf_rejected : parseHeaders [("x-a", "a\r\nb")] = none := rfl
theorem getHeader_first_wins :
    getHeader [⟨"x-a", "1"⟩, ⟨"x-a", "2"⟩] "X-A" = some "1" := rfl

/-! ### Whole request (body stays at shim boundary: size only) -/
structure HttpRequest where
  method : Method
  target : RequestTarget
  headers : List Header
  bodySize : Nat
deriving DecidableEq, Repr

def parseRequest (method target : String) (rawHeaders : List (String × String)) (bodySize : Nat) :
    Option HttpRequest :=
  match parseMethod method with
  | none => none
  | some m => match parseRequestTarget target with
    | none => none
    | some t => (parseHeaders rawHeaders).map fun hs => ⟨m, t, hs, bodySize⟩

theorem parseRequest_example :
    parseRequest "GET" "/api/v1/devices?x=1" [("Host", "rc")] 0 =
      some ⟨.GET, ⟨"/api/v1/devices", [("x", some "1")]⟩, [⟨"host", "rc"⟩], 0⟩ := rfl

/-! ### Routing (path-only, coarse; see docstring) -/
inductive ControlKind where
  | Challenge | Open | Pipe (id : String)
deriving DecidableEq, Repr

inductive Route where
  | Health | PublicPage (path : String) | ApiMe | ApiDevices
  | ApiDevice (id : String) | ApiProcesses (deviceId : String)
  | ApiEvents | ApiTokens | ApiControl (c : ControlKind)
  | NodeEnroll | NodeHeartbeat | NodeConnect
  | OAuthAuthorize | OAuthToken | OAuthRegister | Mcp
  | StaticAsset (name : String) | NotFound
deriving DecidableEq, Repr

def joinSlash : List String → String
  | [] => ""
  | [s] => s
  | s :: ss => s ++ "/" ++ joinSlash ss

/-- Segment matching reuses `Rc.HttpAuthz.segments`; captures are single
nonempty segments (except `StaticAsset`: joins the `assets/` rest, rejects
empty/`"."`/`".."` segments). -/
def routePath (path : String) : Route :=
  match Rc.HttpAuthz.segments path with
  | ["", "healthz"] => .Health
  | ["", "api", "v1", "health"] => .Health
  | ["", ""] => .PublicPage path
  | ["", "docs"] => .PublicPage path
  | ["", "docs", topic] => if topic.isEmpty then .NotFound else .PublicPage path
  | ["", "login"] => .PublicPage path
  | ["", "signup"] => .PublicPage path
  | ["", "api", "v1", "me"] => .ApiMe
  | ["", "api", "v1", "events"] => .ApiEvents
  | ["", "api", "v1", "devices"] => .ApiDevices
  | ["", "api", "v1", "devices", id] => if id.isEmpty then .NotFound else .ApiDevice id
  | ["", "api", "v1", "devices", id, "processes"] =>
      if id.isEmpty then .NotFound else .ApiProcesses id
  | ["", "api", "v1", "tokens"] => .ApiTokens
  | ["", "api", "v1", "tokens", id] => if id.isEmpty then .NotFound else .ApiTokens
  | ["", "api", "v1", "control", "challenge"] => .ApiControl .Challenge
  | ["", "api", "v1", "control", "open"] => .ApiControl .Open
  | ["", "api", "v1", "control", "pipe", id] =>
      if id.isEmpty then .NotFound else .ApiControl (.Pipe id)
  | ["", "api", "v1", "node", "enroll"] => .NodeEnroll
  | ["", "api", "v1", "node", "heartbeat"] => .NodeHeartbeat
  | ["", "api", "v1", "node", "connect"] => .NodeConnect
  | ["", "oauth", "authorize"] => .OAuthAuthorize
  | "" :: "oauth" :: "authorize" :: sub :: _ =>
      if sub.isEmpty then .NotFound else .OAuthAuthorize
  | ["", "oauth", "token"] => .OAuthToken
  | ["", "oauth", "register"] => .OAuthRegister
  | ["", "mcp"] => .Mcp
  | "" :: "assets" :: rest =>
      if rest.isEmpty || rest.any (fun s => decide (s.isEmpty ∨ s = "." ∨ s = ".."))
      then .NotFound else .StaticAsset (joinSlash rest)
  | _ => .NotFound

def route (req : HttpRequest) : Route := routePath req.target.path

theorem route_device_id_capture :
    route ⟨.GET, ⟨"/api/v1/devices/abc123", []⟩, [], 0⟩ = .ApiDevice "abc123" := rfl
theorem route_processes_capture :
    routePath "/api/v1/devices/abc123/processes" = .ApiProcesses "abc123" := rfl
theorem route_empty_capture_404 : routePath "/api/v1/devices/" = .NotFound := rfl
theorem route_unknown_404 :
    route ⟨.GET, ⟨"/definitely/not/a/route", []⟩, [], 0⟩ = .NotFound := rfl
theorem route_static_asset : routePath "/assets/app.js" = .StaticAsset "app.js" := rfl
theorem route_static_asset_traversal_404 :
    routePath "/assets/../secret.txt" = .NotFound := rfl
theorem route_control_pipe_capture :
    routePath "/api/v1/control/pipe/sess1" = .ApiControl (.Pipe "sess1") := rfl

/-! ### Unification mapping onto `Rc.HttpAuthz.RouteKind` -/
def toRouteKind : Route → Option Rc.HttpAuthz.RouteKind
  | .ApiMe => some .me | .ApiDevices => some .devices
  | .ApiDevice _ => some .device | .ApiProcesses _ => some .deviceProcesses
  | .ApiEvents => some .events | .ApiTokens => some .tokens
  | .ApiControl _ => some .control
  | _ => none

theorem toRouteKind_me : toRouteKind .ApiMe = some .me := rfl
theorem toRouteKind_health_none : toRouteKind .Health = none := rfl

end Rc.HttpParse
