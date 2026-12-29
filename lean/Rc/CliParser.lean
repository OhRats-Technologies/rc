import Rc.FFI
import Rc.Effects

/-!
Total CLI argument parser: `parseArgs : List String → Except ParseError Command`.

Exhaustive static verb table — no dispatch fallback. An unknown first token
is `.unknownCommand`, never a component/plugin command (component command
extension is removed by design; `rc commands` = `commandsList` lists this
static table). Every other mismatch is a typed `ParseError`: `missingArg`
(required token absent), `unexpectedArg` (extra positional), `unknownFlag`.
Verbs (canonical): `run`, `shell`, `update`, `upgrade`, `repair`, `doctor`,
`logs`, `ps`, `login`, `logout`, `devices`, `device delete`, `device-delete`
(alias), `schedule list|add|remove`, `version` (aliases `--version`, `-v`),
`help` (aliases `--help`, `-h`), `commands`. No args → `missingArg "command"`.
Flags use spaced form only (`--state-dir X`, `--url X`, `--command X`);
`--flag=value` is `unknownFlag`. Repeated value flag rejected at second
occurrence; repeated boolean flags idempotent. `--` terminates flags.
`run` by shape: no positional → daemon `run` (optional `--state-dir X`, no
positional); `DEVICE -- ARGV...` → `execRun`, argv verbatim and nonempty.
`shell DEVICE [--command CMD | --device DEVICE]` (either order). `logs
--follow|-f --commands`, `ps --watch --commands`, `upgrade --force`,
`login --url X` take only listed flags. `update|repair|doctor|logout|
devices|version|commands` take no arguments. `device delete ID`,
`schedule remove ID` exactly one positional. `help [TOPIC]` at most one.
Schedule stubs (real fields owned by `Rc.Scheduler` at composition):
`schedule add DEVICE CRON -- ARGV...` (CRON one token, ARGV nonempty).
TODO design: `--flag=value`; Go-era `--state-dir` on doctor/logs/ps
(dropped, enum has no field); scheduleAdd field shapes. -/
namespace Rc.CliParser

/-- Error kind of a `ParseError`, for callers that only need the class. -/
inductive ParseErrorKind where
  | missingArg | unexpectedArg | unknownFlag | unknownCommand
deriving DecidableEq, Repr

/-- Typed parse failures; payload is the offending/missing token. -/
inductive ParseError where
  | missingArg (name : String) | unexpectedArg (arg : String)
  | unknownFlag (flag : String) | unknownCommand (name : String)
deriving DecidableEq, Repr

def ParseError.kind : ParseError → ParseErrorKind
  | .missingArg _ => .missingArg
  | .unexpectedArg _ => .unexpectedArg
  | .unknownFlag _ => .unknownFlag
  | .unknownCommand _ => .unknownCommand

/-- The closed verb table. No constructor accepts a component payload. -/
inductive Command where
  | run (stateDir : Option String)
  | shell (device : String) (command : Option String)
  | execRun (device : String) (argv : List String)
  | update | repair | doctor
  | upgrade (force : Bool)
  | logs (follow : Bool) (commands : Bool)
  | ps (watch : Bool) (commands : Bool)
  | login (url : Option String)
  | logout | devices
  | deviceDelete (id : String)
  | scheduleList
  | scheduleAdd (device : String) (cron : String) (argv : List String)
  | scheduleRemove (id : String)
  | version | help (topic : Option String) | commandsList
deriving DecidableEq, Repr

def isFlagToken (s : String) : Bool :=
  match s.toList with | '-' :: _ => true | _ => false

/-- Classify an unwanted token: flag-like → `unknownFlag`, else `unexpectedArg`. -/
def unexpectedError (x : String) : ParseError :=
  if isFlagToken x then .unknownFlag x else .unexpectedArg x

/-- No tokens remain (`--` alone ends input; after `--` all is positional). -/
def expectEnd : List String → Except ParseError Unit
  | [] => .ok ()
  | "--" :: [] => .ok ()
  | "--" :: x :: _ => .error (.unexpectedArg x)
  | x :: _ => .error (unexpectedError x)

def parseNil (args : List String) (cmd : Command) : Except ParseError Command :=
  match expectEnd args with | .error e => .error e | .ok () => .ok cmd

/-- Consume boolean flags named in `allowed`; stops at the first positional
or at `--`, returning seen flags plus the remainder. Other flags: `unknownFlag`. -/
def takeBoolFlags : List String → List String → Except ParseError (List String × List String)
  | _, [] => .ok ([], [])
  | _, "--" :: rest => .ok ([], "--" :: rest)
  | allowed, x :: rest =>
      if allowed.contains x then
        match takeBoolFlags allowed rest with
        | .ok (seen, rem) => .ok (x :: seen, rem)
        | .error e => .error e
      else if isFlagToken x then .error (.unknownFlag x)
      else .ok ([], x :: rest)

