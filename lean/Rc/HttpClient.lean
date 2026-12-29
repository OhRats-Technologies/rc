import Rc.RealFFI
import Rc.Http
import Rc.Cli

/-!
# Rc.HttpClient: Pure-Lean HTTP/1.1 + OpenSSL TLS client over `RealFFI.httpExchange`

Replaces `curl` shell-outs in `Rc.Upgrade` and `Rc.NodeClient` with a typed Lean
URL parser, HTTP/1.1 serializer, chunked-transfer decoder, and redirect follower.
-/
namespace Rc.HttpClient

structure ParsedUrl where
  useTls : Bool
  host : String
  port : Nat
  path : String

def parseUrl (url : String) : Option ParsedUrl :=
  let (tls, rest) :=
    if url.startsWith "https://" then (true, (url.drop 8).toString)
    else if url.startsWith "http://" then (false, (url.drop 7).toString)
    else (false, "")
  if rest.isEmpty then none
  else
    let (hostPort, path) := match rest.splitOn "/" with
      | [] => ("", "/")
      | hp :: segs => (hp, "/" ++ String.intercalate "/" segs)
    match hostPort.splitOn ":" with
    | [h, pStr] => (Cli.parseNatOpt pStr).map fun p => ⟨tls, h, p, path⟩
    | [h] => some ⟨tls, h, if tls then 443 else 80, path⟩
    | _ => none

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
  match parseUrl url with
  | none => pure (.error s!"invalid URL: {url}")
  | some u =>
      let hostHdr := if (u.useTls && u.port == 443) || (!u.useTls && u.port == 80) then u.host else s!"{u.host}:{u.port}"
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
              if (resp.status == 301 || resp.status == 302 || resp.status == 307 || resp.status == 308) then
                match maxRedirects with
                | 0 => pure (.ok resp)
                | rem + 1 =>
                    match (resp.headers.find? fun h => h.1 == "location").map Prod.snd with
                    | some loc => requestRaw method loc body extraHeaders rem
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
