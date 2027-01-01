import Rc.Core
import Rc.Json

/-!
# Rc.McpSchema: MCP tool descriptors, exact `outputSchema`s, and scope mapping

All `inputSchema` and `outputSchema` objects are flat `{type, additionalProperties: false,
properties, required}` schemas with no string length caps or union combinators.
Optional output fields are omitted from `required` (and omitted by callers when absent).
`toolRequiresTerminal` is the single source of truth for Observe vs Terminal scope.
-/

namespace Rc.McpSchema

private def strType : Json.Value := .obj [("type", .str "string")]
private def intType : Json.Value := .obj [("type", .str "integer")]
private def boolType : Json.Value := .obj [("type", .str "boolean")]

private def strEnum (vals : List String) : Json.Value :=
  .obj [("type", .str "string"), ("enum", .arr (vals.map Json.Value.str))]

private def strDesc (d : String) : Json.Value :=
  .obj [("type", .str "string"), ("description", .str d)]

private def arrOf (item : Json.Value) : Json.Value :=
  .obj [("type", .str "array"), ("items", item)]

private def objSchema (props : List (String × Json.Value)) (required : List String) : Json.Value :=
  .obj [ ("type", .str "object")
       , ("additionalProperties", .bool false)
       , ("properties", .obj props)
       , ("required", .arr (required.map Json.Value.str)) ]

private def ann (readOnly destructive idempotent openWorld : Bool) : Json.Value :=
  .obj [ ("readOnlyHint", .bool readOnly)
       , ("destructiveHint", .bool destructive)
       , ("idempotentHint", .bool idempotent)
       , ("openWorldHint", .bool openWorld) ]

private def mkTool (name title description : String) (inputSchema outputSchema annotations : Json.Value) :
    Json.Value :=
  .obj [ ("name", .str name), ("title", .str title), ("description", .str description)
       , ("inputSchema", inputSchema), ("outputSchema", outputSchema)
       , ("annotations", annotations) ]

/-! ### Schemas -/

private def machineItemSchema : Json.Value :=
  objSchema [ ("id", strType), ("name", strType), ("workspaceId", strType)
            , ("platform", strType), ("online", boolType) ]
    ["id", "name", "workspaceId", "platform", "online"]

private def machinesListInput : Json.Value := objSchema [] []

private def machinesListOutput : Json.Value :=
  objSchema [("machines", arrOf machineItemSchema)] ["machines"]

private def processStatusInput : Json.Value :=
  objSchema [ ("deviceId", strType), ("processId", strType), ("cursor", intType)
            , ("maxBytes", intType), ("waitSeconds", intType) ]
    ["deviceId", "processId"]

private def chunkItemSchema : Json.Value :=
  objSchema [ ("stream", strEnum ["stdout", "stderr"]), ("cursor", intType)
            , ("encoding", strEnum ["text", "base64"]), ("data", strType) ]
    ["stream", "cursor", "encoding", "data"]

/-- Shared `process_run` / `process_status` output schema; `exitCode`/`signal`/`error` optional. -/
def processOutputSchema : Json.Value :=
  objSchema
    [ ("processId", strType)
    , ("deviceId", strType)
    , ("status", strEnum ["starting", "running", "exited", "lost"])
    , ("chunks", arrOf chunkItemSchema)
    , ("nextCursor", intType)
    , ("outputPending", boolType)
    , ("truncatedBeforeCursor", intType)
    , ("exitCode", intType)
    , ("signal", strType)
    , ("error", strType) ]
    ["processId", "deviceId", "status", "chunks", "nextCursor", "outputPending", "truncatedBeforeCursor"]

private def processRunInput : Json.Value :=
  objSchema [ ("deviceId", strType), ("argv", arrOf strType), ("cwd", strType)
            , ("waitSeconds", intType), ("idempotency_key", strType) ]
    ["deviceId", "argv"]

private def processInputInput : Json.Value :=
  objSchema [ ("deviceId", strType), ("processId", strType), ("data", strType)
            , ("encoding", strEnum ["text", "base64"]), ("eof", boolType) ]
    ["deviceId", "processId"]

private def processInputOutput : Json.Value :=
  objSchema [ ("deviceId", strType), ("processId", strType)
            , ("acceptedBytes", intType), ("stdinClosed", boolType) ]
    ["deviceId", "processId", "acceptedBytes", "stdinClosed"]

private def processCancelInput : Json.Value :=
  objSchema [ ("deviceId", strType), ("processId", strType)
            , ("signal", strEnum ["INT", "TERM", "KILL"]) ]
    ["deviceId", "processId"]

private def processCancelOutput : Json.Value :=
  objSchema [("processId", strType), ("signal", strType), ("accepted", boolType)]
    ["processId", "signal", "accepted"]

private def imageViewInput : Json.Value :=
  objSchema [ ("deviceId", strType)
            , ("path", strDesc "Path relative to the machine user's home directory. Absolute paths, backslashes, empty or `.`/`..` segments, and symlinks are rejected.") ]
    ["deviceId", "path"]

private def imageViewOutput : Json.Value :=
  objSchema
    [ ("deviceId", strType), ("path", strType)
    , ("mimeType", strEnum ["image/png", "image/jpeg", "image/webp", "image/gif"])
    , ("sizeBytes", intType) ]
    ["deviceId", "path", "mimeType", "sizeBytes"]

/-! ### Descriptors and scope -/

def machinesListTool : Json.Value :=
  mkTool "machines_list" "List RC machines"
    "List machines granted to this connection and their online status."
    machinesListInput machinesListOutput (ann true false true false)

