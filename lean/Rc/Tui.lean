import Rc.Core
import Rc.Grid
import Rc.TuiTheme
import Rc.TuiModal

/-!
# Rc.Tui: OpenCode-style borderless TUI with target computer, inline `/` menu & modals

- Home screen: zero top bar, centered half-block `RC` logo, composer with active
  target computer row (`● <hostname> · local`), inline `/` slash-command menu
  above the composer, and minimal two-tone footer.
- Split view (when sessions exist): compact top bar + raised left rail + output pane.
- Modals: `Computers` picker (`Tab`/`d`), `Commands` palette (`Ctrl-P`), `Pair` (real QR), `Help` (`?`).
-/
namespace Rc.Tui

open Rc.Grid (Grid Style)
open Rc.TuiTheme

inductive ProcStatus where | running | exited (code : Int) | lost
deriving DecidableEq, Repr

structure ProcRow where
  execId : String
  command : String
  pid : Nat
  status : ProcStatus
  bytes : Nat
  outputLines : List String
deriving DecidableEq, Repr

inductive Overlay where
  | none | pair (uri : String) | devices (query : String) (cursor : Nat)
  | palette (query : String) (cursor : Nat) | help
deriving DecidableEq, Repr

inductive InputMode where | normal | compose (buf : String) (slashIdx : Nat)
deriving DecidableEq, Repr

structure TuiState where
  nodeName : String
  publicMode : Bool
  locked : Bool
  devices : List TuiModal.DeviceView
  targetId : String
  procs : List ProcRow
  selected : Nat
  overlay : Overlay
  inputMode : InputMode
  statusMsg : String
deriving DecidableEq, Repr

inductive TuiAction where
  | nextProc | prevProc | setProcs (ps : List ProcRow) | toggleHelp | togglePair (uri : String)
  | openDevices | openPalette | closeOverlay | overlayDown | overlayUp
  | overlayType (c : Char) | overlayBack | selectTarget (devId : String)
  | openCompose (initial : String) | closeCompose | typeChar (c : Char) | backspace
  | slashDown | slashUp | setStatus (msg : String)
deriving DecidableEq, Repr

def clampIndex (n len : Nat) : Nat :=
  if len = 0 then 0 else min n (len - 1)

def activeDevice (st : TuiState) : TuiModal.DeviceView :=
  (st.devices.find? fun d => decide (d.id = st.targetId)).getD
    ⟨"local", st.nodeName, "local", true, true⟩

def dropLastChar (s : String) : String :=
  let cs := s.toList; String.ofList (cs.take (cs.length - 1))

def wrapStep (c n : Nat) (up : Bool) : Nat :=
  if n = 0 then 0 else if up then (c + n - 1) % n else (c + 1) % n

