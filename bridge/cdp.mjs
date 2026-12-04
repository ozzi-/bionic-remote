// bridge/cdp.mjs — Chrome DevTools Protocol helpers used to drive Bionic's
// OWN UI for remote approve/deny (M3a) and prompt-sending (M3b). Choices and
// prompts are submitted through Bionic's real code path (not a raw DB write,
// which it would not pick up and could corrupt). Requires Bionic to be
// running with a remote-debugging port.
//
// Pure module, no side effects, so it can be unit-tested against a mock
// Chromium without starting the bridge server.

const CDP_HOST = process.env.CDP_HOST || '127.0.0.1';
const CDP_PORT = Number(process.env.CDP_PORT || 9222);
const CDP_TIMEOUT_MS = Number(process.env.CDP_TIMEOUT_MS || 8000);
const CDP_MAX_BODY = 1e6;

function readBody(req, limit = CDP_MAX_BODY) {
  return new Promise((resolve, reject) => {
    let size = 0;
    const chunks = [];
    req.on('data', (c) => {
      size += c.length;
      if (size > limit) { reject(new Error('body too large')); req.destroy(); return; }
      chunks.push(c);
    });
    req.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')));
    req.on('error', reject);
  });
}

async function cdpListTargets() {
  for (const p of ['/json', '/json/list']) {
    try {
      const r = await fetch(`http://${CDP_HOST}:${CDP_PORT}${p}`);
      if (r.ok) {
        const j = await r.json();
        if (Array.isArray(j)) return j;
      }
    } catch { /* try the next endpoint */ }
  }
  throw new Error(`CDP not reachable at ${CDP_HOST}:${CDP_PORT}`);
}

// Choose the page most likely to be the Bionic desktop app. Scores by
// title/url keywords; with a single page it is the only candidate.
function pickBionicPage(targets) {
  const pages = (targets || []).filter((t) => t && t.type === 'page' && t.webSocketDebuggerUrl);
  if (pages.length === 0) return null;
  const score = (t) => {
    const s = ((t.title || '') + ' ' + (t.url || '')).toLowerCase();
    let sc = 0;
    if (s.includes('bionic')) sc += 100;
    if (s.includes('lmstudio')) sc += 50;
    if (s.includes('agent') || s.includes('session')) sc += 10;
    return sc;
  };
  pages.sort((a, b) => score(b) - score(a));
  return pages[0];
}

// Build a self-contained JS expression that finds the button whose visible
// text matches the choice label and clicks it. Matching is on normalized
// (lowercased, whitespace-collapsed) text, so it is robust to Bionic's markup
// and relies on Bionic's OWN rendered label rather than CSS classes. No regex,
// no backslashes — split-based normalization only.
function cdpClickExpression(label) {
  return `
(function(){
  var target=${JSON.stringify(label)};
  function norm(s){ return (s||'').toLowerCase().split(' ').filter(function(x){return x.length>0;}).join(' '); }
  var want=norm(target);
  var els=document.querySelectorAll('button,[role="button"],a,[class*="button" i],[class*="Button"]');
  var best=null,bestScore=0,cands=[];
  for(var i=0;i<els.length;i++){
    var el=els[i];
    var txt=norm(el.textContent||el.getAttribute('aria-label')||'');
    if(!txt) continue;
    if(cands.length<20) cands.push(txt);
    var sc=0;
    if(txt===want) sc=100;
    else if(txt.indexOf(want)===0) sc=45;
    else if(txt.indexOf(want)>=0) sc=30;
    if(sc>=30 && sc>bestScore){ bestScore=sc; best=el; }
  }
  if(!best) return {ok:false, matched:false, candidates:cands};
  if(best.scrollIntoView) best.scrollIntoView();
  best.click();
  return {ok:true, clicked:want, score:bestScore};
})()
`;
}

