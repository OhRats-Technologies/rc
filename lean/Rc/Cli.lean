/-!
# Rc.Cli: Total static CLI parser for the single `rc` binary

Closed command table with zero unknown-command fallthrough.
-/
namespace Rc.Cli

inductive Command where
  | version
  | help
  | serve (port : Option Nat) (publicMode : Bool)
  | execRun (device : String) (argv : List String)
  | daemon (stateDir : Option String)
  | pair (baseUrl : Option String)
  | tui (stateDir : Option String)
  | doctor (stateDir : Option String)
  | upgrade (checkOnly : Bool)
  | login (baseUrl : Option String)
  | logout
  | devices
  | enroll (baseUrl : Option String) (name : Option String)
  | service (action : String)
deriving DecidableEq, Repr

inductive ParseError where
  | missingArg (name : String)
  | invalidArg (name value : String)
  | unknownCommand (name : String)
deriving DecidableEq, Repr

def parseNatOpt (s : String) : Option Nat :=
  if s.isEmpty then none
  else s.toList.foldl (fun acc c =>
    match acc with
    | none => none
    | some n =>
        if '0' ≤ c ∧ c ≤ '9' then some (n * 10 + (c.toNat - '0'.toNat))
        else none) (some 0)

def parsePort (portStr : String) : Except ParseError Nat :=
  match parseNatOpt portStr with
  | some p => if 1 ≤ p ∧ p ≤ 65535 then .ok p else .error (.invalidArg "port" portStr)
  | none => .error (.invalidArg "port" portStr)

def parseArgs : List String → Except ParseError Command
  | [] => .ok (.tui none)
  | ["version"] | ["--version"] | ["-v"] => .ok .version
  | ["help"] | ["--help"] | ["-h"] => .ok .help
  | ["serve"] => .ok (.serve none false)
  | ["serve", "--public"] => .ok (.serve none true)
  | ["serve", portStr] => (parsePort portStr).map (fun p => .serve (some p) false)
  | ["serve", portStr, "--public"] => (parsePort portStr).map (fun p => .serve (some p) true)
  | ["serve", "--public", portStr] => (parsePort portStr).map (fun p => .serve (some p) true)
  | ["run"] => .ok (.daemon none)
  | ["run", "--state-dir", dir] => .ok (.daemon (some dir))
  | "run" :: device :: "--" :: argv =>
      if argv.isEmpty then .error (.missingArg "argv")
      else .ok (.execRun device argv)
  | ["pair"] => .ok (.pair none)
  | ["pair", "--url", url] => .ok (.pair (some url))
  | ["tui"] => .ok (.tui none)
  | ["tui", "--state-dir", dir] => .ok (.tui (some dir))
  | ["doctor"] => .ok (.doctor none)
  | ["doctor", "--state-dir", dir] => .ok (.doctor (some dir))
  | ["upgrade"] => .ok (.upgrade false)
  | ["upgrade", "--check"] => .ok (.upgrade true)
  | ["update"] => .ok (.upgrade false)
  | ["update", "--check"] => .ok (.upgrade true)
  | ["login"] => .ok (.login none)
  | ["login", "--url", url] => .ok (.login (some url))
  | ["logout"] => .ok .logout
  | ["devices"] => .ok .devices
  | ["enroll"] => .ok (.enroll none none)
  | ["enroll", "--url", url] => .ok (.enroll (some url) none)
  | ["enroll", "--name", nm] => .ok (.enroll none (some nm))
  | ["enroll", "--url", url, "--name", nm] => .ok (.enroll (some url) (some nm))
  | ["enroll", "--name", nm, "--url", url] => .ok (.enroll (some url) (some nm))
  | ["restart"] => .ok (.service "restart")
  | ["service", act] =>
      if act == "install" || act == "start" || act == "stop" || act == "restart" || act == "status" || act == "uninstall" then
        .ok (.service act)
      else .error (.invalidArg "service action" act)
  | ["service"] => .ok (.service "status")
  | cmd :: _ => .error (.unknownCommand cmd)

def parseErrorText : ParseError → String
  | .missingArg n => s!"rc: missing argument: {n}"
  | .invalidArg n v => s!"rc: invalid {n}: {v}"
  | .unknownCommand c => s!"rc: unknown command: {c}"

example : parseArgs [] = .ok (.tui none) := rfl
example : parseArgs ["version"] = .ok .version := rfl
example : parseArgs ["upgrade"] = .ok (.upgrade false) := rfl
example : parseArgs ["restart"] = .ok (.service "restart") := rfl
example : parseArgs ["service", "restart"] = .ok (.service "restart") := rfl
example : parseArgs ["upgrade", "--check"] = .ok (.upgrade true) := rfl
example : parseArgs ["update"] = .ok (.upgrade false) := rfl
example : parseArgs ["update", "--check"] = .ok (.upgrade true) := rfl
example : parseArgs ["run", "dev", "--", "/bin/echo", "hi"] =
    .ok (.execRun "dev" ["/bin/echo", "hi"]) := rfl
example : parseArgs ["serve"] = .ok (.serve none false) := rfl
example : parseArgs ["serve", "--public"] = .ok (.serve none true) := rfl
example : parseArgs ["serve", "8080"] = .ok (.serve (some 8080) false) := rfl
example : parseArgs ["serve", "8080", "--public"] = .ok (.serve (some 8080) true) := rfl
example : parseArgs ["pair"] = .ok (.pair none) := rfl
example : parseArgs ["tui"] = .ok (.tui none) := rfl
example : parseArgs ["frobnicate"] = .error (.unknownCommand "frobnicate") := rfl

end Rc.Cli
