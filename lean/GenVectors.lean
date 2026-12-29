import Rc.CryptoVerify
import Rc.Ed25519Verify
import Rc.Journal
import Rc.CronParser
import Rc.ProtocolFrames
import Rc.CborDecode
import Rc.UpdateAdmission

/-!
Golden-vector generator for the committed `Rc` pure core.

Prints ONE JSON object (to stdout) with sections `crypto`, `journal`,
`scheduler`, `protocol_frames`, `cbor`, `semver`, built from fixed,
controlled inputs only (no user input), so the hand-rolled JSON string
building below needs no general-purpose escaper beyond `jsonStr`
(quote/backslash/control escaping for the few strings we emit).

Crypto note: `Rc.FFI.sha256` is an axiom and is NONcomputable, so it
cannot be evaluated here (no sha256(""/"abc") vectors). The crypto
section instead uses pure computable pieces: the RFC 8032 TEST 1
`Ed25519Verify.verifyCore` result (digest supplied literally, as in
that module's theorem), the P-256 generator on-curve check, and the
hex of `CryptoVerify.be32Bytes gx`.

Run via `lean/scripts/gen-vectors.sh` (single timed `lake env lean`
run). The trailing `#eval main` makes plain `lake env lean
GenVectors.lean` emit the vectors; do not also pass `--run`.
-/

set_option maxRecDepth 100000

/-! ## Hand-rolled JSON helpers (controlled inputs only) -/

def jsonEscapeChar : Char → String
  | '"' => "\\\""
  | '\\' => "\\\\"
  | '\n' => "\\n"
  | '\r' => "\\r"
  | '\t' => "\\t"
  | c => String.ofList [c]

def jsonEscape (s : String) : String :=
  s.toList.foldl (fun acc c => acc ++ jsonEscapeChar c) ""

def jsonStr (s : String) : String :=
  "\"" ++ jsonEscape s ++ "\""

def jsonBool (b : Bool) : String :=
  if b then "true" else "false"

def joinComma : List String → String
  | [] => ""
  | [s] => s
  | s :: ss => s ++ "," ++ joinComma ss

def jsonNatList (xs : List Nat) : String :=
  "[" ++ joinComma (xs.map fun n => toString n) ++ "]"

/-! ## Crypto -/

def cryptoSection : String :=
  "{\"ed25519_rfc8032_test1_verifyCore\":"
    ++ jsonBool (Rc.Ed25519Verify.verifyCore Rc.Ed25519Verify.testPub
        Rc.Ed25519Verify.testSig Rc.Ed25519Verify.testDigest)
    ++ ",\"p256_generator_onCurve\":"
    ++ jsonBool (decide (Rc.CryptoVerify.onCurve Rc.CryptoVerify.gx
        Rc.CryptoVerify.gy))
    ++ ",\"p256_be32Bytes_gx_hex\":"
    ++ jsonStr (Rc.CryptoVerify.hexEncode
        (Rc.CryptoVerify.be32Bytes Rc.CryptoVerify.gx))
    ++ ",\"sha256\":\"dropped_axiom_noncomputable\"}"

/-! ## Journal -/

def bytesOfString (s : String) : List UInt8 :=
  s.toUTF8.data.toList

def streamName : Rc.Journal.Stream2 → String
  | .stdout => "stdout"
  | .stderr => "stderr"

def chunkJson (c : Rc.Journal.Chunk) : String :=
  "{\"stream\":" ++ jsonStr (streamName c.stream)
    ++ ",\"lo\":" ++ toString c.lo
    ++ ",\"data\":" ++ jsonNatList (c.data.map fun b => b.toNat) ++ "}"

def chunksJson (cs : List Rc.Journal.Chunk) : String :=
  "[" ++ joinComma (cs.map chunkJson) ++ "]"

def journalJson (j : Rc.Journal.Journal) : String :=
  "{\"next\":" ++ toString j.next
    ++ ",\"truncatedBefore\":" ++ toString j.truncatedBefore
    ++ ",\"limit\":" ++ toString j.limit
    ++ ",\"totalBytes\":" ++ toString (Rc.Journal.totalBytes j)
    ++ ",\"chunks\":" ++ chunksJson j.chunks ++ "}"

def readResultJson (r : Rc.Journal.ReadResult) : String :=
  "{\"nextCursor\":" ++ toString r.nextCursor
    ++ ",\"more\":" ++ jsonBool r.more
    ++ ",\"truncatedBefore\":" ++ toString r.truncatedBefore
    ++ ",\"chunks\":" ++ chunksJson r.chunks ++ "}"

/-- Basic scenario: "hello" on stdout, then " world" on stderr. -/
def jBasic : Rc.Journal.Journal :=
  Rc.Journal.append
    (Rc.Journal.append ⟨[], 0, 0, 1024⟩ .stdout (bytesOfString "hello"))
    .stderr (bytesOfString " world")

/-- Eviction scenario: limit 5, three appends ("hello", "!!!", "xy")
force front eviction (`truncatedBefore` advances to 5). -/
def jEvict : Rc.Journal.Journal :=
  Rc.Journal.append
    (Rc.Journal.append
      (Rc.Journal.append ⟨[], 0, 0, 5⟩ .stdout (bytesOfString "hello"))
      .stderr (bytesOfString "!!!"))
    .stdout (bytesOfString "xy")

def journalSection : String :=
  "{\"basic\":" ++ journalJson jBasic
    ++ ",\"basicReadFrom0\":" ++ readResultJson (Rc.Journal.read jBasic 0 100)
    ++ ",\"eviction\":" ++ journalJson jEvict
    ++ ",\"evictionReadFrom0\":" ++ readResultJson (Rc.Journal.read jEvict 0 100)
    ++ ",\"evictionReadPartial\":" ++ readResultJson (Rc.Journal.read jEvict 5 4)
    ++ "}"

/-! ## Scheduler / cron -/

def schedParsed : Option Rc.Scheduler.CronExpr :=
  Rc.CronParser.parseCron "*/15 0 1 jan sun"

def fieldMaskOf (o : Option Rc.Scheduler.CronExpr)
    (f : Rc.Scheduler.CronExpr → Nat) : Nat :=
  match o with
  | some e => f e
  | none => 0

/-- Set-bit positions of `mask` within `[lo, hi]`. -/
def bitsOfMask (mask lo hi : Nat) : List Nat :=
  (List.range 64).filter fun v =>
    decide (lo ≤ v ∧ v ≤ hi) && Nat.testBit mask v

/-- "*/15 * * * *" schedule definition, UTC (`⟨[]⟩` transitions),
used for the `nextOccurrence` vector at 2026-01-01T00:00:00Z. -/
def schedDef : Rc.Scheduler.ScheduleDef :=
  { id := "vec-sched"
    expr := (Rc.CronParser.parseCron "*/15 * * * *").getD ⟨0, 0, 0, 0, 0⟩
    tz := ⟨[]⟩
    enabled := true
    skipMisfire := false
    expiresAt := none }

def schedNextJson : String :=
  match Rc.Scheduler.nextOccurrence schedDef.id schedDef.expr schedDef.tz
      1767225600000 none with
  | none => "null"
  | some occ =>
      "{\"atMs\":" ++ toString occ.atMs
        ++ ",\"id\":" ++ jsonStr occ.id ++ "}"

/-- DOM∧DOW conjunction example expr from `Rc.CronParser`. -/
def schedDomDowExpr : Rc.Scheduler.CronExpr :=
  (Rc.CronParser.parseCron "0 0 1 * sun").getD ⟨0, 0, 0, 0, 0⟩

def schedulerSection : String :=
  "{\"cron\":\"*/15 0 1 jan sun\""
    ++ ",\"parsed\":" ++ jsonBool schedParsed.isSome
    ++ ",\"minuteMask\":"
    ++ toString (fieldMaskOf schedParsed Rc.Scheduler.CronExpr.minute)
    ++ ",\"minuteBits\":"
    ++ jsonNatList (bitsOfMask
        (fieldMaskOf schedParsed Rc.Scheduler.CronExpr.minute) 0 59)
    ++ ",\"hourBits\":"
    ++ jsonNatList (bitsOfMask
        (fieldMaskOf schedParsed Rc.Scheduler.CronExpr.hour) 0 23)
    ++ ",\"domBits\":"
    ++ jsonNatList (bitsOfMask
        (fieldMaskOf schedParsed Rc.Scheduler.CronExpr.dom) 1 31)
    ++ ",\"monthBits\":"
    ++ jsonNatList (bitsOfMask
        (fieldMaskOf schedParsed Rc.Scheduler.CronExpr.month) 1 12)
    ++ ",\"dowBits\":"
    ++ jsonNatList (bitsOfMask
        (fieldMaskOf schedParsed Rc.Scheduler.CronExpr.dow) 0 6)
    ++ ",\"matchesWall_2026_01_01\":"
    ++ jsonBool (Rc.Scheduler.matchesWall schedDomDowExpr ⟨2026, 1, 1, 0, 0⟩)
    ++ ",\"matchesWall_2026_01_04\":"
    ++ jsonBool (Rc.Scheduler.matchesWall schedDomDowExpr ⟨2026, 1, 4, 0, 0⟩)
    ++ ",\"nextOccurrence_after_1767225600000\":"
    ++ schedNextJson
    ++ "}"

/-! ## Protocol frames -/

def msg17000 : ByteArray :=
  (List.replicate 17000 (97 : UInt8)).toByteArray

def protocolFramesSection : String :=
  match Rc.ProtocolFrames.encode msg17000 with
  | none => "null"
  | some fs =>
      "{\"messageBytes\":17000"
        ++ ",\"fragmentCount\":" ++ toString fs.length
        ++ ",\"sizes\":"
        ++ jsonNatList (fs.map fun f => f.payload.size)
        ++ ",\"lastFlags\":["
        ++ joinComma (fs.map fun f => jsonBool f.last)
        ++ "]}"

/-! ## CBOR -/

def showValueFuel : Nat → Rc.CborDecode.Value → String
  | 0, _ => "deep"
  | _ + 1, Rc.CborDecode.Value.natVal n => "nat(" ++ toString n ++ ")"
  | _ + 1, Rc.CborDecode.Value.intVal i => "int(" ++ toString i ++ ")"
  | _ + 1, Rc.CborDecode.Value.bytesVal b =>
      "bytes(" ++ jsonNatList (b.data.toList.map fun x => x.toNat) ++ ")"
  | _ + 1, Rc.CborDecode.Value.textVal s => "text(\"" ++ s ++ "\")"
  | fuel + 1, Rc.CborDecode.Value.arrayVal vs =>
      "array([" ++ joinComma (vs.map (showValueFuel fuel)) ++ "])"
  | fuel + 1, Rc.CborDecode.Value.mapVal ps =>
      "map(["
        ++ joinComma (ps.map fun p =>
            showValueFuel fuel p.1 ++ "=>" ++ showValueFuel fuel p.2)
        ++ "])"

def showValue (v : Rc.CborDecode.Value) : String :=
  showValueFuel 32 v

def cborExampleJson (inp : List UInt8) : String :=
  "{\"input\":" ++ jsonNatList (inp.map fun b => b.toNat)
    ++ ",\"value\":"
    ++ (match Rc.CborDecode.decodeOne 32 inp with
        | none => "null"
        | some v => jsonStr (showValue v))
    ++ "}"

def cborInputs : List (List UInt8) :=
  [ [0x18, 0x2a], [0x20], [0x42, 0x01, 0x02], [0x62, 104, 105],
    [0x83, 1, 2, 3], [0xa1, 0x61, 97, 1] ]

def cborSection : String :=
  "[" ++ joinComma (cborInputs.map cborExampleJson) ++ "]"

/-! ## Semver / update admission -/

def orderingName : Ordering → String
  | .lt => "lt"
  | .eq => "eq"
  | .gt => "gt"

def semverOptionJson : Option Rc.UpdateAdmission.Semver → String
  | none => "null"
  | some v =>
      "[" ++ toString v.major ++ "," ++ toString v.minor ++ ","
        ++ toString v.patch ++ "]"

def semverParseExampleJson (s : String) : String :=
  "{\"input\":" ++ jsonStr s
    ++ ",\"parsed\":"
    ++ semverOptionJson (Rc.UpdateAdmission.parseSemver s)
    ++ "}"

def semverCompareExampleJson (a b : Rc.UpdateAdmission.Semver) : String :=
  "{\"a\":" ++ semverOptionJson (some a)
    ++ ",\"b\":" ++ semverOptionJson (some b)
    ++ ",\"compare\":"
    ++ jsonStr (orderingName (Rc.UpdateAdmission.compareSemver a b))
    ++ "}"

def semverSection : String :=
  "{\"parse\":["
    ++ joinComma (["1.2.3", "0.0.0", "10.20.300", "1.2", "1.2.3.4", "a.2.3"].map
        semverParseExampleJson)
    ++ "],\"compare\":["
    ++ joinComma
        [ semverCompareExampleJson ⟨1, 2, 3⟩ ⟨1, 3, 0⟩
        , semverCompareExampleJson ⟨2, 0, 0⟩ ⟨1, 9, 9⟩
        , semverCompareExampleJson ⟨1, 2, 3⟩ ⟨1, 2, 3⟩ ]
    ++ "]}"

/-! ## Main -/

def vectorsJson : String :=
  "{\n"
    ++ joinComma
        [ "\"crypto\":" ++ cryptoSection
        , "\"journal\":" ++ journalSection
        , "\"scheduler\":" ++ schedulerSection
        , "\"protocol_frames\":" ++ protocolFramesSection
        , "\"cbor\":" ++ cborSection
        , "\"semver\":" ++ semverSection ]
    ++ "\n}\n"

def main : IO Unit :=
  IO.println vectorsJson

#eval main
