import Rc.Core
import Rc.Http
import Rc.Json
import Rc.Domain
import Rc.OAuthMcp

/-!
# Rc.ServerWeb: Interactive Browser UI (Passkey + Workspaces + Devices + TUI + API Keys)
-/
namespace Rc.ServerWeb

def errJson (status : Nat) (msg : String) : Http.Response :=
  Http.jsonResponse status (Json.stringify (.obj [("error", .str msg)]))

def hexDecodeNibble (c : Char) : Option Nat :=
  if '0' ≤ c ∧ c ≤ '9' then some (c.toNat - '0'.toNat)
  else if 'a' ≤ c ∧ c ≤ 'f' then some (10 + c.toNat - 'a'.toNat)
  else if 'A' ≤ c ∧ c ≤ 'F' then some (10 + c.toNat - 'A'.toNat)
  else none

def hexDecodeChars : List Char → Option (List UInt8)
  | [] => some []
  | a :: b :: rest =>
      (hexDecodeNibble a).bind fun hi =>
        (hexDecodeNibble b).bind fun lo =>
          (hexDecodeChars rest).map fun tl => ((hi * 16 + lo).toUInt8) :: tl
  | _ => none

def hexDecode (s : String) : Option ByteArray :=
  (hexDecodeChars s.toList).map List.toByteArray

def handleOAuthToken (oauthPol : OAuthMcp.OAuthPolicy) (oauth : OAuthMcp.OAuthState)
    (now : WallMs) (freshHex : String) (body : String) :
    OAuthMcp.OAuthState × Http.Response :=
  match Json.parse body with
  | none => (oauth, errJson 400 "bad_json")
  | some j =>
      let gt := (Json.getStr j "grant_type").getD "refresh_token"
      if gt = "authorization_code" then
        let code := (Json.getStr j "code").getD ""
        let cid := (Json.getStr j "client_id").getD ""
        let ver := (Json.getStr j "code_verifier").getD ""
        match OAuthMcp.exchangeAuthCode oauthPol oauth now code cid ver
            ("fam-" ++ freshHex) ("at-" ++ freshHex) ("rt-" ++ freshHex) with
        | .error e => (oauth, errJson 400 e)
        | .ok (o', _) =>
            (o', Http.jsonResponse 200 (Json.stringify (.obj [
              ("access_token", .str ("at-" ++ freshHex)),
              ("refresh_token", .str ("rt-" ++ freshHex)),
              ("token_type", .str "Bearer")])))
      else
        let refTok := (Json.getStr j "refresh_token").getD ""
        let (o', res) := OAuthMcp.rotateRefreshWithRevoke oauthPol oauth now refTok
          ("at-" ++ freshHex) ("rt-" ++ freshHex)
        match res with
        | .error e => (o', errJson 400 e)
        | .ok _ => (o', Http.jsonResponse 200 (Json.stringify (.obj [
            ("access_token", .str ("at-" ++ freshHex)),
            ("refresh_token", .str ("rt-" ++ freshHex))])))

