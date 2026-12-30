import Rc.RealFFI
import Rc.Http
import Rc.Cli

/-!
# Rc.HttpClient: Pure-Lean HTTP/1.1 + OpenSSL TLS client over `RealFFI.httpExchange`

Typed URL parser, HTTP/1.1 serializer, chunked-transfer decoder, and
same-origin credential-preserving redirect follower. Plain HTTP is allowed
only to loopback hosts; cross-origin redirects strip sensitive headers.
-/
namespace Rc.HttpClient

structure ParsedUrl where
  useTls : Bool
  host : String
  port : Nat
  path : String

def hasCrlf (s : String) : Bool :=
  s.toList.any fun c => c == '\r' || c == '\n'

theorem hasCrlf_iff (s : String) :
    hasCrlf s = true ↔ ∃ c ∈ s.toList, c = '\r' ∨ c = '\n' := by
  simp [hasCrlf]

def isBadAuthorityChar (c : Char) : Bool :=
  c.toNat ≤ 32 || c.toNat == 127 || c == '@' || c == '\\'

def isBadPathChar (c : Char) : Bool :=
  c.toNat ≤ 32 || c.toNat == 127 || c == '\\'

def validPort (p : Nat) : Bool := 1 ≤ p && p ≤ 65535

def parsePortOpt (s : String) : Option Nat := do
  let p ← Cli.parseNatOpt s
  if validPort p then some p else none

def validPlainHost (h : String) : Bool :=
  !h.isEmpty && !(h.toList.any fun c =>
    isBadAuthorityChar c || c == '[' || c == ']' || c == '/')

/-- Parse authority into `(hostWithoutBrackets, port)`; rejects userinfo and junk. -/
def parseAuthority (auth : String) (defPort : Nat) : Option (String × Nat) :=
  if auth.startsWith "[" then
    match auth.splitOn "]" with
    | [hp, tail] =>
        let h := (hp.drop 1).toString
        if h.isEmpty || h.toList.any (fun c => c == '[' || isBadAuthorityChar c) then none
        else if tail.isEmpty then some (h, defPort)
        else if tail.startsWith ":" then (parsePortOpt (tail.drop 1).toString).map fun p => (h, p)
        else none
    | _ => none
  else
    match auth.splitOn ":" with
    | [h] => if validPlainHost h then some (h, defPort) else none
    | [h, ps] => if validPlainHost h then (parsePortOpt ps).map fun p => (h, p) else none
    | _ => none

/-- Split authority from path/query at first `/` or `?`. -/
def splitAtPath : List Char → List Char → List Char × List Char
  | [], acc => (acc.reverse, [])
  | cs@(c :: rest), acc =>
      if c == '/' || c == '?' then (acc.reverse, cs) else splitAtPath rest (c :: acc)

def parseUrl (url : String) : Option ParsedUrl := do
  let schemeOpt : Option (Bool × String) :=
    if url.startsWith "https://" then some (true, (url.drop 8).toString)
    else if url.startsWith "http://" then some (false, (url.drop 7).toString)
    else none
  let (tls, rest0) ← schemeOpt
  let rest := (rest0.splitOn "#").headD ""
  let (authCs, pathCs) := splitAtPath rest.toList []
  let auth := String.ofList authCs
  let rawPath := String.ofList pathCs
  let path := if rawPath.isEmpty then "/" else if rawPath.startsWith "/" then rawPath else "/" ++ rawPath
  if auth.isEmpty || path.toList.any isBadPathChar then none
  else do
    let (h, p) ← parseAuthority auth (if tls then 443 else 80)
    pure ⟨tls, h, p, path⟩

def hostForHeader (u : ParsedUrl) : String :=
  if u.host.toList.contains ':' then s!"[{u.host}]" else u.host

def hostHeader (u : ParsedUrl) : String :=
  let h := hostForHeader u
  if (u.useTls && u.port == 443) || (!u.useTls && u.port == 80) then h else s!"{h}:{u.port}"

def originOf (u : ParsedUrl) : String :=
  (if u.useTls then "https://" else "http://") ++ hostHeader u

def isLoopbackHost (h : String) : Bool :=
  let hl := Http.asciiLower h
  hl == "127.0.0.1" || hl == "localhost" || hl == "::1"

