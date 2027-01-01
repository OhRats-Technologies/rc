import Rc.RealFFI
import Rc.Core

/-! # Rc.LiveImage: Confined image-file viewing for MCP `image_view`
Rejects absolute/`..`/empty segments and any symlink segment (including the
base dir itself) before reading; size-capped by the caller. -/
namespace Rc.LiveImage

def sniffMime (bs : ByteArray) : String :=
  if bs.size ≥ 4 && byteAt bs 0 == 0x89 && byteAt bs 1 == 0x50 && byteAt bs 2 == 0x4e && byteAt bs 3 == 0x47 then "image/png"
  else if bs.size ≥ 3 && byteAt bs 0 == 0xff && byteAt bs 1 == 0xd8 && byteAt bs 2 == 0xff then "image/jpeg"
  else if bs.size ≥ 4 && byteAt bs 0 == 0x47 && byteAt bs 1 == 0x49 && byteAt bs 2 == 0x46 && byteAt bs 3 == 0x38 then "image/gif"
  else if bs.size ≥ 12 && byteAt bs 0 == 0x52 && byteAt bs 1 == 0x49 && byteAt bs 2 == 0x46 && byteAt bs 3 == 0x46 &&
    byteAt bs 8 == 0x57 && byteAt bs 9 == 0x45 && byteAt bs 10 == 0x42 && byteAt bs 11 == 0x50 then "image/webp"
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