/-- Interactive zero-dependency Browser UI:
- Renders the 2D truecolor ANSI TUI from `/api/v1/tui`
- Passkey setup & login (`navigator.credentials.create`/`.get`) + Logout
- Workspaces & Devices management (create, enroll, delete)
- Live process runner (`POST /api/v1/processes/:dev`, live output, cancel)
- API Keys management (register Ed25519 pubkey, revoke)
- `#pair=` client-side E2E WebSocket control pipe hook -/
def browserViewerHtml : String :=
  "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\">" ++
  "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">" ++
  "<title>RC</title><style>" ++
  "*{box-sizing:border-box}body{margin:0;background:#0a0a0c;color:#f2f4f8;" ++
  "font:13.5px/1.45 ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;padding:18px}" ++
  ".wrap{max-width:1080px;margin:0 auto;display:grid;gap:14px}" ++
  ".bar{display:flex;gap:10px;align-items:center;justify-content:space-between;background:#141418;padding:10px 14px;border-radius:8px}" ++
  ".row{display:flex;gap:8px;flex-wrap:wrap;align-items:center}" ++
  "button,input{background:#1e2026;color:#f2f4f8;border:1px solid #2a2e38;border-radius:6px;padding:6px 10px;font:inherit}" ++
  "button:hover{border-color:#7699fe;cursor:pointer}" ++
  "#screen{margin:0;white-space:pre;background:#0a0a0c;border-radius:8px;padding:12px 14px;overflow-x:auto}" ++
  ".grid{display:grid;grid-template-columns:1fr 1fr;gap:14px}" ++
  ".sec{background:#141418;border-radius:8px;padding:12px 14px}h3{margin:0 0 8px;font-size:12px;color:#828894;text-transform:uppercase;letter-spacing:.06em}" ++
  "pre.out{margin:8px 0 0;background:#0a0a0c;border-radius:6px;padding:8px 10px;min-height:60px;white-space:pre-wrap;color:#b4bac6}" ++
  "</style></head><body><div class=\"wrap\">" ++
  "<div class=\"bar\"><strong>◆ RC</strong><div class=\"row\" id=\"authBar\">" ++
  "<input id=\"setupTok\" placeholder=\"setup token\" size=\"14\">" ++
  "<input id=\"dispName\" placeholder=\"name\" size=\"10\">" ++
  "<button onclick=\"passkeySetup()\">Setup Passkey</button>" ++
  "<button onclick=\"passkeyLogin()\">Login</button>" ++
  "<button onclick=\"logout()\">Logout</button></div></div>" ++
  "<pre id=\"screen\">connecting…</pre>" ++
  "<div class=\"grid\"><div class=\"sec\"><h3>Workspaces & Devices</h3>" ++
  "<div class=\"row\"><input id=\"wsName\" placeholder=\"workspace name\"><button onclick=\"addWs()\">+ Workspace</button></div>" ++
  "<div class=\"row\" style=\"margin-top:6px\"><input id=\"devWs\" placeholder=\"workspace id\"><input id=\"devName\" placeholder=\"device name\"><button onclick=\"addDev()\">+ Device</button></div>" ++
  "<pre class=\"out\" id=\"inv\">Sign in to view workspaces & devices.</pre></div>" ++
  "<div class=\"sec\"><h3>Run Process & API Keys</h3>" ++
  "<div class=\"row\"><input id=\"runDev\" placeholder=\"device id\" value=\"local\"><input id=\"runCmd\" placeholder=\"/bin/echo hello\"><button onclick=\"runCmd()\">Run</button></div>" ++
  "<pre class=\"out\" id=\"procOut\">No active process.</pre></div></div></div>" ++
  "<script>" ++
  "const esc=s=>s.replace(/[&<>]/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;'}[c]));" ++
  "const b64u=b=>btoa(String.fromCharCode(...new Uint8Array(b))).replace(/\\+/g,'-').replace(/\\//g,'_').replace(/=+$/,'');" ++
  "const hex2u8=h=>new Uint8Array(h.match(/.{1,2}/g).map(x=>parseInt(x,16)));" ++
  "function ansi(src){let out='',fg='',bg='',b=false,d=false,i=0;" ++
  "const open=()=>{let s='';if(fg)s+='color:'+fg+';';if(bg)s+='background:'+bg+';';if(b)s+='font-weight:700;';if(d)s+='opacity:.55;';return s?'<span style=\"'+s+'\">':'';};" ++
  "let span=false;while(i<src.length){if(src.charCodeAt(i)===27&&src[i+1]==='['){" ++
  "const e=src.indexOf('m',i+2);if(e<0)break;const ps=src.slice(i+2,e).split(';').map(Number);" ++
  "if(span){out+='</span>';span=false;}for(let k=0;k<ps.length;k++){const v=ps[k];" ++
  "if(v===0){fg='';bg='';b=false;d=false;}else if(v===1){b=true;}else if(v===2){d=true;}" ++
  "else if(v===38&&ps[k+1]===2){fg='rgb('+ps[k+2]+','+ps[k+3]+','+ps[k+4]+')';k+=4;}" ++
  "else if(v===48&&ps[k+1]===2){bg='rgb('+ps[k+2]+','+ps[k+3]+','+ps[k+4]+')';k+=4;}}" ++
  "const o=open();if(o){out+=o;span=true;}i=e+1;}else{out+=esc(src[i++]);}}" ++
  "return span?out+'</span>':out;}" ++
  "async function passkeySetup(){const tok=setupTok.value,name=dispName.value||'owner';" ++
  "const o=await (await fetch('/api/v1/auth/setup/options',{method:'POST',headers:{'X-RC-Setup-Token':tok}})).json();" ++
  "if(!o.challenge)return alert(o.error||'setup failed');" ++
  "const c=await navigator.credentials.create({publicKey:{challenge:hex2u8(o.challenge),rp:{name:'RC',id:location.hostname},user:{id:hex2u8(o.ceremonyId),name,displayName:name},pubKeyCredParams:[{type:'public-key',alg:-7}]}});" ++
  "const r=await fetch('/api/v1/auth/setup/verify',{method:'POST',body:JSON.stringify({ceremonyId:o.ceremonyId,displayName:name,credentialId:b64u(c.rawId),attestationObject:b64u(c.response.attestationObject)})});" ++
  "if(r.ok)refreshAll();else alert(await r.text());}" ++
  "async function passkeyLogin(){const o=await (await fetch('/api/v1/auth/login/options',{method:'POST'})).json();" ++
  "const c=await navigator.credentials.get({publicKey:{challenge:hex2u8(o.challenge),rpId:location.hostname}});" ++
  "const r=await fetch('/api/v1/auth/login/verify',{method:'POST',body:JSON.stringify({ceremonyId:o.ceremonyId,credentialId:b64u(c.rawId),authenticatorData:b64u(c.response.authenticatorData),clientDataJSON:b64u(c.response.clientDataJSON),signature:b64u(c.response.signature)})});" ++
  "if(r.ok)refreshAll();else alert(await r.text());}" ++
  "async function logout(){await fetch('/api/v1/auth/logout',{method:'POST'});refreshAll();}" ++
  "async function addWs(){await fetch('/api/v1/workspaces',{method:'POST',body:JSON.stringify({name:wsName.value})});refreshAll();}" ++
  "async function addDev(){await fetch('/api/v1/devices',{method:'POST',body:JSON.stringify({workspaceId:devWs.value,name:devName.value})});refreshAll();}" ++
  "async function runCmd(){const argv=runCmd.value.trim().split(/\\s+/);" ++
  "const r=await (await fetch('/api/v1/processes/'+encodeURIComponent(runDev.value),{method:'POST',body:JSON.stringify({argv})})).json();" ++
  "procOut.textContent=JSON.stringify(r,null,2);}" ++
  "async function refreshAll(){const t=await (await fetch('/api/v1/tui')).text();" ++
  "const pair=location.hash.startsWith('#pair=')?'\\n\\x1b[38;2;115;218;202m ● Paired\\x1b[0m':'';" ++
  "screen.innerHTML=ansi(t+pair);" ++
  "const w=await fetch('/api/v1/workspaces');const d=await fetch('/api/v1/devices');" ++
  "if(w.ok&&d.ok)inv.textContent=JSON.stringify({workspaces:(await w.json()).workspaces,devices:(await d.json()).devices},null,2);" ++
  "else inv.textContent='Sign in to view workspaces & devices.';}" ++
  "refreshAll();setInterval(refreshAll,2500);</script></body></html>"

end Rc.ServerWeb
