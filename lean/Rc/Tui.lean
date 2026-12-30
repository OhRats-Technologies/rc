import Rc.Core
import Rc.Grid
import Rc.TuiTheme
import Rc.TuiModal

/-!
# Rc.Tui: Authentic 2-pane RC Control-Plane TUI Dashboard (`Rc.Grid`)

Left pane: live Computers across the account + paired Server Uplinks.
Right pane: selected Computer inspector + live command output viewport.
-/
namespace Rc.Tui

open Rc.Grid (Grid Style)
open Rc.TuiTheme
open Rc.TuiModal

inductive RunStatus where
  | running
  | exited (code : Int)
  | lost
  | failed (err : String)
deriving DecidableEq, Repr

structure ComputerView where
  id : String
  name : String
  platform : String
  online : Bool
  isLocal : Bool
  uplink : String
deriving DecidableEq, Repr

structure UplinkView where
  url : String
  deviceId : String
  name : String
deriving DecidableEq, Repr

structure CmdRun where
  execId : String
  deviceId : String
  command : String
  pid : Nat
  status : RunStatus
  bytes : Nat
  outputLines : List String
deriving DecidableEq, Repr

inductive AuthView where
  | signedOut (serverUrl : String)
  | signedIn (serverUrl userId : String)
deriving DecidableEq, Repr

inductive Overlay where
  | none
  | enroll (phase : FlowPhase)
  | login (phase : FlowPhase)
  | help
deriving DecidableEq, Repr

inductive InputMode where
  | normal
  | command (buf : String)
deriving DecidableEq, Repr

structure TuiState where
  nodeName : String
  auth : AuthView
  uplinks : List UplinkView
  computers : List ComputerView
  selected : Nat
  runs : List CmdRun
  overlay : Overlay
  inputMode : InputMode
  statusMsg : String
deriving DecidableEq, Repr

def clampIndex (n i : Nat) : Nat :=
  if n = 0 then 0 else min i (n - 1)

theorem clampIndex_lt {n i : Nat} (h : 0 < n) : clampIndex n i < n := by
  unfold clampIndex
  have hne : n ≠ 0 := Nat.ne_of_gt h
  simp only [hne, ↓reduceIte]
  exact Nat.lt_of_le_of_lt (Nat.min_le_right i (n - 1)) (Nat.sub_lt h (by decide))

inductive TuiAction where
  | nextComputer | prevComputer
  | setComputers (cs : List ComputerView)
  | setAuth (a : AuthView)
  | setUplinks (us : List UplinkView)
  | setRuns (rs : List CmdRun)
  | openEnroll | openLogin
  | setOverlayPhase (ov : Overlay)
  | toggleHelp | closeOverlay
  | openCommand | closeCommand
  | typeChar (c : Char) | backspace
  | setStatus (msg : String)
deriving DecidableEq, Repr

def stepTui (st : TuiState) : TuiAction → TuiState
  | .nextComputer => { st with selected := clampIndex st.computers.length (st.selected + 1) }
  | .prevComputer => { st with selected := clampIndex st.computers.length (st.selected - 1) }
  | .setComputers cs => { st with computers := cs, selected := clampIndex cs.length st.selected }
  | .setAuth a => { st with auth := a }
  | .setUplinks us => { st with uplinks := us }
  | .setRuns rs => { st with runs := rs }
  | .openEnroll => { st with overlay := .enroll .starting, inputMode := .normal }
  | .openLogin => { st with overlay := .login .starting, inputMode := .normal }
  | .setOverlayPhase ov => { st with overlay := ov }
  | .toggleHelp => { st with overlay := match st.overlay with | .help => .none | _ => .help }
  | .closeOverlay => { st with overlay := .none }
  | .openCommand => { st with overlay := .none, inputMode := .command "" }
  | .closeCommand => { st with inputMode := .normal }
  | .typeChar c =>
      match st.inputMode with
      | .command buf => { st with inputMode := .command (buf.push c) }
      | .normal => st
  | .backspace =>
      match st.inputMode with
      | .command buf => { st with inputMode := .command (buf.dropEnd 1).toString }
      | .normal => st
  | .setStatus msg => { st with statusMsg := msg }

