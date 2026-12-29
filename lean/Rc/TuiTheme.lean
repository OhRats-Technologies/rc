import Rc.Grid

/-!
# Rc.TuiTheme: Neutral surface elevation ladder & typography (OpenCode-inspired)

Explicit full-canvas background ramp eliminates terminal-bg bleed and removes
the need for 4-sided ASCII box borders.
-/
namespace Rc.TuiTheme

open Rc.Grid (RGB Style)

-- Neutral surface ladder
def bgBase   : Option RGB := some (10, 10, 12)   -- #0a0a0c main canvas
def bgPanel  : Option RGB := some (20, 20, 24)   -- #141418 sidebar, composer, modal card
def bgRaised : Option RGB := some (30, 32, 38)   -- #1e2026 top bar, modal footer, selected row
def bgPill   : Option RGB := some (42, 46, 56)   -- #2a2e38 badges / active chips

-- Text hierarchy
def cInk    : Option RGB := some (242, 244, 248) -- primary text
def cSub    : Option RGB := some (180, 186, 198) -- keycaps / secondary emphasis
def cMuted  : Option RGB := some (130, 136, 148) -- labels / metadata
def cFaint  : Option RGB := some (76, 80, 92)    -- placeholders / subtle dividers

-- Semantic accents
def cAccent : Option RGB := some (118, 153, 254) -- #7699fe primary accent
def cMint   : Option RGB := some (158, 231, 122) -- #9ee77a live / online
def cAmber  : Option RGB := some (245, 167, 66)  -- #f5a742 local / warning
def cRose   : Option RGB := some (239, 108, 108) -- #ef6c6c error / stopped

/-- Crisp 3-line half-block wordmark for the centered Home screen. -/
def rcLogo : List String :=
  [ "█▀▀█  █▀▀▀"
  , "█▄▄▀  █   "
  , "█  █  ▀▀▀▀" ]

end Rc.TuiTheme