def finishBoolFlags (allowed : List String) (args : List String)
    (build : List String → Command) : Except ParseError Command :=
  match takeBoolFlags allowed args with
  | .error e => .error e
  | .ok (seen, rem) =>
      match expectEnd rem with | .error e => .error e | .ok () => .ok (build seen)

/-- Exactly one positional; `--` makes it verbatim. -/
def parseExactlyOne (name : String) (build : String → Command) :
    List String → Except ParseError Command
  | [] => .error (.missingArg name)
  | "--" :: [] => .error (.missingArg name)
  | "--" :: id :: [] => .ok (build id)
  | "--" :: _ :: x :: _ => .error (.unexpectedArg x)
  | id :: [] => if isFlagToken id then .error (.unknownFlag id) else .ok (build id)
  | id :: x :: _ =>
      if isFlagToken id then .error (.unknownFlag id) else .error (unexpectedError x)

/-- Zero or one positional (`help [TOPIC]`); `--` makes it verbatim. -/
def parseOptionalOne (build : Option String → Command) :
    List String → Except ParseError Command
  | [] => .ok (build none)
  | "--" :: [] => .ok (build none)
  | "--" :: t :: [] => .ok (build (some t))
  | "--" :: _ :: x :: _ => .error (.unexpectedArg x)
  | t :: [] => if isFlagToken t then .error (.unknownFlag t) else .ok (build (some t))
  | t :: x :: _ =>
      if isFlagToken t then .error (.unknownFlag t) else .error (unexpectedError x)

/-- `run`: daemon (`--state-dir X` only, no positional) or `DEVICE -- ARGV...`
exec form; argv after `--` is verbatim and nonempty. -/
def parseRun : List String → Except ParseError Command
  | [] => .ok (.run none)
  | "--state-dir" :: [] => .error (.missingArg "--state-dir")
  | "--state-dir" :: v :: [] => .ok (.run (some v))
  | "--state-dir" :: _ :: x :: _ =>
      .error (if x == "--state-dir" then .unexpectedArg x else unexpectedError x)
  | "--" :: _ => .error (.missingArg "device")
  | d :: "--" :: [] =>
      if isFlagToken d then .error (.unknownFlag d) else .error (.missingArg "argv")
  | d :: "--" :: a :: argv =>
      if isFlagToken d then .error (.unknownFlag d) else .ok (.execRun d (a :: argv))
  | d :: [] =>
      if isFlagToken d then .error (.unknownFlag d) else .error (.missingArg "--")
  | d :: x :: _ =>
      if isFlagToken d then .error (.unknownFlag d) else .error (.unexpectedArg x)

/-- `shell DEVICE [--command CMD | --device DEVICE]`, flags in any order. -/
def parseShellAux (device command : Option String) :
    List String → Except ParseError Command
  | [] => match device with
      | none => .error (.missingArg "device") | some d => .ok (.shell d command)
  | "--command" :: [] => .error (.missingArg "--command")
  | "--command" :: v :: rest =>
      match command with
      | some _ => .error (.unexpectedArg "--command")
      | none => parseShellAux device (some v) rest
  | "--device" :: [] => .error (.missingArg "--device")
  | "--device" :: v :: rest =>
      match device with
      | some _ => .error (.unexpectedArg "--device")
      | none => parseShellAux (some v) command rest
  | "--" :: [] => match device with
      | none => .error (.missingArg "device") | some d => .ok (.shell d command)
  | "--" :: d :: rest =>
      match device, rest with
      | none, [] => .ok (.shell d command)
      | none, x :: _ => .error (.unexpectedArg x)
      | some _, _ => .error (.unexpectedArg d)
  | x :: rest =>
      if isFlagToken x then .error (.unknownFlag x)
      else match device with
        | some _ => .error (.unexpectedArg x)
        | none => parseShellAux (some x) command rest

def parseShell (args : List String) : Except ParseError Command :=
  parseShellAux none none args

/-- `login [--url X]`; no positional. -/
def parseLogin : List String → Except ParseError Command
  | [] => .ok (.login none)
  | "--url" :: [] => .error (.missingArg "--url")
  | "--url" :: v :: [] => .ok (.login (some v))
  | "--url" :: _ :: x :: _ =>
      .error (if x == "--url" then .unexpectedArg x else unexpectedError x)
  | "--" :: [] => .ok (.login none)
  | "--" :: x :: _ => .error (.unexpectedArg x)
  | x :: _ => .error (unexpectedError x)

def parseLogs (args : List String) : Except ParseError Command :=
  finishBoolFlags ["--follow", "-f", "--commands"] args
    (fun seen => .logs (seen.contains "--follow" || seen.contains "-f") (seen.contains "--commands"))

def parsePs (args : List String) : Except ParseError Command :=
  finishBoolFlags ["--watch", "--commands"] args
    (fun seen => .ps (seen.contains "--watch") (seen.contains "--commands"))

def parseUpgrade (args : List String) : Except ParseError Command :=
  finishBoolFlags ["--force"] args (fun seen => .upgrade (seen.contains "--force"))