theorem stepTui_selected_lt (st : TuiState) (a : TuiAction)
    (hinv : st.computers = [] ∨ st.selected < st.computers.length) :
    (stepTui st a).computers = [] ∨ (stepTui st a).selected < (stepTui st a).computers.length := by
  cases a <;> simp only [stepTui]
  · cases hc : st.computers with
    | nil => left; rfl
    | cons _ _ => right; exact clampIndex_lt (Nat.zero_lt_succ _)
  · cases hc : st.computers with
    | nil => left; rfl
    | cons _ _ => right; exact clampIndex_lt (Nat.zero_lt_succ _)
  · rename_i cs
    cases cs with
    | nil => left; rfl
    | cons _ _ => right; exact clampIndex_lt (Nat.zero_lt_succ _)
  all_goals
    cases st.inputMode <;> exact hinv

def selectedComputer (st : TuiState) : Option ComputerView :=
  let idx := clampIndex st.computers.length st.selected
  (st.computers.drop idx).head?

def displayHost (url : String) : String :=
  let s := if url.startsWith "https://" then (url.drop 8).toString
           else if url.startsWith "http://" then (url.drop 7).toString
           else url
  (s.splitOn "/").headD s

def shortPlat (p : String) : String :=
  if p.startsWith "macOS" then "macOS"
  else if p.startsWith "Linux" then "linux"
  else if p.startsWith "Windows" then "win"
  else String.ofList (p.toList.take 6)

def drawHeader (g : Grid) (st : TuiState) : Grid :=
  let w := g.cols
  let g := g.fillRect 0 0 w 1 ⟨cInk, bgRaised, false, false⟩
  let g := g.putText 1 0 4 " RC " ⟨bgBase, cAccent, true, false⟩
  let onCnt := (st.computers.filter (·.online)).length
  let tot := st.computers.length
  let runCnt := (st.runs.filter fun r => r.status == .running).length
  let rightTxt := s!"{onCnt}/{tot} online" ++ (if runCnt > 0 then s!" · {runCnt} active" else "")
  let authMax := if w > rightTxt.length + 8 then w - rightTxt.length - 8 else 8
  let (authTxt, authCol) := match st.auth with
    | .signedIn srv uid => (s!"{displayHost srv} · {uid}", cSub)
    | .signedOut srv => (s!"{displayHost srv} · not signed in (press l)", cAmber)
  let g := g.putEllipsis 6 0 authMax authTxt ⟨authCol, bgRaised, false, false⟩
  let rCol := if onCnt > 0 then cMint else cMuted
  g.putText (w - rightTxt.length - 1) 0 rightTxt.length rightTxt ⟨rCol, bgRaised, false, false⟩

