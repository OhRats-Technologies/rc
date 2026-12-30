import Rc.RealFFI

/-! # Rc.LiveImage: Confined image-file viewing for MCP `image_view`
Rejects absolute/`..`/empty segments and any symlink segment (including the
base dir itself) before reading; size-capped by the caller. -/
namespace Rc.LiveImage

def sniffMime (bs : ByteArray) : String :=
  if bs.size ≥ 4 && bs.data.getD 0 0 == 0x89 && bs.data.getD 1 0 == 0x50 && bs.data.getD 2 0 == 0x4e && bs.data.getD 3 0 == 0x47 then "image/png"
  else if bs.size ≥ 3 && bs.data.getD 0 0 == 0xff && bs.data.getD 1 0 == 0xd8 && bs.data.getD 2 0 == 0xff then "image/jpeg"
  else if bs.size ≥ 4 && bs.data.getD 0 0 == 0x47 && bs.data.getD 1 0 == 0x49 && bs.data.getD 2 0 == 0x46 && bs.data.getD 3 0 == 0x38 then "image/gif"
  else if bs.size ≥ 12 && bs.data.getD 0 0 == 0x52 && bs.data.getD 1 0 == 0x49 && bs.data.getD 8 0 == 0x57 && bs.data.getD 9 0 == 0x45 then "image/webp"
  else "application/octet-stream"

partial def anySymlinkSeg (cur : String) : List String → IO Bool
  | [] => pure false
  | seg :: ss => do
      let next := cur ++ "/" ++ seg
      match ← RealFFI.statSnap next with
      | some snap => if snap.isSymlink then pure true else anySymlinkSeg next ss
      | none => pure false

def viewImageFile (baseDir relPath : String) (maxBytes : Nat) : IO (Except String (String × ByteArray × Nat)) := do
  if relPath.isEmpty || relPath.startsWith "/" || relPath.toList.contains '\\' ||
     (relPath.splitOn "/").any (fun s => s == ".." || s == "." || s.isEmpty) then
    pure (.error "invalid_path")
  else do
    let baseSym ← match ← RealFFI.statSnap baseDir with
      | some snap => pure snap.isSymlink
      | none => pure false
    if baseSym || (← anySymlinkSeg baseDir (relPath.splitOn "/")) then
      pure (.error "invalid_path")
    else
      try
        let bs ← IO.FS.readBinFile (baseDir ++ "/" ++ relPath)
        if maxBytes < bs.size then pure (.error "image_too_large")
        else
          let mime := sniffMime bs
          if mime == "application/octet-stream" then
            pure (.error "unsupported_image_format")
          else pure (.ok (mime, bs, bs.size))
      catch _ => pure (.error "not_found")


end Rc.LiveImage
