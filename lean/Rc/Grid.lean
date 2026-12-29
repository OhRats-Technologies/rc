/-!
# Rc.Grid: Bounds-safe 2D Cell-Grid buffer with dimming & run-length SGR ANSI
-/
namespace Rc.Grid

abbrev RGB := Nat × Nat × Nat

structure Style where
  fg : Option RGB := none
  bg : Option RGB := none
  bold : Bool := false
  dim : Bool := false
deriving DecidableEq, Repr

structure Cell where
  ch : Char := ' '
  st : Style := {}
deriving DecidableEq, Repr

structure Grid where
  cols : Nat
  rows : Nat
  cells : Array Cell

def Grid.mkBlank (cols rows : Nat) : Grid :=
  ⟨cols, rows, Array.replicate (cols * rows) {}⟩

def Grid.mkFilled (cols rows : Nat) (st : Style) : Grid :=
  ⟨cols, rows, Array.replicate (cols * rows) ⟨' ', st⟩⟩

def Grid.set (g : Grid) (x y : Nat) (ch : Char) (st : Style) : Grid :=
  if x < g.cols ∧ y < g.rows then
    let idx := y * g.cols + x
    if h : idx < g.cells.size then { g with cells := g.cells.set idx ⟨ch, st⟩ h }
    else g
  else g

def Grid.putText (g : Grid) (x y maxW : Nat) (s : String) (st : Style) : Grid :=
  let cs := s.toList.take maxW
  (cs.zip (List.range cs.length)).foldl (fun acc (c, i) => acc.set (x + i) y c st) g

/-- Write text clipped to `maxW`, appending `…` when truncated. -/
def Grid.putEllipsis (g : Grid) (x y maxW : Nat) (s : String) (st : Style) : Grid :=
  if maxW = 0 then g
  else if s.length ≤ maxW then g.putText x y maxW s st
  else if maxW = 1 then g.set x y '…' st
  else
    let clipped := String.ofList (s.toList.take (maxW - 1)) ++ "…"
    g.putText x y maxW clipped st

/-- Write styled spans sequentially left-to-right within `maxW`. -/
def Grid.putSpans (g : Grid) (x y maxW : Nat) (spans : List (String × Style)) : Grid :=
  (spans.foldl (fun (acc : Grid × Nat) (sp : String × Style) =>
    let (gr, used) := acc
    if used ≥ maxW then acc
    else
      let rem := maxW - used
      let gr' := gr.putText (x + used) y rem sp.1 sp.2
      (gr', used + min rem sp.1.length)) (g, 0)).1

def Grid.fillRect (g : Grid) (x y w h : Nat) (st : Style) : Grid :=
  (List.range h).foldl (fun acc dy =>
    (List.range w).foldl (fun a dx => a.set (x + dx) (y + dy) ' ' st) acc) g

def Grid.hLine (g : Grid) (x y w : Nat) (ch : Char) (st : Style) : Grid :=
  (List.range w).foldl (fun acc dx => acc.set (x + dx) y ch st) g

def Grid.vLine (g : Grid) (x y h : Nat) (ch : Char) (st : Style) : Grid :=
  (List.range h).foldl (fun acc dy => acc.set x (y + dy) ch st) g

def darkenRgb : Option RGB → Option RGB
  | none => none
  | some (r, g, b) => some (r / 2, g / 2, b / 2)

/-- Dim the entire canvas for modal backdrop contrast (OpenCode-style overlay). -/
def Grid.dimAll (g : Grid) : Grid :=
  { g with cells := g.cells.map fun c =>
      ⟨c.ch, { fg := darkenRgb c.st.fg, bg := darkenRgb c.st.bg, bold := false, dim := true }⟩ }

def sgrOf (st : Style) : String :=
  let b := if st.bold then ";1" else ""
  let d := if st.dim then ";2" else ""
  let f := match st.fg with | none => "" | some (r, g, bl) => s!";38;2;{r};{g};{bl}"
  let bg := match st.bg with | none => "" | some (r, g, bl) => s!";48;2;{r};{g};{bl}"
  s!"\x1b[0{b}{d}{f}{bg}m"

def Grid.toAnsi (g : Grid) : String :=
  let rowStrs := (List.range g.rows).map fun y =>
    let rec go (x : Nat) (prev : Option Style) (acc : String) : String :=
      if x ≥ g.cols then acc ++ "\x1b[0m"
      else
        let cell := g.cells.getD (y * g.cols + x) {}
        let acc := if prev = some cell.st then acc.push cell.ch
                   else (acc ++ sgrOf cell.st).push cell.ch
        go (x + 1) (some cell.st) acc
      termination_by g.cols - x
    go 0 none ""
  String.intercalate "\r\n" rowStrs

end Rc.Grid
