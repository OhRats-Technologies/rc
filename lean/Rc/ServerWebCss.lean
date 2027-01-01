/-!
# Rc.ServerWebCss: OhRats `--or-*` flat Control Plane stylesheet
-/
namespace Rc.ServerWebCss

def stylesheet : String :=
  ":root{" ++
  "--or-bg:#161514;--or-surface:#1c1b1a;--or-surface-hover:#252321;--or-surface-sunken:#121110;" ++
  "--or-text:#efede5;--or-text-muted:#9f9c92;--or-text-subtle:#6f6c63;" ++
  "--or-border:#634936;--or-border-subtle:#2a2724;--or-grid:#262421;" ++
  "--or-accent:#d9a54a;--or-positive:#43b777;--or-negative:#e26464;" ++
  "--or-font-sans:'Inter',system-ui,-apple-system,sans-serif;" ++
  "--or-font-mono:'JetBrains Mono','SF Mono',ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;" ++
  "color-scheme:dark}" ++
  "*,*::before,*::after{box-sizing:border-box}" ++
  "html,body{margin:0;height:100%;background:var(--or-bg);color:var(--or-text);" ++
  "font-family:var(--or-font-sans);-webkit-font-smoothing:antialiased}" ++
  "[hidden]{display:none!important}" ++
  "::selection{background:var(--or-text);color:var(--or-bg)}" ++
  ".ohrats-grid{position:fixed;inset:0;pointer-events:none;opacity:.3;" ++
  "background-image:linear-gradient(to right,var(--or-grid) 1px,transparent 1px)," ++
  "linear-gradient(to bottom,var(--or-grid) 1px,transparent 1px);background-size:40px 40px;" ++
  "mask-image:radial-gradient(ellipse 75% 70% at 50% 45%,#000 35%,transparent 100%)}" ++
  -- Auth Shell
  ".auth-shell{min-height:100vh;display:grid;place-items:center;padding:24px;position:relative}" ++
  ".auth-content{width:min(100%,380px);display:flex;flex-direction:column;gap:20px;position:relative;z-index:1}" ++
  ".brand{display:flex;align-items:center;gap:10px;font-family:var(--or-font-mono);font-size:14px;font-weight:700;letter-spacing:.06em}" ++
  ".auth-title{margin:0;font-size:clamp(28px,4vw,34px);font-weight:500;letter-spacing:-.04em;line-height:1.1}" ++
  ".meta{margin:0;font-size:14px;color:var(--or-text-muted);line-height:1.45}" ++
  ".auth-form{display:flex;flex-direction:column;gap:16px}" ++
  ".field{display:flex;flex-direction:column;gap:6px}" ++
  ".field label{font-family:var(--or-font-mono);font-size:11px;letter-spacing:.08em;text-transform:uppercase;color:var(--or-text-muted)}" ++
  ".field input,.field select{width:100%;border:0;border-bottom:1px solid var(--or-border-subtle);background:transparent;" ++
  "color:var(--or-text);padding:10px 2px;font-family:var(--or-font-mono);font-size:13.5px;border-radius:0;outline:none}" ++
  ".field select option{background:var(--or-surface);color:var(--or-text)}" ++
  ".field input:focus,.field select:focus{border-bottom-color:var(--or-text)}" ++
  ".field input::placeholder{color:var(--or-text-subtle)}" ++
  ".field label.check-label{display:flex;flex-direction:row;align-items:flex-start;gap:10px;" ++
  "font-family:inherit;font-size:14px;letter-spacing:0;text-transform:none;color:var(--or-text);" ++
  "line-height:1.45;cursor:pointer}" ++
  ".field input[type=checkbox]{width:16px;height:16px;flex:none;margin-top:2px;padding:0;" ++
  "border:0;accent-color:var(--or-text)}" ++
  ".form-actions{display:flex;gap:10px;align-items:stretch}" ++
  ".form-actions .or-button.full{flex:1;width:auto}" ++
  ".meta .mono{overflow-wrap:anywhere}" ++
  "details.tok-opt{font-family:var(--or-font-mono);font-size:12px;color:var(--or-text-muted)}" ++
  "details.tok-opt summary{cursor:pointer;list-style:none;user-select:none}" ++
  "details.tok-opt summary:hover{color:var(--or-text)}" ++
  "details.tok-opt .field{margin-top:10px}" ++
  ".or-button{min-height:38px;padding:9px 16px;border:0;border-radius:0;background:var(--or-text);" ++
  "color:var(--or-bg);font-family:var(--or-font-mono);font-size:11.5px;font-weight:700;text-transform:uppercase;" ++
  "letter-spacing:.05em;cursor:pointer;transition:opacity .12s;white-space:nowrap}" ++
  ".or-button.full{width:100%}.or-button:hover{opacity:.88}.or-button:disabled{opacity:.45;cursor:wait}" ++
  ".or-button.ghost{background:transparent;color:var(--or-text);border:1px solid var(--or-border-subtle)}" ++
  ".or-button.ghost:hover{border-color:var(--or-text);opacity:1}" ++
  ".or-button.danger{background:var(--or-negative);color:#161514}" ++
  ".text-action{background:none;border:0;padding:0;color:var(--or-text-muted);font-family:var(--or-font-mono);" ++
  "font-size:12px;cursor:pointer;text-align:left}.text-action:hover{color:var(--or-text)}" ++
  ".err{margin:0;font-family:var(--or-font-mono);font-size:12px;color:var(--or-negative);min-height:16px}" ++
  -- App Shell & Collapsible Sidebar
  ".site-shell{height:100vh;height:100dvh;display:grid;grid-template-columns:248px minmax(0,1fr);overflow:hidden}" ++
  "html[data-sidebar='closed'] .site-shell{grid-template-columns:56px minmax(0,1fr)}" ++
  ".site-sidebar{background:var(--or-surface-sunken);border-right:1px solid var(--or-border-subtle);" ++
  "display:flex;flex-direction:column;min-width:0;overflow:hidden}" ++
  ".site-brand{min-height:56px;padding:0 14px;display:flex;align-items:center;justify-content:space-between;" ++
  "border-bottom:1px solid var(--or-border-subtle);flex:none}" ++
  "html[data-sidebar='closed'] .site-brand{justify-content:center;padding:0}" ++
  "html[data-sidebar='closed'] .brand-mark{display:none}" ++
  ".icon-btn{width:30px;height:30px;border:0;border-radius:0;background:transparent;color:var(--or-text-muted);" ++
  "display:grid;place-items:center;cursor:pointer;flex:none}" ++
  ".icon-btn:hover{background:var(--or-surface-hover);color:var(--or-text)}" ++
  ".sidebar-scroll{flex:1;overflow-y:auto;padding:14px 10px;display:flex;flex-direction:column;gap:18px}" ++
  "html[data-sidebar='closed'] .sidebar-scroll{padding:14px 8px;align-items:center}" ++
  "html[data-sidebar='closed'] .sec-head,html[data-sidebar='closed'] .ws-block," ++
  "html[data-sidebar='closed'] .nav-label,html[data-sidebar='closed'] .acct-name{display:none}" ++
  ".sec-head{display:flex;align-items:center;justify-content:space-between;padding:0 8px 6px;" ++
  "font-family:var(--or-font-mono);font-size:10.5px;letter-spacing:.1em;text-transform:uppercase;color:var(--or-text-subtle)}" ++
  ".nav-list,.tree{display:flex;flex-direction:column;gap:2px;width:100%}" ++
  ".nav-item,.ws-row,.dev-row{display:flex;align-items:center;gap:10px;min-height:36px;padding:0 10px;width:100%;" ++
  "border:0;border-radius:0;background:transparent;color:var(--or-text-muted);font-family:var(--or-font-sans);" ++
  "font-size:13.5px;cursor:pointer;text-align:left;position:relative}" ++
  "html[data-sidebar='closed'] .nav-item{justify-content:center;padding:0;width:36px}" ++
  ".nav-item:hover,.ws-row:hover,.dev-row:hover{background:var(--or-surface-hover);color:var(--or-text)}" ++
  ".nav-item.active,.dev-row.active{background:var(--or-surface-hover);color:var(--or-text)}" ++
  ".nav-item.active::before,.dev-row.active::before{content:'';position:absolute;left:0;top:0;bottom:0;width:2px;background:var(--or-accent)}" ++
  ".ws-row{color:var(--or-text);font-size:13px;padding:0 6px 0 8px;min-height:34px}" ++
  ".dev-row{padding:0 6px 0 24px;min-height:32px;font-size:12.5px}" ++
  ".row-wrap{display:flex;align-items:center;position:relative}" ++
  ".row-more{width:24px;height:24px;border:0;background:transparent;color:var(--or-text-subtle);cursor:pointer;display:grid;place-items:center;opacity:0;flex:none}" ++
  ".row-wrap:hover .row-more,.row-more:focus,.row-more[aria-expanded='true']{opacity:1;color:var(--or-text)}" ++
  ".row-more:hover{background:var(--or-surface-hover)}" ++
  ".ctx-menu{position:fixed;z-index:50;min-width:160px;background:var(--or-surface);border:1px solid var(--or-border-subtle);padding:4px 0;display:flex;flex-direction:column}" ++
  ".ctx-item{background:none;border:0;padding:8px 12px;text-align:left;color:var(--or-text);font-family:var(--or-font-sans);font-size:12.5px;cursor:pointer}" ++
  ".ctx-item:hover{background:var(--or-surface-hover)}.ctx-item.danger{color:var(--or-negative)}" ++
  ".term-box{background:#0b0b0c;border:1px solid var(--or-border-subtle);display:flex;flex-direction:column}" ++
  ".term-head{display:flex;align-items:center;justify-content:space-between;padding:8px 12px;border-bottom:1px solid var(--or-border-subtle);font-family:var(--or-font-mono);font-size:11.5px;color:var(--or-text-muted)}" ++
  ".term-out{margin:0;padding:12px 14px;height:360px;overflow-y:auto;white-space:pre-wrap;word-break:break-all;font:13px/1.35 var(--or-font-mono);color:#efede5;outline:none;cursor:text}" ++
  ".qr-box{display:flex;flex-direction:column;align-items:flex-start;gap:12px;padding:16px 0}" ++
  ".title-edit{background:transparent;border:0;border-bottom:1px solid var(--or-accent);color:var(--or-text);font:600 32px/1.1 var(--or-font-sans);letter-spacing:-.03em;outline:none;width:100%}" ++
  ".dev-name{flex:1;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}" ++
  ".dot{width:7px;height:7px;border-radius:50%;flex:none;background:var(--or-negative)}" ++
  ".dot.on{background:var(--or-positive)}" ++
  ".inline-ws{width:100%;border:0;border-bottom:1px solid var(--or-accent);background:var(--or-surface);" ++
  "color:var(--or-text);padding:7px 8px;font-family:var(--or-font-mono);font-size:12.5px;outline:none;border-radius:0}" ++
  ".quiet{padding:4px 8px;font-family:var(--or-font-mono);font-size:11.5px;color:var(--or-text-subtle)}" ++
  ".sidebar-footer{padding:10px 12px;border-top:1px solid var(--or-border-subtle);" ++
  "display:flex;align-items:center;justify-content:space-between;gap:8px;min-height:52px;flex:none}" ++
  "html[data-sidebar='closed'] .sidebar-footer{justify-content:center;padding:10px 0}" ++
  ".acct-btn{display:flex;align-items:center;gap:8px;min-width:0;flex:1;background:none;border:0;padding:4px 6px;" ++
  "color:var(--or-text-muted);font-family:var(--or-font-sans);font-size:13px;cursor:pointer;text-align:left}" ++
  ".acct-btn:hover{color:var(--or-text);background:var(--or-surface-hover)}" ++
  "html[data-sidebar='closed'] .acct-btn{display:none}" ++
  ".acct-name{overflow:hidden;text-overflow:ellipsis;white-space:nowrap}" ++
  -- Main Control Plane Canvas (Flat, OhRats-grade)
  ".main-stage{min-width:0;height:100vh;height:100dvh;overflow-y:auto;padding:32px 44px}" ++
  ".page{max-width:1080px;margin:0 auto;display:flex;flex-direction:column;gap:28px}" ++
  ".page-head{display:flex;align-items:flex-end;justify-content:space-between;gap:16px;flex-wrap:wrap}" ++
  ".eyebrow{font-family:var(--or-font-mono);font-size:11px;letter-spacing:.12em;text-transform:uppercase;color:var(--or-text-subtle);margin:0 0 6px}" ++
  ".page-title{margin:0;font-size:32px;font-weight:600;letter-spacing:-.03em;line-height:1.1}" ++
  ".head-actions{display:flex;gap:10px;align-items:center;flex-wrap:wrap}" ++
  -- Flat 4-up Metrics Strip
  ".metrics{display:grid;grid-template-columns:repeat(4,1fr);border:1px solid var(--or-border-subtle)}" ++
  ".metric{padding:16px 18px;border-right:1px solid var(--or-border-subtle);display:flex;flex-direction:column;gap:8px}" ++
  ".metric:last-child{border-right:0}" ++
  ".metric-k{font-family:var(--or-font-mono);font-size:10.5px;letter-spacing:.1em;text-transform:uppercase;color:var(--or-text-subtle)}" ++
  ".metric-v{font-family:var(--or-font-mono);font-size:24px;font-weight:600;color:var(--or-text)}" ++
  ".metric-v.pos{color:var(--or-positive)}" ++
  -- Flat Data Table
  ".tbl{width:100%;border-collapse:collapse;border:1px solid var(--or-border-subtle)}" ++
  ".tbl th{text-align:left;padding:12px 16px;font-family:var(--or-font-mono);font-size:10.5px;letter-spacing:.1em;" ++
  "text-transform:uppercase;color:var(--or-text-subtle);border-bottom:1px solid var(--or-border-subtle);font-weight:500}" ++
  ".tbl td{padding:14px 16px;border-bottom:1px solid var(--or-border-subtle);vertical-align:middle;font-size:13.5px}" ++
  ".tbl tr:last-child td{border-bottom:0}" ++
  ".tbl-wrap{width:100%;overflow-x:auto;-webkit-overflow-scrolling:touch}.tbl tbody tr[data-dev-link]{cursor:pointer}.tbl tbody tr:hover{background:var(--or-surface-hover)}" ++
  ".plat-badge{display:inline-block;padding:4px 8px;border:1px solid var(--or-border-subtle);" ++
  "font-family:var(--or-font-mono);font-size:11.5px;color:var(--or-text-muted)}" ++
  ".stat-pill{display:inline-flex;align-items:center;gap:7px;padding:4px 10px;border:1px solid var(--or-border-subtle);" ++
  "font-family:var(--or-font-mono);font-size:11px;letter-spacing:.06em;text-transform:uppercase;color:var(--or-text-muted)}" ++
  ".stat-pill.on{border-color:rgba(67,183,119,.4);color:var(--or-positive)}" ++
  ".sub-txt{display:block;font-size:12px;color:var(--or-text-subtle);margin-top:2px}" ++
  ".mono{font-family:var(--or-font-mono);font-size:12.5px}" ++
  ".section{display:flex;flex-direction:column;gap:12px;padding-top:16px;border-top:1px solid var(--or-border-subtle)}" ++
  ".section h2{margin:0;font-family:var(--or-font-mono);font-size:11.5px;letter-spacing:.1em;text-transform:uppercase;color:var(--or-text-muted)}" ++
  ".code-box{background:var(--or-surface-sunken);border:1px solid var(--or-border-subtle);padding:12px 14px;" ++
  "font-family:var(--or-font-mono);font-size:12.5px;color:var(--or-text);overflow-x:auto;margin:0}" ++
  -- Centered Native Dialogs (override universal margin reset)
  "dialog{margin:auto;padding:24px;width:min(92vw,440px);background:var(--or-surface);color:var(--or-text);" ++
  "border:1px solid var(--or-border-subtle);border-radius:0}" ++
  "dialog::backdrop{background:rgba(10,10,10,.72)}" ++
  ".dlg-head{display:flex;align-items:center;justify-content:space-between;margin-bottom:16px}" ++
  ".dlg-title{margin:0;font-size:18px;font-weight:500}.dlg-actions{display:flex;justify-content:flex-end;gap:10px;margin-top:20px}" ++
  "@media(hover:none){.row-more{opacity:1}}" ++
  ".mob-bar{display:none;align-items:center;justify-content:space-between;min-height:52px;padding:0 16px;background:var(--or-surface-sunken);border-bottom:1px solid var(--or-border-subtle);flex:none}" ++
  ".mob-backdrop{position:fixed;inset:0;background:rgba(10,10,10,.65);z-index:39}" ++
  ".add-mem-form{display:flex;gap:10px;align-items:flex-end;max-width:560px;flex-wrap:wrap}" ++
  "@media(max-width:760px){.site-shell{grid-template-columns:1fr;grid-template-rows:auto minmax(0,1fr)}.mob-bar{display:flex}.site-sidebar{display:none;position:fixed;inset:0 auto 0 0;width:min(82vw,280px);z-index:40}html[data-mob-nav='open'] .site-sidebar{display:flex}.main-stage{height:auto;padding:20px 16px}.metrics{grid-template-columns:1fr 1fr}.metric:nth-child(2){border-right:0}.metric:nth-child(1),.metric:nth-child(2){border-bottom:1px solid var(--or-border-subtle)}" ++ ".term-out{height:55dvh}}"

end Rc.ServerWebCss
