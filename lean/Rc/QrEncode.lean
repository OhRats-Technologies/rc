/-!
# Rc.QrEncode: Pure-Lean ISO 18004 QR Code encoder (Byte mode, EC Level L, V1–V8)

Generates real, camera-scannable QR codes with GF(256) Reed-Solomon error
correction, finder patterns, timing patterns, alignment patterns, mask 0, and
format bits (no external library). Rendered via Unicode half-blocks (`▀▄█ `)
with a 1-module light quiet zone.
-/
namespace Rc.QrEncode

/-- QR Version parameters for EC Level L (Byte mode, Versions 1..8):
`(ver, size, dataCodewords, ecPerBlock, blocks, alignPos)`. -/
structure QrVer where
  ver : Nat
  size : Nat
  dataBytes : Nat
  ecBytes : Nat
  align : List Nat
deriving DecidableEq

/-- Architectural ISO 18004 Table 7/9 specs (EC Level L, 1-block V1-V5, 2-block V6-V8). -/
def versions : List QrVer :=
  [ ⟨1, 21, 19,  7, []⟩
  , ⟨2, 25, 34, 10, [6, 18]⟩
  , ⟨3, 29, 55, 15, [6, 22]⟩
  , ⟨4, 33, 80, 20, [6, 26]⟩
  , ⟨5, 37, 108, 26, [6, 30]⟩
  , ⟨6, 41, 136, 18, [6, 34]⟩ -- 2 blocks of (68 data, 18 EC)
  , ⟨7, 45, 156, 20, [6, 22, 38]⟩ -- 2 blocks of (78 data, 20 EC)
  , ⟨8, 49, 194, 24, [6, 24, 42]⟩ ] -- 2 blocks of (97 data, 24 EC)

def pickVersion (byteLen : Nat) : Option QrVer :=
  versions.find? fun v => decide (byteLen + 2 ≤ v.dataBytes)

/-! ### GF(256) arithmetic (primitive polynomial 0x11d) -/

def gfMul (a b : Nat) : Nat :=
  (List.range 8).foldl (fun (acc : Nat × Nat × Nat) _ =>
    let (p, x, y) := acc
    let p := if y % 2 = 1 then p ^^^ x else p
    let x := x * 2
    let x := if x ≥ 256 then x ^^^ 0x11d else x
    (p, x, y / 2)) (0, a, b) |>.1

def rsGenPoly (ecLen : Nat) : List Nat :=
  (List.range ecLen).foldl (fun (acc : List Nat × Nat) _ =>
    let (poly, root) := acc
    let shifted := poly ++ [0]
    let scaled := 0 :: poly.map (gfMul · root)
    let next := (shifted.zip scaled).map fun p => p.1 ^^^ p.2
    (next, gfMul root 2)) ([1], 1) |>.1

def rsRemainder (data : List Nat) (ecLen : Nat) : List Nat :=
  let gen := rsGenPoly ecLen
  let init := data ++ List.replicate ecLen 0
  let rem := (List.range data.length).foldl (fun buf i =>
    let coef := buf.getD i 0
    if coef = 0 then buf
    else
      (List.range gen.length).foldl (fun b j =>
        let idx := i + j
        let cur := b.getD idx 0
        b.set idx (cur ^^^ gfMul (gen.getD j 0) coef)) buf) init
  rem.drop data.length

/-! ### Byte-mode bitstream + EC interleaving -/

def pushBits (acc : List Bool) (val width : Nat) : List Bool :=
  acc ++ (List.range width).map fun i => ((val >>> (width - 1 - i)) % 2) == 1

def bitsToBytes : List Bool → List Nat
  | b0 :: b1 :: b2 :: b3 :: b4 :: b5 :: b6 :: b7 :: rest =>
      let v := (if b0 then 128 else 0) + (if b1 then 64 else 0) + (if b2 then 32 else 0) +
               (if b3 then 16 else 0) + (if b4 then 8 else 0) + (if b5 then 4 else 0) +
               (if b6 then 2 else 0) + (if b7 then 1 else 0)
      v :: bitsToBytes rest
  | _ => []