def stepTui (st : TuiState) : TuiAction → TuiState
  | .nextProc =>
      if st.procs.isEmpty then { st with selected := 0 }
      else { st with selected := (st.selected + 1) % st.procs.length }
  | .prevProc =>
      if st.procs.isEmpty then { st with selected := 0 }
      else { st with selected := (st.selected + st.procs.length - 1) % st.procs.length }
  | .setProcs ps => { st with procs := ps, selected := clampIndex st.selected ps.length }
  | .toggleHelp => { st with overlay := match st.overlay with | .help => .none | _ => .help }
  | .togglePair uri => { st with overlay := match st.overlay with | .pair _ => .none | _ => .pair uri }
  | .openDevices => { st with overlay := .devices "" 0, inputMode := .normal }
  | .openPalette => { st with overlay := .palette "" 0, inputMode := .normal }
  | .closeOverlay => { st with overlay := .none }
  | .overlayDown => match st.overlay with
      | .devices q c => { st with overlay := .devices q (wrapStep c (TuiModal.filterDevices st.devices q).length false) }
      | .palette q c => { st with overlay := .palette q (wrapStep c (TuiModal.filterSlash q).length false) }
      | _ => st
  | .overlayUp => match st.overlay with
      | .devices q c => { st with overlay := .devices q (wrapStep c (TuiModal.filterDevices st.devices q).length true) }
      | .palette q c => { st with overlay := .palette q (wrapStep c (TuiModal.filterSlash q).length true) }
      | _ => st
  | .overlayType ch => match st.overlay with
      | .devices q _ => { st with overlay := .devices (q.push ch) 0 }
      | .palette q _ => { st with overlay := .palette (q.push ch) 0 }
      | _ => st
  | .overlayBack => match st.overlay with
      | .devices q _ => { st with overlay := .devices (dropLastChar q) 0 }
      | .palette q _ => { st with overlay := .palette (dropLastChar q) 0 }
      | _ => st
  | .selectTarget devId => { st with targetId := devId, overlay := .none }
  | .openCompose initial => { st with overlay := .none, inputMode := .compose initial 0 }
  | .closeCompose => { st with inputMode := .normal }
  | .typeChar c => match st.inputMode with
      | .compose buf _ => { st with inputMode := .compose (buf.push c) 0 }
      | .normal => st
  | .backspace => match st.inputMode with
      | .compose buf _ => { st with inputMode := .compose (dropLastChar buf) 0 }
      | .normal => st
  | .slashDown => match st.inputMode with
      | .compose buf idx => { st with inputMode := .compose buf (wrapStep idx (TuiModal.filterSlash buf).length false) }
      | .normal => st
  | .slashUp => match st.inputMode with
      | .compose buf idx => { st with inputMode := .compose buf (wrapStep idx (TuiModal.filterSlash buf).length true) }
      | .normal => st
  | .setStatus msg => { st with statusMsg := msg }

theorem clampIndex_lt {n len : Nat} (h : 0 < len) : clampIndex n len < len := by
  simp only [clampIndex]
  have hne : len ≠ 0 := by omega
  simp [hne]
  omega

theorem stepTui_selected_lt (st : TuiState) (a : TuiAction)
    (hinv : st.procs = [] ∨ st.selected < st.procs.length) :
    (stepTui st a).procs = [] ∨ (stepTui st a).selected < (stepTui st a).procs.length := by
  cases a with
  | nextProc =>
    simp only [stepTui]
    cases hp : st.procs with
    | nil => left; rfl
    | cons _ _ => right; simp [List.isEmpty]; exact Nat.mod_lt _ (Nat.zero_lt_succ _)
  | prevProc =>
    simp only [stepTui]
    cases hp : st.procs with
    | nil => left; rfl
    | cons _ _ => right; simp [List.isEmpty]; exact Nat.mod_lt _ (Nat.zero_lt_succ _)
  | setProcs ps =>
    cases ps with
    | nil => left; rfl
    | cons _ _ => right; exact clampIndex_lt (Nat.zero_lt_succ _)
  | toggleHelp | togglePair _ | openDevices | openPalette | closeOverlay
  | selectTarget _ | openCompose _ | closeCompose | setStatus _ => exact hinv
  | overlayDown | overlayUp | overlayType _ | overlayBack =>
    simp only [stepTui]; cases st.overlay <;> exact hinv
  | typeChar _ | backspace | slashDown | slashUp =>
    simp only [stepTui]; cases st.inputMode <;> exact hinv

def activeCount (ps : List ProcRow) : Nat :=
  (ps.filter fun p => decide (p.status = .running)).length