def insecureTransportAllowed (u : ParsedUrl) : Bool := u.useTls || isLoopbackHost u.host

theorem non_loopback_http_disallowed (u : ParsedUrl)
    (ht : u.useTls = false) (hl : isLoopbackHost u.host = false) :
    insecureTransportAllowed u = false := by
  simp [insecureTransportAllowed, ht, hl]

def sameOrigin (a b : ParsedUrl) : Bool :=
  a.useTls == b.useTls && a.host == b.host && a.port == b.port

def redirectPermitted (src dst : ParsedUrl) : Bool :=
  (!src.useTls || dst.useTls) && insecureTransportAllowed dst

theorem redirect_no_tls_downgrade (src dst : ParsedUrl)
    (h : redirectPermitted src dst = true) (hf : src.useTls = true) : dst.useTls = true := by
  simp [redirectPermitted, hf] at h
  exact h.1

def isSensitiveHeader (k : String) : Bool :=
  let kl := Http.asciiLower k
  kl == "cookie" || kl == "authorization" || kl == "proxy-authorization" ||
    kl == "set-cookie" || kl.startsWith "x-rc-"

def stripSensitiveHeaders (hs : List (String × String)) : List (String × String) :=
  hs.filter fun h => !isSensitiveHeader h.1

theorem stripSensitiveHeaders_clean (hs : List (String × String)) :
    ∀ h ∈ stripSensitiveHeaders hs, isSensitiveHeader h.1 = false := by
  intro h hh
  simp only [stripSensitiveHeaders, List.mem_filter, Bool.not_eq_true'] at hh
  exact hh.2

def dirOfPath (path : String) : String :=
  let p := (path.splitOn "?").headD "/"
  let dir := String.intercalate "/" (p.splitOn "/").dropLast
  if dir.isEmpty then "/" else dir ++ "/"

def resolveLocation (u : ParsedUrl) (loc : String) : Option ParsedUrl :=
  if loc.isEmpty || hasCrlf loc then none
  else if loc.startsWith "https://" || loc.startsWith "http://" then parseUrl loc
  else if loc.startsWith "//" then
    parseUrl ((if u.useTls then "https://" else "http://") ++ (loc.drop 2).toString)
  else if loc.startsWith "/" then parseUrl (originOf u ++ loc)
  else parseUrl (originOf u ++ dirOfPath u.path ++ loc)

def validHeader (h : String × String) : Bool :=
  !h.1.isEmpty && !hasCrlf h.1 && !hasCrlf h.2 &&
    !(h.1.toList.any fun c => c == ':' || c.toNat ≤ 32 || c.toNat == 127)

structure ClientResponse where
  status : Nat
  headers : List (String × String)
  body : ByteArray

def findHdrEnd (bs : ByteArray) : Option Nat :=
  let n := bs.size
  let rec go (i : Nat) : Option Nat :=
    if i + 4 > n then none
    else if bs.data.getD i 0 == 13 && bs.data.getD (i + 1) 0 == 10 &&
            bs.data.getD (i + 2) 0 == 13 && bs.data.getD (i + 3) 0 == 10 then some i
    else go (i + 1)
    termination_by n - i
  go 0

def parseHexNat (s : String) : Nat :=
  (Http.trimWs s).toList.foldl (fun acc c =>
    if '0' ≤ c ∧ c ≤ '9' then acc * 16 + (c.toNat - '0'.toNat)
    else if 'a' ≤ c ∧ c ≤ 'f' then acc * 16 + (10 + c.toNat - 'a'.toNat)
    else if 'A' ≤ c ∧ c ≤ 'F' then acc * 16 + (10 + c.toNat - 'A'.toNat)
    else acc) 0

def decodeChunked (bs : ByteArray) : ByteArray :=
  let n := bs.size
  let rec findCrLf (i : Nat) : Option Nat :=
    if i + 2 > n then none
    else if bs.data.getD i 0 == 13 && bs.data.getD (i + 1) 0 == 10 then some i
    else findCrLf (i + 1)
    termination_by n - i
  let rec go (pos : Nat) (acc : ByteArray) (fuel : Nat) : ByteArray :=
    match fuel with
    | 0 => acc
    | f + 1 =>
        match findCrLf pos with
        | none => acc
        | some eol =>
            let szStr := (String.fromUTF8? (bs.extract pos eol)).getD "0"
            let sz := parseHexNat ((szStr.splitOn ";").headD "0")
            if sz == 0 then acc
            else
              let dataStart := eol + 2
              let dataEnd := min n (dataStart + sz)
              go (min n (dataEnd + 2)) (acc ++ bs.extract dataStart dataEnd) f
  go 0 ByteArray.empty 4096

def parseResponse (raw : ByteArray) : Option ClientResponse := do
  let hdrEnd ← findHdrEnd raw
  let hdrStr ← String.fromUTF8? (raw.extract 0 hdrEnd)
  let lines := hdrStr.splitOn "\r\n"
  let statusLine ← lines.head?
  let status ← match statusLine.splitOn " " with
    | _ :: codeStr :: _ => Cli.parseNatOpt codeStr
    | _ => none
  let hdrs := lines.tail.filterMap fun line =>
    match line.splitOn ":" with
    | k :: rest => some (Http.asciiLower (Http.trimWs k), Http.trimWs (String.intercalate ":" rest))
    | _ => none
  let rawBody := raw.extract (hdrEnd + 4) raw.size
  let isChunked := hdrs.any fun h => h.1 == "transfer-encoding" && (Http.asciiLower h.2).startsWith "chunked"
  let body := if isChunked then decodeChunked rawBody else rawBody
  pure ⟨status, hdrs, body⟩

def requestRaw (method url : String) (body : ByteArray)
    (extraHeaders : List (String × String) := []) (maxRedirects : Nat := 5) :
    IO (Except String ClientResponse) := do
  if !extraHeaders.all validHeader then return .error "invalid_header"
  if hasCrlf method || hasCrlf url || method.toList.any (fun c => c.toNat ≤ 32 || c.toNat ≥ 127) then
    return .error "invalid_request"
  match parseUrl url with
  | none => pure (.error s!"invalid URL: {url}")
  | some u =>
      if !insecureTransportAllowed u then return .error "insecure_http_url"
      let hostHdr := hostHeader u
      let mut hdrs := s!"{method} {u.path} HTTP/1.1\r\nHost: {hostHdr}\r\nUser-Agent: rc-lean\r\nConnection: close\r\n"
      if body.size > 0 then hdrs := hdrs ++ s!"Content-Length: {body.size}\r\n"
      for (k, v) in extraHeaders do hdrs := hdrs ++ s!"{k}: {v}\r\n"
      hdrs := hdrs ++ "\r\n"
      match ← RealFFI.httpExchange u.host u.port.toUInt32 u.useTls (hdrs.toUTF8 ++ body) with
      | none => pure (.error s!"connection failed: {u.host}:{u.port}")
      | some raw =>
          match parseResponse raw with
          | none => pure (.error "malformed HTTP response")
          | some resp =>
              if resp.status == 301 || resp.status == 302 || resp.status == 307 || resp.status == 308 then
                match maxRedirects with
                | 0 => pure (.ok resp)
                | rem + 1 =>
                    match (resp.headers.find? fun h => h.1 == "location").map Prod.snd with
                    | none => pure (.ok resp)
                    | some loc =>
                        match resolveLocation u loc with
                        | some u2 =>
                            if redirectPermitted u u2 &&
                               (sameOrigin u u2 || method == "GET" || method == "HEAD") then
                              let nextHdrs := if sameOrigin u u2 then extraHeaders else stripSensitiveHeaders extraHeaders
                              requestRaw method (originOf u2 ++ u2.path) body nextHdrs rem
                            else pure (.ok resp)
                        | none => pure (.ok resp)
              else pure (.ok resp)
termination_by maxRedirects

def requestText (method url body : String) (extraHeaders : List (String × String) := []) :
    IO (Except String String) := do
  match ← requestRaw method url body.toUTF8 extraHeaders with
  | .error e => pure (.error e)
  | .ok r =>
      if 200 ≤ r.status && r.status < 300 then
        pure (.ok ((String.fromUTF8? r.body).getD ""))
      else pure (.error s!"HTTP {r.status}")

end Rc.HttpClient
