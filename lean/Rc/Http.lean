import Rc.Core

/-!
# Rc.Http: Total HTTP/1.1 parser, response serializer, security headers, routing
-/
namespace Rc.Http

inductive Method where
  | GET | POST | DELETE | PUT | PATCH | OPTIONS
deriving DecidableEq, Repr

structure Request where
  method : Method
  path : String
  headers : List (String × String)
  body : String
deriving DecidableEq, Repr

structure Response where
  status : Nat
  headers : List (String × String)
  body : String
deriving DecidableEq, Repr

inductive Route where
  | index
  | pageDevices
  | pageDevice (deviceId : String)
  | pageAccess (wsId : String)
  | pageApi
  | pageMcp
  | pageAccount
  | pageSignup
  | tuiFrame
  | healthz
  | status
  | authSetupOptions
  | authSetupVerify
  | authSignupOptions
  | authSignupVerify
  | authLoginOptions
  | authLoginVerify
  | authLogout
  | authQrStart
  | authQrApprove
  | authQrPoll
  | enrollStart
  | enrollApprove
  | enrollPoll
  | apiMe
  | apiWorkspaces
  | apiWorkspace (wsId : String)
  | apiWorkspaceMembers (wsId : String)
  | apiDevices
  | apiDevice (deviceId : String)
  | apiProcesses (deviceId : String)
  | apiTokens
  | apiToken (keyId : String)
  | apiEvents
  | apiTerminal (deviceId : String)
  | nodeHeartbeat (deviceId : String)
  | nodeConnect (deviceId : String)
  | controlPipe (sessionId : String)
  | oauthMeta
  | oauthRegister
  | oauthAuthorize
  | oauthToken
  | oauthRevoke
  | mcp
  | notFound
deriving DecidableEq, Repr

def cspValue : String :=
  "default-src 'self'; " ++
  "script-src 'self' 'unsafe-inline' https://assets.ohrats.party https://challenges.cloudflare.com; " ++
  "style-src 'self' 'unsafe-inline' https://assets.ohrats.party https://fonts.googleapis.com; " ++
  "font-src 'self' https://fonts.gstatic.com https://assets.ohrats.party data:; " ++
  "img-src 'self' https://assets.ohrats.party data: blob:; " ++
  "connect-src 'self'; frame-src https://challenges.cloudflare.com; " ++
  "frame-ancestors 'none'; base-uri 'self'; object-src 'none'"

def securityHeaders : List (String × String) :=
  [ ("Content-Security-Policy", cspValue)
  , ("X-Frame-Options", "DENY")
  , ("X-Content-Type-Options", "nosniff")
  , ("Referrer-Policy", "no-referrer")
  , ("Permissions-Policy", "camera=(), microphone=(), geolocation=(), payment=(), usb=()") ]

def mkResponse (status : Nat) (extra : List (String × String)) (body : String) : Response :=
  ⟨status, extra ++ securityHeaders, body⟩

def jsonResponse (status : Nat) (body : String) (extra : List (String × String) := []) : Response :=
  mkResponse status (("Content-Type", "application/json") :: extra) body

theorem headers_always_present (status : Nat) (extra : List (String × String))
    (body : String) {h : String × String} (hh : h ∈ securityHeaders) :
    h ∈ (mkResponse status extra body).headers :=
  List.mem_append_right extra hh

def parseMethod : String → Option Method
  | "GET" => some .GET | "POST" => some .POST | "DELETE" => some .DELETE
  | "PUT" => some .PUT | "PATCH" => some .PATCH | "OPTIONS" => some .OPTIONS | _ => none

def stripQuery (target : String) : String :=
  String.ofList (target.toList.takeWhile fun c => c ≠ '?')

def splitCharAux (sep : Char) : List Char → List Char → List String → List String
  | [], cur, acc => (String.ofList cur.reverse :: acc).reverse
  | c :: cs, cur, acc =>
      if c = sep then splitCharAux sep cs [] (String.ofList cur.reverse :: acc)
      else splitCharAux sep cs (c :: cur) acc

def splitChar (sep : Char) (s : String) : List String :=
  splitCharAux sep s.toList [] []