def drawComputersPane (g : Grid) (st : TuiState) (leftW bodyH : Nat) : Grid :=
  let g := g.fillRect 0 1 leftW bodyH ⟨cInk, bgPanel, false, false⟩
  let g := g.putText 2 1 12 "COMPUTERS" ⟨cMuted, bgPanel, true, false⟩
  let cnt := toString st.computers.length
  let g := g.putText (leftW - cnt.length - 2) 1 cnt.length cnt ⟨cFaint, bgPanel, false, false⟩
  let uplinkRows := if bodyH ≥ 12 then min 4 (max 2 (st.uplinks.length + 1)) else 0
  let listH := if bodyH > uplinkRows + 2 then bodyH - uplinkRows - 2 else 1
  let sel := clampIndex st.computers.length st.selected
  let start := if sel ≥ listH then sel - listH + 1 else 0
  let visible := (st.computers.drop start).take listH
  let g := (visible.zip (List.range visible.length)).foldl (fun acc (c, i) =>
    let y := 2 + i
    let isSel := start + i == sel
    let rowBg := if isSel then bgRaised else bgPanel
    let a1 := acc.fillRect 0 y leftW 1 ⟨cInk, rowBg, false, false⟩
    let a2 := if isSel then a1.set 0 y '▎' ⟨cAccent, rowBg, true, false⟩ else a1
    let a3 := a2.set 2 y (if c.online then '●' else '○') ⟨if c.online then cMint else cFaint, rowBg, false, false⟩
    let badge := if c.isLocal then "local" else shortPlat c.platform
    let nameW := if leftW > badge.length + 6 then leftW - badge.length - 6 else 8
    let a4 := a3.putEllipsis 4 y nameW c.name ⟨if isSel then cInk else cSub, rowBg, isSel, false⟩
    a4.putText (leftW - badge.length - 1) y badge.length badge ⟨if c.isLocal then cAmber else cMuted, rowBg, false, false⟩) g
  if uplinkRows == 0 then g
  else
    let uy := 1 + bodyH - uplinkRows
    let g := g.putText 2 uy (leftW - 4) "SERVER UPLINKS" ⟨cMuted, bgPanel, true, false⟩
    if st.uplinks.isEmpty then
      g.putEllipsis 2 (uy + 1) (leftW - 4) "○ none · press e" ⟨cFaint, bgPanel, false, false⟩
    else
      let us := st.uplinks.take (uplinkRows - 1)
      (us.zip (List.range us.length)).foldl (fun acc (u, i) =>
        acc.putEllipsis 2 (uy + 1 + i) (leftW - 4) ("● " ++ displayHost u.url) ⟨cMint, bgPanel, false, false⟩) g

def drawInspectorPane (g : Grid) (st : TuiState) (rx rw bodyH : Nat) : Grid :=
  let g := g.fillRect rx 1 rw 2 ⟨cInk, bgPanel, false, false⟩
  let g := g.hLine rx 3 rw '─' ⟨cFaint, bgBase, false, false⟩
  match selectedComputer st with
  | none => g.putEllipsis (rx + 2) 5 (rw - 4) "No computers. Press l to sign in or e to enroll." ⟨cMuted, bgBase, false, false⟩
  | some c =>
      let stTxt := if c.online then "● online" else "○ offline"
      let idW := min c.id.length (rw / 3)
      let nameW := if rw > idW + stTxt.length + 8 then rw - idW - stTxt.length - 8 else 6
      let g := g.putEllipsis (rx + 2) 1 nameW c.name ⟨cInk, bgPanel, true, false⟩
      let stX := rx + 2 + min c.name.length nameW + 2
      let g := g.putText stX 1 stTxt.length stTxt ⟨if c.online then cMint else cFaint, bgPanel, false, false⟩
      let g := g.putEllipsis (rx + rw - idW - 2) 1 idW c.id ⟨cMuted, bgPanel, false, false⟩
      let g := g.putEllipsis (rx + 2) 2 (rw - 4) s!"{c.platform} · {c.uplink}" ⟨cMuted, bgPanel, false, false⟩
      let runs := st.runs.filter fun r => r.deviceId == c.id
      if runs.isEmpty then
        let msg := if c.online then s!"Ready on {c.name}. Press Enter or : to run a command."
                   else s!"{c.name} is offline. Press r to refresh."
        g.putEllipsis (rx + 2) 5 (rw - 4) msg ⟨cMuted, bgBase, false, false⟩
      else
        let outH := if bodyH > 4 then bodyH - 3 else 1
        let lines : List (String × Style) := runs.foldl (fun acc r =>
          let (tag, col) := match r.status with
            | .running => (s!"● running · {r.bytes} B", cMint)
            | .exited 0 => (s!"exit 0 · {r.bytes} B", cMuted)
            | .exited code => (s!"exit {code}", cRose)
            | .lost => ("lost", cRose)
            | .failed e => (s!"err: {e}", cRose)
          let hdr := s!"> {r.command}   [{tag}]"
          let out := r.outputLines.map fun l => ("  " ++ l, ⟨cInk, bgBase, false, false⟩)
          acc ++ [(hdr, ⟨col, bgRaised, true, false⟩)] ++ out) []
        let shown := if lines.length > outH then lines.drop (lines.length - outH) else lines
        (shown.zip (List.range shown.length)).foldl (fun acc ((txt, sty), i) =>
          let y := 4 + i
          let a1 := if sty.bg == bgRaised then acc.fillRect rx y rw 1 sty else acc
          a1.putEllipsis (rx + 2) y (rw - 4) txt sty) g

