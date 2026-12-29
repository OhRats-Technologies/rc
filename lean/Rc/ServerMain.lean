import Rc.RealFFI
import Rc.ServerCore

/-!
# ServerMain: IO shell for `Rc.ServerCore` (thin, single-threaded)

Socket loop over the sibling-owned `Rc.RealFFI` extern table (exact
signatures as landed: `socketListen (port : UInt32) : IO (Option UInt32)`,
`socketAccept`, `socketRead … : IO (Option ByteArray)` (`none` = error),
`socketWrite … : IO Bool` (write-all contract), `fdClose`).

- Port: first CLI arg if it parses as a Nat ≤ 65535, else env `RC_PORT`,
  else 8080. Config: `mkServerConfig .devInsecure .unix … "/data"` with a
  raw-literal fallback (documented bypass; env→config wiring is TODO).
- Accept loop is **sequential/single-threaded**: one connection at a time,
  no keep-alive (`Connection: close`, fd closed after each response).
  `socketAccept = none` exits the loop (no retry/backoff v1). Slow-loris
  exposure is accepted for v1; concurrency is a shim TODO.
- Read loop accumulates until the `\r\n\r\n` header terminator, EOF/error,
  or a 1 MiB cap (`maxRequestBytes`); cap-without-terminator ⇒ `431`,
  EOF-mid-headers/invalid UTF-8/parse failure ⇒ `400` (all via
  `Rc.ServerCore` header-uniform responses). Go's 49 KiB-class hand-rolled
  caps are not copied; 1 MiB is the documented shim wire-size boundary.
- Request bodies are **not retained or consumed v1**: parsing stops at the
  header terminator, body bytes already buffered are counted
  approximately (`bodySize`, char count) and discarded; Content-Length
  framing/TLS/keep-alive belong to the composition step. Closing the
  connection after the response is what makes this safe-ish today.
- **Principal wiring honesty**: no cookie session, API-key, or node-PoP
  authentication is extracted yet. Every request is passed to
  `ServerCore.handleRequest` as a guest session (`session "guest" viewer`,
  `wsRole viewer`): read-scoped gated routes pass, mutations/tokens deny
  `403`. `devBypass` is deliberately NOT used — `true` must never ship
  (see `Rc.HttpAuthz`), `false` would 403 every gated route. TODO(auth):
  session-cookie lookup → session principal, API-key scopes → apiKey
  principal, signed node routes → node principal.
- Serialization adds `Content-Length` + `Connection: close` at the wire
  layer (core headers unchanged). `socketWrite` is write-all per the
  RealFFI contract, so one call per response.

`partial def`s here are the IO shell only; the pure core stays total.
Run target: native build linking `lean/shim/rc_shim.c`; in the
interpreter the RealFFI fallbacks fail closed (`socketListen = none`).
-/
namespace ServerMain

def maxRequestBytes : Nat := 1048576
def readChunkSize : UInt32 := 16384
def defaultPortNat : Nat := 8080

/-! ### Small pure helpers (parsing the wire text) -/

def parseNatStep (acc : Option Nat) (c : Char) : Option Nat :=
  acc.bind fun n =>
    if '0'.toNat ≤ c.toNat ∧ c.toNat ≤ '9'.toNat
    then some (n * 10 + (c.toNat - '0'.toNat)) else none

def parseNat (s : String) : Option Nat :=
  if s.isEmpty then none else s.toList.foldl parseNatStep (some 0)

def resolvePortNat (args : List String) (envPort : Option String) : Nat :=
  match args.head?.bind parseNat with
  | some p => if p ≤ 65535 then p else defaultPortNat
  | none =>
    match envPort.bind parseNat with
    | some p => if p ≤ 65535 then p else defaultPortNat
    | none => defaultPortNat

/-- Char index of the first `\r\n\r\n` header terminator, if present. -/
def findHeaderEndAux : Nat → List Char → Option Nat
  | _, [] => none
  | i, '\r' :: '\n' :: '\r' :: '\n' :: _ => some i
  | i, _ :: rest => findHeaderEndAux (i + 1) rest

def findHeaderEnd (cs : List Char) : Option Nat := findHeaderEndAux 0 cs

def bytesHasHeaderEnd (b : ByteArray) : Bool :=
  match String.fromUTF8? b with
  | some s => (findHeaderEnd s.toList).isSome
  | none => false

def stripCR (l : String) : String :=
  String.ofList (Rc.HttpParse.dropEndWhile (fun c => decide (c = '\r')) l.toList)

def requestLines (s : String) : List String :=
  (Rc.HttpParse.splitOnChar '\n' s).map stripCR

/-- `METHOD SP TARGET SP VERSION` → `(method, target)`; version ignored v1. -/
def parseRequestLine (l : String) : Option (String × String) :=
  match Rc.HttpParse.splitOnChar ' ' l with
  | m :: t :: _ => some (m, t)
  | _ => none