def route (req : Request) : Route :=
  let p := stripQuery req.path
  if p = "/" then .index
  else if p = "/devices" then .pageDevices
  else if p = "/api" then .pageApi
  else if p = "/integrations/mcp" then .pageMcp
  else if p = "/account" then .pageAccount
  else if p = "/signup" then .pageSignup
  else if p = "/api/v1/tui" then .tuiFrame
  else if p = "/healthz" || p = "/api/v1/health" then .healthz
  else if p = "/api/v1/status" then .status
  else if p = "/api/v1/auth/setup/options" then .authSetupOptions
  else if p = "/api/v1/auth/setup/verify" then .authSetupVerify
  else if p = "/api/v1/auth/signup/options" then .authSignupOptions
  else if p = "/api/v1/auth/signup/verify" then .authSignupVerify
  else if p = "/api/v1/auth/login/options" then .authLoginOptions
  else if p = "/api/v1/auth/login/verify" then .authLoginVerify
  else if p = "/api/v1/auth/logout" then .authLogout
  else if p = "/api/v1/auth/qr/start" then .authQrStart
  else if p = "/api/v1/auth/qr/approve" then .authQrApprove
  else if p = "/api/v1/auth/qr/poll" then .authQrPoll
  else if p = "/api/v1/enroll/start" then .enrollStart
  else if p = "/api/v1/enroll/approve" then .enrollApprove
  else if p = "/api/v1/enroll/poll" then .enrollPoll
  else if p = "/api/v1/events" then .apiEvents
  else if p = "/api/v1/me" then .apiMe
  else if p = "/api/v1/workspaces" then .apiWorkspaces
  else if p = "/api/v1/devices" then .apiDevices
  else if p = "/api/v1/tokens" then .apiTokens
  else if p = "/.well-known/oauth-authorization-server" then .oauthMeta
  else if p = "/oauth/register" then .oauthRegister
  else if p = "/oauth/authorize" then .oauthAuthorize
  else if p = "/oauth/token" then .oauthToken
  else if p = "/oauth/revoke" then .oauthRevoke
  else if p = "/mcp" then .mcp
  else match splitChar '/' p with
    | ["", "devices", id] => if id.isEmpty then .notFound else .pageDevice id
    | ["", "workspaces", wsId, "access"] => if wsId.isEmpty then .notFound else .pageAccess wsId
    | ["", "api", "v1", "workspaces", wsId] => if wsId.isEmpty then .notFound else .apiWorkspace wsId
    | ["", "api", "v1", "workspaces", wsId, "members"] => if wsId.isEmpty then .notFound else .apiWorkspaceMembers wsId
    | ["", "api", "v1", "devices", id] => if id.isEmpty then .notFound else .apiDevice id
    | ["", "api", "v1", "processes", dev] => if dev.isEmpty then .notFound else .apiProcesses dev
    | ["", "api", "v1", "tokens", id] => if id.isEmpty then .notFound else .apiToken id
    | ["", "api", "v1", "terminal", dev] => if dev.isEmpty then .notFound else .apiTerminal dev
    | ["", "api", "v1", "node", "heartbeat", dev] => if dev.isEmpty then .notFound else .nodeHeartbeat dev
    | ["", "api", "v1", "node", "connect", dev] => if dev.isEmpty then .notFound else .nodeConnect dev
    | ["", "api", "v1", "control", "pipe", sid] => if sid.isEmpty then .notFound else .controlPipe sid
    | _ => .notFound

def queryParam (req : Request) (key : String) : Option String :=
  match splitChar '?' req.path with
  | _ :: qs :: _ =>
      (splitChar '&' qs).findSome? fun kv =>
        match splitChar '=' kv with
        | [k, v] => if k = key then some v else none
        | _ => none
  | _ => none

def statusReason : Nat → String
  | 101 => "Switching Protocols" | 200 => "OK" | 201 => "Created"
  | 301 => "Moved Permanently" | 302 => "Found"
  | 400 => "Bad Request" | 401 => "Unauthorized" | 403 => "Forbidden"
  | 404 => "Not Found" | 405 => "Method Not Allowed"
  | 409 => "Conflict" | 410 => "Gone" | _ => "Error"

def trimWs (s : String) : String :=
  let l := s.toList.dropWhile (fun c => c == ' ' || c == '\t' || c == '\r')
  String.ofList (l.reverse.dropWhile (fun c => c == ' ' || c == '\t' || c == '\r')).reverse

def asciiLower (s : String) : String :=
  String.ofList (s.toList.map fun c =>
    if 'A' ≤ c ∧ c ≤ 'Z' then Char.ofNat (c.toNat + 32) else c)

def getHeader (req : Request) (nameLower : String) : Option String :=
  (req.headers.find? fun h => decide (h.1 = nameLower)).map Prod.snd

def getCookie (req : Request) (name : String) : Option String :=
  (getHeader req "cookie").bind fun raw =>
    let parts := splitChar ';' raw
    parts.findSome? fun p =>
      match splitChar '=' (trimWs p) with
      | k :: v :: rest => if trimWs k = name then some (String.intercalate "=" (v :: rest)) else none
      | _ => none

def parseHeaderLine (line : String) : Option (String × String) :=
  match line.splitOn ":" with
  | k :: v :: rest =>
      some (asciiLower (trimWs k), trimWs (String.intercalate ":" (v :: rest)))
  | _ => none

def parseRequest (raw : String) : Option Request :=
  match raw.splitOn "\r\n\r\n" with
  | head :: bodyParts =>
      let body := String.intercalate "\r\n\r\n" bodyParts
      match head.splitOn "\r\n" with
      | reqLine :: hdrLines =>
          match reqLine.splitOn " " with
          | mStr :: target :: _ =>
              (parseMethod mStr).map fun m =>
                ⟨m, target, hdrLines.filterMap parseHeaderLine, body⟩
          | _ => none
      | [] => none
  | [] => none

def serialize (r : Response) : ByteArray :=
  let bodyBytes := r.body.toUTF8
  let hdrs := (r.headers.map fun h => h.1 ++ ": " ++ h.2 ++ "\r\n").foldl (· ++ ·) ""
  let head := s!"HTTP/1.1 {r.status} {statusReason r.status}\r\n" ++
    hdrs ++ s!"Content-Length: {bodyBytes.size}\r\nConnection: close\r\n\r\n"
  head.toUTF8 ++ bodyBytes

example : route ⟨.GET, "/healthz", [], ""⟩ = .healthz := rfl
example : route ⟨.GET, "/api/v1/status", [], ""⟩ = .status := rfl
example : route ⟨.GET, "/nope", [], ""⟩ = .notFound := rfl

end Rc.Http