def buildCodewords (v : QrVer) (payload : ByteArray) : List Nat :=
  let bits := pushBits [] 0x4 4 -- Byte mode indicator
  let bits := pushBits bits payload.size 8
  let bits := payload.data.toList.foldl (fun acc b => pushBits acc b.toNat 8) bits
  let maxBits := v.dataBytes * 8
  let termLen := min 4 (maxBits - min maxBits bits.length)
  let bits := bits ++ List.replicate termLen false
  let pad0 := (8 - bits.length % 8) % 8
  let bits := bits ++ List.replicate pad0 false
  let bytes := bitsToBytes bits
  let padCount := v.dataBytes - min v.dataBytes bytes.length
  let pads := (List.range padCount).map fun i => if i % 2 = 0 then 0xEC else 0x11
  let data := (bytes ++ pads).take v.dataBytes
  if v.ver ≤ 5 then
    data ++ rsRemainder data v.ecBytes
  else
    let half := v.dataBytes / 2
    let b1 := data.take half
    let b2 := data.drop half
    let e1 := rsRemainder b1 v.ecBytes
    let e2 := rsRemainder b2 v.ecBytes
    let interleave (x y : List Nat) : List Nat :=
      (x.zip y).flatMap fun p => [p.1, p.2]
    interleave b1 b2 ++ interleave e1 e2

/-! ### Matrix placement (0 = empty, 1 = light func, 2 = dark func, 3 = light data, 4 = dark data) -/

structure QrMat where
  sz : Nat
  cells : Array UInt8

def QrMat.get (m : QrMat) (x y : Nat) : UInt8 :=
  if x < m.sz ∧ y < m.sz then m.cells.getD (y * m.sz + x) 0 else 0

def QrMat.set (m : QrMat) (x y : Nat) (v : UInt8) : QrMat :=
  if x < m.sz ∧ y < m.sz then
    let idx := y * m.sz + x
    if h : idx < m.cells.size then { m with cells := m.cells.set idx v h } else m
  else m

def drawFinder (m : QrMat) (ox oy : Nat) : QrMat :=
  (List.range 7).foldl (fun acc dy =>
    (List.range 7).foldl (fun a dx =>
      let dark := dx = 0 ∨ dx = 6 ∨ dy = 0 ∨ dy = 6 ∨ (2 ≤ dx ∧ dx ≤ 4 ∧ 2 ≤ dy ∧ dy ≤ 4)
      a.set (ox + dx) (oy + dy) (if dark then 2 else 1)) acc) m

def drawSep (m : QrMat) (x y w h : Nat) : QrMat :=
  (List.range h).foldl (fun acc dy =>
    (List.range w).foldl (fun a dx => a.set (x + dx) (y + dy) 1) acc) m

def drawAlign (m : QrMat) (cx cy : Nat) : QrMat :=
  let sz := m.sz
  if (cx ≤ 8 ∧ cy ≤ 8) ∨ (cx + 8 ≥ sz ∧ cy ≤ 8) ∨ (cx ≤ 8 ∧ cy + 8 ≥ sz) then m
  else
    (List.range 5).foldl (fun acc dy =>
      (List.range 5).foldl (fun a dx =>
        let dark := dx = 0 ∨ dx = 4 ∨ dy = 0 ∨ dy = 4 ∨ (dx = 2 ∧ dy = 2)
        a.set (cx + dx - 2) (cy + dy - 2) (if dark then 2 else 1)) acc) m

/-- Format bits for EC Level L (01) + Mask 0 (000) = `0x77c4` (ISO 18004 Annex C). -/
def formatBitsL0 : Nat := 0x77c4

def placeFormat (m : QrMat) : QrMat :=
  let sz := m.sz
  let bit (i : Nat) : UInt8 := if ((formatBitsL0 >>> (14 - i)) % 2) = 1 then 2 else 1
  let m := (List.range 6).foldl (fun a i => a.set i 8 (bit i)) m
  let m := m.set 7 8 (bit 6) |>.set 8 8 (bit 7) |>.set 8 7 (bit 8)
  let m := (List.range 6).foldl (fun a i => a.set 8 (5 - i) (bit (9 + i))) m
  let m := (List.range 7).foldl (fun a i => a.set 8 (sz - 1 - i) (bit i)) m
  let m := m.set 8 (sz - 8) 2 -- dark module
  (List.range 8).foldl (fun a i => a.set (sz - 8 + i) 8 (bit (7 + i))) m

