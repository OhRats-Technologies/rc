/-!
# Rc.ServerWebJs: State-machine controller, Passkey WebAuthn, Sidebar tree, ANSI TUI
-/
namespace Rc.ServerWebJs

def script : String :=
  "const $=id=>document.getElementById(id);" ++
  "const esc=s=>String(s).replace(/[&<>]/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;'}[c]));" ++
  "const b64u=b=>btoa(String.fromCharCode(...new Uint8Array(b))).replace(/\\+/g,'-').replace(/\\//g,'_').replace(/=+$/,'');" ++
  "const hex2u8=h=>new Uint8Array((h.match(/.{1,2}/g)||[]).map(x=>parseInt(x,16)));" ++
  "function ansi(src){let out='',fg='',bg='',b=false,d=false,i=0,span=false;" ++
  "const open=()=>{let s='';if(fg)s+='color:'+fg+';';if(bg)s+='background:'+bg+';';if(b)s+='font-weight:700;';if(d)s+='opacity:.55;';return s?'<span style=\"'+s+'\">':'';};" ++
  "while(i<src.length){if(src.charCodeAt(i)===27&&src[i+1]==='['){" ++
  "const e=src.indexOf('m',i+2);if(e<0)break;const ps=src.slice(i+2,e).split(';').map(Number);" ++
  "if(span){out+='</span>';span=false;}for(let k=0;k<ps.length;k++){const v=ps[k];" ++
  "if(v===0){fg='';bg='';b=false;d=false;}else if(v===1){b=true;}else if(v===2){d=true;}" ++
  "else if(v===38&&ps[k+1]===2){fg='rgb('+ps[k+2]+','+ps[k+3]+','+ps[k+4]+')';k+=4;}" ++
  "else if(v===48&&ps[k+1]===2){bg='rgb('+ps[k+2]+','+ps[k+3]+','+ps[k+4]+')';k+=4;}}" ++
  "const o=open();if(o){out+=o;span=true;}i=e+1;}else{out+=esc(src[i++]);}}" ++
  "return span?out+'</span>':out;}" ++
  "let S={status:null,me:null,workspaces:[],devices:[],openWs:{},target:'local',timer:null,addingWs:false};" ++
  "function showView(v){$('view-setup').hidden=v!=='setup';$('view-login').hidden=v!=='login';$('view-app').hidden=v!=='app';}" ++
  "function stopPoll(){if(S.timer){clearInterval(S.timer);S.timer=null;}}" ++
  "function startPoll(){stopPoll();refreshApp();S.timer=setInterval(()=>{if(!document.hidden)refreshApp();},3000);}" ++
  "async function boot(){" ++
  "const st=await fetch('/api/v1/status').then(r=>r.json()).catch(()=>({setupRequired:false}));S.status=st;" ++
  "const paired=location.hash.startsWith('#pair=');" ++
  "if(st.setupRequired&&!paired){stopPoll();$('setupTokWrap').hidden=!st.setupTokenRequired;$('setupTokOpt').hidden=!!st.setupTokenRequired;showView('setup');return;}" ++
  "const meRes=await fetch('/api/v1/me').catch(()=>null);" ++
  "if(meRes&&meRes.ok){S.me=await meRes.json();}else{S.me=null;}" ++
  "if(S.me||paired){showView('app');renderFooter();startPoll();}" ++
  "else{stopPoll();$('signupRow').hidden=!st.publicSignup;showView('login');}}" ++
  "function renderFooter(){" ++
  "const paired=location.hash.startsWith('#pair=');" ++
  "if(S.me){$('footerUser').textContent=S.me.displayName||S.me.userId;$('signOutBtn').hidden=false;}" ++
  "else if(paired){$('footerUser').innerHTML='<span class=\"dot on\" style=\"display:inline-block;margin-right:6px\"></span>Paired';$('signOutBtn').hidden=true;}}" ++
  "function renderTree(){" ++
  "const el=$('wsTree');let html='';" ++
  "if(S.addingWs){html+='<input class=\"inline-ws\" id=\"newWsIn\" placeholder=\"Workspace name\" autocomplete=\"off\">';}" ++
  "const localActive=S.target==='local';" ++
  "html+='<button class=\"dev-row'+(localActive?' active':'')+'\" style=\"padding-left:8px\" data-dev=\"local\"><span class=\"dot on\"></span><span class=\"dev-name\">local</span></button>';" ++
  "for(const w of S.workspaces){const open=S.openWs[w.id]!==false;" ++
  "const devs=S.devices.filter(d=>d.workspaceId===w.id);" ++
  "html+='<button class=\"ws-row\" data-ws=\"'+esc(w.id)+'\"><span class=\"ws-caret\">'+(open?'▾':'▸')+'</span><span class=\"dev-name\">'+esc(w.name)+'</span></button>';" ++
  "if(open){html+='<div class=\"ws-children\">';" ++
  "for(const d of devs.slice(0,5)){const act=S.target===d.id;" ++
  "html+='<button class=\"dev-row'+(act?' active':'')+'\" data-dev=\"'+esc(d.id)+'\"><span class=\"dot'+(d.online?' on':'')+'\"></span><span class=\"dev-name\">'+esc(d.name)+'</span></button>';}" ++
  "if(!devs.length){html+='<div class=\"quiet\" style=\"padding-left:22px\">No devices</div>';}" ++
  "html+='</div>';}}" ++
  "if(!S.workspaces.length&&!S.devices.length&&!S.addingWs){html+='<div class=\"quiet\">No remote devices.</div>';}" ++
  "el.innerHTML=html;" ++
  "el.querySelectorAll('[data-ws]').forEach(b=>b.onclick=()=>{const id=b.dataset.ws;S.openWs[id]=S.openWs[id]===false;renderTree();});" ++
  "el.querySelectorAll('[data-dev]').forEach(b=>b.onclick=()=>{S.target=b.dataset.dev;renderTree();updateBar();});" ++
  "const inp=$('newWsIn');if(inp){inp.focus();inp.onkeydown=async e=>{if(e.key==='Escape'){S.addingWs=false;renderTree();}" ++
  "if(e.key==='Enter'){const name=inp.value.trim();S.addingWs=false;if(name){await fetch('/api/v1/workspaces',{method:'POST',body:JSON.stringify({name})});await refreshApp();}else renderTree();}};" ++
  "inp.onblur=()=>{if(S.addingWs){S.addingWs=false;renderTree();}};}}" ++
  "function updateBar(){const d=S.devices.find(x=>x.id===S.target);const name=d?d.name:'local';const on=d?d.online:true;" ++
  "$('barDot').className='dot'+(on?' on':'');$('barTarget').textContent=name;}" ++
  "async function refreshApp(){" ++
  "try{const t=await fetch('/api/v1/tui').then(r=>r.text());$('screen').innerHTML='<div>'+ansi(t)+'</div>';$('barState').textContent='live';}" ++
  "catch(_){$('barState').textContent='offline';}" ++
  "if(S.me){const[wRes,dRes]=await Promise.all([fetch('/api/v1/workspaces'),fetch('/api/v1/devices')]);" ++
  "if(wRes.status===401||dRes.status===401){S.me=null;boot();return;}" ++
  "if(wRes.ok)S.workspaces=(await wRes.json()).workspaces||[];" ++
  "if(dRes.ok)S.devices=(await dRes.json()).devices||[];}" ++
  "renderTree();updateBar();}" ++
  "$('setupForm').onsubmit=async e=>{e.preventDefault();$('setupErr').textContent='';const btn=$('setupBtn');btn.disabled=true;" ++
  "try{const name=($('setupName').value||'').trim()||'Owner';const tok=($('setupTok').value||$('setupTokOptIn').value||'').trim();" ++
  "const o=await fetch('/api/v1/auth/setup/options',{method:'POST',headers:tok?{'X-RC-Setup-Token':tok}:{}}).then(r=>r.json());" ++
  "if(!o.challenge)throw new Error(o.error||'Setup unavailable');" ++
  "const c=await navigator.credentials.create({publicKey:{challenge:hex2u8(o.challenge),rp:{name:'RC',id:location.hostname}," ++
  "user:{id:hex2u8(o.ceremonyId),name,displayName:name},pubKeyCredParams:[{type:'public-key',alg:-7}]}});" ++
  "const r=await fetch('/api/v1/auth/setup/verify',{method:'POST',body:JSON.stringify({ceremonyId:o.ceremonyId,displayName:name,credentialId:b64u(c.rawId),attestationObject:b64u(c.response.attestationObject)})});" ++
  "if(!r.ok)throw new Error((await r.json().catch(()=>({}))).error||'Verification failed');await boot();" ++
  "}catch(err){$('setupErr').textContent=err.message||'Setup failed';}finally{btn.disabled=false;}};" ++
  "$('loginBtn').onclick=async()=>{$('loginErr').textContent='';const btn=$('loginBtn');btn.disabled=true;" ++
  "try{const o=await fetch('/api/v1/auth/login/options',{method:'POST'}).then(r=>r.json());" ++
  "if(!o.challenge)throw new Error(o.error||'Sign-in unavailable');" ++
  "const c=await navigator.credentials.get({publicKey:{challenge:hex2u8(o.challenge),rpId:location.hostname}});" ++
  "const r=await fetch('/api/v1/auth/login/verify',{method:'POST',body:JSON.stringify({ceremonyId:o.ceremonyId,credentialId:b64u(c.rawId),authenticatorData:b64u(c.response.authenticatorData),clientDataJSON:b64u(c.response.clientDataJSON),signature:b64u(c.response.signature)})});" ++
  "if(!r.ok)throw new Error((await r.json().catch(()=>({}))).error||'Sign-in failed');await boot();" ++
  "}catch(err){$('loginErr').textContent=err.message||'Sign-in failed';}finally{btn.disabled=false;}};" ++
  "$('signOutBtn').onclick=async()=>{await fetch('/api/v1/auth/logout',{method:'POST'});S.me=null;S.workspaces=[];S.devices=[];await boot();};" ++
  "$('addWsBtn').onclick=()=>{S.addingWs=true;renderTree();};" ++
  "$('toggleSide').onclick=()=>{const h=document.documentElement;h.dataset.sidebar=h.dataset.sidebar==='closed'?'open':'closed';};" ++
  "window.addEventListener('hashchange',boot);boot();"

end Rc.ServerWebJs
