import Rc.CliParser
import Rc.Runtime
import Rc.Step
import Rc.RealShim
import Rc.RealFFI
import Rc.ServerMain

/-!
Executable entry point (`rc`): parses argv with the total static table
`Rc.CliParser.parseArgs` (no component-command fallback, ever) and dispatches
on the typed `Command`. Exit convention: `main (args : List String) : IO UInt32`
(Lake exe convention, cf. Lake's own `LakeMain.lean` in toolchain v4.36.0);
`0` success, `1` parse/stub/shim failure, child exit code propagated for
`execRun`. The lakefile declares `lean_exe rc` with `root := \`Main`
(C-shim linking is not yet wired in Lake; see the lakefile comment).

Dispatch coverage:
- `version` → prints `rc-lean 0.1.0 (lean/native-runtime)`, exit 0.
- `help [TOPIC]` → static command table (from the `CliParser.Command`
  constructors), exit 0. Per-topic detail pages are not wired; a topic is
  echoed above the same table.
- `commandsList` → static command names, one per line, exit 0.
- `execRun {device, argv}` → v1 UNLOCKED DEV PATH (see below).
- `run (stateDir?)` → daemon skeleton (see below).
- every other constructor → `<verb>: not yet wired in lean executable
  (see lean/DELETION-MAP.md phase)` on stderr, exit 1. No fake success.
- parse error → typed error text on stderr, exit 1.

`execRun` scope (honest): grant/lock gating is NOT wired. The gated path is
`Rc.Composition.trySpawn` (lock + owner + grant + replay claim) feeding
`Rc.Runtime.runEffects`; it needs persisted lock/grant state files that do
not exist yet, so wiring it is the next milestone. Until then `execRun`
prints an `UNLOCKED DEV PATH` warning to stderr and spawns `argv` directly
(locally — device routing is not wired either), pumps the child stdout fd to
our stdout, waits, and exits with the child code. Never present this path
as gated.

Deviation from the coordinator sketch (evidence over spec): the sketch had
`execRun` spawn via `ShimOps.spawnGroup` (plan `ShellExecutor.encodeArgv`)
and then stream/wait via the pid-keyed `RealFFI.osStdoutFd`/`processWait`.
The landed `Rc.RealShim.spawnGroup` returns `some group` and keeps the pid in
a private table, and `ShimOps` exposes no wait/stdout-read op, so the pid is
unreachable through `ShimOps` from here. `execRun` therefore spawns via
`Rc.RealFFI.osSpawn` directly (same call `spawnGroup` makes internally) to
keep the stream+wait+exit-code behavior. When Composition gating lands, the
spawn must return to `spawnGroup`+`runEffects` and the shim layer must then
expose wait/stdout by group (flagged unify gap).

`run` scope (honest skeleton): best-effort create the state dir, take the
per-state-dir singleton lock (`RealFFI.flockNb "<stateDir>/run.lock"`, default
state dir `.rc-state`), then drive `Rc.Runtime.drive` over stdin events
(`RealShim.stdinEventSource`, `String` chunks) with an identity step (state
unchanged, no effects) until stdin EOF (`drained`). No real event/step wiring
yet; fuel bounds are large finite counters so the loops are total, documented
here rather than hidden.

Landed sibling surface (verified against `Rc/RealShim.lean` and
`Rc/RealFFI.lean` on disk, 2026-12-28):
- `Rc.RealShim.mkRealShimOps (stateDir : String)
  (sessionFd : String → IO (Option UInt32)) : IO Rc.Runtime.ShimOps`.
  The second argument is the session-id → control-fd resolver for
  `sendFrame`, NOT a process-wait function. Main passes `noSessions`
  (`fun _ => pure none`): no control sessions in v1, `sendFrame` fails closed.
- `Rc.RealShim.stdinEventSource : IO (Option String)` (event type `String`).
- `Rc.RealFFI.flockNb : String → IO Bool`.
- `Rc.RealFFI.osSpawn : Array String → String → Array String →
  IO (Option UInt32)`; `osStdoutFd : UInt32 → IO (Option UInt32)`;
  `processWait : UInt32 → IO (Option Int32)` (negative = killed by signal).
- `Rc.RealFFI.socketRead : UInt32 → UInt32 → IO (Option ByteArray)`
  (`none` on error; an empty `some` is also treated as EOF by the pump).
-/
namespace RcMain

def versionText : String := "rc-lean 0.1.0 (lean/native-runtime)"

def defaultStateDir : String := ".rc-state"

/-- The closed verb table, mirroring `Rc.CliParser.Command` constructors. -/
def commandTable : List (String × String) := [
  ("run", "start the daemon (no positional), or run on a device: run DEVICE -- ARGV..."),
  ("shell DEVICE", "interactive shell on DEVICE [--command CMD]"),
  ("update", "update managed components"),
  ("repair", "repair local state"),
  ("doctor", "diagnose local state"),
  ("upgrade [--force]", "upgrade the native kernel"),
  ("logs [--follow] [--commands]", "show logs"),
  ("ps [--watch] [--commands]", "list processes"),
  ("login [--url URL]", "log in (passkey browser flow)"),
  ("logout", "log out"),
  ("devices", "list devices"),
  ("device delete ID", "delete a device (alias: device-delete ID)"),
  ("schedule list", "list schedules"),
  ("schedule add DEVICE CRON -- ARGV...", "add a schedule"),
  ("schedule remove ID", "remove a schedule"),
  ("version", "print version (aliases: --version, -v)"),
  ("help [TOPIC]", "print this help (aliases: --help, -h)"),
  ("commands", "list command names"),
]

def commandsText : String :=
  String.intercalate "\n" (commandTable.map Prod.fst) ++ "\n"

def helpText : String :=
  "rc-lean - RC native-runtime executable (lean/native-runtime)\n\n"
    ++ String.intercalate "\n"
        (commandTable.map fun p => s!"  {p.1}\n      {p.2}")
    ++ "\n  serve [PORT]\n      run the HTTP server (same binary; no separate rc-server)\n"
    ++ "\n"

def parseErrorText : Rc.CliParser.ParseError → String
  | .missingArg name => s!"rc: missing argument: {name}"
  | .unexpectedArg arg => s!"rc: unexpected argument: {arg}"
  | .unknownFlag flag => s!"rc: unknown flag: {flag}"
  | .unknownCommand name => s!"rc: unknown command: {name}"

def notWired (verb : String) : IO UInt32 := do
  IO.eprintln s!"{verb}: not yet wired in lean executable (see lean/DELETION-MAP.md phase)"
  pure 1

/-- No control sessions in v1: the `sessionFd` resolver injected into
`mkRealShimOps` always fails closed, so `sendFrame` acks `false`. -/
def noSessions (_ : String) : IO (Option UInt32) :=
  pure none

/-- Exit code from `rc_process_wait`: `-signal` maps to `128 + signal`. -/
def exitCodeOf (code : Int32) : UInt32 :=
  let i := code.toInt
  if i < 0 then (128 + (0 - i).toNat).toUInt32 else i.toNat.toUInt32

def writeStdout (bs : ByteArray) : IO Unit := do
  let out ← IO.getStdout
  out.write bs
  out.flush

/-- Pump a child stdout fd to our stdout until EOF (`none`/empty read) or the
chunk fuel bound is hit. Total by fuel; the bound (8192-byte chunks) is far
above any smoke workload and is documented here, not hidden. -/
def pumpFd (fd : UInt32) : Nat → IO Unit
  | 0 => pure ()
  | fuel + 1 => do
      match ← Rc.RealFFI.socketRead fd 8192 with
      | none => pure ()
      | some bs =>
          if bs.isEmpty then pure ()
          else do
            writeStdout bs
            pumpFd fd fuel

def pumpStdout (pid : UInt32) : IO Unit := do
  match ← Rc.RealFFI.osStdoutFd pid with
  | none => pure ()
  | some fd => pumpFd fd 1000000

/-- `execRun` v1 UNLOCKED DEV PATH: spawn `argv` directly via
`Rc.RealFFI.osSpawn` (see module docstring for why not `ShimOps.spawnGroup`
in v1), stream child stdout, wait, propagate the child exit code. Device
routing is not wired: `argv` executes locally; `device` is context only. -/
def execRun (device : String) (argv : List String) : IO UInt32 := do
  IO.eprintln "rc: warning: UNLOCKED DEV PATH - grant/lock gating is NOT wired in this lean executable yet (Composition.trySpawn wiring is a later milestone); spawning argv directly, ungated"
  match ← Rc.RealFFI.osSpawn argv.toArray "" #[] with
  | none => do
      IO.eprintln s!"rc: spawn failed for device {device}: {String.intercalate " " argv}"
      pure 1
  | some pid => do
      pumpStdout pid
      match ← Rc.RealFFI.processWait pid with
      | none => do
          IO.eprintln "rc: process wait failed (unknown or already-reaped child)"
          pure 1
      | some code => pure (exitCodeOf code)

/-- Identity step for the daemon skeleton: state unchanged, no effects. -/
def daemonStep : Rc.Step.StepFn Unit String :=
  fun s _ => (s, ([] : List Rc.Effect))

/-- Re-invoke fuel-bounded `Runtime.drive` until stdin drains (EOF -> exit 0),
an effect batch aborts (exit 1), or the outer skeleton fuel bound is hit. -/
def driveDaemon (ops : Rc.Runtime.ShimOps) : Nat → IO UInt32
  | 0 => do
      IO.eprintln "rc: run: drive fuel exhausted (daemon skeleton bound)"
      pure 1
  | fuel + 1 => do
      match ← Rc.Runtime.drive daemonStep () ops Rc.RealShim.stdinEventSource 1024 with
      | .drained _ => pure 0
      | .fuelExhausted _ => driveDaemon ops fuel
      | .aborted _ idx _ => do
          IO.eprintln s!"rc: run: effect batch aborted at index {idx}"
          pure 1

/-- `run` daemon skeleton: singleton lock via `flockNb`, then the drive loop
above. Lock failure (another `rc run` owns this state dir) exits 1. -/
def runDaemon (stateDirOpt : Option String) : IO UInt32 := do
  let stateDir := stateDirOpt.getD defaultStateDir
  try IO.FS.createDirAll stateDir catch _ => pure ()
  let locked ← Rc.RealFFI.flockNb (stateDir ++ "/run.lock")
  if locked then do
    IO.eprintln s!"rc: run: holding lock {stateDir}/run.lock (daemon skeleton: stdin events drive an identity step; no commands wired yet)"
    let ops ← Rc.RealShim.mkRealShimOps stateDir noSessions
    driveDaemon ops 100000
  else do
    IO.eprintln s!"rc: run: could not acquire lock {stateDir}/run.lock (another rc run owns this state dir, or the state dir is unavailable)"
    pure 1

def dispatch : Rc.CliParser.Command → IO UInt32
  | .version => do
      IO.println versionText
      pure 0
  | .help topic => do
      match topic with
      | none => IO.print helpText
      | .some t => IO.print (s!"help topic: {t}\n\n" ++ helpText)
      pure 0
  | .commandsList => do
      IO.print commandsText
      pure 0
  | .execRun device argv => execRun device argv
  | .run stateDir => runDaemon stateDir
  | .shell _ _ => notWired "shell"
  | .update => notWired "update"
  | .repair => notWired "repair"
  | .doctor => notWired "doctor"
  | .upgrade _ => notWired "upgrade"
  | .logs _ _ => notWired "logs"
  | .ps _ _ => notWired "ps"
  | .login _ => notWired "login"
  | .logout => notWired "logout"
  | .devices => notWired "devices"
  | .deviceDelete _ => notWired "device delete"
  | .scheduleList => notWired "schedule list"
  | .scheduleAdd _ _ _ => notWired "schedule add"
  | .scheduleRemove _ => notWired "schedule remove"

def runMain (args : List String) : IO UInt32 :=
  match args with
  | "serve" :: rest => serveMain rest
  | _ =>
    match Rc.CliParser.parseArgs args with
    | .error e => do
        IO.eprintln (parseErrorText e)
        pure 1
    | .ok cmd => dispatch cmd

end RcMain

/-- Lake exe entry point: `main (args : List String) : IO UInt32`. -/
def main (args : List String) : IO UInt32 :=
  RcMain.runMain args
