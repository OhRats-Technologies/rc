/-!
# Rc.ServerWebHtml: Reusable SVG icons & centered native `<dialog>` primitives
-/
namespace Rc.ServerWebHtml

def rcMarkSvg (px : Nat) : String :=
  s!"<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 512 512\" width=\"{px}\" height=\"{px}\" role=\"img\" aria-label=\"RC\">" ++
  "<rect width=\"512\" height=\"512\" fill=\"#634936\"/>" ++
  "<rect x=\"64\" y=\"68\" width=\"84\" height=\"24\" fill=\"#F4F3DF\" stroke=\"#1D1D1B\" stroke-width=\"10\"/>" ++
  "<rect x=\"166\" y=\"68\" width=\"84\" height=\"24\" fill=\"#F4F3DF\" stroke=\"#1D1D1B\" stroke-width=\"10\"/>" ++
  "<rect x=\"268\" y=\"68\" width=\"84\" height=\"24\" fill=\"#1D1D1B\"/>" ++
  "<rect x=\"370\" y=\"68\" width=\"78\" height=\"24\" fill=\"#1D1D1B\" opacity=\"0.45\"/>" ++
  "<text x=\"256\" y=\"382\" text-anchor=\"middle\" font-family=\"'JetBrains Mono','SF Mono',ui-monospace,monospace\" " ++
  "font-size=\"292\" font-weight=\"700\" letter-spacing=\"-6\" fill=\"#F4F3DF\" stroke=\"#1D1D1B\" stroke-width=\"22\" " ++
  "paint-order=\"stroke fill\" stroke-linejoin=\"round\">rc</text></svg>"

def icoMonitor : String := "<svg width=\"16\" height=\"16\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.8\"><rect x=\"2\" y=\"3\" width=\"20\" height=\"14\"/><path d=\"M8 21h8M12 17v4\"/></svg>"
def icoKey : String := "<svg width=\"16\" height=\"16\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.8\"><circle cx=\"7.5\" cy=\"15.5\" r=\"4.5\"/><path d=\"M11 12l9-9M16 7l3 3M19 4l2 2\"/></svg>"
def icoLink : String := "<svg width=\"16\" height=\"16\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.8\"><path d=\"M10 13a5 5 0 0 0 7.5.5l3-3a5 5 0 0 0-7-7l-1.7 1.7\"/><path d=\"M14 11a5 5 0 0 0-7.5-.5l-3 3a5 5 0 0 0 7 7l1.7-1.7\"/></svg>"
def icoSidebar : String := "<svg width=\"16\" height=\"16\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.8\"><rect x=\"3\" y=\"3\" width=\"18\" height=\"18\"/><path d=\"M9 3v18\"/></svg>"
def icoSignOut : String := "<svg width=\"15\" height=\"15\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.8\"><path d=\"M9 21H5a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h4\"/><polyline points=\"16 17 21 12 16 7\"/><line x1=\"21\" y1=\"12\" x2=\"9\" y2=\"12\"/></svg>"
def icoUser : String := "<svg width=\"15\" height=\"15\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.8\"><circle cx=\"12\" cy=\"8\" r=\"4\"/><path d=\"M4 21v-1a6 6 0 0 1 6-6h4a6 6 0 0 1 6 6v1\"/></svg>"

def dialogs (wsOptions : String) : String :=
  "<dialog id=\"enrollDlg\"><div class=\"dlg-head\"><h2 class=\"dlg-title\">Enroll device</h2>" ++
  "<button class=\"icon-btn\" type=\"button\" onclick=\"enrollDlg.close()\">✕</button></div>" ++
  "<form id=\"enrollForm\" class=\"auth-form\">" ++
  "<div class=\"field\"><label for=\"enrWs\">Workspace</label><select id=\"enrWs\">" ++ wsOptions ++ "</select></div>" ++
  "<div class=\"field\"><label for=\"enrName\">Device name</label><input id=\"enrName\" placeholder=\"macbook-air\" required></div>" ++
  "<div class=\"field\"><label for=\"enrPlat\">Platform</label><select id=\"enrPlat\">" ++
  "<option value=\"macOS / arm64\">macOS / arm64</option><option value=\"Linux / amd64\">Linux / amd64</option>" ++
  "<option value=\"Linux / arm64\">Linux / arm64</option><option value=\"Windows / amd64\">Windows / amd64</option></select></div>" ++
  "<p class=\"err\" id=\"enrErr\"></p>" ++
  "<div class=\"dlg-actions\"><button class=\"or-button ghost\" type=\"button\" onclick=\"enrollDlg.close()\">Cancel</button>" ++
  "<button class=\"or-button\" type=\"submit\">Enroll</button></div></form></dialog>" ++
  "<dialog id=\"delAcctDlg\"><div class=\"dlg-head\"><h2 class=\"dlg-title\">Delete account</h2>" ++
  "<button class=\"icon-btn\" type=\"button\" onclick=\"delAcctDlg.close()\">✕</button></div>" ++
  "<p class=\"meta\">This permanently removes your account, owned workspaces, and enrolled devices.</p>" ++
  "<div class=\"dlg-actions\"><button class=\"or-button ghost\" type=\"button\" onclick=\"delAcctDlg.close()\">Cancel</button>" ++
  "<button class=\"or-button danger\" id=\"confirmDelAcct\" type=\"button\">Delete account</button></div></dialog>" ++
  "<dialog id=\"confirmDlg\"><div class=\"dlg-head\"><h2 class=\"dlg-title\" id=\"confirmTitle\">Confirm</h2>" ++
  "<button class=\"icon-btn\" type=\"button\" onclick=\"confirmDlg.close()\">✕</button></div>" ++
  "<p class=\"meta\" id=\"confirmMsg\"></p>" ++
  "<div class=\"dlg-actions\"><button class=\"or-button ghost\" type=\"button\" onclick=\"confirmDlg.close()\">Cancel</button>" ++
  "<button class=\"or-button danger\" id=\"confirmOkBtn\" type=\"button\">Delete</button></div></dialog>" ++
  "<div class=\"ctx-menu\" id=\"ctxMenu\" hidden></div>"

end Rc.ServerWebHtml