function cdpEvaluate(wsUrl, expression, timeoutMs) {
  return new Promise((resolve, reject) => {
    let ws;
    let settled = false;
    const timer = setTimeout(() => {
      if (settled) return;
      settled = true;
      try { ws && ws.close(); } catch { /* ignore */ }
      reject(new Error('CDP evaluate timed out after ' + timeoutMs + 'ms'));
    }, timeoutMs);
    const done = (err, val) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      try { ws && ws.close(); } catch { /* ignore */ }
      if (err) reject(err); else resolve(val);
    };
    try {
      ws = new WebSocket(wsUrl);
    } catch (e) {
      clearTimeout(timer);
      reject(e);
      return;
    }
    ws.addEventListener('open', () => {
      ws.send(JSON.stringify({
        id: 1,
        method: 'Runtime.evaluate',
        params: { expression, returnByValue: true, awaitPromise: true },
      }));
    });
    ws.addEventListener('message', (ev) => {
      let msg;
      try { msg = JSON.parse(String(ev.data)); } catch { return; }
      if (msg.id !== 1) return;
      if (msg.error) return done(new Error(msg.error.message || 'CDP error'));
      if (msg.result && msg.result.exceptionDetails) {
        return done(new Error('page exception: ' + JSON.stringify(msg.result.exceptionDetails)));
      }
      done(null, msg.result && msg.result.result ? msg.result.result.value : undefined);
    });
    ws.addEventListener('error', () => done(new Error('CDP socket error')));
  });
}

async function cdpApprove(label) {
  let targets;
  try {
    targets = await cdpListTargets();
  } catch (e) {
    return { ok: false, error: 'CDP not reachable at ' + CDP_HOST + ':' + CDP_PORT +
      ' — is Bionic running with --remote-debugging-port=' + CDP_PORT + '? (' + (e.message || e) + ')' };
  }
  const page = pickBionicPage(targets);
  if (!page) {
    return { ok: false, error: 'No Bionic page found in CDP targets — is the desktop app open on the session that needs approval?' };
  }
  const target = { title: page.title, url: page.url };
  try {
    const value = await cdpEvaluate(page.webSocketDebuggerUrl, cdpClickExpression(label), CDP_TIMEOUT_MS);
    return { ok: !!(value && value.ok), value, target };
  } catch (e) {
    return { ok: false, error: 'CDP evaluate failed: ' + (e.message || e), target };
  }
}

// ── Prompt sending (M3b) ──────────────────────────────────────────────
// Drives Bionic's OWN composer (TipTap/ProseMirror) to:
//   1. switch the desktop to the TARGET session (its sidebar button),
//   2. focus the composer with a REAL mouse click (programmatic .focus() does
//      NOT register in ProseMirror after a session switch — that is the bug
//      that made the phone's send button appear to "do nothing"),
//   3. insert the text with CDP Input.insertText (real typing, handled
//      natively by ProseMirror/TipTap),
//   4. either submit (click the Send button) or — for dryRun — read back the
//      text and clear it (net-zero, the approved way to test against live Bionic).
//
// The composer is a contenteditable DIV (aria-label "Message draft 1"); a
// plain .value set won't register. Bionic renders the composer as duplicate
// nodes, so all "read/clear" logic inspects every composer. The Send action is
// the composer's primary icon button (aria-label "Send"; "Interrupt" when the
// agent is running).
//
// SAFETY: cdpSendPrompt(text, {dryRun:true}) is net-zero (no message sent,
// composer left empty) — the approved way to test the insertion path against a
// live Bionic. A real send ({dryRun:false}) submits into the TARGET session
// (the one the caller passes) — verify a real send ONLY on the user's phone.

