/-!
# Rc.ServerWebTermJs: Browser interactive terminal WebSocket client, SSE events, QR & Enroll approval
-/
namespace Rc.ServerWebTermJs

def script : String :=
  "let TERM_WS=null,SSE=null,QR_TIMER=null;" ++
  "function closeTerm(){if(TERM_WS){try{TERM_WS.close();}catch(_){}TERM_WS=null;}}" ++
  "function stripAnsi(s){return s.replace(/\\x1b\\[[0-9;?]*[a-zA-Z]|\\x1b\\][^\\x07]*\\x07/g,'');}" ++
  "function openTerm(devId){closeTerm();const out=$('termOut'),st=$('termState');if(!out)return;" ++
  "const proto=location.protocol==='https:'?'wss:':'ws:';" ++
  "const ws=new WebSocket(proto+'//'+location.host+'/api/v1/terminal/'+encodeURIComponent(devId));TERM_WS=ws;" ++
  "out.textContent='';st.textContent='connecting…';" ++
  "ws.onopen=()=>{st.textContent='connected';ws.send(JSON.stringify({type:'resize',cols:100,rows:26}));out.focus();};" ++
  "ws.onmessage=ev=>{out.textContent+=stripAnsi(String(ev.data));if(out.textContent.length>65536)out.textContent=out.textContent.slice(-48000);out.scrollTop=out.scrollHeight;};" ++
  "ws.onclose=()=>{st.textContent='disconnected';};" ++
  "out.onkeydown=e=>{if(!TERM_WS||TERM_WS.readyState!==1)return;let d=null;" ++
  "if(e.ctrlKey&&e.key.length===1){const c=e.key.toLowerCase().charCodeAt(0)-96;if(c>=1&&c<=26)d=String.fromCharCode(c);}" ++
  "else if(e.key==='Enter')d='\\r';else if(e.key==='Backspace')d='\\x7f';else if(e.key==='Tab')d='\\t';" ++
  "else if(e.key==='Escape')d='\\x1b';else if(e.key==='ArrowUp')d='\\x1b[A';else if(e.key==='ArrowDown')d='\\x1b[B';" ++
  "else if(e.key==='ArrowRight')d='\\x1b[C';else if(e.key==='ArrowLeft')d='\\x1b[D';else if(e.key.length===1&&!e.metaKey&&!e.altKey)d=e.key;" ++
  "if(d!==null){e.preventDefault();TERM_WS.send(JSON.stringify({type:'input',data:d}));}};}" ++
  "function startSse(){if(SSE)return;try{SSE=new EventSource('/api/v1/events');" ++
  "const upd=(on)=>ev=>{try{const d=JSON.parse(ev.data);const x=S.devices.find(k=>k.id===d.deviceId);if(x){x.online=on;renderSidebar();if(S.view==='devices'||S.view==='device')renderPage();}}catch(_){}};" ++
  "SSE.addEventListener('device.online',upd(true));SSE.addEventListener('device.offline',upd(false));}catch(_){}}" ++
  "function stopSse(){if(SSE){SSE.close();SSE=null;}}" ++
  "async function startQrLogin(){if(QR_TIMER){clearInterval(QR_TIMER);QR_TIMER=null;}" ++
  "$('loginErr').textContent='';const r=await fetch('/api/v1/auth/qr/start',{method:'POST'}).then(x=>x.json()).catch(()=>({}));" ++
  "if(!r.code){$('loginErr').textContent='QR sign-in unavailable';return;}" ++
  "$('qrSvg').innerHTML=r.svg||'';$('qrBox').hidden=false;" ++
  "QR_TIMER=setInterval(async()=>{const p=await fetch('/api/v1/auth/qr/poll?code='+encodeURIComponent(r.code)).then(x=>x.json()).catch(()=>({}));" ++
  "if(p.status==='approved'){clearInterval(QR_TIMER);QR_TIMER=null;$('qrBox').hidden=true;await boot();}" ++
  "else if(p.status==='expired'){clearInterval(QR_TIMER);QR_TIMER=null;$('qrBox').hidden=true;$('loginErr').textContent='QR code expired. Try again.';}},2000);}" ++
  "async function checkHashFlow(){const h=location.hash||'';" ++
  "if(h.startsWith('#approve=')){const code=h.slice(9);S.view='approve';S.flowCode=code;renderPage();}" ++
  "else if(h.startsWith('#enroll=')){const code=h.slice(8);S.view='enroll_approve';S.flowCode=code;renderPage();}}"

end Rc.ServerWebTermJs