/-- OpenCode-style composer: `❯` prompt + target computer metadata row + `╹▀` bevel. -/
def drawComposer (g : Grid) (x y w : Nat) (st : TuiState) : Grid :=
  let dev := activeDevice st
  let (barCol, promptTxt, txtCol) := match st.inputMode with
    | .normal => (cFaint, "Type / for commands, or n to run…", cFaint)
    | .compose buf _ =>
        let maxVis := max 1 (w - min w 6)
        let vis := if buf.length + 1 ≤ maxVis then buf ++ "█"
                   else String.ofList (buf.toList.drop (buf.length + 1 - maxVis)) ++ "█"
        (cAccent, vis, cInk)
  let g := match st.inputMode with
    | .compose buf idx => TuiModal.drawSlashMenu g x y w buf idx
    | .normal => g
  let g := g.fillRect x y w 3 { bg := bgPanel }
  let g := g.vLine x y 3 '┃' { fg := barCol, bg := bgPanel }
  let g := g.putText (x + 2) (y + 1) 2 "❯" { fg := if barCol = cAccent then cAccent else cFaint, bg := bgPanel, bold := true }
  let g := g.putEllipsis (x + 4) (y + 1) (w - min w 5) promptTxt { fg := txtCol, bg := bgPanel }
  -- Target computer metadata row inside composer
  let dotCol := if dev.online then cMint else cRose
  let whereTxt := if dev.isLocal then "this machine" else dev.os
  let maxName := max 8 (min 28 (w - min w (whereTxt.length + 24)))
  let dispName := if dev.name.length ≤ maxName then dev.name
    else String.ofList (dev.name.toList.take (maxName - 1)) ++ "…"
  let metaLeft : List (String × Style) :=
    [ ("● ", { fg := dotCol, bg := bgPanel })
    , (dispName, { fg := cAccent, bg := bgPanel, bold := true })
    , (" · " ++ whereTxt, { fg := cMuted, bg := bgPanel }) ]
  let hint := "tab computers"
  let g := g.putSpans (x + 2) (y + 2) (w - min w (hint.length + 4)) metaLeft
  let g := g.putText (x + w - hint.length - 2) (y + 2) hint.length hint { fg := cFaint, bg := bgPanel }
  let g := g.set x (y + 3) '╹' { fg := barCol, bg := bgBase }
  g.hLine (x + 1) (y + 3) (w - min w 1) '▀' { fg := bgPanel, bg := bgBase }

def drawFooter (g : Grid) (st : TuiState) : Grid :=
  let w := g.cols
  let y := g.rows - 1
  let g := g.fillRect 0 y w 1 { bg := bgBase }
  let spans : List (String × Style) := match st.inputMode with
    | .normal =>
        [ (" /", { fg := cSub, bg := bgBase }), (" commands  ", { fg := cMuted, bg := bgBase })
        , ("tab", { fg := cSub, bg := bgBase }), (" computers  ", { fg := cMuted, bg := bgBase })
        , ("ctrl+p", { fg := cSub, bg := bgBase }), (" palette  ", { fg := cMuted, bg := bgBase })
        , ("p", { fg := cSub, bg := bgBase }), (" pair  ", { fg := cMuted, bg := bgBase })
        , ("q", { fg := cSub, bg := bgBase }), (" quit", { fg := cMuted, bg := bgBase }) ]
    | .compose buf _ =>
        if buf.startsWith "/" then
          [ (" ↑↓", { fg := cSub, bg := bgBase }), (" select  ", { fg := cMuted, bg := bgBase })
          , ("enter", { fg := cSub, bg := bgBase }), (" run  ", { fg := cMuted, bg := bgBase })
          , ("esc", { fg := cSub, bg := bgBase }), (" cancel", { fg := cMuted, bg := bgBase }) ]
        else
          [ (" enter", { fg := cSub, bg := bgBase }), (" run  ", { fg := cMuted, bg := bgBase })
          , ("esc", { fg := cSub, bg := bgBase }), (" cancel", { fg := cMuted, bg := bgBase }) ]
  let rightTxt := if st.statusMsg.isEmpty then st.nodeName else st.statusMsg
  let rightCol := if st.statusMsg.isEmpty then cFaint else cMint
  let rw := min (w / 2) (rightTxt.length + 1)
  let g := g.putSpans 0 y (w - min w (rw + 2)) spans
  g.putEllipsis (w - rw) y rw rightTxt { fg := rightCol, bg := bgBase }

def renderHome (g : Grid) (st : TuiState) : Grid :=
  let w := g.cols
  let h := g.rows
  let boxW := min 74 (w - min w 6)
  let bx := (w - boxW) / 2
  let logoY := max 2 ((h - 9) / 2)
  let g := (rcLogo.zip (List.range rcLogo.length)).foldl (fun (acc : Grid) (item : String × Nat) =>
    let lx := (w - min w item.1.length) / 2
    acc.putText lx (logoY + item.2) w item.1 { fg := cInk, bg := bgBase, bold := true }) g
  drawComposer g bx (logoY + 5) boxW st