def drawBottomBar (g : Grid) (st : TuiState) : Grid :=
  let w := g.cols
  let y := g.rows - 1
  let g := g.fillRect 0 y w 1 ⟨cInk, bgRaised, false, false⟩
  match st.inputMode with
  | .command buf =>
      let target := (selectedComputer st).map (·.name) |>.getD "local"
      let pfx := s!" [{String.ofList (target.toList.take 18)}] > "
      let g := g.putText 0 y pfx.length pfx ⟨cAccent, bgRaised, true, false⟩
      let hint := "enter run · esc cancel"
      let g := g.putEllipsis pfx.length y (w - pfx.length - hint.length - 2) (buf ++ "█") ⟨cInk, bgRaised, false, false⟩
      g.putText (w - hint.length - 1) y hint.length hint ⟨cMuted, bgRaised, false, false⟩
  | .normal =>
      let mw := if st.statusMsg.isEmpty then 0 else min st.statusMsg.length (w / 3)
      let hintsMax := if mw == 0 then w - 2 else if w > mw + 3 then w - mw - 3 else 4
      let hints := if hintsMax ≥ 72 then " [↵] run  [r] refresh  [e] enroll  [l] login  [x] stop  [?] help  [q] quit"
                   else " [↵] run [r] ref [e] enr [l] login [?] help [q] quit"
      let g := g.putEllipsis 0 y hintsMax hints ⟨cSub, bgRaised, false, false⟩
      if mw == 0 then g
      else g.putEllipsis (w - mw - 1) y mw st.statusMsg ⟨cMuted, bgRaised, false, false⟩

def renderGrid (st : TuiState) (cols rows : Nat) : Grid :=
  if cols < 60 || rows < 16 then
    let w := max 1 cols; let h := max 1 rows
    let g := Grid.mkFilled w h ⟨cInk, bgBase, false, false⟩
    g.putEllipsis 1 (h / 2) (if w > 2 then w - 2 else w) "Resize terminal to >= 60x16" ⟨cAmber, bgBase, true, false⟩
  else
  let w := cols
  let h := rows
  let g := Grid.mkFilled w h ⟨cInk, bgBase, false, false⟩
  let g := drawHeader g st
  let leftW := max 26 (min 36 (w * 30 / 100))
  let bodyH := h - 2
  let g := drawComputersPane g st leftW bodyH
  let g := g.vLine leftW 1 bodyH '│' ⟨cFaint, bgBase, false, false⟩
  let g := drawInspectorPane g st (leftW + 1) (w - leftW - 1) bodyH
  let g := drawBottomBar g st
  match st.overlay with
  | .none => g
  | .enroll ph => renderAuthModal g "Enroll this computer" "Scan or open in your browser to enroll:" ph
  | .login ph => renderAuthModal g "Sign in to RC" "Scan or open in your browser to sign in:" ph
  | .help => renderHelpModal g

def renderAnsi (st : TuiState) (cols rows : Nat) : String :=
  "\x1b[?2026h\x1b[H" ++ (renderGrid st cols rows).toAnsi ++ "\x1b[?2026l"

end Rc.Tui