/-- Stub grammar: `schedule add DEVICE CRON -- ARGV...`, argv nonempty verbatim. -/
def parseScheduleAdd : List String → Except ParseError Command
  | [] => .error (.missingArg "device")
  | d :: [] =>
      if isFlagToken d then .error (.unknownFlag d) else .error (.missingArg "cron")
  | d :: c :: [] =>
      if isFlagToken d then .error (.unknownFlag d)
      else if isFlagToken c then .error (.unknownFlag c)
      else .error (.missingArg "--")
  | d :: _ :: "--" :: [] =>
      if isFlagToken d then .error (.unknownFlag d) else .error (.missingArg "argv")
  | d :: c :: "--" :: a :: argv =>
      if isFlagToken d then .error (.unknownFlag d)
      else if isFlagToken c then .error (.unknownFlag c)
      else .ok (.scheduleAdd d c (a :: argv))
  | d :: c :: x :: _ =>
      if isFlagToken d then .error (.unknownFlag d)
      else if isFlagToken c then .error (.unknownFlag c)
      else .error (.unexpectedArg x)

def parseDevice : List String → Except ParseError Command
  | [] => .error (.missingArg "delete")
  | "delete" :: rest => parseExactlyOne "id" Command.deviceDelete rest
  | sub :: _ => .error (.unknownCommand sub)

def parseSchedule : List String → Except ParseError Command
  | [] => .error (.missingArg "subcommand")
  | "list" :: rest => parseNil rest .scheduleList
  | "add" :: rest => parseScheduleAdd rest
  | "remove" :: rest => parseExactlyOne "id" Command.scheduleRemove rest
  | sub :: _ => .error (.unknownCommand sub)

/-- Total entry point: every token list yields a command or a typed error.
There is deliberately no component-command fallback branch. -/
def parseArgs : List String → Except ParseError Command
  | [] => .error (.missingArg "command")
  | "run" :: rest => parseRun rest
  | "shell" :: rest => parseShell rest
  | "update" :: rest => parseNil rest .update
  | "upgrade" :: rest => parseUpgrade rest
  | "repair" :: rest => parseNil rest .repair
  | "doctor" :: rest => parseNil rest .doctor
  | "logs" :: rest => parseLogs rest
  | "ps" :: rest => parsePs rest
  | "login" :: rest => parseLogin rest
  | "logout" :: rest => parseNil rest .logout
  | "devices" :: rest => parseNil rest .devices
  | "device" :: rest => parseDevice rest
  | "device-delete" :: rest => parseExactlyOne "id" Command.deviceDelete rest
  | "schedule" :: rest => parseSchedule rest
  | "version" :: rest => parseNil rest .version
  | "--version" :: rest => parseNil rest .version
  | "-v" :: rest => parseNil rest .version
  | "help" :: rest => parseOptionalOne Command.help rest
  | "--help" :: rest => parseOptionalOne Command.help rest
  | "-h" :: rest => parseOptionalOne Command.help rest
  | "commands" :: rest => parseNil rest .commandsList
  | verb :: _ => .error (.unknownCommand verb)

theorem parse_total (args : List String) :
    ∃ r : Except ParseError Command, parseArgs args = r :=
  ⟨parseArgs args, rfl⟩

theorem unknown_command_rejected :
    parseArgs ["frobnicate"] = .error (.unknownCommand "frobnicate") := rfl
theorem execRun_dashdash_verbatim :
    parseArgs ["run", "dev", "--", "-x", "--flag"] = .ok (.execRun "dev" ["-x", "--flag"]) := rfl
theorem missing_device_rejected :
    parseArgs ["shell"] = .error (.missingArg "device") := rfl
/-- `run` daemon takes no positional: `--state-dir` consumes `/tmp/x`, then
`extra` is rejected (the mandated arity design). -/
theorem flag_value_consumed :
    parseArgs ["run", "--state-dir", "/tmp/x", "extra"] = .error (.unexpectedArg "extra") := rfl
theorem run_state_dir_consumed :
    parseArgs ["run", "--state-dir", "/tmp/x"] = .ok (.run (some "/tmp/x")) := rfl
theorem login_url_consumed :
    parseArgs ["login", "--url", "https://rc.example.test"] = .ok (.login (some "https://rc.example.test")) := rfl
theorem shell_command_flag :
    parseArgs ["shell", "dev", "--command", "ls"] = .ok (.shell "dev" (some "ls")) := rfl
theorem logs_bool_flags :
    parseArgs ["logs", "--follow", "--commands"] = .ok (.logs true true) := rfl
theorem unknown_flag_rejected :
    parseArgs ["update", "--bogus"] = .error (.unknownFlag "--bogus") := rfl
theorem no_args_missing_command :
    parseArgs [] = .error (.missingArg "command") := rfl
theorem parse_error_kind_unknown :
    (ParseError.unknownCommand "x").kind = ParseErrorKind.unknownCommand := rfl

end Rc.CliParser
