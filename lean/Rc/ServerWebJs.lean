/-!
# Rc.ServerWebJs: State-driven Control Plane UI controller (Passkey, Devices, API, MCP, Account)
-/
namespace Rc.ServerWebJs

def script : String :=
  "const $=id=>document.getElementById(id);" ++
  "const esc=s=>String(s).replace(/[&<>\"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','\"':'&quot;',\"'\":'&#39;'}[c]));" ++
  "const b64u=b=>btoa(String.fromCharCode(...new Uint8Array(b))).replace(/\\+/g,'-').replace(/\\//g,'_').replace(/=+$/,'');" ++
  "const hex2u8=h=>new Uint8Array((h.match(/.{1,2}/g)||[]).map(x=>parseInt(x,16)));" ++
  "const u8hex=a=>Array.from(new Uint8Array(a)).map(b=>b.toString(16).padStart(2,'0')).join('');" ++
  "const friendlyErr=e=>({unknown_credential:'Passkey not recognized for this instance.',bad_setup_token:'Invalid setup token.'," ++
  "setup_closed:'Setup is already complete.',unauthorized:'Session expired. Please sign in again.'}[e]||e||'Request failed');" ++
  "let S={status:null,me:null,workspaces:[],devices:[],keys:[],openWs:{},view:'devices',deviceId:null,addingWs:false,newKeyMsg:''};" ++
  "function showView(v){$('view-setup').hidden=v!=='setup';$('view-login').hidden=v!=='login';$('view-app').hidden=v!=='app';}" ++
  "async function boot(){" ++
  "const st=await fetch('/api/v1/status').then(r=>r.json()).catch(()=>({setupRequired:false}));S.status=st;" ++
  "if(st.setupRequired){$('setupTokWrap').hidden=!st.setupTokenRequired;$('setupTokOpt').hidden=!!st.setupTokenRequired;showView('setup');return;}" ++
  "const meRes=await fetch('/api/v1/me').catch(()=>null);" ++
  "if(meRes&&meRes.ok){S.me=await meRes.json();$('footerUser').textContent=S.me.displayName||S.me.userId;showView('app');await loadData();}" ++
  "else{S.me=null;$('signupRow').hidden=!st.publicSignup;showView('login');}}" ++
  "async function loadData(){" ++
  "const[wR,dR,kR]=await Promise.all([fetch('/api/v1/workspaces'),fetch('/api/v1/devices'),fetch('/api/v1/tokens')]);" ++
  "if(wR.status===401){S.me=null;return boot();}" ++
  "if(wR.ok)S.workspaces=(await wR.json()).workspaces||[];" ++
  "if(dR.ok)S.devices=(await dR.json()).devices||[];" ++
  "if(kR.ok)S.keys=(await kR.json()).keys||[];" ++
  "renderSidebar();renderPage();}" ++
  "function wsNameOf(id){const w=S.workspaces.find(x=>x.id===id);return w?w.name:'Personal';}" ++
  "function renderSidebar(){" ++
  "document.querySelectorAll('[data-nav]').forEach(b=>b.classList.toggle('active',b.dataset.nav===S.view&&!S.deviceId));" ++
  "const el=$('wsTree');let html='';" ++
  "if(S.addingWs){html+='<input class=\"inline-ws\" id=\"newWsIn\" placeholder=\"Workspace name\" autocomplete=\"off\">';}" ++
  "for(const w of S.workspaces){const open=S.openWs[w.id]!==false;" ++
  "const devs=S.devices.filter(d=>d.workspaceId===w.id);" ++
  "html+='<button class=\"ws-row\" data-ws=\"'+esc(w.id)+'\"><span style=\"width:12px;color:var(--or-text-subtle)\">'+(open?'▾':'▸')+'</span><span class=\"dev-name\">'+esc(w.name)+'</span></button>';" ++
  "if(open){for(const d of devs.slice(0,5)){const act=S.view==='device'&&S.deviceId===d.id;" ++
  "html+='<button class=\"dev-row'+(act?' active':'')+'\" data-dev=\"'+esc(d.id)+'\"><span class=\"dot'+(d.online?' on':'')+'\"></span><span class=\"dev-name\">'+esc(d.name)+'</span></button>';}" ++
  "if(!devs.length){html+='<div class=\"quiet\" style=\"padding-left:24px\">No devices</div>';}}}" ++
  "el.innerHTML=html;" ++
  "el.querySelectorAll('[data-ws]').forEach(b=>b.onclick=()=>{S.openWs[b.dataset.ws]=S.openWs[b.dataset.ws]===false;renderSidebar();});" ++
  "el.querySelectorAll('[data-dev]').forEach(b=>b.onclick=()=>{S.view='device';S.deviceId=b.dataset.dev;renderSidebar();renderPage();});" ++
  "const inp=$('newWsIn');if(inp){inp.focus();inp.onkeydown=async e=>{if(e.key==='Escape'){S.addingWs=false;renderSidebar();}" ++
  "if(e.key==='Enter'){const name=inp.value.trim();S.addingWs=false;if(name){await fetch('/api/v1/workspaces',{method:'POST',body:JSON.stringify({name})});await loadData();}else renderSidebar();}};" ++
  "inp.onblur=()=>{if(S.addingWs){S.addingWs=false;renderSidebar();}};}}" ++
  "function openEnroll(){const sel=$('enrWs');sel.innerHTML=S.workspaces.map(w=>'<option value=\"'+esc(w.id)+'\">'+esc(w.name)+'</option>').join('');" ++
  "$('enrName').value='';$('enrErr').textContent='';$('enrollDlg').showModal();}" ++
  "function renderDevices(){" ++
  "const on=S.devices.filter(d=>d.online).length,off=S.devices.length-on;" ++
  "let rows=S.devices.map(d=>'<tr data-open=\"'+esc(d.id)+'\"><td><strong>'+esc(d.name)+'</strong><span class=\"sub-txt\">'+esc(wsNameOf(d.workspaceId))+'</span></td>'+" ++
  "'<td><span class=\"plat-badge\">'+esc(d.platform||'Linux · amd64')+'</span></td>'+" ++
  "'<td><span class=\"stat-pill'+(d.online?' on':'')+'\"><span class=\"dot'+(d.online?' on':'')+'\"></span>'+(d.online?'ONLINE':'OFFLINE')+'</span></td></tr>').join('');" ++
  "if(!rows)rows='<tr><td colspan=\"3\" class=\"meta\" style=\"padding:28px 16px\">No devices enrolled yet. Click <strong>Enroll device</strong> to connect your first computer.</td></tr>';" ++
  "return '<div class=\"page-head\"><div><h1 class=\"page-title\">Devices</h1></div>'+" ++
  "'<div class=\"head-actions\"><button class=\"or-button\" id=\"enrollOpenBtn\">Enroll device</button></div></div>'+" ++
  "'<div class=\"metrics\"><div class=\"metric\"><span class=\"metric-k\">Nodes</span><span class=\"metric-v\">'+S.devices.length+'</span></div>'+" ++
  "'<div class=\"metric\"><span class=\"metric-k\">Online</span><span class=\"metric-v pos\">'+on+'</span></div>'+" ++
  "'<div class=\"metric\"><span class=\"metric-k\">Offline</span><span class=\"metric-v\">'+off+'</span></div>'+" ++
  "'<div class=\"metric\"><span class=\"metric-k\">Workspaces</span><span class=\"metric-v\">'+S.workspaces.length+'</span></div></div>'+" ++
  "'<table class=\"tbl\"><thead><tr><th>Node</th><th>Platform</th><th>Status</th></tr></thead><tbody>'+rows+'</tbody></table>';}" ++
  "function renderDeviceDetail(){" ++
  "const d=S.devices.find(x=>x.id===S.deviceId);if(!d){S.view='devices';S.deviceId=null;return renderDevices();}" ++
  "return '<div class=\"page-head\"><div><p class=\"eyebrow\">Device · '+esc(wsNameOf(d.workspaceId))+'</p><h1 class=\"page-title\">'+esc(d.name)+'</h1></div>'+" ++
  "'<div class=\"head-actions\"><span class=\"stat-pill'+(d.online?' on':'')+'\"><span class=\"dot'+(d.online?' on':'')+'\"></span>'+(d.online?'ONLINE':'OFFLINE')+'</span>'+" ++
  "'<button class=\"or-button danger\" id=\"delDevBtn\">Delete</button></div></div>'+" ++
  "'<div class=\"section\"><h2>Identity</h2><p class=\"mono\">ID: '+esc(d.id)+' &nbsp;·&nbsp; Platform: '+esc(d.platform||'unknown')+'</p></div>'+" ++
  "'<div class=\"section\"><h2>Connect from CLI</h2><pre class=\"code-box\">curl -fsSL https://github.com/OhRats-Technologies/rc/releases/latest/download/install.sh | sh\\nrc run '+esc(d.id)+' -- /bin/sh -c \"uname -a\"</pre></div>';}" ++
  "function renderApi(){" ++
  "let rows=S.keys.map(k=>'<tr><td class=\"mono\">'+esc(k.id)+'</td><td style=\"text-align:right\"><button class=\"text-action\" data-rev=\"'+esc(k.id)+'\">Revoke</button></td></tr>').join('');" ++
  "if(!rows)rows='<tr><td colspan=\"2\" class=\"meta\">No API keys registered.</td></tr>';" ++
  "const banner=S.newKeyMsg?'<div class=\"section\"><h2>One-time private key (copy now)</h2><pre class=\"code-box\">'+esc(S.newKeyMsg)+'</pre></div>':'';" ++
  "return '<div class=\"page-head\"><div><h1 class=\"page-title\">API</h1></div>'+" ++
  "'<div class=\"head-actions\"><button class=\"or-button\" id=\"newKeyBtn\">+ New key</button></div></div>'+" ++
  "'<p class=\"meta\">Ed25519 proof-of-possession keys for automation. Private keys are generated in your browser and never stored on RC.</p>'+banner+" ++
  "'<table class=\"tbl\"><thead><tr><th>Key ID</th><th></th></tr></thead><tbody>'+rows+'</tbody></table>';}" ++
  "function renderMcp(){" ++
  "const url=location.origin+'/mcp';" ++
  "return '<div class=\"page-head\"><div><h1 class=\"page-title\">MCP</h1></div></div>'+" ++
  "'<p class=\"meta\">Remote Model Context Protocol endpoint with OAuth 2.1 PKCE and passkey-backed execution grants.</p>'+" ++
  "'<div class=\"section\"><h2>Endpoint</h2><pre class=\"code-box\">'+esc(url)+'</pre></div>'+" ++
  "'<div class=\"section\"><h2>Tools</h2><table class=\"tbl\"><tbody>'+" ++
  "'<tr><td class=\"mono\">machines_list</td><td class=\"meta\">List enrolled computers (observe)</td></tr>'+" ++
  "'<tr><td class=\"mono\">process_run</td><td class=\"meta\">Start a process with optional wait_ms &amp; idempotency_key (terminal)</td></tr>'+" ++
  "'<tr><td class=\"mono\">process_status</td><td class=\"meta\">Read bounded cursor output journal</td></tr>'+" ++
  "'<tr><td class=\"mono\">process_input</td><td class=\"meta\">Write exact bytes or EOF to stdin</td></tr>'+" ++
  "'<tr><td class=\"mono\">process_cancel</td><td class=\"meta\">Send INT, TERM, or KILL</td></tr>'+" ++
  "'<tr><td class=\"mono\">image_view</td><td class=\"meta\">View an image asset (observe)</td></tr></tbody></table></div>';}" ++
  "function renderAccount(){" ++
  "return '<div class=\"page-head\"><div><p class=\"eyebrow\">Account</p><h1 class=\"page-title\">'+esc(S.me.displayName||S.me.userId)+'</h1></div></div>'+" ++
  "'<div class=\"section\"><h2>Identity</h2><p class=\"mono\">User ID: '+esc(S.me.userId)+'</p></div>'+" ++
  "'<div class=\"section\"><h2>Danger zone</h2><p class=\"meta\">Deleting your account removes owned workspaces and enrolled devices.</p>'+" ++
  "'<div><button class=\"or-button danger\" id=\"openDelAcct\">Delete account</button></div></div>';}" ++
  "function renderPage(){" ++
  "const root=$('pageRoot');" ++
  "root.innerHTML=S.view==='device'?renderDeviceDetail():S.view==='api'?renderApi():S.view==='mcp'?renderMcp():S.view==='account'?renderAccount():renderDevices();" ++
  "if($('enrollOpenBtn'))$('enrollOpenBtn').onclick=openEnroll;" ++
  "root.querySelectorAll('[data-open]').forEach(tr=>tr.onclick=()=>{S.view='device';S.deviceId=tr.dataset.open;renderSidebar();renderPage();});" ++
  "if($('delDevBtn'))$('delDevBtn').onclick=async()=>{await fetch('/api/v1/devices/'+encodeURIComponent(S.deviceId),{method:'DELETE'});S.view='devices';S.deviceId=null;await loadData();};" ++
  "if($('newKeyBtn'))$('newKeyBtn').onclick=async()=>{const kp=await crypto.subtle.generateKey({name:'Ed25519'},true,['sign','verify']);" ++
  "const rawPub=await crypto.subtle.exportKey('raw',kp.publicKey);const pkcs8=await crypto.subtle.exportKey('pkcs8',kp.privateKey);" ++
  "const r=await fetch('/api/v1/tokens',{method:'POST',body:JSON.stringify({pubkey:u8hex(rawPub)})});" ++
  "if(r.ok){const j=await r.json();S.newKeyMsg='Key ID: '+j.id+'\\nPrivate (PKCS8 b64url): '+b64u(pkcs8);await loadData();}};" ++
  "root.querySelectorAll('[data-rev]').forEach(b=>b.onclick=async()=>{await fetch('/api/v1/tokens/'+encodeURIComponent(b.dataset.rev),{method:'DELETE'});await loadData();});" ++
  "if($('openDelAcct'))$('openDelAcct').onclick=()=>$('delAcctDlg').showModal();}" ++
  -- Event wiring
  "document.querySelectorAll('[data-nav]').forEach(b=>b.onclick=()=>{S.view=b.dataset.nav;S.deviceId=null;S.newKeyMsg='';renderSidebar();renderPage();});" ++
  "$('acctBtn').onclick=()=>{S.view='account';S.deviceId=null;renderSidebar();renderPage();};" ++
  "$('addWsBtn').onclick=()=>{S.addingWs=true;renderSidebar();};" ++
  "$('toggleSide').onclick=()=>{const h=document.documentElement;h.dataset.sidebar=h.dataset.sidebar==='closed'?'open':'closed';};" ++
  "$('signOutBtn').onclick=async()=>{await fetch('/api/v1/auth/logout',{method:'POST'});S.me=null;S.workspaces=[];S.devices=[];await boot();};" ++
  "$('enrollForm').onsubmit=async e=>{e.preventDefault();$('enrErr').textContent='';" ++
  "const pub=u8hex(crypto.getRandomValues(new Uint8Array(32)));" ++
  "const r=await fetch('/api/v1/devices',{method:'POST',body:JSON.stringify({workspaceId:$('enrWs').value,name:$('enrName').value.trim(),platform:$('enrPlat').value,pubkey:pub})});" ++
  "if(r.ok){const j=await r.json();$('enrollDlg').close();S.view='device';S.deviceId=j.id;await loadData();}" ++
  "else{$('enrErr').textContent=friendlyErr((await r.json().catch(()=>({}))).error);}};" ++
  "$('confirmDelAcct').onclick=async()=>{await fetch('/api/v1/me',{method:'DELETE'});$('delAcctDlg').close();S.me=null;await boot();};" ++
  "$('setupForm').onsubmit=async e=>{e.preventDefault();$('setupErr').textContent='';const btn=$('setupBtn');btn.disabled=true;" ++
  "try{const name=($('setupName').value||'').trim()||'Owner';const tok=($('setupTok').value||$('setupTokOptIn').value||'').trim();" ++
  "const o=await fetch('/api/v1/auth/setup/options',{method:'POST',headers:tok?{'X-RC-Setup-Token':tok}:{}}).then(r=>r.json());" ++
  "if(!o.challenge)throw new Error(friendlyErr(o.error));" ++
  "const c=await navigator.credentials.create({publicKey:{challenge:hex2u8(o.challenge),rp:{name:'RC',id:location.hostname}," ++
  "user:{id:hex2u8(o.ceremonyId),name,displayName:name},pubKeyCredParams:[{type:'public-key',alg:-7}]}});" ++
  "const r=await fetch('/api/v1/auth/setup/verify',{method:'POST',body:JSON.stringify({ceremonyId:o.ceremonyId,displayName:name,credentialId:b64u(c.rawId),attestationObject:b64u(c.response.attestationObject)})});" ++
  "if(!r.ok)throw new Error(friendlyErr((await r.json().catch(()=>({}))).error));await boot();" ++
  "}catch(err){$('setupErr').textContent=err.message||'Setup failed';}finally{btn.disabled=false;}};" ++
  "$('loginBtn').onclick=async()=>{$('loginErr').textContent='';const btn=$('loginBtn');btn.disabled=true;" ++
  "try{const o=await fetch('/api/v1/auth/login/options',{method:'POST'}).then(r=>r.json());" ++
  "if(!o.challenge)throw new Error(friendlyErr(o.error));" ++
  "const c=await navigator.credentials.get({publicKey:{challenge:hex2u8(o.challenge),rpId:location.hostname}});" ++
  "const r=await fetch('/api/v1/auth/login/verify',{method:'POST',body:JSON.stringify({ceremonyId:o.ceremonyId,credentialId:b64u(c.rawId),authenticatorData:b64u(c.response.authenticatorData),clientDataJSON:b64u(c.response.clientDataJSON),signature:b64u(c.response.signature)})});" ++
  "if(!r.ok)throw new Error(friendlyErr((await r.json().catch(()=>({}))).error));await boot();" ++
  "}catch(err){$('loginErr').textContent=err.message||'Sign-in failed';}finally{btn.disabled=false;}};" ++
  "boot();"

end Rc.ServerWebJs