function cdpCommand(wsUrl, method, params, timeoutMs) {
  // Send ONE arbitrary CDP command (not just Runtime.evaluate) and await its
  // result. Needed for Input.insertText / Input.dispatchMouseEvent in the
  // prompt-sending flow.
  return new Promise((resolve, reject) => {
    let ws;
    let settled = false;
    const timer = setTimeout(() => {
      if (settled) return;
      settled = true;
      try { ws && ws.close(); } catch { /* ignore */ }
      reject(new Error('CDP command timed out after ' + timeoutMs + 'ms'));
    }, timeoutMs);
    const done = (err, val) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      try { ws && ws.close(); } catch { /* ignore */ }
      if (err) reject(err); else resolve(val);
    };
    try { ws = new WebSocket(wsUrl); } catch (e) { clearTimeout(timer); reject(e); return; }
    ws.addEventListener('open', () => {
      ws.send(JSON.stringify({ id: 1, method, params: params || {} }));
    });
    ws.addEventListener('message', (ev) => {
      let msg;
      try { msg = JSON.parse(String(ev.data)); } catch { return; }
      if (msg.id !== 1) return;
      if (msg.error) return done(new Error(msg.error.message || 'CDP error'));
      const r = msg.result || {};
      if (r.exceptionDetails) return done(new Error('page exception: ' + JSON.stringify(r.exceptionDetails)));
      done(null, (r && r.result) ? r.result.value : r);
    });
    ws.addEventListener('error', () => done(new Error('CDP socket error')));
  });
}

// Switch the desktop to a specific session by clicking its sidebar button
// (button[data-bionic-session-id="<sid>"]). Bionic renders recent sessions as
// such buttons (across projects), so this also switches the active project.
// Returns the session's display name so the caller can poll the selected tab.
function cdpSwitchExpression(sid) {
  return `
(function(){
  var sid=${JSON.stringify(String(sid || ''))};
  if(!sid) return {ok:false, error:'no session id given'};
  var b=document.querySelector('[data-bionic-session-id="'+sid+'"]');
  if(!b) return {ok:false, error:'session '+sid+' is not in the desktop session list — open it once in the desktop app'};
  var name=(b.textContent||'').replace(/\\s+/g,' ').trim();
  if(b.scrollIntoView) try{ b.scrollIntoView({block:'center'}); }catch(e){}
  b.click();
  return {ok:true, name:name};
})()
`;
}

// True once the selected tab matches the target session's name (switch landed).
function cdpActiveCheckExpression(name) {
  return `
(function(){
  var want=${JSON.stringify(String(name || ''))};
  function norm(s){ return (s||'').toLowerCase().replace(/\\s+/g,' ').trim(); }
  var t=document.querySelector('[role="tab"][aria-selected="true"]');
  var cur=t ? (t.textContent||'').replace(/\\s+/g,' ').trim() : '';
  return {active: (want!=='' && norm(cur)===norm(want)), cur:cur};
})()
`;
}

// Center of the active session's composer (first visible "Message draft").
function cdpComposerCenterExpression() {
  return `
(function(){
  function vis(el){ var r=el.getBoundingClientRect(); return r.width>20 && r.height>10; }
  var comps=Array.prototype.slice.call(document.querySelectorAll('[contenteditable="true"]'));
  var comp=null;
  for(var i=0;i<comps.length;i++){ if(((comps[i].getAttribute('aria-label')||'').indexOf('Message draft')===0) && vis(comps[i])){ comp=comps[i]; break; } }
  if(!comp) return {ok:false, error:'no composer found — is a session open in the Bionic desktop app?'};
  var r=comp.getBoundingClientRect();
  return {ok:true, x:Math.round(r.x+r.width/2), y:Math.round(r.y+r.height/2)};
})()
`;
}

// Read back the inserted length and clear it (net-zero dry-run). Bionic renders
// the composer as duplicate nodes, so check/clear ALL of them.
function cdpPromptReadbackClearExpression() {
  return `
(function(){
  var comps=Array.prototype.slice.call(document.querySelectorAll('[contenteditable="true"]'));
  function lenAll(){ var n=0; for(var i=0;i<comps.length;i++){ n+=((comps[i].innerText)||'').replace(/\\s+/g,'').length; } return n; }
  var before=lenAll();
  for(var i=0;i<comps.length;i++){ var c=comps[i]; if(((c.innerText)||'').replace(/\\s+/g,'').length>0){ try{ c.focus(); var s=window.getSelection(); var r=document.createRange(); r.selectNodeContents(c); if(s){s.removeAllRanges();s.addRange(r);} document.execCommand('delete',false,null);}catch(e){} } }
  var after=lenAll();
  return {ok: (before>0 && after===0), insertedLen:before, remainingLen:after};
})()
`;
}

