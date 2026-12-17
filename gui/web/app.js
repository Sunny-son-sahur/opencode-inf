/* OpenCode Infinite — UI controller */
(() => {
  'use strict';

  const $ = (s, r = document) => r.querySelector(s);
  const $$ = (s, r = document) => Array.from(r.querySelectorAll(s));
  const ROUTES = ['WARP', 'TOR', 'PROXY', 'NONE'];

  const S = {
    view: 'launch',
    target: 'CLI',
    route: 'NONE',
    settings: {},
    schema: [],
    last: 0,
    running: false,
    exitCode: null,
    mode: null,
    started: null,
    terminal: '',
    status: null,
    browse: null,
    home: '',
    pollBusy: false,
  };

  const TITLES = {
    launch: ['SESSION CONTROL', 'Launch'],
    status: ['DIAGNOSTICS', 'Status'],
    settings: ['CONFIGURATION', 'Settings'],
    logs: ['OUTPUT', 'Logs'],
  };

  // ------------------------------------------------------------------ helpers
  function esc(s) {
    return String(s).replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
  }

  async function api(path, body) {
    const opts = { headers: {} };
    if (body !== undefined) {
      opts.method = 'POST';
      opts.headers['Content-Type'] = 'application/json';
      opts.body = JSON.stringify(body);
    }
    const r = await fetch(path, opts);
    let data = {};
    try { data = await r.json(); } catch (_) {}
    if (!r.ok) throw Object.assign(new Error(data.error || `HTTP ${r.status}`), { data });
    return data;
  }

  let toastTimer = null;
  function toast(msg, bad = false) {
    const el = $('#toast');
    el.textContent = msg;
    el.classList.toggle('bad', !!bad);
    el.classList.add('show');
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => el.classList.remove('show'), 3200);
  }

  function fmtTime(t) {
    const d = new Date((t || Date.now() / 1000) * 1000);
    return d.toLocaleTimeString([], { hour12: false });
  }
  function fmtDate(t) {
    if (!t) return '—';
    return new Date(t * 1000).toLocaleString([], { hour12: false });
  }

  // ------------------------------------------------------------------ views
  function setView(name) {
    S.view = name;
    $$('.nav-item').forEach((b) => b.classList.toggle('active', b.dataset.view === name));
    $$('.view').forEach((v) => v.classList.toggle('active', v.id === `view-${name}`));
    const [eyebrow, title] = TITLES[name] || TITLES.launch;
    $('#eyebrow').textContent = eyebrow;
    $('#pageTitle').textContent = title;
    if (name === 'status') refreshStatus();
    if (name === 'logs') refreshLog();
  }

  // ------------------------------------------------------------------ segments
  function setTarget(v, persist = false) {
    S.target = v === 'DESKTOP' ? 'DESKTOP' : 'CLI';
    $$('#segTarget button').forEach((b) => b.classList.toggle('active', b.dataset.val === S.target));
    $('#flagsField').style.display = S.target === 'DESKTOP' ? '' : 'none';
    $('#modeHint').textContent = S.target === 'DESKTOP'
      ? 'The desktop app runs under the launcher; its output streams into the console.'
      : 'The CLI opens in a terminal window. Close that window (or press Stop) when done.';
    if (persist) {
      S.settings.OC_TARGET = S.target;
      saveSetting('OC_TARGET', S.target, true);
    }
  }

  function setRoute(v) {
    S.route = ROUTES.includes(v) ? v : 'NONE';
    $$('#segRoute button').forEach((b) => b.classList.toggle('active', b.dataset.val === S.route));
    syncRotate();
  }

  function syncRotate() {
    const row = $('#rotateRow');
    const can = S.route !== 'NONE';
    row.classList.toggle('disabled', !can);
    if (!can) $('#rotate').checked = false;
  }

  function bindSegments() {
    $$('#segTarget button').forEach((b) => b.addEventListener('click', () => setTarget(b.dataset.val)));
    $$('#segRoute button').forEach((b) => b.addEventListener('click', () => setRoute(b.dataset.val)));
  }

  // ------------------------------------------------------------------ console
  function lineNode(l) {
    const row = document.createElement('div');
    row.className = `cline ${l.src || 'gui'}`;
    const lt = document.createElement('span');
    lt.className = 'lt';
    lt.textContent = fmtTime(l.t);
    const ls = document.createElement('span');
    ls.className = 'ls';
    ls.textContent = l.src || 'gui';
    const msg = document.createElement('span');
    msg.className = 'msg';
    msg.textContent = l.line;
    row.append(lt, ls, msg);
    return row;
  }

  function addLines(lines) {
    if (!lines || !lines.length) return;
    const el = $('#console');
    const stick = el.scrollTop + el.clientHeight >= el.scrollHeight - 48;
    const frag = document.createDocumentFragment();
    for (const l of lines) frag.appendChild(lineNode(l));
    el.appendChild(frag);
    while (el.children.length > 1800) el.removeChild(el.firstChild);
    if (stick && $('#autoscroll').checked) el.scrollTop = el.scrollHeight;
  }

  function clearConsole() {
    $('#console').textContent = '';
  }

  // ------------------------------------------------------------------ poll
  async function poll() {
    if (S.pollBusy) return;
    S.pollBusy = true;
    try {
      const r = await api(`/api/poll?after=${S.last}`);
      if (r.lines && r.lines.length) addLines(r.lines);
      if (typeof r.last === 'number') S.last = r.last;
      updateSession(r.session);
    } catch (_) {
      /* transient; retry on next tick */
    } finally {
      S.pollBusy = false;
    }
  }

  let _sessKey = null;
  function updateSession(sess) {
    if (!sess) return;
    const key = [sess.running, sess.exit_code, sess.mode, sess.target, sess.route,
      sess.folder, sess.started, sess.terminal, sess.max_rotations].join('|');
    if (key === _sessKey) return;
    _sessKey = key;
    const was = S.running;
    S.running = !!sess.running;
    S.exitCode = sess.exit_code;
    S.mode = sess.mode;
    S.terminal = sess.terminal || '';
    S.started = sess.started;

    const pill = $('#statePill');
    pill.classList.remove('run', 'err', 'idle');
    const dot = $('#railDot');
    dot.classList.remove('on', 'err');
    if (S.running) {
      pill.classList.add('run');
      pill.querySelector('span').textContent = 'running';
      $('#railState').textContent = 'running';
      dot.classList.add('on');
    } else if (S.exitCode && S.exitCode !== 0) {
      pill.classList.add('err');
      pill.querySelector('span').textContent = `exit ${S.exitCode}`;
      $('#railState').textContent = 'error';
      dot.classList.add('err');
    } else {
      pill.classList.add('idle');
      pill.querySelector('span').textContent = 'idle';
      $('#railState').textContent = 'idle';
    }

    $('#startBtn').disabled = S.running;
    $('#stopBtn').disabled = !S.running;
    $('#rotateBtn').disabled = S.running;

    if (sess.target) $('#mTarget').textContent = sess.target;
    if (sess.route) $('#mRoute').textContent = sess.route;
    if (sess.folder) {
      $('#mFolder').textContent = sess.folder;
      $('#mFolder').title = sess.folder;
    }
    $('#mStarted').textContent = sess.started ? fmtDate(sess.started) : '—';
    $('#mMaxRot').textContent = (sess.max_rotations === null || sess.max_rotations === undefined)
      ? 'unlimited' : String(sess.max_rotations);
    $('#mExit').textContent = sess.exit_code === null || sess.exit_code === undefined ? '—' : sess.exit_code;

    if (S.running && !was) setView(S.view);
  }

  // ------------------------------------------------------------------ start / stop
  async function start() {
    const folder = $('#folder').value.trim();
    if (!folder) { toast('Choose a working folder first.', true); return; }
    const maxRotRaw = $('#maxRotations').value.trim();
    const maxRotations = maxRotRaw === '' ? null : Math.max(0, parseInt(maxRotRaw, 10) || 0);
    const body = {
      folder,
      target: S.target,
      route: S.route,
      rotate: $('#rotate').checked && S.route !== 'NONE',
      desktop_flags: $('#desktopFlags').value.trim(),
      max_rotations: maxRotations,
    };
    $('#startBtn').disabled = true;
    try {
      const r = await api('/api/start', body);
      updateSession(r.session);
      localStorage.setItem('oci.folder', folder);
      localStorage.setItem('oci.maxRotations', maxRotRaw);
      toast(S.target === 'DESKTOP' ? 'Desktop session started.' : 'CLI session opened in a terminal.');
    } catch (e) {
      toast(e.message || 'Could not start the session.', true);
      $('#startBtn').disabled = false;
    }
  }

  async function stop() {
    $('#stopBtn').disabled = true;
    try {
      await api('/api/stop', {});
      toast('Session stopped.');
      await poll();
    } catch (e) {
      toast(e.message || 'Stop failed.', true);
    } finally {
      $('#stopBtn').disabled = false;
    }
  }

  // ------------------------------------------------------------------ status
  function routeRow(name, state) {
    const ok = /installed/i.test(state || '');
    return `<div class="route"><span class="rn">${esc(name)}</span><span class="rst ${ok ? 'ok' : ''}">${esc(state || 'unknown')}</span></div>`;
  }

  async function refreshStatus() {
    const btn = $('#refreshStatus');
    if (btn) btn.disabled = true;
    try {
      const st = await api('/api/status');
      S.status = st;
      $('#sfKind').textContent = st.app || '—';
      $('#sfKind').classList.toggle('on', !!st.app);
      $('#sfPath').textContent = st.app_path || '—';
      $('#sfPath').title = st.app_path || '';
      $('#sfSub').textContent = st.app_path
        ? 'Resolved front-end binary.'
        : 'No front-end resolved. Check Settings → App.';
      const routes = st.routes || {};
      const installed = ['WARP', 'TOR', 'PROXY'].filter((r) => /installed/i.test(routes[r] || '')).length;
      $('#sfRoutesBadge').textContent = `${installed}/3`;
      $('#sfRoutes').innerHTML = ['WARP', 'TOR', 'PROXY', 'NONE'].map((r) => routeRow(r, routes[r])).join('');
      $('#sfExit').textContent = st.exit || 'unknown';
      $('#sfExitBadge').textContent = st.exit ? 'live' : 'offline';
      $('#sfExitBadge').classList.toggle('on', !!st.exit);
      const p = st.paths || {};
      $('#pConfig').textContent = p.config || '—';
      $('#pState').textContent = p.state || '—';
      $('#pLog').textContent = p.log || '—';
      $('#pScript').textContent = (S.paths && S.paths.script) || '—';
      $('#statusRaw').textContent = (st.raw || '').trim() || st.error || 'No status output.';
      if (st.error) toast(st.error, true);
    } catch (e) {
      toast(e.message || 'Status probe failed.', true);
    } finally {
      if (btn) btn.disabled = false;
    }
  }

  async function rotateNow() {
    if (S.route === 'NONE') { toast('Pick WARP, TOR or PROXY to rotate.', true); return; }
    const btn = $('#rotateBtn');
    btn.disabled = true;
    try {
      const r = await api('/api/rotate', { route: S.route });
      toast(r.exit ? `New exit: ${r.exit}` : 'Route rotated.');
      await refreshStatus();
    } catch (e) {
      toast(e.message || 'Rotation failed.', true);
    } finally {
      btn.disabled = false;
    }
  }

  // ------------------------------------------------------------------ settings
  function saveSetting(key, value, quiet = false) {
    api('/api/settings', { key, value })
      .then(() => {
        S.settings[key] = value;
        if (key === 'OC_TARGET' && (value === 'CLI' || value === 'DESKTOP')) setTarget(value);
        if (key === 'OC_EGRESS_DEFAULT' && ROUTES.includes(value)) setRoute(value);
        if (!quiet) toast(`${key} saved.`);
      })
      .catch((e) => toast(`${key}: ${e.message}`, true));
  }

  function fieldControl(f) {
    const val = S.settings[f.key] ?? f.value ?? '';
    if (f.type === 'bool') {
      const cb = document.createElement('input');
      cb.type = 'checkbox';
      cb.className = 'switch';
      cb.checked = val === '1';
      cb.addEventListener('change', () => saveSetting(f.key, cb.checked ? '1' : '0'));
      return cb;
    }
    if (f.type === 'enum') {
      const wrap = document.createElement('div');
      wrap.className = 'mset';
      for (const opt of (f.opts || '').split(',').filter(Boolean)) {
        const b = document.createElement('button');
        b.type = 'button';
        b.textContent = opt;
        if (opt === val) b.classList.add('active');
        b.addEventListener('click', () => {
          Array.from(wrap.children).forEach((x) => x.classList.toggle('active', x === b));
          saveSetting(f.key, opt);
        });
        wrap.appendChild(b);
      }
      return wrap;
    }
    const inp = document.createElement('input');
    inp.type = 'text';
    inp.value = val;
    inp.spellcheck = false;
    if (f.type === 'num') {
      const [lo, hi] = (f.opts || '').split(':');
      inp.inputMode = 'numeric';
      inp.placeholder = lo && hi ? `${lo}–${hi}` : '';
    }
    if (f.type === 'key') inp.maxLength = 1;
    inp.addEventListener('change', () => saveSetting(f.key, inp.value));
    return inp;
  }

  function renderSettings(schema) {
    const form = $('#settingsForm');
    form.innerHTML = '';
    const groups = [];
    for (const f of schema) if (!groups.includes(f.group)) groups.push(f.group);
    for (const g of groups) {
      const sec = document.createElement('div');
      sec.className = 'set-group';
      const h = document.createElement('h3');
      h.textContent = g;
      sec.appendChild(h);
      for (const f of schema.filter((x) => x.group === g)) {
        const row = document.createElement('div');
        row.className = 'set-row';
        const key = document.createElement('div');
        key.className = 'set-key';
        const code = document.createElement('code');
        code.textContent = f.key;
        const help = document.createElement('span');
        help.textContent = f.help || '';
        key.append(code, help);
        const ctl = document.createElement('div');
        ctl.className = 'set-ctl';
        const control = fieldControl(f);
        ctl.appendChild(control);
        if (f.type === 'enum') {
          const note = document.createElement('span');
          note.className = 'set-note';
          note.textContent = `one of: ${(f.opts || '').split(',').join(', ')}`;
          ctl.appendChild(note);
        }
        row.append(key, ctl);
        sec.appendChild(row);
      }
      form.appendChild(sec);
    }
  }

  async function reloadSettings() {
    try {
      const st = await api('/api/state');
      S.schema = st.schema || [];
      S.settings = st.settings || {};
      renderSettings(S.schema);
      toast('Settings reloaded.');
    } catch (e) {
      toast(e.message || 'Reload failed.', true);
    }
  }

  // ------------------------------------------------------------------ browser modal
  async function openBrowser(startPath) {
    try {
      const r = await api(`/api/browse?path=${encodeURIComponent(startPath || '')}`);
      S.browse = r;
      renderBrowser();
      $('#modal').classList.remove('hidden');
      $('#modal').setAttribute('aria-hidden', 'false');
    } catch (e) {
      toast(e.message || 'Cannot open that folder.', true);
    }
  }

  function renderBrowser() {
    const b = S.browse;
    if (!b || !b.ok) return;
    $('#modalPath').textContent = b.path;
    const list = $('#modalList');
    list.innerHTML = '';
    if (!b.dirs.length) {
      const empty = document.createElement('div');
      empty.className = 'dir-item';
      empty.textContent = 'No sub-folders here.';
      list.appendChild(empty);
    }
    for (const d of b.dirs) {
      const btn = document.createElement('button');
      btn.className = `dir-item${d.hidden ? ' hidden-dir' : ''}`;
      btn.innerHTML = `<span class="di">▸</span><span>${esc(d.name)}</span>`;
      btn.addEventListener('click', () => openBrowser(d.path));
      list.appendChild(btn);
    }
    $('#modalUp').disabled = !b.parent;
  }

  function closeBrowser() {
    $('#modal').classList.add('hidden');
    $('#modal').setAttribute('aria-hidden', 'true');
  }

  // ------------------------------------------------------------------ logs
  async function refreshLog() {
    try {
      const r = await api('/api/log');
      $('#logPath').textContent = r.path;
      $('#logView').textContent = (r.lines || []).join('');
      $('#logView').scrollTop = $('#logView').scrollHeight;
    } catch (e) {
      toast(e.message || 'Cannot read the log.', true);
    }
  }

  // ------------------------------------------------------------------ bind
  function bind() {
    $$('.nav-item').forEach((b) => b.addEventListener('click', () => setView(b.dataset.view)));
    bindSegments();
    $('#startBtn').addEventListener('click', start);
    $('#stopBtn').addEventListener('click', stop);
    $('#browseBtn').addEventListener('click', () => openBrowser($('#folder').value.trim()));
    $('#clearBtn').addEventListener('click', clearConsole);
    $('#refreshStatus').addEventListener('click', refreshStatus);
    $('#rotateBtn').addEventListener('click', rotateNow);
    $('#refreshLog').addEventListener('click', refreshLog);
    $('#reloadSettings').addEventListener('click', reloadSettings);
    $('#sfToggle').addEventListener('click', () => setTarget(S.target === 'DESKTOP' ? 'CLI' : 'DESKTOP', true));
    $('#modalClose').addEventListener('click', closeBrowser);
    $('#modalUp').addEventListener('click', () => { if (S.browse && S.browse.parent) openBrowser(S.browse.parent); });
    $('#modalPick').addEventListener('click', () => {
      if (S.browse && S.browse.path) {
        $('#folder').value = S.browse.path;
        localStorage.setItem('oci.folder', S.browse.path);
      }
      closeBrowser();
    });
    $('#modal').addEventListener('click', (e) => { if (e.target === $('#modal')) closeBrowser(); });
    document.addEventListener('keydown', (e) => {
      if (e.key === 'Escape') { if (!$('#modal').classList.contains('hidden')) closeBrowser(); }
      if (e.key === 'Enter' && (e.metaKey || e.ctrlKey)) {
        if (S.running) stop(); else start();
      }
    });
    $('#folder').addEventListener('change', () => localStorage.setItem('oci.folder', $('#folder').value.trim()));
    $('#waylandFix').addEventListener('click', () => {
      $('#desktopFlags').value = '--ozone-platform=x11 --disable-gpu --disable-gpu-compositing --in-process-gpu --no-sandbox';
      localStorage.setItem('oci.flags', $('#desktopFlags').value);
      toast('Wayland/Vulkan flags set for this run.');
    });
    $('#desktopFlags').addEventListener('change', () => localStorage.setItem('oci.flags', $('#desktopFlags').value.trim()));
  }

  // ------------------------------------------------------------------ boot
  async function boot() {
    bind();
    try {
      const st = await api('/api/state');
      S.schema = st.schema || [];
      S.settings = st.settings || {};
      S.home = st.home || '';
      S.last = st.last || 0;
      S.paths = st.paths || {};

      $('#version').textContent = `v${String(st.version || '?').replace(/^linux-/, '')}`;
      $('#cfgPath').textContent = (st.paths && st.paths.config) || '—';
      $('#scriptPath').textContent = (st.paths && st.paths.script) || '—';
      $('#scriptPath').title = (st.paths && st.paths.script) || '';
      $('#logPath').textContent = (st.paths && st.paths.log) || '—';
      $('#pScript').textContent = (st.paths && st.paths.script) || '—';

      setTarget(S.settings.OC_TARGET || 'CLI');
      let route = S.settings.OC_EGRESS_DEFAULT || 'NONE';
      if (route === 'ASK' || !ROUTES.includes(route)) {
        route = ['WARP', 'TOR', 'PROXY'].find((r) => st.routes && st.routes[r]) || 'NONE';
      }
      setRoute(route);

      const savedFolder = localStorage.getItem('oci.folder');
      $('#folder').value = savedFolder || S.default_folder || S.home || '';
      const savedFlags = localStorage.getItem('oci.flags');
      $('#desktopFlags').value = savedFlags !== null ? savedFlags : (st.desktop_flags || '');
      const savedMaxRot = localStorage.getItem('oci.maxRotations');
      $('#maxRotations').value = savedMaxRot !== null ? savedMaxRot
        : ((S.settings.MAX_ROTATIONS && S.settings.MAX_ROTATIONS !== '0') ? S.settings.MAX_ROTATIONS : '');
      setTarget(S.target);
      syncRotate();

      if (st.lines && st.lines.length) addLines(st.lines);
      renderSettings(S.schema);
      updateSession(st.session);
      const deep = new URLSearchParams(location.search).get('view');
      setView(deep && TITLES[deep] ? deep : 'launch');
    } catch (e) {
      toast('Cannot reach the launcher backend.', true);
    }
    setInterval(poll, 900);
  }

  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', boot);
  else boot();
})();
