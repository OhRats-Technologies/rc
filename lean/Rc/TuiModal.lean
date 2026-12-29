import Rc.Grid
import Rc.TuiTheme
import Rc.QrEncode

/-!
# Rc.TuiModal: Centered dimmed modals (Pair + real ISO QR, Computers Picker, Command Palette, Help)
-/
namespace Rc.TuiModal

open Rc.Grid (Grid Style)
open Rc.TuiTheme

structure DeviceView where
  id : String
  name : String
  os : String
  online : Bool
  isLocal : Bool
deriving DecidableEq, Repr

structure SlashCmd where
  cmd : String
  desc : String
deriving DecidableEq, Repr

def slashCommands : List SlashCmd :=
  [ ⟨"/devices", "Switch target computer"⟩
  , ⟨"/pair",    "Pair another device (QR + link)"⟩
  , ⟨"/stop",    "Stop selected session"⟩
  , ⟨"/clear",   "Clear exited sessions"⟩
  , ⟨"/help",    "Show keyboard shortcuts"⟩
  , ⟨"/quit",    "Exit RC"⟩ ]

def strLower (s : String) : String :=
  String.ofList (s.toList.map fun c =>
    if 'A' ≤ c ∧ c ≤ 'Z' then Char.ofNat (c.toNat + 32) else c)

def containsSub (hay needle : String) : Bool :=
  if needle.isEmpty then true
  else
    let hl := (strLower hay).toList
    let nl := (strLower needle).toList
    let rec go : List Char → Bool
      | [] => false
      | c :: cs => if (c :: cs).take nl.length == nl then true else go cs
    go hl

def filterSlash (query : String) : List SlashCmd :=
  slashCommands.filter fun sc => containsSub sc.cmd query || containsSub sc.desc query

def filterDevices (devs : List DeviceView) (query : String) : List DeviceView :=
  devs.filter fun d => containsSub d.name query || containsSub d.os query || containsSub d.id query

def wrapText (s : String) : Nat → List String
  | 0 => []
  | w' + 1 =>
    let rec go (cs : List Char) : List String :=
      if h : cs.isEmpty then []
      else String.ofList (cs.take (w' + 1)) :: go (cs.drop (w' + 1))
      termination_by cs.length
      decreasing_by
        have hne : 0 < cs.length := List.length_pos_iff.mpr (by simpa using h)
        simp [List.length_drop]; omega
    go s.toList

def isLoopbackUrl (url : String) : Bool :=
  containsSub url "127.0.0.1" || containsSub url "localhost" || containsSub url "[::1]"

def drawCardFrame (base : Grid) (cardW cardH : Nat) (title : String)
    (footerLeft : List (String × Style)) (footerRight : String) : Grid × Nat × Nat :=
  let g := base.dimAll
  let cw := min cardW (g.cols - min g.cols 4)
  let ch := min cardH (g.rows - min g.rows 2)
  let x0 := (g.cols - cw) / 2
  let y0 := (g.rows - ch) / 2
  let inset := 3
  let innerW := cw - min cw (inset * 2)
  let g := g.fillRect x0 y0 cw ch { bg := bgPanel }
  let g := g.vLine x0 y0 ch '┃' { fg := cAccent, bg := bgPanel }
  let g := g.putText (x0 + inset) (y0 + 1) (innerW - 4) title { fg := cInk, bg := bgPanel, bold := true }
  let g := g.putText (x0 + cw - inset - 3) (y0 + 1) 3 "esc" { fg := cMuted, bg := bgPanel }
  let fy := y0 + ch - 1
  let g := g.fillRect x0 fy cw 1 { bg := bgRaised }
  let g := g.set x0 fy '╹' { fg := cAccent, bg := bgRaised }
  let g := g.putSpans (x0 + inset) fy (innerW - min innerW (footerRight.length + 2)) footerLeft
  let rx := x0 + cw - inset - min innerW footerRight.length
  let g := g.putText rx fy innerW footerRight { fg := cMuted, bg := bgRaised }
  (g, x0, y0)