def placeVersionInfo (m : QrMat) (ver : Nat) : QrMat :=
  let bitsOpt := match ver with | 7 => some 0x07C94 | 8 => some 0x085BC | _ => none
  match bitsOpt with
  | none => m
  | some vb =>
      let sz := m.sz
      (List.range 18).foldl (fun a i =>
        let v : UInt8 := if ((vb >>> i) % 2) == 1 then 2 else 1
        let a := a.set (i / 3) (sz - 11 + i % 3) v
        a.set (sz - 11 + i % 3) (i / 3) v) m

def placeData (m : QrMat) (codewords : List Nat) : QrMat :=
  let bits := codewords.flatMap fun cw => (List.range 8).map fun i => ((cw >>> (7 - i)) % 2) == 1
  let sz := m.sz
  let rec goCol (col : Nat) (upward : Bool) (bitIdx : Nat) (mat : QrMat) : QrMat :=
    let c := if col = 6 then 5 else col
    let ys := if upward then (List.range sz).reverse else List.range sz
    let (mat', bIdx') := ys.foldl (fun (acc : QrMat × Nat) y =>
      let step (acc2 : QrMat × Nat) (x : Nat) : QrMat × Nat :=
        let (mt, bi) := acc2
        if mt.get x y ≠ 0 then acc2
        else
          let raw := bits.getD bi false
          let masked := if (x + y) % 2 = 0 then !raw else raw -- Mask 0
          (mt.set x y (if masked then 4 else 3), bi + 1)
      step (step acc c) (c - 1)) (mat, bitIdx)
    if h : c < 2 then mat' else goCol (c - 2) (!upward) bIdx' mat'
    termination_by col
    decreasing_by simp only [c] at h ⊢; split at h <;> split <;> omega
  goCol (sz - 1) true 0 m

/-- Encode `text` into a square boolean matrix (`true` = dark module). -/
def encodeMatrix (text : String) : Option (Nat × Array Bool) :=
  let bs := text.toUTF8
  (pickVersion bs.size).map fun v =>
    let sz := v.size
    let m : QrMat := ⟨sz, Array.replicate (sz * sz) 0⟩
    let m := drawFinder (drawFinder (drawFinder m 0 0) (sz - 7) 0) 0 (sz - 7)
    let m := drawSep m 0 7 8 1 |> (drawSep · 7 0 1 8)
    let m := drawSep m (sz - 8) 7 8 1 |> (drawSep · (sz - 8) 0 1 8)
    let m := drawSep m 0 (sz - 8) 8 1 |> (drawSep · 7 (sz - 8) 1 8)
    let m := (List.range (sz - 16)).foldl (fun a i =>
      let v : UInt8 := if i % 2 = 0 then 2 else 1
      (a.set (8 + i) 6 v).set 6 (8 + i) v) m
    let m := v.align.foldl (fun a cy => v.align.foldl (fun a2 cx => drawAlign a2 cx cy) a) m
    let m := placeFormat m
    let m := placeVersionInfo m v.ver
    let m := placeData m (buildCodewords v bs)
    (sz, m.cells.map fun c => decide (c = 2 ∨ c = 4))

/-- Render `text` as compact Unicode half-block rows (`▀`, `▄`, `█`, `' '`)
with a 1-module quiet zone (`true` = dark module, rendered inverted when fg=white/bg=black). -/
def renderHalfBlocks (text : String) : Option (List String) :=
  (encodeMatrix text).map fun (sz, mods) =>
    let q := 2
    let total := sz + 2 * q
    let isDark (x y : Nat) : Bool :=
      if q ≤ x ∧ x < q + sz ∧ q ≤ y ∧ y < q + sz then
        mods.getD ((y - q) * sz + (x - q)) false
      else false
    let rowCount := (total + 1) / 2
    (List.range rowCount).map fun r =>
      let yTop := 2 * r
      let yBot := 2 * r + 1
      String.ofList ((List.range total).map fun x =>
        -- Render light modules as foreground white (`█`/`▀`/`▄`) on dark background
        let topLight := !isDark x yTop
        let botLight := if yBot < total then !isDark x yBot else true
        match topLight, botLight with
        | true, true => '█'
        | true, false => '▀'
        | false, true => '▄'
        | false, false => ' ')

end Rc.QrEncode
