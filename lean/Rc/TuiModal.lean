import Rc.Grid
import Rc.TuiTheme
import Rc.QrEncode

/-!
# Rc.TuiModal: Real Enroll / Login QR overlays and Help modal
-/
namespace Rc.TuiModal

open Rc.Grid (Grid Style)
open Rc.TuiTheme

inductive FlowPhase where
  | starting
  | waiting (code url : String)
  | approved (summary : String)
  | failed (reason : String)
deriving DecidableEq, Repr

def containsSub (haystack needle : String) : Bool :=
  if needle.isEmpty then true
  else
    let hs := haystack.toList
    let ns := needle.toList
    let nlen := ns.length
    let rec go : List Char → Bool
      | [] => false
      | cs@(_ :: tl) => if cs.take nlen == ns then true else go tl
    go hs

def wrapText (s : String) (width : Nat) : List String :=
  if width == 0 then []
  else
    let rec go (cs : List Char) (fuel : Nat) : List String :=
      match fuel with
      | 0 => []
      | k + 1 =>
          if cs.isEmpty then []
          else String.ofList (cs.take width) :: go (cs.drop width) k
    go s.toList (s.length / width + 2)

def isLoopbackUrl (url : String) : Bool :=
  containsSub url "127.0.0.1" || containsSub url "localhost" || containsSub url "[::1]"

def drawCardFrame (base : Grid) (ox oy cw ch : Nat) (title footerL footerR : String) : Grid :=
  let g := base.dimAll
  let g := g.fillRect ox oy cw ch ⟨cInk, bgPanel, false, false⟩
  let g := g.vLine ox oy ch '│' ⟨cAccent, bgPanel, false, false⟩
  let g := g.putEllipsis (ox + 3) (oy + 1) (cw - 10) title ⟨cInk, bgPanel, true, false⟩
  let g := g.putText (ox + cw - 5) (oy + 1) 4 "esc" ⟨cMuted, bgPanel, false, false⟩
  let fy := oy + ch - 1
  let g := g.fillRect ox fy cw 1 ⟨cMuted, bgRaised, false, false⟩
  let g := g.putEllipsis (ox + 2) fy (cw - footerR.length - 5) footerL ⟨cSub, bgRaised, false, false⟩
  g.putText (ox + cw - footerR.length - 2) fy footerR.length footerR ⟨cMuted, bgRaised, false, false⟩

def renderAuthModal (base : Grid) (title hint : String) (phase : FlowPhase) : Grid :=
  let w := base.cols
  let h := base.rows
  match phase with
  | .starting =>
      let cw := min (w - 4) 56; let ch := 9
      let ox := (w - cw) / 2; let oy := (h - ch) / 2
      let g := drawCardFrame base ox oy cw ch title "esc cancel" "CONNECTING"
      g.putEllipsis (ox + 3) (oy + 4) (cw - 6) "Contacting RC server..." ⟨cMuted, bgPanel, false, false⟩
  | .approved summary =>
      let cw := min (w - 4) 64; let ch := 10
      let ox := (w - cw) / 2; let oy := (h - ch) / 2
      let g := drawCardFrame base ox oy cw ch title "esc close" "DONE"
      let g := g.putEllipsis (ox + 3) (oy + 4) (cw - 6) ("● " ++ summary) ⟨cMint, bgPanel, true, false⟩
      g.putEllipsis (ox + 3) (oy + 6) (cw - 6) "Press Esc to return to dashboard." ⟨cMuted, bgPanel, false, false⟩
  | .failed reason =>
      let cw := min (w - 4) 64; let ch := 10
      let ox := (w - cw) / 2; let oy := (h - ch) / 2
      let g := drawCardFrame base ox oy cw ch title "esc close" "ERROR"
      g.putEllipsis (ox + 3) (oy + 4) (cw - 6) ("✗ " ++ reason) ⟨cRose, bgPanel, true, false⟩
  | .waiting _ url =>
      let qrRows := (QrEncode.renderHalfBlocks url).getD []
      let qrW := (qrRows.headD "").length
      let qrH := qrRows.length
      let cw := min (w - 4) (max 62 (qrW + 38))
      let ch := min (h - 2) (max 16 (qrH + 3))
      let ox := (w - cw) / 2
      let oy := (h - ch) / 2
      let g := drawCardFrame base ox oy cw ch title "c copy · esc cancel" "WAITING"
      let qrFits := qrW > 0 && qrH > 0 && qrH + 3 ≤ ch && cw > qrW + 24
      let infoW := if qrFits then cw - qrW - 7 else cw - 6
      let g := g.putEllipsis (ox + 3) (oy + 3) infoW hint ⟨cMuted, bgPanel, false, false⟩
      let urlLines := (wrapText url infoW).take 6
      let g := (urlLines.zip (List.range urlLines.length)).foldl (fun acc (ln, i) =>
        acc.putText (ox + 3) (oy + 5 + i) infoW ln ⟨cAccent, bgPanel, false, false⟩) g
      let warnY := oy + 5 + urlLines.length + 1
      let g := if isLoopbackUrl url && warnY + 1 < oy + ch - 1 then
          g.putEllipsis (ox + 3) warnY infoW "⚠ Loopback URL (set RC_URL for remote)" ⟨cAmber, bgPanel, false, false⟩
        else if !qrFits && warnY + 1 < oy + ch - 1 then
          g.putEllipsis (ox + 3) warnY infoW "Terminal too short for QR — open URL or press c" ⟨cAmber, bgPanel, false, false⟩
        else
          g.putEllipsis (ox + 3) warnY infoW "Waiting for browser approval..." ⟨cMint, bgPanel, false, false⟩
      let qrX := ox + cw - qrW - 2
      let qrY := oy + 2
      if qrFits then
        (qrRows.zip (List.range qrRows.length)).foldl (fun acc (r, i) =>
          acc.putText qrX (qrY + i) qrW r ⟨some (245, 245, 245), some (10, 10, 12), false, false⟩) g
      else g

def renderHelpModal (base : Grid) : Grid :=
  let cw := min (base.cols - 4) 56
  let ch := 14
  let ox := (base.cols - cw) / 2
  let oy := (base.rows - ch) / 2
  let g := drawCardFrame base ox oy cw ch "Keybindings" "esc close" "HELP"
  let items : List (String × String) :=
    [ ("↑/↓  j/k",  "Select computer")
    , ("Enter / :", "Run command on selected computer")
    , ("r",         "Refresh computers & uplinks")
    , ("e",         "Enroll this computer (QR)")
    , ("l",         "Sign in to RC server (QR)")
    , ("x",         "Stop running local process")
    , ("c",         "Clear exited runs")
    , ("?",         "Toggle help")
    , ("q / ^C",    "Quit") ]
  (items.zip (List.range items.length)).foldl (fun acc ((k, desc), i) =>
    let y := oy + 3 + i
    let a1 := acc.putText (ox + 3) y 12 k ⟨cAccent, bgPanel, true, false⟩
    a1.putEllipsis (ox + 16) y (cw - 18) desc ⟨cInk, bgPanel, false, false⟩) g

end Rc.TuiModal