def processStatusTool : Json.Value :=
  mkTool "process_status" "Process status"
    "Read process status and ordered output chunks from an absolute cursor on a granted machine."
    processStatusInput processOutputSchema (ann true false true false)

def processRunTool : Json.Value :=
  mkTool "process_run" "Run process"
    "Run an exact argv command on a granted machine and return its process handle and output."
    processRunInput processOutputSchema (ann false true false true)

def processInputTool : Json.Value :=
  mkTool "process_input" "Write process input"
    "Write text or base64 bytes or close stdin on a running process on a granted machine."
    processInputInput processInputOutput (ann false true false true)

def processCancelTool : Json.Value :=
  mkTool "process_cancel" "Cancel process"
    "Request INT, TERM, or KILL for a process on a granted machine."
    processCancelInput processCancelOutput (ann false true false false)

def imageViewTool : Json.Value :=
  mkTool "image_view" "View image"
    "Read an image file from a granted machine for visual inspection. The path is relative to the machine user's home directory (not absolute). PNG, JPEG, WebP, and GIF up to 8 MiB."
    imageViewInput imageViewOutput (ann true false true false)

def observeTools : List Json.Value := [machinesListTool, processStatusTool]

def allTools : List Json.Value :=
  [ machinesListTool, processStatusTool, processRunTool
  , processInputTool, processCancelTool, imageViewTool ]

def allToolNames : List String :=
  ["machines_list", "process_status", "process_run", "process_input", "process_cancel", "image_view"]

/-- Single source of truth: `some true` = Terminal required, `some false` = Observe, `none` = unknown. -/
def toolRequiresTerminal (name : String) : Option Bool :=
  match name with
  | "machines_list" => some false
  | "process_status" => some false
  | "process_run" => some true
  | "process_input" => some true
  | "process_cancel" => some true
  | "image_view" => some true
  | _ => none

def toolDescriptor (name : String) : Option Json.Value :=
  match name with
  | "machines_list" => some machinesListTool
  | "process_status" => some processStatusTool
  | "process_run" => some processRunTool
  | "process_input" => some processInputTool
  | "process_cancel" => some processCancelTool
  | "image_view" => some imageViewTool
  | _ => none

/-- Observe grants see only the 2 read-only tools; Terminal grants see all 6 in order. -/
def toolsListValue (terminal : Bool) : Json.Value :=
  .obj [("tools", .arr (if terminal then allTools else observeTools))]

/-- Membership by tool name in the published `tools` list for a scope. -/
def listedTool (terminal : Bool) (name : String) : Bool :=
  match Json.getArr (toolsListValue terminal) "tools" with
  | some ts => ts.any fun d => Json.getStr d "name" == some name
  | none => false

/-! ### Theorems -/

theorem toolRequiresTerminal_table :
    allToolNames.map toolRequiresTerminal =
      [some false, some false, some true, some true, some true, some true] := by
  rfl

theorem toolDescriptor_some_iff (name : String) :
    (toolDescriptor name).isSome = (toolRequiresTerminal name).isSome := by
  unfold toolDescriptor toolRequiresTerminal
  split <;> simp_all

theorem toolRequiresTerminal_agrees_listing :
    allToolNames.all (fun n =>
      listedTool true n && ((toolRequiresTerminal n == some false) == listedTool false n)) = true := by
  decide

theorem observeTools_names :
    observeTools.map (fun d => (Json.getStr d "name").getD "") =
      ["machines_list", "process_status"] := by
  rfl

theorem allTools_names :
    allTools.map (fun d => (Json.getStr d "name").getD "") = allToolNames := by
  rfl

theorem observeTools_length : observeTools.length = 2 := rfl

theorem allTools_length : allTools.length = 6 := rfl

theorem toolsListValue_observe_tools :
    Json.getArr (toolsListValue false) "tools" = some observeTools := rfl

theorem toolsListValue_terminal_tools :
    Json.getArr (toolsListValue true) "tools" = some allTools := rfl

/-- Observe list contains no Terminal-required tool names. -/
theorem observeTools_excludes_terminal_names :
    !listedTool false "process_run" && !listedTool false "process_input" &&
      !listedTool false "process_cancel" && !listedTool false "image_view" = true := by
  decide

theorem allTools_have_descriptors_and_schemas :
    allTools.all (fun d => (Json.lookup d "inputSchema").isSome &&
      (Json.lookup d "outputSchema").isSome && (Json.lookup d "description").isSome) = true := by
  rfl

theorem allTools_schemas_closed :
    allTools.all (fun d =>
      (Json.lookup d "inputSchema").bind (fun s => Json.getBool s "additionalProperties") == some false &&
      (Json.lookup d "outputSchema").bind (fun s => Json.getBool s "additionalProperties") == some false) = true := by
  decide

/-- Optional `processOutputSchema` fields are never listed in `required`. -/
theorem processOutputSchema_optional_not_required :
    !(Json.getStrs processOutputSchema "required").contains "exitCode" &&
    !(Json.getStrs processOutputSchema "required").contains "signal" &&
    !(Json.getStrs processOutputSchema "required").contains "error" = true := by
  decide

theorem listedTool_true_iff_scoped (name : String) :
    listedTool true name = (toolRequiresTerminal name).isSome := by
  have hget : Json.getArr (toolsListValue true) "tools" = some allTools := rfl
  simp only [listedTool, hget]
  clear hget
  unfold toolRequiresTerminal
  split <;> simp_all [allTools, machinesListTool, processStatusTool, processRunTool,
    processInputTool, processCancelTool, imageViewTool, mkTool, Json.getStr, Json.lookup] <;> grind

end Rc.McpSchema
