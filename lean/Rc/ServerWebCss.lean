/-!
# Rc.ServerWebCss: OhRats `--or-*` tokens and flat TUI-first layout stylesheet
-/
namespace Rc.ServerWebCss

def stylesheet : String :=
  ":root{" ++
  "--or-bg:#1a1a1b;--or-surface:#202021;--or-surface-hover:#2a2a2b;--or-surface-sunken:#0a0a0c;" ++
  "--or-text:#efede5;--or-text-muted:#a3a393;--or-text-subtle:#7d7b70;" ++
  "--or-border:#634936;--or-border-strong:#8a6a52;--or-border-subtle:#2e2b28;--or-grid:#2a2a2b;" ++
  "--or-accent:#d9a54a;--or-on-accent:#1a1a1b;--or-positive:#43b777;--or-negative:#e26464;" ++
  "--or-font-sans:'Inter',system-ui,-apple-system,sans-serif;" ++
  "--or-font-mono:'JetBrains Mono','SF Mono',ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;" ++
  "color-scheme:dark}" ++
  "*,*::before,*::after{box-sizing:border-box}" ++
  "html,body{margin:0;height:100%;background:var(--or-bg);color:var(--or-text);" ++
  "font-family:var(--or-font-sans);-webkit-font-smoothing:antialiased}" ++
  "[hidden]{display:none!important}" ++
  "::selection{background:var(--or-text);color:var(--or-bg)}" ++
  ".ohrats-grid{position:fixed;inset:0;pointer-events:none;opacity:.32;" ++
  "background-image:linear-gradient(to right,var(--or-grid) 1px,transparent 1px)," ++
  "linear-gradient(to bottom,var(--or-grid) 1px,transparent 1px);background-size:40px 40px;" ++
  "mask-image:radial-gradient(ellipse 75% 70% at 50% 45%,#000 35%,transparent 100%)}" ++
  -- Auth shell (State 1 Setup & State 2 Sign-in)
  ".auth-shell{min-height:100vh;display:grid;place-items:center;padding:24px;position:relative}" ++
  ".auth-content{width:min(100%,380px);display:flex;flex-direction:column;gap:20px;position:relative;z-index:1}" ++
  ".brand{display:flex;align-items:center;gap:10px;font-family:var(--or-font-mono);font-size:14px;font-weight:700;letter-spacing:.06em}" ++
  ".auth-title{margin:0;font-size:clamp(28px,4vw,34px);font-weight:400;letter-spacing:-.04em;line-height:1.1}" ++
  ".meta{margin:0;font-size:14px;color:var(--or-text-muted);line-height:1.45}" ++
  ".auth-form{display:flex;flex-direction:column;gap:16px}" ++
  ".field{display:flex;flex-direction:column;gap:6px}" ++
  ".field label{font-family:var(--or-font-mono);font-size:11px;letter-spacing:.08em;text-transform:uppercase;color:var(--or-text-muted)}" ++
  ".field input{width:100%;border:0;border-bottom:1px solid var(--or-border-subtle);background:transparent;" ++
  "color:var(--or-text);padding:10px 2px;font-family:var(--or-font-mono);font-size:14px;border-radius:0;outline:none}" ++
  ".field input:focus{border-bottom-color:var(--or-text)}" ++
  ".field input::placeholder{color:var(--or-text-subtle)}" ++
  "details.tok-opt{font-family:var(--or-font-mono);font-size:12px;color:var(--or-text-muted)}" ++
  "details.tok-opt summary{cursor:pointer;list-style:none;user-select:none}" ++
  "details.tok-opt summary:hover{color:var(--or-text)}" ++
  "details.tok-opt .field{margin-top:10px}" ++
  ".or-button{width:100%;min-height:40px;padding:10px 16px;border:0;border-radius:0;background:var(--or-text);" ++
  "color:var(--or-bg);font-family:var(--or-font-mono);font-size:12px;font-weight:700;text-transform:uppercase;" ++
  "letter-spacing:.05em;cursor:pointer;transition:opacity .12s}" ++
  ".or-button:hover{opacity:.88}.or-button:disabled{opacity:.45;cursor:wait}" ++
  ".or-button:focus-visible{outline:1px solid var(--or-text);outline-offset:3px}" ++
  ".text-action{background:none;border:0;padding:0;color:var(--or-text-muted);font-family:var(--or-font-mono);" ++
  "font-size:12px;cursor:pointer;text-align:left}" ++
  ".text-action:hover{color:var(--or-text)}" ++
  ".err{margin:0;font-family:var(--or-font-mono);font-size:12px;color:var(--or-negative);min-height:16px}" ++
  -- Authenticated Workspace Shell (State 3)
  ".site-shell{height:100vh;display:grid;grid-template-columns:248px minmax(0,1fr);overflow:hidden}" ++
  "html[data-sidebar='closed'] .site-shell{grid-template-columns:52px minmax(0,1fr)}" ++
  ".site-sidebar{background:var(--or-bg);border-right:1px solid var(--or-border-subtle);" ++
  "display:flex;flex-direction:column;min-width:0;overflow:hidden}" ++
  ".site-brand{min-height:52px;padding:0 12px;display:flex;align-items:center;justify-content:space-between;" ++
  "border-bottom:1px solid var(--or-border-subtle)}" ++
  ".icon-btn{width:28px;height:28px;border:0;border-radius:0;background:transparent;color:var(--or-text-muted);" ++
  "display:grid;place-items:center;cursor:pointer;font-family:var(--or-font-mono);font-size:14px}" ++
  ".icon-btn:hover{background:var(--or-surface-hover);color:var(--or-text)}" ++
  "html[data-sidebar='closed'] .brand-label,html[data-sidebar='closed'] .sidebar-scroll," ++
  "html[data-sidebar='closed'] .footer-user{display:none}" ++
  ".sidebar-scroll{flex:1;overflow-y:auto;padding:12px 8px;display:flex;flex-direction:column;gap:8px}" ++
  ".sec-head{display:flex;align-items:center;justify-content:space-between;padding:0 6px;" ++
  "font-family:var(--or-font-mono);font-size:10.5px;letter-spacing:.1em;text-transform:uppercase;color:var(--or-text-muted)}" ++
  ".tree{display:flex;flex-direction:column;gap:2px}" ++
  ".ws-row,.dev-row{display:flex;align-items:center;gap:8px;min-height:34px;padding:0 8px;width:100%;" ++
  "border:0;border-radius:0;background:transparent;color:var(--or-text);font-family:var(--or-font-sans);" ++
  "font-size:13px;cursor:pointer;text-align:left;position:relative}" ++
  ".ws-row:hover,.dev-row:hover{background:var(--or-surface-hover)}" ++
  ".ws-caret{font-family:var(--or-font-mono);font-size:10px;color:var(--or-text-subtle);width:10px;text-align:center}" ++
  ".ws-children{display:flex;flex-direction:column;gap:1px}" ++
  ".dev-row{padding-left:22px;font-size:12.5px;color:var(--or-text-muted)}" ++
  ".dev-row.active{background:var(--or-surface-hover);color:var(--or-text)}" ++
  ".dev-row.active::before{content:'';position:absolute;left:0;top:0;bottom:0;width:2px;background:var(--or-accent)}" ++
  ".dev-name{flex:1;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}" ++
  ".dot{width:7px;height:7px;border-radius:50%;flex:none;background:var(--or-text-subtle);opacity:.55}" ++
  ".dot.on{background:var(--or-positive);opacity:1}" ++
  ".inline-ws{width:100%;border:0;border-bottom:1px solid var(--or-accent);background:var(--or-surface);" ++
  "color:var(--or-text);padding:7px 8px;font-family:var(--or-font-mono);font-size:12.5px;outline:none;border-radius:0}" ++
  ".quiet{padding:6px 8px;font-family:var(--or-font-mono);font-size:11.5px;color:var(--or-text-subtle)}" ++
  ".sidebar-footer{padding:10px 12px;border-top:1px solid var(--or-border-subtle);" ++
  "display:flex;align-items:center;justify-content:space-between;gap:8px;min-height:44px}" ++
  ".footer-user{font-family:var(--or-font-mono);font-size:11.5px;color:var(--or-text-muted);" ++
  "overflow:hidden;text-overflow:ellipsis;white-space:nowrap}" ++
  -- Main TUI Canvas
  ".tui-stage{min-width:0;height:100vh;display:flex;flex-direction:column;background:var(--or-surface-sunken)}" ++
  "#screen{flex:1;margin:0;padding:16px 20px;overflow:auto;white-space:pre;outline:none;" ++
  "font:14px/1.12 var(--or-font-mono);font-variant-ligatures:none;color:var(--or-text);display:flex;align-items:center;justify-content:center}" ++
  ".tui-bar{height:32px;padding:0 16px;border-top:1px solid var(--or-border-subtle);background:var(--or-bg);" ++
  "display:flex;align-items:center;justify-content:space-between;font-family:var(--or-font-mono);" ++
  "font-size:11.5px;color:var(--or-text-muted)}" ++
  ".bar-left{display:flex;align-items:center;gap:8px}.bar-hints{color:var(--or-text-subtle)}" ++
  "@media(max-width:720px){.site-shell{grid-template-columns:1fr}.site-sidebar{display:none}}"

end Rc.ServerWebCss
