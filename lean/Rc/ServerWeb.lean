import Rc.Core
import Rc.Http
import Rc.Json
import Rc.Domain
import Rc.OAuthMcp

/-!
# Rc.ServerWeb: Shared HTTP/JSON/Hex helpers (OAuth token endpoint lives in Rc.ServerOAuth)
-/
namespace Rc.ServerWeb

def errJson (status : Nat) (msg : String) : Http.Response :=
  Http.jsonResponse status (Json.stringify (.obj [("error", .str msg)]))

def hexDecodeNibble (c : Char) : Option Nat :=
  if '0' ≤ c ∧ c ≤ '9' then some (c.toNat - '0'.toNat)
  else if 'a' ≤ c ∧ c ≤ 'f' then some (10 + c.toNat - 'a'.toNat)
  else if 'A' ≤ c ∧ c ≤ 'F' then some (10 + c.toNat - 'A'.toNat)
  else none

def hexDecodeChars : List Char → Option (List UInt8)
  | [] => some []
  | a :: b :: rest =>
      (hexDecodeNibble a).bind fun hi =>
        (hexDecodeNibble b).bind fun lo =>
          (hexDecodeChars rest).map fun tl => ((hi * 16 + lo).toUInt8) :: tl
  | _ => none

def hexDecode (s : String) : Option ByteArray :=
  (hexDecodeChars s.toList).map List.toByteArray

end Rc.ServerWeb