def renderPairModal (base : Grid) (uri : String) : Grid :=
  let qrRows := (QrEncode.renderHalfBlocks uri).getD []
  let qrW := match qrRows with | r :: _ => r.length | [] => 0
  let qrH := qrRows.length
  let twoCol := base.cols ≥ qrW + 38 && qrW > 0
  let cardW := if twoCol then min (base.cols - 4) (qrW + 38) else min 68 (base.cols - 4)
  let cardH := max 12 (min (base.rows - 2) (max (qrH + 5) 14))
  let fl : List (String × Style) :=
    [ ("c", { fg := cSub, bg := bgRaised }), (" copy  ", { fg := cMuted, bg := bgRaised })
    , ("esc", { fg := cSub, bg := bgRaised }), (" close", { fg := cMuted, bg := bgRaised }) ]
  let (g, x0, y0) := drawCardFrame base cardW cardH "Pair" fl "QR"
  let cw := min cardW (base.cols - min base.cols 4)
  let leftW := if twoCol then cw - qrW - 8 else cw - 6
  let g := g.putEllipsis (x0 + 3) (y0 + 3) leftW "Scan or open on a device:" { fg := cMuted, bg := bgPanel }
  let wrapped := wrapText uri (max 12 leftW)
  let g := (wrapped.take 5 |>.zip (List.range (min wrapped.length 5))).foldl
    (fun (acc : Grid) (p : String × Nat) =>
      acc.putEllipsis (x0 + 3) (y0 + 5 + p.2) leftW p.1 { fg := cAccent, bg := bgPanel }) g
  let warnY := y0 + 6 + min wrapped.length 5
  let g := if isLoopbackUrl uri then
      let g := g.putEllipsis (x0 + 3) warnY leftW "⚠ Loopback only (localhost)" { fg := cAmber, bg := bgPanel }
      g.putEllipsis (x0 + 3) (warnY + 1) leftW "Set RC_URL or --public" { fg := cMuted, bg := bgPanel }
    else g
  if twoCol then
    let qx := x0 + cw - qrW - 3
    let qrSt : Style := { fg := some (244, 244, 246), bg := some (14, 14, 16) }
    (qrRows.take (cardH - 5) |>.zip (List.range (min qrRows.length (cardH - 5)))).foldl
      (fun (acc : Grid) (p : String × Nat) => acc.putText qx (y0 + 3 + p.2) qrW p.1 qrSt) g
  else g

def renderDevicesModal (base : Grid) (devs : List DeviceView) (activeId query : String)
    (cursor : Nat) : Grid :=
  let filtered := filterDevices devs query
  let cardW := min 64 (base.cols - min base.cols 6)
  let cardH := max 11 (min (base.rows - 4) (filtered.length + 8))
  let fl : List (String × Style) :=
    [ ("↑↓", { fg := cSub, bg := bgRaised }), (" select  ", { fg := cMuted, bg := bgRaised })
    , ("enter", { fg := cSub, bg := bgRaised }), (" switch  ", { fg := cMuted, bg := bgRaised })
    , ("esc", { fg := cSub, bg := bgRaised }), (" close", { fg := cMuted, bg := bgRaised }) ]
  let (g, x0, y0) := drawCardFrame base cardW cardH "Computers" fl s!"{filtered.length}/{devs.length}"
  let cw := min cardW (base.cols - min base.cols 4)
  let innerW := cw - min cw 6
  let qText := if query.isEmpty then "Search computers…" else query ++ "█"
  let qCol := if query.isEmpty then cFaint else cInk
  let g := g.putText (x0 + 3) (y0 + 3) 2 "⌕" { fg := cAccent, bg := bgPanel }
  let g := g.putEllipsis (x0 + 5) (y0 + 3) (innerW - 2) qText { fg := qCol, bg := bgPanel }
  let maxRows := cardH - min cardH 7
  if filtered.isEmpty then
    g.putEllipsis (x0 + 3) (y0 + 5) innerW "No matching computers" { fg := cFaint, bg := bgPanel }
  else
    (filtered.take maxRows |>.zip (List.range (min filtered.length maxRows))).foldl
      (fun (acc : Grid) (p : DeviceView × Nat) =>
        let (d, i) := p
        let y := y0 + 5 + i
        let sel := i = cursor
        let rbg := if sel then bgRaised else bgPanel
        let acc := acc.fillRect (x0 + 1) y (cw - 1) 1 { bg := rbg }
        let acc := if sel then acc.set x0 y '┃' { fg := cAccent, bg := rbg } else acc
        let dotCol := if d.online then cMint else cFaint
        let acc := acc.set (x0 + 3) y (if d.online then '●' else '○') { fg := dotCol, bg := rbg }
        let badge := (if d.isLocal then "this machine" else d.os) ++ (if d.id = activeId then " ✓" else "")
        let acc := acc.putEllipsis (x0 + 5) y (innerW - min innerW (badge.length + 3)) d.name
          { fg := if sel then cInk else cSub, bg := rbg, bold := sel }
        acc.putText (x0 + cw - 3 - badge.length) y badge.length badge
          { fg := if d.id = activeId then cMint else cMuted, bg := rbg }) g

