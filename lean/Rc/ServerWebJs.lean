/-!
# Rc.ServerWebJs: Full OhRats Control Plane UI controller
(Passkey, Public Signup, QR Sign-in, Workspace/Device ellipsis menus, Access, Terminal, Account)
-/
namespace Rc.ServerWebJs

def script : String :=
  "const $=id=>document.getElementById(id);" ++
  "const esc=s=>String(s).replace(/[&<>\"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','\"':'&quot;',\"'\":'&#39;'}[c]));" ++
  "const b64u=b=>btoa(String.fromCharCode(...new Uint8Array(b))).replace(/\\+/g,'-').replace(/\\//g,'_').replace(/=+$/,'');" ++
  "const hex2u8=h=>new Uint8Array((h.match(/.{1,2}/g)||[]).map(x=>parseInt(x,16)));" ++
  "const u8hex=a=>Array.from(new Uint8Array(a)).map(b=>b.toString(16).padStart(2,'0')).join('');" ++
  "const friendlyErr=e=>({unknown_credential:'Passkey not recognized.',bad_setup_token:'Invalid setup token.'," ++
  "setup_closed:'Setup already complete.',unauthorized:'Session expired.',owner_required:'Owner role required.'," ++
  "last_owner_protected:'Cannot remove the last owner.'}[e]||e||'Request failed');" ++
  "let S={status:null,me:null,workspaces:[],devices:[],keys:[],members:[],openWs:{},view:'devices',deviceId:null,wsId:null,flowCode:'',termOpen:false,addingWs:false,renameKey:null,newKeyMsg:'',confirmFn:null};" ++
  "function showView(v){['setup','login','signup','app'].forEach(k=>{$('view-'+k).hidden=v!==k;});}" ++
  "function closeCtx(){$('ctxMenu').hidden=true;}" ++
  "document.addEventListener('click',e=>{if(!e.target.closest('.ctx-menu')&&!e.target.closest('.row-more'))closeCtx();});" ++
  "document.addEventListener('keydown',e=>{if(e.key==='Escape')closeCtx();});" ++
  "function openConfirm(title,msg,fn){$('confirmTitle').textContent=title;$('confirmMsg').textContent=msg;S.confirmFn=fn;$('confirmDlg').showModal();}" ++
  "$('confirmOkBtn').onclick=async()=>{$('confirmDlg').close();if(S.confirmFn){const f=S.confirmFn;S.confirmFn=null;await f();}};" ++
  "function openCtx(btn,items){const m=$('ctxMenu');m.innerHTML=items.map((it,i)=>'<button class=\"ctx-item'+(it.danger?' danger':'')+'\" data-ci=\"'+i+'\">'+esc(it.label)+'</button>').join('');" ++
  "const r=btn.getBoundingClientRect();m.style.left=Math.min(r.left,innerWidth-180)+'px';m.style.top=(r.bottom+4)+'px';m.hidden=false;" ++
  "m.querySelectorAll('[data-ci]').forEach(b=>b.onclick=()=>{closeCtx();items[Number(b.dataset.ci)].fn();});}" ++
  "async function boot(){" ++
  "const st=await fetch('/api/v1/status').then(r=>r.json()).catch(()=>({setupRequired:false}));S.status=st;" ++
  "if(st.setupRequired){stopSse();$('setupTokWrap').hidden=!st.setupTokenRequired;$('setupTokOpt').hidden=!!st.setupTokenRequired;showView('setup');return;}" ++
  "const meRes=await fetch('/api/v1/me').catch(()=>null);" ++
  "if(meRes&&meRes.ok){S.me=await meRes.json();$('footerUser').textContent=S.me.displayName||S.me.userId;showView('app');startSse();await loadData();await checkHashFlow();}" ++
  "else{stopSse();S.me=null;$('signupRow').hidden=!st.publicSignup;showView('login');}}" ++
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
  "for(const w of S.workspaces){const open=S.openWs[w.id]!==false;const devs=S.devices.filter(d=>d.workspaceId===w.id);" ++
  "if(S.renameKey==='ws:'+w.id){html+='<input class=\"inline-ws\" id=\"renIn\" value=\"'+esc(w.name)+'\">';}" ++
  "else{html+='<div class=\"row-wrap\"><button class=\"ws-row\" data-ws=\"'+esc(w.id)+'\"><span style=\"width:12px;color:var(--or-text-subtle)\">'+(open?'▾':'▸')+'</span><span class=\"dev-name\">'+esc(w.name)+'</span></button>'+" ++
  "'<button class=\"row-more\" data-wsm=\"'+esc(w.id)+'\" aria-label=\"Workspace actions\">⋯</button></div>';}" ++
  "if(open){for(const d of devs.slice(0,5)){const act=S.view==='device'&&S.deviceId===d.id;" ++
  "if(S.renameKey==='dev:'+d.id){html+='<input class=\"inline-ws\" id=\"renIn\" value=\"'+esc(d.name)+'\" style=\"padding-left:24px\">';}" ++
  "else{html+='<div class=\"row-wrap\"><button class=\"dev-row'+(act?' active':'')+'\" data-dev=\"'+esc(d.id)+'\"><span class=\"dot'+(d.online?' on':'')+'\"></span><span class=\"dev-name\">'+esc(d.name)+'</span></button>'+" ++
  "'<button class=\"row-more\" data-devm=\"'+esc(d.id)+'\" aria-label=\"Device actions\">⋯</button></div>';}}" ++
  "if(!devs.length){html+='<div class=\"quiet\" style=\"padding-left:24px\">No devices</div>';}}}" ++
  "el.innerHTML=html;" ++
  "el.querySelectorAll('[data-ws]').forEach(b=>b.onclick=()=>{S.openWs[b.dataset.ws]=S.openWs[b.dataset.ws]===false;renderSidebar();});" ++
  "el.querySelectorAll('[data-dev]').forEach(b=>b.onclick=()=>{closeTerm();S.view='device';S.deviceId=b.dataset.dev;S.termOpen=false;renderSidebar();renderPage();});" ++
  "el.querySelectorAll('[data-wsm]').forEach(b=>b.onclick=e=>{e.stopPropagation();const id=b.dataset.wsm;openCtx(b,[" ++
  "{label:'Enroll device',fn:()=>openEnroll(id)}," ++
  "{label:'Access',fn:async()=>{S.view='access';S.wsId=id;S.deviceId=null;await loadMembers(id);renderSidebar();renderPage();}}," ++
  "{label:'Rename',fn:()=>{S.renameKey='ws:'+id;renderSidebar();}}," ++
  "{label:'Delete',danger:true,fn:()=>openConfirm('Delete workspace','Delete '+wsNameOf(id)+' and all its devices?',async()=>{await fetch('/api/v1/workspaces/'+encodeURIComponent(id),{method:'DELETE'});if(S.wsId===id)S.view='devices';await loadData();})}]);});" ++
  "el.querySelectorAll('[data-devm]').forEach(b=>b.onclick=e=>{e.stopPropagation();const id=b.dataset.devm;const d=S.devices.find(x=>x.id===id);const items=[];" ++
  "if(d&&d.online)items.push({label:'Terminal',fn:()=>{S.view='device';S.deviceId=id;S.termOpen=true;renderSidebar();renderPage();}});" ++
  "items.push({label:'Rename',fn:()=>{S.renameKey='dev:'+id;renderSidebar();}});" ++
  "items.push({label:'Delete',danger:true,fn:()=>openConfirm('Delete device','Remove '+(d?d.name:id)+'?',async()=>{await fetch('/api/v1/devices/'+encodeURIComponent(id),{method:'DELETE'});if(S.deviceId===id){S.view='devices';S.deviceId=null;}await loadData();})});openCtx(b,items);});" ++
  "const nw=$('newWsIn');if(nw){nw.focus();nw.onkeydown=async e=>{if(e.key==='Escape'){S.addingWs=false;renderSidebar();}" ++
  "if(e.key==='Enter'){const name=nw.value.trim();S.addingWs=false;if(name){await fetch('/api/v1/workspaces',{method:'POST',body:JSON.stringify({name})});await loadData();}else renderSidebar();}};" ++
  "nw.onblur=()=>{if(S.addingWs){S.addingWs=false;renderSidebar();}};}" ++
  "const ri=$('renIn');if(ri){ri.focus();ri.select();ri.onkeydown=async e=>{if(e.key==='Escape'){S.renameKey=null;renderSidebar();}" ++
  "if(e.key==='Enter'){const v=ri.value.trim(),k=S.renameKey;S.renameKey=null;if(v&&k){const url=k.startsWith('ws:')?'/api/v1/workspaces/'+encodeURIComponent(k.slice(3)):'/api/v1/devices/'+encodeURIComponent(k.slice(4));" ++
  "await fetch(url,{method:'PATCH',body:JSON.stringify({name:v})});await loadData();}else renderSidebar();}};" ++
  "ri.onblur=()=>{if(S.renameKey){S.renameKey=null;renderSidebar();}};}}" ++
  "async function loadMembers(wsId){const r=await fetch('/api/v1/workspaces/'+encodeURIComponent(wsId)+'/members');S.members=r.ok?(await r.json()).members||[]:[];}" ++
  "function openEnroll(wsId){const sel=$('enrWs');sel.innerHTML=S.workspaces.map(w=>'<option value=\"'+esc(w.id)+'\"'+(w.id===wsId?' selected':'')+'>'+esc(w.name)+'</option>').join('');" ++
  "$('enrName').value='';$('enrErr').textContent='';$('enrollDlg').showModal();}" ++
  "function renderDevices(){" ++
  "const on=S.devices.filter(d=>d.online).length,off=S.devices.length-on;" ++
  "let rows=S.devices.map(d=>'<tr data-open=\"'+esc(d.id)+'\"><td><strong>'+esc(d.name)+'</strong><span class=\"sub-txt\">'+esc(wsNameOf(d.workspaceId))+'</span></td>'+" ++
  "'<td><span class=\"plat-badge\">'+esc(d.platform||'Linux / amd64')+'</span></td>'+" ++
  "'<td><span class=\"stat-pill'+(d.online?' on':'')+'\"><span class=\"dot'+(d.online?' on':'')+'\"></span>'+(d.online?'ONLINE':'OFFLINE')+'</span></td></tr>').join('');" ++
  "if(!rows)rows='<tr><td colspan=\"3\" class=\"meta\" style=\"padding:28px 16px\">No devices enrolled yet. Click <strong>Enroll device</strong> or run <code>rc enroll</code> on a computer.</td></tr>';" ++
  "return '<div class=\"page-head\"><div><h1 class=\"page-title\">Devices</h1></div>'+" ++
  "'<div class=\"head-actions\"><button class=\"or-button\" id=\"enrollOpenBtn\">Enroll device</button></div></div>'+" ++
  "'<div class=\"metrics\"><div class=\"metric\"><span class=\"metric-k\">Nodes</span><span class=\"metric-v\">'+S.devices.length+'</span></div>'+" ++
  "'<div class=\"metric\"><span class=\"metric-k\">Online</span><span class=\"metric-v pos\">'+on+'</span></div>'+" ++
  "'<div class=\"metric\"><span class=\"metric-k\">Offline</span><span class=\"metric-v\">'+off+'</span></div>'+" ++
  "'<div class=\"metric\"><span class=\"metric-k\">Workspaces</span><span class=\"metric-v\">'+S.workspaces.length+'</span></div></div>'+" ++
  "'<table class=\"tbl\"><thead><tr><th>Node</th><th>Platform</th><th>Status</th></tr></thead><tbody>'+rows+'</tbody></table>';}" ++
  "function renderDeviceDetail(){" ++
  "const d=S.devices.find(x=>x.id===S.deviceId);if(!d){S.view='devices';S.deviceId=null;return renderDevices();}" ++
  "if(!d.online&&S.termOpen){closeTerm();S.termOpen=false;}" ++
  "const term=S.termOpen&&d.online?'<div class=\"term-box\"><div class=\"term-head\"><span>Terminal · '+esc(d.name)+'</span><div style=\"display:flex;gap:12px;align-items:center\"><span id=\"termState\">connecting</span><button class=\"text-action\" id=\"closeTermBtn\">Close</button></div></div><pre class=\"term-out\" id=\"termOut\" tabindex=\"0\"></pre></div>':'';" ++
  "const termBtn=d.online?'<button class=\"or-button\" id=\"openTermBtn\">Terminal</button>':'<button class=\"or-button ghost\" disabled title=\"Device is offline\">Offline</button>';" ++
  "return '<div class=\"page-head\"><div><p class=\"eyebrow\">Device · '+esc(wsNameOf(d.workspaceId))+'</p><h1 class=\"page-title\">'+esc(d.name)+'</h1></div>'+" ++
  "'<div class=\"head-actions\"><span class=\"stat-pill'+(d.online?' on':'')+'\"><span class=\"dot'+(d.online?' on':'')+'\"></span>'+(d.online?'ONLINE':'OFFLINE')+'</span>'+termBtn+" ++
  "'<button class=\"or-button ghost\" id=\"renDevBtn\">Rename</button>'+" ++
  "'<button class=\"or-button danger\" id=\"delDevBtn\">Delete</button></div></div>'+term+" ++
  "'<div class=\"section\"><h2>Identity</h2><p class=\"mono\">ID: '+esc(d.id)+' &nbsp;·&nbsp; Platform: '+esc(d.platform||'unknown')+'</p></div>'+" ++
  "'<div class=\"section\"><h2>Connect from CLI</h2><pre class=\"code-box\">curl -fsSL https://github.com/OhRats-Technologies/rc/releases/latest/download/install.sh | sh\\nrc enroll --url '+esc(location.origin)+' --name '+esc(d.name)+'</pre></div>';}" ++
  "function renderAccess(){" ++
  "let rows=S.members.map(m=>'<tr><td><strong>'+esc(m.displayName)+'</strong><span class=\"sub-txt mono\">'+esc(m.userId)+'</span></td><td><span class=\"plat-badge\">'+esc(m.role)+'</span></td><td style=\"text-align:right\"><button class=\"text-action\" data-rmm=\"'+esc(m.userId)+'\">Remove</button></td></tr>').join('');" ++
  "return '<div class=\"page-head\"><div><p class=\"eyebrow\">Workspace / Access</p><h1 class=\"page-title\">'+esc(wsNameOf(S.wsId))+'</h1></div></div>'+" ++
  "'<form id=\"addMemForm\" style=\"display:flex;gap:10px;align-items:flex-end;max-width:560px\"><div class=\"field\" style=\"flex:1\"><label>User ID</label><input id=\"memUid\" placeholder=\"u-...\" required></div>'+" ++
  "'<div class=\"field\" style=\"width:130px\"><label>Role</label><select id=\"memRole\"><option value=\"operator\">operator</option><option value=\"viewer\">viewer</option><option value=\"owner\">owner</option></select></div>'+" ++
  "'<button class=\"or-button\" type=\"submit\">Add</button></form><p class=\"err\" id=\"memErr\"></p>'+" ++
  "'<table class=\"tbl\"><thead><tr><th>Member</th><th>Role</th><th></th></tr></thead><tbody>'+rows+'</tbody></table>';}" ++
  "function renderApi(){" ++
  "let rows=S.keys.map(k=>'<tr><td class=\"mono\">'+esc(k.id)+'</td><td style=\"text-align:right\"><button class=\"text-action\" data-rev=\"'+esc(k.id)+'\">Revoke</button></td></tr>').join('');" ++
  "if(!rows)rows='<tr><td colspan=\"2\" class=\"meta\">No API keys registered.</td></tr>';" ++
  "const banner=S.newKeyMsg?'<div class=\"section\"><h2>One-time private key (copy now)</h2><pre class=\"code-box\">'+esc(S.newKeyMsg)+'</pre></div>':'';" ++
  "return '<div class=\"page-head\"><div><h1 class=\"page-title\">API</h1></div><div class=\"head-actions\"><button class=\"or-button\" id=\"newKeyBtn\">+ New key</button></div></div>'+" ++
  "'<p class=\"meta\">Ed25519 proof-of-possession keys. Private keys are generated in your browser and never stored on RC.</p>'+banner+" ++
  "'<table class=\"tbl\"><thead><tr><th>Key ID</th><th></th></tr></thead><tbody>'+rows+'</tbody></table>';}" ++
  "function renderMcp(){" ++
  "return '<div class=\"page-head\"><div><h1 class=\"page-title\">MCP</h1></div></div>'+" ++
  "'<p class=\"meta\">Remote Model Context Protocol endpoint with OAuth 2.1 PKCE and passkey-backed execution grants.</p>'+" ++
  "'<div class=\"section\"><h2>Endpoint</h2><pre class=\"code-box\">'+esc(location.origin+'/mcp')+'</pre></div>'+" ++
  "'<div class=\"section\"><h2>Tools</h2><table class=\"tbl\"><tbody>'+" ++
  "'<tr><td class=\"mono\">machines_list</td><td class=\"meta\">List enrolled computers (observe)</td></tr>'+" ++
  "'<tr><td class=\"mono\">process_run</td><td class=\"meta\">Start process with wait_ms &amp; idempotency_key (terminal)</td></tr>'+" ++
  "'<tr><td class=\"mono\">process_status</td><td class=\"meta\">Read bounded cursor output journal</td></tr>'+" ++
  "'<tr><td class=\"mono\">process_input</td><td class=\"meta\">Write exact bytes or EOF</td></tr>'+" ++
  "'<tr><td class=\"mono\">process_cancel</td><td class=\"meta\">Send INT, TERM, or KILL</td></tr>'+" ++
  "'<tr><td class=\"mono\">image_view</td><td class=\"meta\">View an image asset (observe)</td></tr></tbody></table></div>';}" ++
  "function renderAccount(){" ++
  "return '<div class=\"page-head\"><div><p class=\"eyebrow\">Account</p><h1 class=\"page-title\" id=\"acctTitle\" style=\"cursor:text\" title=\"Click to rename\">'+esc(S.me.displayName||S.me.userId)+'</h1></div></div>'+" ++
  "'<div class=\"section\"><h2>Identity</h2><p class=\"mono\">User ID: '+esc(S.me.userId)+'</p></div>'+" ++
  "'<div class=\"section\"><h2>Danger zone</h2><p class=\"meta\">Deleting your account removes owned workspaces and enrolled devices.</p>'+" ++
  "'<div><button class=\"or-button danger\" id=\"openDelAcct\">Delete account</button></div></div>';}" ++
  "function renderApprove(){" ++
  "return '<div class=\"page-head\"><div><p class=\"eyebrow\">Sign-in approval</p><h1 class=\"page-title\">Approve device sign-in</h1></div></div>'+" ++
  "'<p class=\"meta\">Approve sign-in request <code class=\"mono\">'+esc(S.flowCode)+'</code> as <strong>'+esc(S.me.displayName)+'</strong>?</p>'+" ++
  "'<div><button class=\"or-button\" id=\"doApproveQr\">Approve sign-in</button></div><p class=\"err\" id=\"appErr\"></p>';}" ++
  "function renderEnrollApprove(){" ++
  "const opts=S.workspaces.map(w=>'<option value=\"'+esc(w.id)+'\">'+esc(w.name)+'</option>').join('');" ++
  "return '<div class=\"page-head\"><div><p class=\"eyebrow\">Device enrollment</p><h1 class=\"page-title\">Approve computer</h1></div></div>'+" ++
  "'<div class=\"field\" style=\"max-width:340px\"><label>Workspace</label><select id=\"enrAppWs\">'+opts+'</select></div>'+" ++
  "'<div><button class=\"or-button\" id=\"doApproveEnr\">Approve device</button></div><p class=\"err\" id=\"appErr\"></p>';}" ++
  "function renderPage(){" ++
  "const root=$('pageRoot');" ++
  "root.innerHTML=S.view==='device'?renderDeviceDetail():S.view==='access'?renderAccess():S.view==='api'?renderApi():S.view==='mcp'?renderMcp():S.view==='account'?renderAccount():S.view==='approve'?renderApprove():S.view==='enroll_approve'?renderEnrollApprove():renderDevices();" ++
  "if($('enrollOpenBtn'))$('enrollOpenBtn').onclick=()=>openEnroll(S.workspaces[0]?.id);" ++
  "root.querySelectorAll('[data-open]').forEach(tr=>tr.onclick=()=>{S.view='device';S.deviceId=tr.dataset.open;S.termOpen=false;renderSidebar();renderPage();});" ++
  "if($('openTermBtn'))$('openTermBtn').onclick=()=>{S.termOpen=true;renderPage();openTerm(S.deviceId);};" ++
  "if($('closeTermBtn'))$('closeTermBtn').onclick=()=>{closeTerm();S.termOpen=false;renderPage();};" ++
  "if(S.view==='device'&&S.termOpen&&$('termOut'))openTerm(S.deviceId);" ++
  "if($('renDevBtn'))$('renDevBtn').onclick=()=>{S.renameKey='dev:'+S.deviceId;renderSidebar();};" ++
  "if($('delDevBtn'))$('delDevBtn').onclick=()=>openConfirm('Delete device','Remove this device permanently?',async()=>{closeTerm();await fetch('/api/v1/devices/'+encodeURIComponent(S.deviceId),{method:'DELETE'});S.view='devices';S.deviceId=null;await loadData();});" ++
  "if($('addMemForm'))$('addMemForm').onsubmit=async e=>{e.preventDefault();$('memErr').textContent='';const r=await fetch('/api/v1/workspaces/'+encodeURIComponent(S.wsId)+'/members',{method:'POST',body:JSON.stringify({userId:$('memUid').value.trim(),role:$('memRole').value})});if(r.ok){await loadMembers(S.wsId);renderPage();}else{$('memErr').textContent=friendlyErr((await r.json().catch(()=>({}))).error);}};" ++
  "root.querySelectorAll('[data-rmm]').forEach(b=>b.onclick=async()=>{const r=await fetch('/api/v1/workspaces/'+encodeURIComponent(S.wsId)+'/members',{method:'DELETE',body:JSON.stringify({userId:b.dataset.rmm})});if(r.ok){await loadMembers(S.wsId);renderPage();}else{$('memErr').textContent=friendlyErr((await r.json().catch(()=>({}))).error);}});" ++
  "if($('newKeyBtn'))$('newKeyBtn').onclick=async()=>{const kp=await crypto.subtle.generateKey({name:'Ed25519'},true,['sign','verify']);const rawPub=await crypto.subtle.exportKey('raw',kp.publicKey);const pkcs8=await crypto.subtle.exportKey('pkcs8',kp.privateKey);" ++
  "const r=await fetch('/api/v1/tokens',{method:'POST',body:JSON.stringify({pubkey:u8hex(rawPub)})});if(r.ok){const j=await r.json();S.newKeyMsg='Key ID: '+j.id+'\\nPrivate (PKCS8 b64url): '+b64u(pkcs8);await loadData();}};" ++
  "root.querySelectorAll('[data-rev]').forEach(b=>b.onclick=async()=>{await fetch('/api/v1/tokens/'+encodeURIComponent(b.dataset.rev),{method:'DELETE'});await loadData();});" ++
  "if($('acctTitle'))$('acctTitle').onclick=()=>{const h=$('acctTitle');const inp=document.createElement('input');inp.className='title-edit';inp.value=S.me.displayName||'';h.replaceWith(inp);inp.focus();inp.select();" ++
  "const save=async()=>{const v=inp.value.trim();if(v&&v!==S.me.displayName){const r=await fetch('/api/v1/me',{method:'PATCH',body:JSON.stringify({displayName:v})});if(r.ok){S.me.displayName=v;$('footerUser').textContent=v;}}renderPage();};" ++
  "inp.onkeydown=e=>{if(e.key==='Enter')save();if(e.key==='Escape')renderPage();};inp.onblur=save;};" ++
  "if($('openDelAcct'))$('openDelAcct').onclick=()=>$('delAcctDlg').showModal();" ++
  "if($('doApproveQr'))$('doApproveQr').onclick=async()=>{const r=await fetch('/api/v1/auth/qr/approve',{method:'POST',body:JSON.stringify({code:S.flowCode})});if(r.ok){history.replaceState(null,'','/');S.view='devices';renderPage();}else{$('appErr').textContent='Approval failed';}};" ++
  "if($('doApproveEnr'))$('doApproveEnr').onclick=async()=>{const r=await fetch('/api/v1/enroll/approve',{method:'POST',body:JSON.stringify({code:S.flowCode,workspaceId:$('enrAppWs').value})});if(r.ok){const j=await r.json();history.replaceState(null,'','/');S.view='device';S.deviceId=j.deviceId;await loadData();}else{$('appErr').textContent='Enrollment failed';}};}" ++
  -- Global events
  "document.querySelectorAll('[data-nav]').forEach(b=>b.onclick=()=>{closeTerm();S.view=b.dataset.nav;S.deviceId=null;S.newKeyMsg='';renderSidebar();renderPage();});" ++
  "$('acctBtn').onclick=()=>{closeTerm();S.view='account';S.deviceId=null;renderSidebar();renderPage();};" ++
  "$('addWsBtn').onclick=()=>{S.addingWs=true;renderSidebar();};" ++
  "$('toggleSide').onclick=()=>{const h=document.documentElement;h.dataset.sidebar=h.dataset.sidebar==='closed'?'open':'closed';};" ++
  "$('signOutBtn').onclick=async()=>{closeTerm();await fetch('/api/v1/auth/logout',{method:'POST'});S.me=null;S.workspaces=[];S.devices=[];await boot();};" ++
  "$('qrLoginBtn').onclick=startQrLogin;$('openSignupBtn').onclick=()=>showView('signup');" ++
  "$('enrollForm').onsubmit=async e=>{e.preventDefault();$('enrErr').textContent='';const pub=u8hex(crypto.getRandomValues(new Uint8Array(32)));" ++
  "const r=await fetch('/api/v1/devices',{method:'POST',body:JSON.stringify({workspaceId:$('enrWs').value,name:$('enrName').value.trim(),platform:$('enrPlat').value,pubkey:pub})});" ++
  "if(r.ok){const j=await r.json();$('enrollDlg').close();S.view='device';S.deviceId=j.id;await loadData();}else{$('enrErr').textContent=friendlyErr((await r.json().catch(()=>({}))).error);}};" ++
  "$('confirmDelAcct').onclick=async()=>{await fetch('/api/v1/me',{method:'DELETE'});$('delAcctDlg').close();S.me=null;await boot();};" ++
  "async function doPasskeyReg(optUrl,verUrl,name,tok,errEl,btn){errEl.textContent='';btn.disabled=true;try{" ++
  "const o=await fetch(optUrl,{method:'POST',headers:tok?{'X-RC-Setup-Token':tok}:{}}).then(r=>r.json());if(!o.challenge)throw new Error(friendlyErr(o.error));" ++
  "const c=await navigator.credentials.create({publicKey:{challenge:hex2u8(o.challenge),rp:{name:'RC',id:location.hostname},user:{id:hex2u8(o.ceremonyId),name,displayName:name},pubKeyCredParams:[{type:'public-key',alg:-7}]}});" ++
  "const r=await fetch(verUrl,{method:'POST',body:JSON.stringify({ceremonyId:o.ceremonyId,displayName:name,credentialId:b64u(c.rawId),attestationObject:b64u(c.response.attestationObject)})});" ++
  "if(!r.ok)throw new Error(friendlyErr((await r.json().catch(()=>({}))).error));await boot();}catch(err){errEl.textContent=err.message||'Registration failed';}finally{btn.disabled=false;}}" ++
  "$('setupForm').onsubmit=e=>{e.preventDefault();doPasskeyReg('/api/v1/auth/setup/options','/api/v1/auth/setup/verify',($('setupName').value||'').trim()||'Owner',($('setupTok').value||$('setupTokOptIn').value||'').trim(),$('setupErr'),$('setupBtn'));};" ++
  "$('signupForm').onsubmit=e=>{e.preventDefault();doPasskeyReg('/api/v1/auth/signup/options','/api/v1/auth/signup/verify',($('signupName').value||'').trim()||'User','',$('signupErr'),$('signupBtn'));};" ++
  "$('loginBtn').onclick=async()=>{$('loginErr').textContent='';const btn=$('loginBtn');btn.disabled=true;try{" ++
  "const o=await fetch('/api/v1/auth/login/options',{method:'POST'}).then(r=>r.json());if(!o.challenge)throw new Error(friendlyErr(o.error));" ++
  "const c=await navigator.credentials.get({publicKey:{challenge:hex2u8(o.challenge),rpId:location.hostname}});" ++
  "const r=await fetch('/api/v1/auth/login/verify',{method:'POST',body:JSON.stringify({ceremonyId:o.ceremonyId,credentialId:b64u(c.rawId),authenticatorData:b64u(c.response.authenticatorData),clientDataJSON:b64u(c.response.clientDataJSON),signature:b64u(c.response.signature)})});" ++
  "if(!r.ok)throw new Error(friendlyErr((await r.json().catch(()=>({}))).error));await boot();}catch(err){$('loginErr').textContent=err.message||'Sign-in failed';}finally{btn.disabled=false;}};" ++
  "window.addEventListener('hashchange',checkHashFlow);boot();"

end Rc.ServerWebJs
