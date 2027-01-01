/-!
# Rc.ServerWebJs: Minimal browser bindings ONLY (WebAuthn, WebSocket Terminal, SSE, thin actions)
Zero client-side page state machine — Lean owns all page rendering and routing.
-/
namespace Rc.ServerWebJs

def script : String :=
  "const $=id=>document.getElementById(id);" ++
  "const b64u=b=>btoa(String.fromCharCode(...new Uint8Array(b))).replace(/\\+/g,'-').replace(/\\//g,'_').replace(/=+$/,'');" ++
  "const hex2u8=h=>new Uint8Array((h.match(/.{1,2}/g)||[]).map(x=>parseInt(x,16)));" ++
  "const hexToBytes=h=>new Uint8Array((h.match(/.{1,2}/g)||[]).map(x=>parseInt(x,16)));" ++
  "const u8hex=a=>Array.from(new Uint8Array(a)).map(b=>b.toString(16).padStart(2,'0')).join('');" ++
  "const b64uToU8=s=>{s=String(s).replace(/-/g,'+').replace(/_/g,'/');while(s.length%4)s+='=';const b=atob(s);return Uint8Array.from(b,c=>c.charCodeAt(0));};" ++
  "const errTxt=e=>({unknown_credential:'Passkey not recognized.',bad_setup_token:'Invalid setup token.',owner_required:'Owner role required.',last_owner_protected:'Cannot remove last owner.'}[e]||e||'Request failed');" ++
  "async function ensureStepUp(){const o=await fetch('/api/v1/auth/step-up/options',{method:'POST',body:'{}'}).then(r=>r.json());if(!o.challenge)throw new Error(errTxt(o.error));" ++
  "const c=await navigator.credentials.get({publicKey:{challenge:hexToBytes(o.challenge),rpId:location.hostname,userVerification:'required'}});if(!c)throw new Error('Passkey cancelled');" ++
  "const r=await fetch('/api/v1/auth/step-up/verify',{method:'POST',body:JSON.stringify({ceremonyId:o.ceremonyId,credentialId:b64u(c.rawId),authenticatorData:b64u(c.response.authenticatorData),clientDataJSON:b64u(c.response.clientDataJSON),signature:b64u(c.response.signature)})});" ++
  "const j=await r.json().catch(()=>({}));if(!r.ok||j.ok===false)throw new Error(errTxt(j.error));return true;}" ++
  "let ctrl=null;" ++
  "function idbOpen(){return new Promise((res,rej)=>{const q=indexedDB.open('rc-security',1);q.onupgradeneeded=()=>{q.result.createObjectStore('keys');};q.onsuccess=()=>res(q.result);q.onerror=()=>rej(q.error);});}" ++
  "async function idbGet(k){const db=await idbOpen();return new Promise((res,rej)=>{const rq=db.transaction('keys').objectStore('keys').get(k);rq.onsuccess=()=>res(rq.result||null);rq.onerror=()=>rej(rq.error);});}" ++
  "async function idbPut(k,v){const db=await idbOpen();return new Promise((res,rej)=>{const rq=db.transaction('keys','readwrite').objectStore('keys').put(v,k);rq.onsuccess=()=>res();rq.onerror=()=>rej(rq.error);});}" ++
  "async function loadControlKey(){if(ctrl)return ctrl;try{localStorage.removeItem('rc_ctrl_id');localStorage.removeItem('rc_ctrl_pub');localStorage.removeItem('rc_ctrl_priv');}catch(_){}" ++
  "let rec=null;try{rec=await idbGet('control-key');}catch(_){}" ++
  "if(rec&&rec.priv&&rec.pub){ctrl={id:rec.id,keyId:rec.id,priv:rec.priv,pubRaw:b64uToU8(rec.pub)};return ctrl;}" ++
  "const kp=await crypto.subtle.generateKey({name:'Ed25519'},false,['sign','verify']);const pubRaw=new Uint8Array(await crypto.subtle.exportKey('raw',kp.publicKey));" ++
  "const id=crypto.randomUUID?crypto.randomUUID():'c-'+Date.now().toString(16)+'-'+Math.random().toString(16).slice(2);" ++
  "try{await idbPut('control-key',{id,pub:b64u(pubRaw),priv:kp.privateKey});}catch(_){}" ++
  "ctrl={id,keyId:id,priv:kp.privateKey,pubRaw};return ctrl;}" ++
  "async function ensureControlAuthorized(){const c=await loadControlKey();let st=null;try{st=await fetch('/api/v1/control/clients/'+encodeURIComponent(c.id)).then(r=>r.json());}catch(_){}" ++
  "if(st&&st.authorized){const exp=st.expiresAt||0;if(!exp||exp-Date.now()>=60000)return c;}" ++
  "const o=await fetch('/api/v1/control/authorize/options',{method:'POST',body:JSON.stringify({keyId:c.id,pubkey:u8hex(c.pubRaw)})}).then(r=>r.json());if(!o.challenge)throw new Error(errTxt(o.error));" ++
  "const cred=await navigator.credentials.get({publicKey:{challenge:hexToBytes(o.challenge),rpId:location.hostname,userVerification:'required'}});if(!cred)throw new Error('Passkey cancelled');" ++
  "const r=await fetch('/api/v1/control/authorize/verify',{method:'POST',body:JSON.stringify({authorizationId:o.authorizationId,ceremonyId:o.ceremonyId,credentialId:b64u(cred.rawId),authenticatorData:b64u(cred.response.authenticatorData),clientDataJSON:b64u(cred.response.clientDataJSON),signature:b64u(cred.response.signature)})});" ++
  "const j=await r.json().catch(()=>({}));if(!r.ok||j.ok===false)throw new Error(errTxt(j.error));return c;}" ++
  "async function signHex(payloadHex){const c=await loadControlKey();const sig=await crypto.subtle.sign('Ed25519',c.priv,hexToBytes(payloadHex));return u8hex(sig);}" ++
  "if(location.hash.startsWith('#approve=')||location.hash.startsWith('#enroll=')){try{sessionStorage.setItem('rc_pending_hash',location.hash);}catch(_){}}" ++
  "const postAuthHref=()=>{let h='';try{h=sessionStorage.getItem('rc_pending_hash')||'';}catch(_){}if(h.startsWith('#approve=')||h.startsWith('#enroll='))return '/devices'+h;" ++
  "const nx=document.querySelector('[data-next]')?.value||'';const badCtrl=[...nx].some(c=>{const n=c.charCodeAt(0);return n<=32||n===127;});if(nx.startsWith('/')&&!nx.startsWith('//')&&!nx.includes(String.fromCharCode(92))&&!badCtrl)return nx;return '/devices';};" ++
  "async function doReg(oUrl,vUrl,name,tok,errEl,btn){errEl.textContent='';btn.disabled=true;try{" ++
  "const o=await fetch(oUrl,{method:'POST',headers:tok?{'X-RC-Setup-Token':tok}:{}}).then(r=>r.json());if(!o.challenge)throw new Error(errTxt(o.error));" ++
  "const c=await navigator.credentials.create({publicKey:{challenge:hex2u8(o.challenge),rp:{name:'RC',id:location.hostname},user:{id:hex2u8(o.ceremonyId),name,displayName:name},pubKeyCredParams:[{type:'public-key',alg:-7}]}});" ++
  "const r=await fetch(vUrl,{method:'POST',body:JSON.stringify({ceremonyId:o.ceremonyId,displayName:name,credentialId:b64u(c.rawId),attestationObject:b64u(c.response.attestationObject),clientDataJSON:b64u(c.response.clientDataJSON),turnstileToken:(window.turnstile?window.turnstile.getResponse():'')})});" ++
  "if(!r.ok)throw new Error(errTxt((await r.json().catch(()=>({}))).error));location.href=postAuthHref();}catch(e){errEl.textContent=e.message||'Failed';btn.disabled=false;}}" ++
  "if($('setupForm'))$('setupForm').onsubmit=e=>{e.preventDefault();doReg('/api/v1/auth/setup/options','/api/v1/auth/setup/verify',($('setupName').value||'').trim()||'Owner',($('setupTok')?.value||'').trim(),$('setupErr'),$('setupBtn'));};" ++
  "if($('signupForm'))$('signupForm').onsubmit=e=>{e.preventDefault();doReg('/api/v1/auth/signup/options','/api/v1/auth/signup/verify',($('signupName').value||'').trim()||'User','',$('signupErr'),$('signupBtn'));};" ++
  "if($('loginBtn'))$('loginBtn').onclick=async()=>{$('loginErr').textContent='';const btn=$('loginBtn');btn.disabled=true;try{" ++
  "const o=await fetch('/api/v1/auth/login/options',{method:'POST'}).then(r=>r.json());if(!o.challenge)throw new Error(errTxt(o.error));" ++
  "const c=await navigator.credentials.get({publicKey:{challenge:hex2u8(o.challenge),rpId:location.hostname}});" ++
  "const r=await fetch('/api/v1/auth/login/verify',{method:'POST',body:JSON.stringify({ceremonyId:o.ceremonyId,credentialId:b64u(c.rawId),authenticatorData:b64u(c.response.authenticatorData),clientDataJSON:b64u(c.response.clientDataJSON),signature:b64u(c.response.signature)})});" ++
  "if(!r.ok)throw new Error(errTxt((await r.json().catch(()=>({}))).error));location.href=postAuthHref();}catch(e){$('loginErr').textContent=e.message||'Sign-in failed';btn.disabled=false;}};" ++
  "let qrIv=null,qrSecret='';if($('qrLoginBtn'))$('qrLoginBtn').onclick=async()=>{if(qrIv){clearInterval(qrIv);qrIv=null;}const r=await fetch('/api/v1/auth/qr/start',{method:'POST',body:'{}'}).then(x=>x.json()).catch(()=>({}));" ++
  "if(!r.code){$('loginErr').textContent='QR unavailable';return;}qrSecret=r.pollSecret||'';$('qrSvg').innerHTML=r.svg||'';$('qrBox').hidden=false;" ++
  "qrIv=setInterval(async()=>{const p=await fetch('/api/v1/auth/qr/poll?code='+encodeURIComponent(r.code),{headers:{'X-RC-Poll-Secret':qrSecret}}).then(x=>x.json()).catch(()=>({}));" ++
  "if(p.status==='approved'){clearInterval(qrIv);qrIv=null;location.href=postAuthHref();}else if(p.status==='denied'){clearInterval(qrIv);qrIv=null;qrSecret='';if($('qrBox'))$('qrBox').hidden=true;$('loginErr').textContent='QR denied.';}else if(p.status==='expired'){clearInterval(qrIv);qrIv=null;qrSecret='';$('qrBox').hidden=true;$('loginErr').textContent='QR expired.';}},2000);};" ++
  -- Sidebar collapse & sign-out
  "const closeMob=()=>{delete document.documentElement.dataset.mobNav;if($('mobBackdrop'))$('mobBackdrop').hidden=true;};" ++
  "if($('mobMenuBtn'))$('mobMenuBtn').onclick=()=>{const h=document.documentElement,op=h.dataset.mobNav==='open';if(op)closeMob();else{h.dataset.mobNav='open';if($('mobBackdrop'))$('mobBackdrop').hidden=false;}};" ++
  "if($('mobBackdrop'))$('mobBackdrop').onclick=closeMob;" ++
  "if($('toggleSide'))$('toggleSide').onclick=()=>{const h=document.documentElement;if(innerWidth<=760){closeMob();return;}h.dataset.sidebar=h.dataset.sidebar==='closed'?'open':'closed';};" ++
  "if($('signOutBtn'))$('signOutBtn').onclick=async()=>{await fetch('/api/v1/auth/logout',{method:'POST'});try{localStorage.removeItem('rc_ctrl_id');localStorage.removeItem('rc_ctrl_pub');localStorage.removeItem('rc_ctrl_priv');const db=await idbOpen();db.transaction('keys','readwrite').objectStore('keys').delete('control-key');}catch(_){}location.href='/';};" ++
  "document.querySelectorAll('[data-dev-link]').forEach(el=>{el.onclick=()=>{location.href='/devices/'+encodeURIComponent(el.dataset.devLink);};});" ++
  "document.querySelectorAll('[data-close-dlg]').forEach(el=>{el.onclick=()=>{const d=document.getElementById(el.dataset.closeDlg);if(d)d.close();};});" ++
  -- Confirm dialog & context menus
  "let cFn=null,activeWs=null;const closeCtx=()=>{if($('ctxMenu'))$('ctxMenu').hidden=true;};" ++
  "document.addEventListener('click',e=>{if(!e.target.closest('.ctx-menu')&&!e.target.closest('.row-more'))closeCtx();});" ++
  "document.addEventListener('keydown',e=>{if(e.key==='Escape'){closeCtx();closeMob();}});" ++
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
  "if($('copyEnrollBtn'))$('copyEnrollBtn').onclick=async()=>{const b=$('copyEnrollBtn');try{await navigator.clipboard.writeText($('enrCmd').textContent);b.textContent='Copied';}catch(_){b.textContent='Select text';}setTimeout(()=>b.textContent='Copy commands',1500);};" ++
  "if($('upgradeNodeBtn'))$('upgradeNodeBtn').onclick=()=>{const b=$('upgradeNodeBtn');ask('Update device','Update '+b.dataset.name+' to the latest RC release? The node downloads, verifies, replaces its binary, and restarts itself. Its lock and enrollment are preserved.',async()=>{await ensureStepUp();const r=await fetch('/api/v1/devices/'+encodeURIComponent(b.dataset.dev)+'/upgrade',{method:'POST',body:'{}'}).then(x=>x.json()).catch(()=>({}));if(r.ok)location.reload();else alert(r.error||'Update failed');});};" ++
  "if($('delDevBtn'))$('delDevBtn').onclick=()=>ask('Delete device','Remove this device permanently?',async()=>{const r=await fetch('/api/v1/devices/'+encodeURIComponent($('delDevBtn').dataset.dev),{method:'DELETE'});if(r.ok)location.href='/devices';});" ++
  "if($('addMemForm'))$('addMemForm').onsubmit=async e=>{e.preventDefault();const ws=$('addMemForm').dataset.ws;const r=await fetch('/api/v1/workspaces/'+encodeURIComponent(ws)+'/members',{method:'POST',body:JSON.stringify({userId:$('memUid').value.trim(),role:$('memRole').value})});if(r.ok)location.reload();else $('memErr').textContent=errTxt((await r.json().catch(()=>({}))).error);};" ++
  "document.querySelectorAll('[data-rmm]').forEach(b=>b.onclick=async()=>{const r=await fetch('/api/v1/workspaces/'+encodeURIComponent(b.dataset.ws)+'/members',{method:'DELETE',body:JSON.stringify({userId:b.dataset.rmm})});if(r.ok)location.reload();else $('memErr').textContent=errTxt((await r.json().catch(()=>({}))).error);});" ++
  "if($('newKeyBtn'))$('newKeyBtn').onclick=async()=>{try{const kp=await crypto.subtle.generateKey({name:'Ed25519'},true,['sign','verify']);const pub=await crypto.subtle.exportKey('raw',kp.publicKey),pk8=await crypto.subtle.exportKey('pkcs8',kp.privateKey);" ++
  "await ensureStepUp();const r=await fetch('/api/v1/tokens',{method:'POST',body:JSON.stringify({pubkey:u8hex(pub)})});if(r.ok){const j=await r.json();$('newKeyTxt').textContent='Key ID: '+j.id+'\\nPrivate (PKCS8 b64url): '+b64u(pk8);$('newKeyBox').hidden=false;}}catch(e){alert(e.message||'Ed25519 keygen unavailable in this browser');}};" ++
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
  "if($('openTermBtn'))$('openTermBtn').onclick=async()=>{if(activeWs){try{activeWs.close();}catch(_){}activeWs=null;}const dev=$('openTermBtn').dataset.dev;" ++
  "$('termMount').innerHTML='<div class=\"term-box\"><div class=\"term-head\"><span>Terminal</span><div style=\"display:flex;gap:12px;align-items:center\"><span id=\"termSt\">connecting</span><button class=\"text-action\" id=\"closeTermBtn\" type=\"button\">Close</button></div></div><pre class=\"term-out\" id=\"termOut\" tabindex=\"0\"></pre></div>';" ++
  "let ws=null,ticket='';try{await ensureStepUp();const c=await ensureControlAuthorized();" ++
  "let prep=await fetch('/api/v1/control/grant/prepare',{method:'POST',body:JSON.stringify({deviceId:dev,keyId:c.id})}).then(r=>r.json());" ++
  "if(prep.syncRequired&&prep.challenge&&prep.transition){const cr=await navigator.credentials.get({publicKey:{challenge:hexToBytes(prep.challenge),rpId:location.hostname,userVerification:'required'}});if(!cr)throw new Error('Passkey cancelled');" ++
  "const tr=Object.assign({},prep.transition,{signerCredId:b64u(cr.rawId),sig:u8hex(cr.response.signature),authData:u8hex(cr.response.authenticatorData),clientDataJson:u8hex(cr.response.clientDataJSON)});" ++
  "const sr=await fetch('/api/v1/workspaces/'+encodeURIComponent(prep.workspaceId)+'/authority/sync',{method:'POST',body:JSON.stringify({transitions:[tr]})});if(!sr.ok)throw new Error(errTxt((await sr.json().catch(()=>({}))).error));" ++
  "prep=await fetch('/api/v1/control/grant/prepare',{method:'POST',body:JSON.stringify({deviceId:dev,keyId:c.id})}).then(r=>r.json());}" ++
  "if(!prep.grant||!prep.signaturePayload)throw new Error(errTxt(prep.error));" ++
  "const sig=await signHex(prep.signaturePayload);const open=await fetch('/api/v1/control/open',{method:'POST',body:JSON.stringify({deviceId:dev,keyId:c.id,grant:prep.grant,signature:sig})}).then(r=>r.json());" ++
  "if(!open.ticket)throw new Error(errTxt(open.error));ticket=open.ticket;}catch(e){if($('termSt'))$('termSt').textContent='authorization failed: '+(e.message||'');return;}" ++
  "ws=new WebSocket((location.protocol==='https:'?'wss:':'ws:')+'//'+location.host+'/api/v1/terminal/'+encodeURIComponent(dev)+'?ticket='+encodeURIComponent(ticket));activeWs=ws;" ++
  "const out=$('termOut');const sendSz=()=>{if(ws.readyState===1)ws.send(JSON.stringify({type:'resize',cols:Math.max(40,Math.floor(out.clientWidth/8)),rows:Math.max(12,Math.floor(out.clientHeight/18))}));};" ++
  "const ro=typeof ResizeObserver!=='undefined'?new ResizeObserver(sendSz):null;if(ro)ro.observe(out);window.addEventListener('resize',sendSz);" ++
  "const cleanTerm=()=>{if(ro)ro.disconnect();window.removeEventListener('resize',sendSz);};" ++
  "$('closeTermBtn').onclick=()=>{cleanTerm();ws.close();activeWs=null;$('termMount').innerHTML='';};" ++
  "ws.onopen=()=>{$('termSt').textContent='connected';out.focus();sendSz();};" ++
  "ws.onclose=()=>{cleanTerm();if($('termSt'))$('termSt').textContent='disconnected';if(activeWs===ws)activeWs=null;};" ++
  "let tLines=[''],tCol=0;const termFeed=raw=>{const s=String(raw).replace(/\\x1b\\][^\\x07\\x1b]*(?:\\x07|\\x1b\\\\)/g,'').replace(/\\x1b\\([A-Z0-9]/g,'');" ++
  "for(let i=0;i<s.length;i++){const ch=s[i];if(ch==='\\x1b'&&s[i+1]==='['){let j=i+2;while(j<s.length&&!/[@-~]/.test(s[j]))j++;const seq=s.slice(i+2,j),cmd=s[j]||'';i=j;" ++
  "if(cmd==='J'&&(seq==='2'||seq==='3')){tLines=[''];tCol=0;}else if(cmd==='K'){tLines[tLines.length-1]=tLines[tLines.length-1].slice(0,tCol);}else if(cmd==='H'&&(!seq||seq==='1;1')){tCol=0;}continue;}" ++
  "if(ch==='\\r'){tCol=0;continue;}if(ch==='\\n'){tLines.push('');tCol=0;if(tLines.length>2000)tLines=tLines.slice(-1000);continue;}" ++
  "if(ch==='\\x08'){if(tCol>0)tCol--;continue;}if(ch<' '&&ch!=='\\t')continue;" ++
  "const ln=tLines[tLines.length-1];tLines[tLines.length-1]=ln.slice(0,tCol)+ch+ln.slice(tCol+1);tCol++;}out.textContent=tLines.join('\\n');out.scrollTop=out.scrollHeight;};" ++
  "ws.onmessage=e=>termFeed(e.data);" ++
  "out.onpaste=e=>{if(ws.readyState!==1)return;const t=(e.clipboardData||window.clipboardData)?.getData('text');if(t){e.preventDefault();ws.send(JSON.stringify({type:'input',data:t}));}};" ++
  "out.onkeydown=e=>{if(ws.readyState!==1)return;const d=mapKey(e);if(d){e.preventDefault();ws.send(JSON.stringify({type:'input',data:d}));}};};" ++
  -- Live SSE presence reload (guarded against active terminal / revealed key) + hash approval flows
  "if($('signOutBtn')){try{const es=new EventSource('/api/v1/events');const rel=()=>{if(!activeWs&&(!$('newKeyBox')||$('newKeyBox').hidden))location.reload();};es.addEventListener('device.online',rel);es.addEventListener('device.offline',rel);}catch(_){}}" ++
  "const mcpForm=document.querySelector('[data-mcp-form]');const mcpReqId=()=>{const el=document.querySelector('[data-mcp-request]');return (el&&el.dataset.mcpRequest)||document.querySelector('input[name=request_id]')?.value||'';};" ++
  "if(mcpForm){const setMcpErr=t=>{const el=document.querySelector('[data-mcp-error]');if(el)el.textContent=t;};" ++
  "mcpForm.onsubmit=async e=>{e.preventDefault();try{setMcpErr('');const requestId=mcpReqId();" ++
  "const scopes=Array.from(mcpForm.querySelectorAll('input[name=scope]:checked')).map(x=>x.value);const lifetime=mcpForm.querySelector('select[name=lifetime]')?.value||'';" ++
  "const c=await ensureControlAuthorized();const prep=await fetch('/oauth/authorize/prepare',{method:'POST',body:JSON.stringify({requestId,scopes,lifetime,audience:'account',controlClientId:c.id})}).then(r=>r.json());" ++
  "if(!prep.grant||!prep.signaturePayload)throw new Error(errTxt(prep.error));const sig=await signHex(prep.signaturePayload);const tsigs=[];" ++
  "for(const p of(prep.transitionPayloads||[]))tsigs.push(await signHex(p));" ++
  "const res=await fetch('/oauth/authorize/approve',{method:'POST',body:JSON.stringify({requestId,controlClientId:c.id,grant:prep.grant,signature:sig,transitionSignatures:tsigs})}).then(r=>r.json());" ++
  "if(!res.redirect)throw new Error(errTxt(res.error));location.assign(res.redirect);}catch(err){setMcpErr(err.message||'Request failed');}};" ++
  "const mcpCancel=document.querySelector('[data-mcp-cancel]');if(mcpCancel)mcpCancel.onclick=async()=>{try{setMcpErr('');const res=await fetch('/oauth/authorize/cancel',{method:'POST',body:JSON.stringify({requestId:mcpReqId()})}).then(r=>r.json());if(res.redirect)location.assign(res.redirect);else setMcpErr(errTxt(res.error));}catch(err){setMcpErr(err.message||'Request failed');}};}" ++
  "if($('signOutBtn')){const runHash=async()=>{let h=location.hash||'';if(!h){try{h=sessionStorage.getItem('rc_pending_hash')||'';}catch(_){}}" ++
  "if(h.startsWith('#approve=')){try{sessionStorage.removeItem('rc_pending_hash');}catch(_){}" ++
  "let qlabel='a sign-in';try{const qi=await fetch('/api/v1/auth/qr/info?code='+encodeURIComponent(h.slice(9))).then(r=>r.json());if(qi.label)qlabel=qi.label;}catch(_){}" ++
  "if(!confirm('Approve sign-in: '+qlabel+' — only continue if you started this sign-in yourself.')){history.replaceState(null,'',location.pathname);return;}" ++
  "try{await ensureStepUp();}catch(_){history.replaceState(null,'',location.pathname);return;}" ++
  "fetch('/api/v1/auth/qr/approve',{method:'POST',body:JSON.stringify({code:h.slice(9)})}).then(r=>{if(r.ok){history.replaceState(null,'','/devices');location.reload();}});return;}" ++
  "if(h.startsWith('#enroll=')){try{sessionStorage.removeItem('rc_pending_hash');}catch(_){}const ws=$('enrWs')?.value;if(!ws){history.replaceState(null,'',location.pathname);}else{let nm='this device',pf='';try{const pi=await fetch('/api/v1/enroll/poll?code='+encodeURIComponent(h.slice(8))).then(r=>r.json());if(pi.name)nm=pi.name;if(pi.platform)pf=' ('+pi.platform+')';}catch(_){}" ++
  "if(confirm('Approve enrollment of '+nm+pf+' into your workspace?')){try{await ensureStepUp();}catch(_){history.replaceState(null,'',location.pathname);return;}fetch('/api/v1/enroll/approve',{method:'POST',body:JSON.stringify({code:h.slice(8),workspaceId:ws})}).then(r=>r.json()).then(j=>{if(j.deviceId)location.href='/devices/'+encodeURIComponent(j.deviceId);});}else history.replaceState(null,'',location.pathname);}}};runHash();window.addEventListener('hashchange',runHash);}"

end Rc.ServerWebJs
