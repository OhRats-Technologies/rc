/-!
# Rc.Version: Single source of truth for the RC binary/server version
-/
namespace Rc.Version

def rcVersion : String := "0.25.2"
def serverVersion : String := "rc-lean " ++ rcVersion

example : serverVersion = "rc-lean 0.25.2" := rfl

end Rc.Version
