/-!
# Rc.ServerWebJs: Minimal browser bindings ONLY (WebAuthn, WebSocket Terminal, SSE, thin actions)
Zero client-side page state machine — Lean owns all page rendering and routing.
-/
namespace Rc.ServerWebJs

def script : String :=
  "const $=id=>document.getElementById(id);" ++
  "const b64u=b=>btoa(String.fromCharCode(...new Uint8Array(b))).replace(/\\+/g,'-').replace(/\\//g,'_').replace(/=+$/,'');" ++
  "const hex2u8=h=>new Uint8Array((h.match(/.{1,2}/g)||[]).map(x=>parseInt(x,16)));" ++
  "const u8hex=a=>Array.from(new Uint8Array(a)).map(b=>b.toString(16).padStart(2,'0')).join('');" ++
  "const errTxt=e=>({unknown_credential:'Passkey not recognized.',bad_setup_token:'Invalid setup token.',owner_required:'Owner role required.',last_owner_protected:'Cannot remove last owner.'}[e]||e||'Request failed');" ++
  "if(location.hash.startsWith('#approve=')||location.hash.startsWith('#enroll=')){try{sessionStorage.setItem('rc_pending_hash',location.hash);}catch(_){}}" ++
  "const postAuthHref=()=>{let h='';try{h=sessionStorage.getItem('rc_pending_hash')||'';}catch(_){}return '/devices'+h;};" ++
  "async function doReg(oUrl,vUrl,name,tok,errEl,btn){errEl.textContent='';btn.disabled=true;try{" ++
  "const o=await fetch(oUrl,{method:'POST',headers:tok?{'X-RC-Setup-Token':tok}:{}}).then(r=>r.json());if(!o.challenge)throw new Error(errTxt(o.error));" ++
  "const c=await navigator.credentials.create({publicKey:{challenge:hex2u8(o.challenge),rp:{name:'RC',id:location.hostname},user:{id:hex2u8(o.ceremonyId),name,displayName:name},pubKeyCredParams:[{type:'public-key',alg:-7}]}});" ++
  "const r=await fetch(vUrl,{method:'POST',body:JSON.stringify({ceremonyId:o.ceremonyId,displayName:name,credentialId:b64u(c.rawId),attestationObject:b64u(c.response.attestationObject)})});" ++
  "if(!r.ok)throw new Error(errTxt((await r.json().catch(()=>({}))).error));location.href=postAuthHref();}catch(e){errEl.textContent=e.message||'Failed';btn.disabled=false;}}" ++
  "if($('setupForm'))$('setupForm').onsubmit=e=>{e.preventDefault();doReg('/api/v1/auth/setup/options','/api/v1/auth/setup/verify',($('setupName').value||'').trim()||'Owner',($('setupTok')?.value||'').trim(),$('setupErr'),$('setupBtn'));};" ++
  "if($('signupForm'))$('signupForm').onsubmit=e=>{e.preventDefault();doReg('/api/v1/auth/signup/options','/api/v1/auth/signup/verify',($('signupName').value||'').trim()||'User','',$('signupErr'),$('signupBtn'));};" ++
  "if($('loginBtn'))$('loginBtn').onclick=async()=>{$('loginErr').textContent='';const btn=$('loginBtn');btn.disabled=true;try{" ++
  "const o=await fetch('/api/v1/auth/login/options',{method:'POST'}).then(r=>r.json());if(!o.challenge)throw new Error(errTxt(o.error));" ++
  "const c=await navigator.credentials.get({publicKey:{challenge:hex2u8(o.challenge),rpId:location.hostname}});" ++
  "const r=await fetch('/api/v1/auth/login/verify',{method:'POST',body:JSON.stringify({ceremonyId:o.ceremonyId,credentialId:b64u(c.rawId),authenticatorData:b64u(c.response.authenticatorData),clientDataJSON:b64u(c.response.clientDataJSON),signature:b64u(c.response.signature)})});" ++
  "if(!r.ok)throw new Error(errTxt((await r.json().catch(()=>({}))).error));location.href=postAuthHref();}catch(e){$('loginErr').textContent=e.message||'Sign-in failed';btn.disabled=false;}};" ++
  "let qrIv=null;if($('qrLoginBtn'))$('qrLoginBtn').onclick=async()=>{if(qrIv){clearInterval(qrIv);qrIv=null;}const r=await fetch('/api/v1/auth/qr/start',{method:'POST'}).then(x=>x.json()).catch(()=>({}));" ++
  "if(!r.code){$('loginErr').textContent='QR unavailable';return;}$('qrSvg').innerHTML=r.svg||'';$('qrBox').hidden=false;" ++
  "qrIv=setInterval(async()=>{const p=await fetch('/api/v1/auth/qr/poll?code='+encodeURIComponent(r.code)).then(x=>x.json()).catch(()=>({}));" ++
  "if(p.status==='approved'){clearInterval(qrIv);qrIv=null;location.href=postAuthHref();}else if(p.status==='expired'){clearInterval(qrIv);qrIv=null;$('qrBox').hidden=true;$('loginErr').textContent='QR expired.';}},2000);};" ++
  -- Sidebar collapse & sign-out
  "if($('toggleSide'))$('toggleSide').onclick=()=>{const h=document.documentElement;h.dataset.sidebar=h.dataset.sidebar==='closed'?'open':'closed';};" ++
  "if($('signOutBtn'))$('signOutBtn').onclick=async()=>{await fetch('/api/v1/auth/logout',{method:'POST'});location.href='/';};" ++
  -- Confirm dialog & context menus
  "let cFn=null,activeWs=null;const closeCtx=()=>{if($('ctxMenu'))$('ctxMenu').hidden=true;};" ++
  "document.addEventListener('click',e=>{if(!e.target.closest('.ctx-menu')&&!e.target.closest('.row-more'))closeCtx();});" ++
  "document.addEventListener('keydown',e=>{if(e.key==='Escape')closeCtx();});" ++
  "if($('confirmOkBtn'))$('confirmOkBtn').onclick=async()=>{$('confirmDlg').close();if(cFn){const f=cFn;cFn=null;await f();}};" ++
  "const ask=(t,m,f)=>{$('confirmTitle').textContent=t;$('confirmMsg').textContent=m;cFn=f;$('confirmDlg').showModal();};" ++
  "const ctx=(b,items)=>{const m=$('ctxMenu');m.innerHTML=items.map((it,i)=>'<button class=\"ctx-item'+(it.d?' danger':'')+'\" data-i=\"'+i+'\">'+it.l+'</button>').join('');" ++
  "const r=b.getBoundingClientRect();m.style.left=Math.min(r.left,innerWidth-180)+'px';m.style.top=(r.bottom+4)+'px';m.hidden=false;" ++
  "m.querySelectorAll('[data-i]').forEach(x=>x.onclick=()=>{closeCtx();items[Number(x.dataset.i)].f();});};" ++
  "document.querySelectorAll('[data-wsm]').forEach(b=>b.onclick=e=>{e.stopPropagation();const id=b.dataset.wsm,nm=b.dataset.name;ctx(b,[" ++
  "{l:'Enroll device',f:()=>{$('enrWs').value=id;$('enrollDlg').showModal();}}," ++
  "{l:'Access',f:()=>{location.href='/workspaces/'+encodeURIComponent(id)+'/access';}}," ++
  "{l:'Rename',f:async()=>{const v=prompt('Rename workspace',nm);if(v&&v.trim()){const r=await fetch('/api/v1/workspaces/'+encodeURIComponent(id),{method:'PATCH',body:JSON.stringify({name:v.trim()})});if(r.ok)location.reload();}}}," ++
  "{l:'Delete',d:true,f:()=>ask('Delete workspace','Delete '+nm+' and its devices?',async()=>{const r=await fetch('/api/v1/workspaces/'+encodeURIComponent(id),{method:'DELETE'});if(r.ok)location.href='/devices';})}]);});" ++
  "document.querySelectorAll('[data-devm]').forEach(b=>b.onclick=e=>{e.stopPropagation();const id=b.dataset.devm,nm=b.dataset.name,it=[];" ++
  "it.push({l:'Rename',f:async()=>{const v=prompt('Rename device',nm);if(v&&v.trim()){const r=await fetch('/api/v1/devices/'+encodeURIComponent(id),{method:'PATCH',body:JSON.stringify({name:v.trim()})});if(r.ok)location.reload();}}});" ++
  "it.push({l:'Delete',d:true,f:()=>ask('Delete device','Remove '+nm+'?',async()=>{const r=await fetch('/api/v1/devices/'+encodeURIComponent(id),{method:'DELETE'});if(r.ok)location.href='/devices';})});ctx(b,it);});" ++
  -- Inline new workspace, enroll, API keys, members, account
  "if($('addWsBtn'))$('addWsBtn').onclick=()=>{const i=document.createElement('input');i.className='inline-ws';i.placeholder='Workspace name';$('wsTree').prepend(i);i.focus();" ++
  "i.onkeydown=async e=>{if(e.key==='Escape')i.remove();if(e.key==='Enter'){const v=i.value.trim();if(v){const r=await fetch('/api/v1/workspaces',{method:'POST',body:JSON.stringify({name:v})});if(r.ok)location.reload();}else i.remove();}};i.onblur=()=>i.remove();};" ++
  "if($('enrollOpenBtn'))$('enrollOpenBtn').onclick=()=>$('enrollDlg').showModal();" ++
  "if($('enrollForm'))$('enrollForm').onsubmit=async e=>{e.preventDefault();const pub=u8hex(crypto.getRandomValues(new Uint8Array(32)));" ++
  "const r=await fetch('/api/v1/devices',{method:'POST',body:JSON.stringify({workspaceId:$('enrWs').value,name:$('enrName').value.trim(),platform:$('enrPlat').value,pubkey:pub})});" ++
  "if(r.ok){const j=await r.json();location.href='/devices/'+encodeURIComponent(j.id);}else{$('enrErr').textContent=errTxt((await r.json().catch(()=>({}))).error);}};" ++
  "if($('delDevBtn'))$('delDevBtn').onclick=()=>ask('Delete device','Remove this device permanently?',async()=>{const r=await fetch('/api/v1/devices/'+encodeURIComponent($('delDevBtn').dataset.dev),{method:'DELETE'});if(r.ok)location.href='/devices';});" ++
  "if($('addMemForm'))$('addMemForm').onsubmit=async e=>{e.preventDefault();const ws=$('addMemForm').dataset.ws;const r=await fetch('/api/v1/workspaces/'+encodeURIComponent(ws)+'/members',{method:'POST',body:JSON.stringify({userId:$('memUid').value.trim(),role:$('memRole').value})});if(r.ok)location.reload();else $('memErr').textContent=errTxt((await r.json().catch(()=>({}))).error);};" ++
  "document.querySelectorAll('[data-rmm]').forEach(b=>b.onclick=async()=>{const r=await fetch('/api/v1/workspaces/'+encodeURIComponent(b.dataset.ws)+'/members',{method:'DELETE',body:JSON.stringify({userId:b.dataset.rmm})});if(r.ok)location.reload();else $('memErr').textContent=errTxt((await r.json().catch(()=>({}))).error);});" ++
  "if($('newKeyBtn'))$('newKeyBtn').onclick=async()=>{try{const kp=await crypto.subtle.generateKey({name:'Ed25519'},true,['sign','verify']);const pub=await crypto.subtle.exportKey('raw',kp.publicKey),pk8=await crypto.subtle.exportKey('pkcs8',kp.privateKey);" ++
  "const r=await fetch('/api/v1/tokens',{method:'POST',body:JSON.stringify({pubkey:u8hex(pub)})});if(r.ok){const j=await r.json();$('newKeyTxt').textContent='Key ID: '+j.id+'\\nPrivate (PKCS8 b64url): '+b64u(pk8);$('newKeyBox').hidden=false;}}catch(e){alert(e.message||'Ed25519 keygen unavailable in this browser');}};" ++
  "document.querySelectorAll('[data-rev]').forEach(b=>b.onclick=async()=>{const r=await fetch('/api/v1/tokens/'+encodeURIComponent(b.dataset.rev),{method:'DELETE'});if(r.ok)location.reload();});" ++
  "if($('acctTitle'))$('acctTitle').onclick=()=>{const h=$('acctTitle'),i=document.createElement('input');i.className='title-edit';i.value=h.textContent;h.replaceWith(i);i.focus();i.select();let done=false;" ++
  "const sv=async()=>{if(done)return;done=true;const v=i.value.trim();if(v){await fetch('/api/v1/me',{method:'PATCH',body:JSON.stringify({displayName:v})});}location.reload();};" ++
  "i.onkeydown=e=>{if(e.key==='Enter')sv();if(e.key==='Escape'){done=true;location.reload();}};i.onblur=sv;};" ++
  "if($('openDelAcct'))$('openDelAcct').onclick=()=>$('delAcctDlg').showModal();" ++
  "if($('confirmDelAcct'))$('confirmDelAcct').onclick=async()=>{const r=await fetch('/api/v1/me',{method:'DELETE'});if(r.ok)location.href='/';};" ++
  -- Live WebSocket Terminal (only present when Lean rendered #openTermBtn for an online device!)
  "const mapKey=e=>{if(e.ctrlKey&&e.key.length===1){const c=e.key.toLowerCase().charCodeAt(0);if(c>=97&&c<=122)return String.fromCharCode(c-96);}" ++
  "const m={Enter:'\\r',Backspace:'\\x7f',Tab:'\\t',Escape:'\\x1b',ArrowUp:'\\x1b[A',ArrowDown:'\\x1b[B',ArrowRight:'\\x1b[C',ArrowLeft:'\\x1b[D',Home:'\\x1b[H',End:'\\x1b[F',Delete:'\\x1b[3~'};" ++
  "if(m[e.key])return m[e.key];return(!e.ctrlKey&&!e.metaKey&&!e.altKey&&e.key.length===1)?e.key:null;};" ++
  "if($('openTermBtn'))$('openTermBtn').onclick=()=>{if(activeWs){try{activeWs.close();}catch(_){}activeWs=null;}const dev=$('openTermBtn').dataset.dev;" ++
  "$('termMount').innerHTML='<div class=\"term-box\"><div class=\"term-head\"><span>Terminal</span><div style=\"display:flex;gap:12px;align-items:center\"><span id=\"termSt\">connecting</span><button class=\"text-action\" id=\"closeTermBtn\" type=\"button\">Close</button></div></div><pre class=\"term-out\" id=\"termOut\" tabindex=\"0\"></pre></div>';" ++
  "const ws=new WebSocket((location.protocol==='https:'?'wss:':'ws:')+'//'+location.host+'/api/v1/terminal/'+encodeURIComponent(dev));activeWs=ws;" ++
  "const out=$('termOut');$('closeTermBtn').onclick=()=>{ws.close();activeWs=null;$('termMount').innerHTML='';};" ++
  "ws.onopen=()=>{$('termSt').textContent='connected';out.focus();ws.send(JSON.stringify({type:'resize',cols:Math.max(40,Math.floor(out.clientWidth/8)),rows:Math.max(12,Math.floor(out.clientHeight/18))}));};" ++
  "ws.onclose=()=>{if($('termSt'))$('termSt').textContent='disconnected';if(activeWs===ws)activeWs=null;};" ++
  "ws.onmessage=e=>{const s=String(e.data).replace(/\\x1b\\][^\\x07]*\\x07/g,'').replace(/\\x1b\\[[0-9;?]*[a-zA-Z]/g,'').replace(/\\x1b\\([A-Z0-9]/g,'');out.textContent+=s;out.scrollTop=out.scrollHeight;};" ++
  "out.onkeydown=e=>{if(ws.readyState!==1)return;const d=mapKey(e);if(d){e.preventDefault();ws.send(JSON.stringify({type:'input',data:d}));}};};" ++
  -- Live SSE presence reload (guarded against active terminal / revealed key) + hash approval flows
  "if($('signOutBtn')){try{const es=new EventSource('/api/v1/events');const rel=()=>{if(!activeWs&&(!$('newKeyBox')||$('newKeyBox').hidden))location.reload();};es.addEventListener('device.online',rel);es.addEventListener('device.offline',rel);}catch(_){}" ++
  "let h=location.hash||'';if(!h){try{h=sessionStorage.getItem('rc_pending_hash')||'';}catch(_){}}" ++
  "if(h.startsWith('#approve=')){try{sessionStorage.removeItem('rc_pending_hash');}catch(_){}fetch('/api/v1/auth/qr/approve',{method:'POST',body:JSON.stringify({code:h.slice(9)})}).then(r=>{if(r.ok){history.replaceState(null,'','/devices');location.reload();}});}" ++
  "if(h.startsWith('#enroll=')){try{sessionStorage.removeItem('rc_pending_hash');}catch(_){}const ws=$('enrWs')?.value;if(ws&&confirm('Approve device enrollment into your workspace?')){fetch('/api/v1/enroll/approve',{method:'POST',body:JSON.stringify({code:h.slice(8),workspaceId:ws})}).then(r=>r.json()).then(j=>{if(j.deviceId)location.href='/devices/'+encodeURIComponent(j.deviceId);});}else history.replaceState(null,'',location.pathname);}}"

end Rc.ServerWebJs