// Send/queue the composer's draft by clicking the RIGHT submit button. Bionic
// (verified live via CDP) shows, in the composer's submit slot:
//   - agent idle:    a "Send" button.
//   - agent running: an "Add to send queue" button (ON TOP) with a dimmed
//     "Send" behind it, both at the SAME position.
// So the presence of "Add to send queue" is the discriminator: when it's there
// the agent is running and clicking it QUEUES the draft; otherwise clicking
// "Send" SENDS it now. We click the SPECIFIC element by reference with a
// synthetic .click() (proven to work for "Send" in earlier releases) — this
// bypasses overlays/z-order and exact-position issues that a coordinate-based
// real mouse click is subject to, and never touches the stacked "Interrupt"
// stop control (we only ever click the Send or Add-to-send-queue element).
function cdpPromptSendExpression() {
  return `
(function(){
  function vis(el){ var r=el.getBoundingClientRect(); return r.width>10 && r.height>10; }
  var comps=Array.prototype.slice.call(document.querySelectorAll('[contenteditable="true"]'));
  var textLen=0; for(var i=0;i<comps.length;i++){ textLen+=((comps[i].innerText)||'').replace(/\\s+/g,'').length; }
  if(textLen===0) return {ok:false, error:'composer is empty (nothing to send)'};
  var btns=Array.prototype.slice.call(document.querySelectorAll('button, [role="button"]'));
  var addQ=null, send=null;
  for(var m=0;m<btns.length;m++){ var b=btns[m]; var a=b.getAttribute('aria-label')||'';
    if(!vis(b)) continue;
    if(a==='Add to send queue' && !addQ) addQ=b;
    else if(a==='Send' && !send) send=b; }
  var target=null, action=null;
  if(addQ){ target=addQ; action='queue'; }        // agent running -> queue it
  else if(send){ target=send; action='send'; }    // agent idle   -> send now
  if(!target) return {ok:false, error:'no submit button found (Send / Add to send queue)'};
  if(target.scrollIntoView) try{ target.scrollIntoView(); }catch(e){}
  target.click();
  return {ok:true, action:action, queued:action==='queue', clicked:target.getAttribute('aria-label')||action, textLenSent:textLen};
})()
`;
}

const cdpSleep = (ms) => new Promise((r) => setTimeout(r, ms));

// Clear whatever is in the composer(s) (removes any leftover text so a send
// contains exactly the caller's prompt). Bionic renders the composer as
// duplicate nodes, so clear every non-empty one.
function cdpClearComposerExpression() {
  return `
(function(){
  var comps=Array.prototype.slice.call(document.querySelectorAll('[contenteditable="true"]'));
  for(var i=0;i<comps.length;i++){ var c=comps[i]; if(((c.innerText)||'').replace(/\\s+/g,'').length>0){ try{ c.focus(); var s=window.getSelection(); var r=document.createRange(); r.selectNodeContents(c); if(s){s.removeAllRanges();s.addRange(r);} document.execCommand('delete',false,null);}catch(e){} } }
  return {cleared:true};
})()
`;
}

// Poll (up to timeoutMs) until the selected tab matches `name` (switch done).
async function cdpWaitActive(wsUrl, name, timeoutMs) {
  if (!name) return { active: true };
  const start = Date.now();
  let last = null;
  while (Date.now() - start < timeoutMs) {
    try {
      last = await cdpCommand(wsUrl, 'Runtime.evaluate',
        { expression: cdpActiveCheckExpression(name), returnByValue: true }, 1500);
      if (last && last.active) return { active: true, cur: last.cur };
    } catch { /* retry on transient CDP hiccup */ }
    await new Promise((res) => setTimeout(res, 200));
  }
  return { active: false, cur: (last && last.cur) || '' };
}