/-- Every header line must contain `:`; one bad line fails the request. -/
def parseHeaderLines (lines : List String) : Option (List (String × String)) :=
  lines.mapM fun l =>
    match Rc.HttpParse.splitFirstChar ':' l.toList with
    | (nameChars, some valueChars) =>
        some (String.ofList nameChars, String.ofList valueChars)
    | _ => none

/-- Minimal wire parse → `HttpParse.HttpRequest` (body bytes discarded v1;
`bodySize` is the buffered char count past the header terminator). -/
def parseHttpRequest (s : String) : Option Rc.HttpParse.HttpRequest := do
  let lines := requestLines s
  let reqLine ← lines.head?.bind parseRequestLine
  let headerLines := lines.tail.takeWhile fun l => decide (l ≠ "")
  let rawHeaders ← parseHeaderLines headerLines
  let bodySize := match findHeaderEnd s.toList with
    | some i => s.toList.length - (i + 4)
    | none => 0
  Rc.HttpParse.parseRequest reqLine.1 reqLine.2 rawHeaders bodySize

/-! ### Serialization -/

def reasonPhrase : Nat → String
  | 200 => "OK" | 400 => "Bad Request" | 403 => "Forbidden"
  | 404 => "Not Found" | 431 => "Request Header Fields Too Large"
  | 501 => "Not Implemented" | _ => ""

def serializeResponse (r : Rc.ServerCore.ServerResponse) : ByteArray :=
  let bodyBytes := r.body.toUTF8
  let head := "HTTP/1.1 " ++ toString r.status ++ " " ++ reasonPhrase r.status ++ "\r\n"
    ++ (r.headers.map fun h => h.1 ++ ": " ++ h.2 ++ "\r\n").foldl (· ++ ·) ""
    ++ "Content-Length: " ++ toString bodyBytes.size ++ "\r\n"
    ++ "Connection: close\r\n\r\n"
  ByteArray.append head.toUTF8 bodyBytes

/-! ### Config + principal (see header honesty notes) -/

def defaultCfg : Rc.Config.ServerConfig :=
  match Rc.Config.mkServerConfig .devInsecure .unix none none false false none none "/data" with
  | some c => c
  | none => ⟨.devInsecure, none, none, false, false, none, none, "/data"⟩

def guestPrincipal : Rc.HttpAuthz.Principal := .session "guest" .viewer

/-! ### IO loop -/

/-- Accumulate until header terminator, EOF/error (`none`/empty read), cap. -/
partial def readRequest (fd : UInt32) (acc : ByteArray) : IO ByteArray := do
  if bytesHasHeaderEnd acc || maxRequestBytes ≤ acc.size then pure acc
  else match ← Rc.RealFFI.socketRead fd readChunkSize with
    | none => pure acc
    | some chunk =>
        if decide (chunk.size = 0) then pure acc
        else readRequest fd (ByteArray.append acc chunk)

def writeResponse (conn : UInt32) (r : Rc.ServerCore.ServerResponse) : IO Unit := do
  let _written ← Rc.RealFFI.socketWrite conn (serializeResponse r)
  pure ()

partial def handleConn (cfg : Rc.Config.ServerConfig) (conn : UInt32) : IO Unit := do
  let acc ← readRequest conn (ByteArray.mk #[])
  match String.fromUTF8? acc with
  | none => writeResponse conn Rc.ServerCore.badRequest
  | some s => match findHeaderEnd s.toList with
    | none =>
        if maxRequestBytes ≤ acc.size
        then writeResponse conn Rc.ServerCore.headersTooLarge
        else writeResponse conn Rc.ServerCore.badRequest
    | some _ => match parseHttpRequest s with
      | none => writeResponse conn Rc.ServerCore.badRequest
      | some req =>
          writeResponse conn
            (Rc.ServerCore.handleRequest cfg guestPrincipal .viewer req)

/-- Sequential accept loop; `socketAccept = none` exits (documented v1). -/
partial def serveLoop (cfg : Rc.Config.ServerConfig) (listenFd : UInt32) : IO Unit :=
  Rc.RealFFI.socketAccept listenFd >>= fun accepted =>
    match accepted with
    | none => pure ()
    | some conn =>
        handleConn cfg conn >>= fun _ =>
          Rc.RealFFI.fdClose conn >>= fun _ => serveLoop cfg listenFd

end ServerMain

/-- Server entry, called by `rc serve` in `Main` (single-binary
dispatch; there is no separate server binary). Root namespace. -/
def serveMain (args : List String) : IO UInt32 := do
  let envPort ← IO.getEnv "RC_PORT"
  let port := UInt32.ofNat (ServerMain.resolvePortNat args envPort)
  match ← Rc.RealFFI.socketListen port with
  | none => do
      IO.eprintln "rc-server: socketListen failed"
      pure 1
  | some fd => do
      IO.println "rc-server: listening (single-threaded, guest principal v1)"
      ServerMain.serveLoop ServerMain.defaultCfg fd
      pure 0