def renderSplit (g : Grid) (st : TuiState) : Grid :=
  let w := g.cols
  let h := g.rows
  -- Compact top bar only in split view
  let g := g.fillRect 0 0 w 1 { bg := bgRaised }
  let g := g.putSpans 0 0 (w - 22)
    [ (" ◆ RC", { fg := cAccent, bg := bgRaised, bold := true })
    , ("  " ++ (activeDevice st).name, { fg := cInk, bg := bgRaised }) ]
  let stats := s!"{activeCount st.procs} active · {st.procs.length} sessions "
  let g := g.putText (w - min w stats.length) 0 stats.length stats { fg := cMuted, bg := bgRaised }
  let railW := max 24 (min 32 (w * 26 / 100))
  let g := g.fillRect 0 1 railW (h - 2) { bg := bgPanel }
  let g := g.putText 2 2 (railW - 4) "SESSIONS" { fg := cMuted, bg := bgPanel, bold := true }
  let g := (List.range (min st.procs.length (h - 6))).foldl (fun (acc : Grid) (i : Nat) =>
    match st.procs[i]? with
    | none => acc
    | some p =>
      let y := 4 + i
      let sel := i = st.selected
      let rbg := if sel then bgRaised else bgPanel
      let acc := acc.fillRect 0 y railW 1 { bg := rbg }
      let acc := if sel then acc.set 0 y '▎' { fg := cAccent, bg := rbg } else acc
      let (dot, dotCol, tag) := match p.status with
        | .running => ('●', cMint, "run") | .exited 0 => ('○', cFaint, "0")
        | .exited c => ('✕', cRose, toString c) | .lost => ('!', cAmber, "lost")
      let acc := acc.set 2 y dot { fg := dotCol, bg := rbg }
      let acc := acc.putEllipsis 4 y (railW - min railW (6 + tag.length)) p.command
        { fg := if sel then cInk else cSub, bg := rbg, bold := sel }
      acc.putText (railW - tag.length - 1) y tag.length tag { fg := cFaint, bg := rbg }) g
  let mx := railW + 2
  let mw := w - min w (railW + 4)
  let compY := h - 5
  let g := match st.procs[st.selected]? with
    | none => g
    | some p =>
      let g := g.fillRect railW 1 (w - railW) 1 { bg := bgPanel }
      let g := g.putEllipsis mx 1 (mw - 12) s!"{p.command}  ·  pid {p.pid}  ·  {p.bytes} B" { fg := cInk, bg := bgPanel, bold := true }
      let avail := compY - 3
      if p.outputLines.isEmpty then g.putText mx 3 mw "Waiting for output…" { fg := cFaint, bg := bgBase }
      else
        let tail := p.outputLines.drop (p.outputLines.length - min p.outputLines.length avail)
        (tail.zip (List.range tail.length)).foldl (fun (acc : Grid) (item : String × Nat) =>
          acc.putEllipsis mx (3 + item.2) mw item.1 { fg := cInk, bg := bgBase }) g
  drawComposer g mx compY mw st

def renderGrid (st : TuiState) (cols rows : Nat) : Grid :=
  let w := max 52 cols
  let h := max 14 rows
  let g := Grid.mkFilled w h { bg := bgBase }
  let g := if st.procs.isEmpty then renderHome g st else renderSplit g st
  let g := drawFooter g st
  match st.overlay with
  | .none => g
  | .help => TuiModal.renderHelpModal g
  | .pair uri => TuiModal.renderPairModal g uri
  | .devices q c => TuiModal.renderDevicesModal g st.devices st.targetId q c
  | .palette q c => TuiModal.renderPaletteModal g q c

def renderAnsi (st : TuiState) (cols rows : Nat) : String :=
  (renderGrid st cols rows).toAnsi

end Rc.Tui