async function cdpSendPrompt(text, opts = {}) {
  const dryRun = !!(opts && opts.dryRun);
  const sessionId = (opts && opts.sessionId) || '';
  let targets;
  try {
    targets = await cdpListTargets();
  } catch (e) {
    return { ok: false, dryRun, error: 'CDP not reachable at ' + CDP_HOST + ':' + CDP_PORT +
      ' — is Bionic running with --remote-debugging-port=' + CDP_PORT + '? (' + (e.message || e) + ')' };
  }
  const page = pickBionicPage(targets);
  if (!page) {
    return { ok: false, dryRun, error: 'No Bionic page found in CDP targets — open a session in the desktop app' };
  }
  const target = { title: page.title, url: page.url };
  const ws = page.webSocketDebuggerUrl;
  try {
    // 1. Switch the desktop to the target session (if one was given).
    let switchInfo = null;
    if (sessionId) {
      const sw = await cdpCommand(ws, 'Runtime.evaluate',
        { expression: cdpSwitchExpression(sessionId), returnByValue: true }, CDP_TIMEOUT_MS);
      if (!(sw && sw.ok)) {
        return { ok: false, dryRun, target, switch: sw || {}, error: (sw && sw.error) || 'could not find the target session in the desktop' };
      }
      switchInfo = { name: sw.name };
      const ready = await cdpWaitActive(ws, sw.name, 3000);
      switchInfo.active = ready.active;
      switchInfo.cur = ready.cur;
    }
    // 2. Real mouse click on the composer center (focus + caret).
    const pos = await cdpCommand(ws, 'Runtime.evaluate',
      { expression: cdpComposerCenterExpression(), returnByValue: true }, CDP_TIMEOUT_MS);
    if (!(pos && pos.ok)) {
      return { ok: false, dryRun, target, switch: switchInfo, error: (pos && pos.error) || 'could not locate the composer' };
    }
    await cdpCommand(ws, 'Input.dispatchMouseEvent',
      { type: 'mousePressed', x: pos.x, y: pos.y, button: 'left', clickCount: 1 }, CDP_TIMEOUT_MS);
    await cdpCommand(ws, 'Input.dispatchMouseEvent',
      { type: 'mouseReleased', x: pos.x, y: pos.y, button: 'left', clickCount: 1 }, CDP_TIMEOUT_MS);
    // 3. Clear any leftover text so the send is exactly the caller's prompt.
    await cdpCommand(ws, 'Runtime.evaluate',
      { expression: cdpClearComposerExpression(), returnByValue: true }, CDP_TIMEOUT_MS);
    await cdpSleep(120);
    // 4. Insert the text via CDP Input.insertText (real typing), then let
    //    ProseMirror commit before we read back / send.
    await cdpCommand(ws, 'Input.insertText', { text }, CDP_TIMEOUT_MS);
    await cdpSleep(500);
    // 5. dryRun: read back + clear (net-zero). real: click the submit button.
    if (dryRun) {
      const clear = await cdpCommand(ws, 'Runtime.evaluate',
        { expression: cdpPromptReadbackClearExpression(), returnByValue: true }, CDP_TIMEOUT_MS);
      return { ok: !!(clear && clear.ok), dryRun, target, switch: switchInfo, clear };
    }
    // 6. Click the submit button (synthetic .click() on the specific element).
    //    "Add to send queue" while the agent runs (queues the draft), "Send"
    //    when idle (sends it now). Synthetic .click() is proven reliable for
    //    this and never touches the stacked "Interrupt" stop control.
    const send = await cdpCommand(ws, 'Runtime.evaluate',
      { expression: cdpPromptSendExpression(), returnByValue: true }, CDP_TIMEOUT_MS);
    return { ok: !!(send && send.ok), dryRun, target, switch: switchInfo, send };
  } catch (e) {
    return { ok: false, dryRun, target, error: 'CDP send failed: ' + (e.message || e) };
  }
}

export {
  CDP_HOST, CDP_PORT, CDP_TIMEOUT_MS,
  readBody, cdpListTargets, pickBionicPage,
  cdpClickExpression, cdpEvaluate, cdpApprove, cdpCommand,
  cdpSwitchExpression, cdpActiveCheckExpression, cdpComposerCenterExpression,
  cdpClearComposerExpression,
  cdpPromptReadbackClearExpression, cdpPromptSendExpression, cdpSendPrompt,
};