def renderPaletteModal (base : Grid) (query : String) (cursor : Nat) : Grid :=
  let filtered := filterSlash query
  let cardW := min 64 (base.cols - min base.cols 6)
  let cardH := max 11 (min (base.rows - 4) (filtered.length + 8))
  let fl : List (String × Style) :=
    [ ("↑↓", { fg := cSub, bg := bgRaised }), (" select  ", { fg := cMuted, bg := bgRaised })
    , ("enter", { fg := cSub, bg := bgRaised }), (" run  ", { fg := cMuted, bg := bgRaised })
    , ("esc", { fg := cSub, bg := bgRaised }), (" close", { fg := cMuted, bg := bgRaised }) ]
  let (g, x0, y0) := drawCardFrame base cardW cardH "Commands" fl "ctrl+p"
  let cw := min cardW (base.cols - min base.cols 4)
  let innerW := cw - min cw 6
  let qText := if query.isEmpty then "Search commands…" else query ++ "█"
  let g := g.putText (x0 + 3) (y0 + 3) 2 "⌕" { fg := cAccent, bg := bgPanel }
  let g := g.putEllipsis (x0 + 5) (y0 + 3) (innerW - 2) qText { fg := if query.isEmpty then cFaint else cInk, bg := bgPanel }
  let maxRows := cardH - min cardH 7
  (filtered.take maxRows |>.zip (List.range (min filtered.length maxRows))).foldl
    (fun (acc : Grid) (p : SlashCmd × Nat) =>
      let (sc, i) := p
      let y := y0 + 5 + i
      let sel := i = cursor
      let rbg := if sel then bgRaised else bgPanel
      let acc := acc.fillRect (x0 + 1) y (cw - 1) 1 { bg := rbg }
      let acc := if sel then acc.set x0 y '┃' { fg := cAccent, bg := rbg } else acc
      let acc := acc.putText (x0 + 3) y 12 sc.cmd { fg := if sel then cInk else cSub, bg := rbg, bold := sel }
      acc.putEllipsis (x0 + 15) y (innerW - min innerW 13) sc.desc { fg := if sel then cSub else cMuted, bg := rbg }) g

def renderHelpModal (base : Grid) : Grid :=
  let fl : List (String × Style) :=
    [ ("esc", { fg := cSub, bg := bgRaised }), (" close", { fg := cMuted, bg := bgRaised }) ]
  let (g, x0, y0) := drawCardFrame base 60 15 "Help" fl "RC"
  let rows : List (String × Style) :=
    [ ("/  or  ctrl+p    Slash commands & palette", { fg := cSub })
    , ("tab  or  d       Switch target computer", { fg := cSub })
    , ("n                Run command on target", { fg := cSub })
    , ("↑ / ↓   j / k    Select session", { fg := cSub })
    , ("x                Stop selected session", { fg := cSub })
    , ("p                Pair another device (QR)", { fg := cSub })
    , ("q  or  ctrl+c    Quit", { fg := cSub }) ]
  (rows.zip (List.range rows.length)).foldl (fun (acc : Grid) (p : (String × Style) × Nat) =>
    acc.putEllipsis (x0 + 3) (y0 + 3 + p.2) 52 p.1.1 { p.1.2 with bg := bgPanel }) g

/-- Inline `/` slash-command autocomplete popup directly above the composer. -/
def drawSlashMenu (g : Grid) (x compY w : Nat) (buf : String) (selIdx : Nat) : Grid :=
  if !buf.startsWith "/" then g
  else
    let ms := filterSlash buf
    if ms.isEmpty then g
    else
      let rows := min ms.length (min 8 (compY - min compY 2))
      let y0 := compY - rows
      let g := g.fillRect x y0 w rows { bg := bgPanel }
      let g := g.vLine x y0 rows '┃' { fg := cFaint, bg := bgPanel }
      (ms.take rows |>.zip (List.range rows)).foldl
        (fun (acc : Grid) (p : SlashCmd × Nat) =>
          let (sc, i) := p
          let y := y0 + i
          let sel := i = selIdx
          let rbg := if sel then bgRaised else bgPanel
          let acc := acc.fillRect (x + 1) y (w - 1) 1 { bg := rbg }
          let acc := if sel then acc.set x y '┃' { fg := cAccent, bg := rbg } else acc
          let acc := acc.putText (x + 2) y 13 sc.cmd { fg := if sel then cInk else cSub, bg := rbg, bold := sel }
          acc.putEllipsis (x + 15) y (w - min w 17) sc.desc { fg := if sel then cSub else cMuted, bg := rbg }) g

end Rc.TuiModal
