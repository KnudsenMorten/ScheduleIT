'use strict';
// ScheduleIT web GUI. Plain JS (CSP 'self' only). Every change goes through POST /api/commands -> the server's agent
// validates it with the same rules as the CLI and applies or rejects it; this page only shows the outcome.

const $ = (s, r = document) => r.querySelector(s), $$ = (s, r = document) => [...r.querySelectorAll(s)];
const esc = s => String(s ?? '').replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
const S = { me: null, list: { jobs: [], rules: {} }, runs: [], agents: [], hosts: [], sel: new Set(), collapsed: new Set(JSON.parse(localStorage.getItem('sit.collapsed') || '[]')), view: 'today', drawerJob: null, drawerTab: 'overview' };
const DAYN = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'];

// ---------------------------------------------------------------- API
// NO-SILENT-ACTION-1 point 3 (1.2.19): a refused or failed request shows the server's reason WITH its error code (the
// code the server sends, else the HTTP status); a Pro refusal also says where the edition is changed
function apiErr(b, status) {
  const code = b?.code || `HTTP ${status}`, where = b?.code === 'upgrade' ? ' - your edition and licence: Settings > Licence & updates' : '';
  return Object.assign(new Error(`${b?.error || 'the request failed'}${where} (code: ${code})`), { code, status });
}
async function api(path, opt = {}, retried = false) {
  const r = await fetch(path, { credentials: 'same-origin', headers: { 'Content-Type': 'application/json', 'X-Requested-With': 'XMLHttpRequest' }, ...opt }).catch(() => { location.reload(); throw new Error('session expired - signing in again'); });
  if (r.status === 401) {
    if (!retried) { try { await fetch('/.auth/refresh', { credentials: 'same-origin' }); } catch { } return api(path, opt, true); }
    location.href = '/.auth/login/aad?post_login_redirect_uri=' + encodeURIComponent(location.pathname + location.hash); throw new Error('sign-in required');
  }
  if (r.status === 403) {
    const b = await r.json().catch(() => null);
    // a 403 WITHOUT our JSON body comes from Microsoft's sign-in layer (no/expired session on an XHR) -> sign in again
    if (!b) { if (!retried) { try { await fetch('/.auth/refresh', { credentials: 'same-origin' }); } catch { } return api(path, opt, true); } location.href = '/.auth/login/aad?post_login_redirect_uri=' + encodeURIComponent(location.pathname + location.hash); throw new Error('sign-in required'); }
    throw apiErr(b.error === 'forbidden' ? { ...b, error: `No ScheduleIT role for ${b.upn}. Ask a SuperAdmin.` } : b, 403);
  }
  if (!r.ok) { const b = await r.json().catch(() => ({})); throw apiErr(b, r.status); }
  return r.status === 204 ? null : r.json();
}
function toast(msg, kind = 'info', ms = 6000) { const t = document.createElement('div'); t.className = 'toast ' + kind; t.innerHTML = msg; $('#toasts').append(t); setTimeout(() => t.remove(), ms); }

// Sends a command and waits for the server(s) to answer. Returns { ok, errors[] } so a dialog can stay open and show
// what went wrong (ADMIN-UX-1: a form never closes before the server has checked it). quiet = no toasts (the dialog shows).
async function command(action, jobIds, extra = {}, quiet = false) {
  const res = await api('/api/commands', { method: 'POST', body: JSON.stringify({ action, jobIds, ...extra }) });
  const keys = res.queued || [], errors = [...(res.refused || [])];   // refused at the click by the server (RunGuard)
  if (errors.length && !quiet) toast(`Not sent:<br>${errors.map(esc).join('<br>')}`, 'bad', 12000);
  if (!keys.length) { if (!quiet) toast('Nothing to do: no server or cloud runner took this command.', 'info'); return { ok: false, errors: ['Nothing to do: no server or cloud runner took this command.'] }; }
  if (!quiet) toast(`Sent: <b>${esc(extra.edit?.op || action)}</b> ${esc(jobIds.length > 3 ? jobIds.length + ' jobs' : jobIds.map(jobName).join(', '))}`, 'info', 3500);
  const t0 = Date.now(); let left = new Set(keys);
  while (left.size && Date.now() - t0 < 120000) {
    await sleep(2000);
    // the server reads at most 200 keys a call (Program.cs): ask for 200 and judge only those, so a bulk command beyond
    // 200 is never taken for "no longer recorded" (1.2.20 review H, L1)
    const ask = [...left].slice(0, 200);
    const rows = await api('/api/commands?keys=' + encodeURIComponent(ask.join(',')));
    // 1.2.20 (lane l4): the outcome by sitCore.cmdOutcome - a cloud command a worker took up (Handling) is followed on, never
    // reported as refused; a command that will never be answered (row gone, server removed) ends with the reason
    const got = new Map(rows.map(c => [cmdKey(c), c]));
    for (const k of ask) {
      const c = got.get(k) || null, o = sitCore.cmdOutcome(c, hostStateOf(c ? c.PartitionKey : k.split('|')[0]));
      if (sitCore.cmdOpen(o.state)) continue;
      left.delete(k);
      if (o.state !== 'done') errors.push(o.why);
      if (!quiet) toast(`${o.state === 'done' ? '✓' : '✕'} <b>${esc(c ? String(c.JobId).split(',').map(jobName).join(', ') : k)}</b> ${esc(!c || c.Action === 'edit' ? '' : c.Action)}: ${esc(o.why)}`, o.state === 'done' ? 'ok' : 'bad', o.state === 'done' ? 6000 : 15000);
    }
  }
  // NO-SILENT-ACTION-1 point 2 (1.2.19): never a 2-minute give-up - what is still queued is followed in the background and
  // its outcome shown in the Commands bar at the top (and as a toast) when the server answers. Also from a dialog (quiet):
  // the dialog closes, so the page says that the outcome is still to come (1.2.20, lane l4)
  if (left.size) { followLater([...left]); toast('The server has not answered yet - the outcome will show in the Commands bar at the top of the page when it does.', 'info', 9000); }
  await refresh();
  return { ok: !errors.length, errors, pending: [...left] };
}
// ---- NO-SILENT-ACTION-1 point 2 (1.2.19): every queued command is followed to its outcome - accepted, done, refused or
// failed - also after the page stopped waiting for it. The Commands bar at the top shows what is still waiting and what
// was refused or failed (with the server's reason) until it is dismissed; History lists the run commands that never
// became a run (waiting, or refused before they started). Read from /api/state (the last 2 hours) and the followed keys.
S.follow = new Set(JSON.parse(sessionStorage.getItem('sit.follow') || '[]')); S.outcomes = []; S.followRows = new Map();
const CMD_DONE = ['Done'], CMD_WAIT = ['Queued', 'Handling'];
// the state of a command's server (hosts row; '' for 'cloud' or a server from before the hosts table)
const hostStateOf = pk => (S.hosts || []).find(h => h.RowKey === String(pk || '').toLowerCase())?.State || '';
function followLater(keys) { keys.forEach(k => S.follow.add(k)); sessionStorage.setItem('sit.follow', JSON.stringify([...S.follow])); }
async function followTick() {
  if (S.follow.size) {
    try {
      const ask = [...S.follow].slice(0, 200), rows = await api('/api/commands?keys=' + encodeURIComponent(ask.join(','))), got = new Map(rows.map(c => [cmdKey(c), c]));
      for (const k of ask) {
        // 1.2.20 (lane l4): sitCore.cmdOutcome - a row that is gone, or waits for a server that was removed, ends the
        // follow WITH the reason (shown in the Commands bar) instead of being followed for ever without a word
        const c = got.get(k) || null, o = sitCore.cmdOutcome(c, hostStateOf(c ? c.PartitionKey : k.split('|')[0]));
        if (sitCore.cmdOpen(o.state)) { S.followRows.set(k, c); continue; }
        S.follow.delete(k); S.followRows.delete(k);
        const ok = o.state === 'done', what = c ? `${String(c.JobId || '').split(',').filter(Boolean).map(jobName).join(', ') || 'the job list'} ${c.Action === 'edit' ? '' : c.Action}`.trim() : 'a command';
        toast(`${ok ? '✓' : '✕'} <b>${esc(what)}</b>: ${esc(o.why)}`, ok ? 'ok' : 'bad', ok ? 8000 : 20000);
        S.outcomes.unshift(c ? { ...c, Status: o.state === 'lost' ? 'Lost' : c.Status, Result: o.why } : { PartitionKey: k.split('|')[0], RowKey: k.split('|')[1], Status: 'Lost', Result: o.why, RequestedBy: `${S.me?.upn || ''} (web)`, QueuedUtc: new Date().toISOString() });
      }
      sessionStorage.setItem('sit.follow', JSON.stringify([...S.follow]));
    } catch { /* followed again on the next refresh */ }
  }
  await pkFollowTick();
  drawCmdStrip();
}
// a saved package version is followed until its check has a result (Passed / Failed), also past the editor's 60 s
S.pkFollow = new Set(JSON.parse(sessionStorage.getItem('sit.pkfollow') || '[]'));
function pkFollowLater(id, ver) { S.pkFollow.add(`${id}@${ver}`); sessionStorage.setItem('sit.pkfollow', JSON.stringify([...S.pkFollow])); }
async function pkFollowTick() {
  if (!S.pkFollow.size) return;
  try {
    const vs = (await api('/api/packages?nowake=1')).versions || [];
    for (const k of [...S.pkFollow]) {
      const [id, ver] = k.split('@'), v = vs.find(x => x.PackageId === id && x.Version === ver);
      if (!v || v.ValidationState === 'Pending') continue;
      S.pkFollow.delete(k);
      toast(`${v.ValidationState === 'Passed' ? '✓' : '✕'} <b>${esc(id)} ${esc(ver)}</b>: the check ${v.ValidationState === 'Passed' ? 'passed - it can be approved' : 'failed - open it under Packages for the reasons'}`, v.ValidationState === 'Passed' ? 'ok' : 'bad', 20000);
      if (S.view === 'packages') loadPackages();
    }
    sessionStorage.setItem('sit.pkfollow', JSON.stringify([...S.pkFollow]));
  } catch { /* followed again on the next refresh */ }
}
const cmdKey = c => `${c.PartitionKey}|${c.RowKey}`;
const cmdSeen = () => new Set(JSON.parse(localStorage.getItem('sit.cmdseen') || '[]'));
function drawCmdStrip() {
  const box = $('#cmd-strip'); if (!box) return;
  // the rows: /api/state (the last 2 hours, and every unfinished command of the last 7 days - 1.2.20 lane l4), this tab's
  // outcomes, and the commands this tab still follows (S.followRows)
  const seen = cmdSeen(), rows = new Map();
  for (const c of [...(S.commands || []), ...S.followRows.values(), ...S.outcomes]) if (c && !rows.has(cmdKey(c))) rows.set(cmdKey(c), c);
  const all = [...rows.values()].map(c => ({ c, o: sitCore.cmdOutcome(c, hostStateOf(c.PartitionKey)) }));
  const waiting = all.filter(x => sitCore.cmdOpen(x.o.state) && Date.now() - Date.parse(x.c.QueuedUtc) > 30000).map(x => x.c.Status === 'Handling' ? { ...x.c, Result: x.o.why } : x.c);
  // a refused, failed or lost command shows in the bar of the person who sent it until dismissed; everyone sees it in
  // History and on the job's Runs tab (product review L4)
  const bad = all.filter(x => ['refused', 'lost'].includes(x.o.state) && !seen.has(cmdKey(x.c)) && sitCore.cmdMine(x.c, S.me?.upn)).map(x => ({ ...x.c, Result: x.o.why }));
  const line = c => `<li>${esc(fmtT(c.QueuedUtc))} · <b>${esc(String(c.JobId || '').split(',').filter(Boolean).map(jobName).join(', ') || 'the job list')}</b> ${esc(c.Action === 'edit' ? 'change' : c.Action || 'command')} on ${esc(c.PartitionKey)}${c.Result ? ': ' + esc(c.Result) : ''}</li>`;
  box.innerHTML = `${bad.length ? `<div class="cmd-bad"><b>${bad.length} command${bad.length > 1 ? 's were' : ' was'} refused or failed</b> <button type="button" class="ghost" data-cmdok="1">Dismiss</button><ul>${bad.slice(0, 8).map(line).join('')}</ul></div>` : ''}${waiting.length ? `<div class="cmd-wait"><b>${waiting.length} command${waiting.length > 1 ? 's are' : ' is'} waiting for a server</b> - followed here until it answers (a server that is off takes it when it is back; Azure jobs within 15 minutes)<ul>${waiting.slice(0, 8).map(line).join('')}</ul></div>` : ''}`;
  box.classList.toggle('hidden', !bad.length && !waiting.length);
  box.onclick = e => { if (e.target.dataset.cmdok) { const s = cmdSeen(); bad.forEach(c => s.add(cmdKey(c))); localStorage.setItem('sit.cmdseen', JSON.stringify([...s].slice(-500))); drawCmdStrip(); } };
}
// History: the run commands that never became a run (still waiting, or refused before they started)
function commandRuns(job, st, list = S.histCmds || S.commands || []) {
  if (st && st !== 'Refused') return [];
  return list.filter(c => RUNCMDS.includes(c.Action) && !CMD_DONE.includes(c.Status) && (!job || c.JobId === job) && (!st || !sitCore.cmdOpen(sitCore.cmdOutcome(c, hostStateOf(c.PartitionKey)).state)));
}
// the rows History and the job's Runs tab show for them (1.2.20 lane l4: also on the job page; a command for a removed
// server says that it will not start, with the reason)
function notRunRows(cmds, cols) {
  return cmds.map(c => { const o = sitCore.cmdOutcome(c, hostStateOf(c.PartitionKey));
    const st = o.state === 'accepted' ? badge('Running', 'Starting') : o.state === 'waiting' ? badge('Running', 'Waiting to start') : badge('Refused', o.state === 'lost' ? 'Will not start' : 'Refused - not started');
    return `<tr title="A command that never became a run (NO-SILENT-ACTION-1)">${cols(c, st, o)}</tr>`; }).join('');
}
const RUNCMDS = ['run', 'rerun', 'dryrun', 'stop', 'test-run'];
const edit = (op, jobIds, fields = {}, reason = '', quiet = false) => command('edit', jobIds, { edit: { op, ...fields }, reason }, quiet);
// for a dialog's OK: null when the server accepted it, else the reason (shown in the dialog, which stays open)
const editErr = async (op, jobIds, fields = {}, reason = '') => { const r = await edit(op, jobIds, fields, reason, true); return r.ok ? null : r.errors.join(' · '); };
const jobName = id => S.list.jobs.find(j => j.id === id)?.name || id;
const sleep = ms => new Promise(r => setTimeout(r, ms));

// ---------------------------------------------------------------- schedule engine (display only; the agent decides)
const mins = hhmm => { const [h, m] = hhmm.split(':').map(Number); return h * 60 + m; };
// ALL schedule maths is in Copenhagen WALL-CLOCK time, whatever time zone the browser is in: a "wall" Date carries the
// Copenhagen date/time in its UTC fields (read with getUTC*). Instants from the server (…Utc) go through cph() first.
const TZ = 'Europe/Copenhagen';
const tzParts = new Intl.DateTimeFormat('en-US', { timeZone: TZ, hourCycle: 'h23', year: 'numeric', month: '2-digit', day: '2-digit', hour: '2-digit', minute: '2-digit', second: '2-digit' });
function cph(instant) { const p = {}; for (const x of tzParts.formatToParts(new Date(instant))) p[x.type] = x.value; return new Date(Date.UTC(+p.year, +p.month - 1, +p.day, +p.hour % 24, +p.minute, +p.second)); }
const cphNow = () => cph(Date.now());
const wallDay = (d, plus = 0) => new Date(Date.UTC(d.getUTCFullYear(), d.getUTCMonth(), d.getUTCDate() + plus));
// Danish public holidays (same rules as the agent: ScheduleIT.psm1 Get-SitHolidays; Store Bededag abolished 2024)
const _hol = {};
function easter(y) { const a = y % 19, b = Math.floor(y / 100), c = y % 100, d = Math.floor(b / 4), e = b % 4, f = Math.floor((b + 8) / 25), g = Math.floor((b - f + 1) / 3), h = (19 * a + b - d - g + 15) % 30, i = Math.floor(c / 4), k = c % 4, l = (32 + 2 * e + 2 * i - h - k) % 7, m = Math.floor((a + 11 * h + 22 * l) / 451), mo = Math.floor((h + l - 7 * m + 114) / 31), da = ((h + l - 7 * m + 114) % 31) + 1; return Date.UTC(y, mo - 1, da); }
function holidays(y) {
  if (!_hol[y]) { const e = easter(y), D = 86400000, k = t => new Date(t).toISOString().slice(0, 10);
    _hol[y] = { [`${y}-01-01`]: 'Nytårsdag', [k(e - 3 * D)]: 'Skærtorsdag', [k(e - 2 * D)]: 'Langfredag', [k(e)]: 'Påskedag', [k(e + D)]: '2. påskedag', [k(e + 39 * D)]: 'Kristi himmelfartsdag', [k(e + 49 * D)]: 'Pinsedag', [k(e + 50 * D)]: '2. pinsedag', [`${y}-12-25`]: 'Juledag', [`${y}-12-26`]: '2. juledag' }; }
  return _hol[y];
}
const isoDay = d => d.toISOString().slice(0, 10);
function holidayName(d, cal) { const n = holidays(d.getUTCFullYear())[isoDay(d)]; if (n) return n; if (cal && (cal.extraDays || []).includes(isoDay(d).slice(5))) return 'extra day off'; return null; }
const isHoliday = (d, cal) => !!holidayName(d, cal);
function isWorkday(d, cal) { const wd = d.getUTCDay(); if (wd === 0 || wd === 6) return false; return !calOff(d, cal); }
function isFirstWorkday(d, cal) { if (!isWorkday(d, cal)) return false; for (let i = 1; i < d.getUTCDate(); i++) if (isWorkday(new Date(Date.UTC(d.getUTCFullYear(), d.getUTCMonth(), i)), cal)) return false; return true; }
function isLastWorkday(d, cal) { if (!isWorkday(d, cal)) return false; const last = new Date(Date.UTC(d.getUTCFullYear(), d.getUTCMonth() + 1, 0)).getUTCDate(); for (let i = d.getUTCDate() + 1; i <= last; i++) if (isWorkday(new Date(Date.UTC(d.getUTCFullYear(), d.getUTCMonth(), i)), cal)) return false; return true; }
function dateMatch(s, d, cal) {
  if (!['firstWorkday', 'lastWorkday'].includes(s.type) && calOff(d, cal)) return false;
  switch (s.type) { case 'daily': case 'interval': return true; case 'weekly': return (s.days || []).includes(DAYN[d.getUTCDay()]);
    case 'monthDays': return (s.days || []).map(Number).includes(d.getUTCDate()); case 'firstWorkday': return isFirstWorkday(d, cal); case 'lastWorkday': return isLastWorkday(d, cal); default: return false; }
}
const calOf = j => resolveCal(j?.policy?.calendar);
// a wall-clock Copenhagen time -> the maintenance window (rules.maintenance) covering this job then, if any. A repeating
// window comes back as a copy with its occurrence (fromWall / toWall) and mode; a one-off one with its mode and toWall.
// off = Copenhagen's offset from UTC in ms (cphOffset()): a caller that checks many runs computes it ONCE (review 1.2.16 L)
const cphOffset = () => +cphNow() - Date.now();
function maintenanceAt(j, wall, rules = S.list.rules, off = cphOffset()) {
  const utc = new Date(+wall - off);
  for (const w of rules?.maintenance || []) {
    if (!windowHits(w, j)) continue;
    if (w.repeat) { const o = windowAt(w, wall); if (o) return o; }
    else if (utc >= new Date(w.fromUtc) && utc < new Date(w.toUtc)) return { ...w, mode: windowMode(w), toWall: cph(w.toUtc) };
  }
  return null;
}
// ---- ADMIN-UX-1 phase 5: repeating windows, named calendars. The SAME rules as the agent (src/ScheduleIT/
// ScheduleIT.Schedule.ps1); tests/fixtures/schedule-cases.json is checked against both (tests/schedule-mirror.mjs).
function resolveCal(c) {
  if (!c) return null; if (!c.name) return c;
  const n = (S.list.rules?.calendars || {})[c.name]; if (!n) return c;
  return { name: c.name, holidays: n.holidays || 'none', extraDays: [...new Set([...(n.extraDays || []), ...(c.extraDays || [])])] };
}
// a day off: a Danish holiday when holidays = dk; an extra day when dk or the calendar is a named one
function calOff(d, cal) {
  if (!cal) return false; const dk = cal.holidays === 'dk';
  if (dk && holidays(d.getUTCFullYear())[isoDay(d)]) return true;
  return (dk || !!cal.name) && (cal.extraDays || []).includes(isoDay(d).slice(5));
}
function patchTuesday(y, m) { const first = new Date(Date.UTC(y, m - 1, 1)).getUTCDay(); return new Date(Date.UTC(y, m - 1, 1 + ((2 - first + 7) % 7) + 7)); }
function windowStart(w, day) {
  const r = w.repeat || {}, d = wallDay(day);
  if (r.type === 'weekly') { if (!(r.days || []).includes(DAYN[d.getUTCDay()])) return null; }
  else if (r.type === 'patchTuesday') { if (+wallDay(patchTuesday(d.getUTCFullYear(), d.getUTCMonth() + 1), Number(r.offsetDays) || 0) !== +d) return null; }
  else return null;
  return new Date(+d + mins(r.from) * 60000);
}
function windowEnd(w, start) { let m = mins(w.repeat.to) - mins(w.repeat.from); if (m <= 0) m += 1440; return new Date(+start + m * 60000); }
const windowMode = w => w?.mode === 'catchup' ? 'catchup' : 'skip';
const windowHits = (w, j) => !!w && (w.scope === 'all' || (w.scope === 'group' && w.name === j.group) || (w.scope === 'host' && (w.name || '').toLowerCase() === (j.host || '').toLowerCase()));
function windowAt(w, wall) {
  for (const back of [0, 1]) { const s = windowStart(w, wallDay(wall, -back)); if (!s) continue; const e = windowEnd(w, s); if (wall >= s && wall < e) return { ...w, fromWall: s, toWall: e, mode: windowMode(w) }; }
  return null;
}
// the next `days` days of every active job's planned runs a window covers: one row per job and occurrence (Get-SitMaintenancePreview)
function maintenancePreview(days = 14, from = cphNow(), list = S.list) {
  const rows = new Map(), off = cphOffset();   // once per preview, not per planned run
  for (const j of list.jobs || []) {
    if (!j.enabled || !j.schedule || j.schedule.type === 'manual') continue;
    for (let i = 0; i < days; i++) for (const t of timesOn(j.schedule, wallDay(from, i), calOf(j))) {
      if (t < from) continue; const w = maintenanceAt(j, t, list.rules, off); if (!w) continue;
      const k = `${j.id}|${w.id}|${+(w.fromWall || 0)}`;
      if (!rows.has(k)) rows.set(k, { job: j.id, window: w.id, first: t, runs: 0, mode: w.mode, catchUpAt: w.mode === 'catchup' ? w.toWall : null });
      rows.get(k).runs++;
    }
  }
  return [...rows.values()];
}
function timesOn(s, day, cal) {
  const d = wallDay(day); if (!dateMatch(s, d, cal)) return [];
  if (s.type === 'interval') { const f = s.from ? mins(s.from) : 0, t = s.to ? mins(s.to) : 1439, out = []; for (let m = f; m <= t; m += Number(s.everyMinutes)) out.push(new Date(d.getTime() + m * 60000)); return out; }
  return [new Date(d.getTime() + mins(s.at) * 60000)];
}
function nextRuns(s, n = 5, from = cphNow(), cal = null) {
  if (!s || s.type === 'manual') return []; const out = [];
  for (let i = 0; i < 800 && out.length < n; i++) { for (const t of timesOn(s, wallDay(from, i), cal)) if (t > from && out.length < n) out.push(t); }
  return out;
}
function dayList(ds) { const d = [...new Set((ds || []).map(Number))].sort((a, b) => a - b), p = []; for (let i = 0; i < d.length;) { let j = i; while (j + 1 < d.length && d[j + 1] === d[j] + 1) j++; p.push(j > i + 1 ? `${d[i]}-${d[j]}` : j === i + 1 ? `${d[i]},${d[j]}` : `${d[i]}`); i = j + 1; } return p.join(','); }
function fmtSched(s) {
  if (!s) return '';
  switch (s.type) { case 'daily': return `Daily ${s.at}`; case 'weekly': return `${(s.days || []).join(', ')} ${s.at}`; case 'interval': return `Every ${s.everyMinutes} min${s.from ? ` (${s.from}-${s.to})` : ''}`;
    case 'monthDays': return `Day ${dayList(s.days)} of the month, ${s.at}`; case 'firstWorkday': return `1st workday of the month, ${s.at}`; case 'lastWorkday': return `Last workday of the month, ${s.at}`; case 'manual': return 'Manual only'; default: return s.type; }
}
function ruleHints(job, s) {
  const r = S.list.rules || {}, h = []; if (!s || s.type === 'manual' || s.type === 'interval') return h;
  if (!(r.slotGroups || []).includes(job.group)) return h;
  const m = mins(s.at);
  for (const b of r.blackout || []) if ((b.groups || []).includes(job.group) && m >= mins(b.from) && m < mins(b.to)) h.push(`${s.at} is inside the quiet window ${b.from}-${b.to} (${b.why || 'maintenance'}). The agent will refuse it.`);
  const slot = Math.floor(m / (r.slotMinutes || 15));
  for (const o of S.list.jobs) if (o.id !== job.id && o.enabled && o.schedule?.at && (r.slotGroups || []).includes(o.group) && Math.floor(mins(o.schedule.at) / (r.slotMinutes || 15)) === slot) {
    const exc = (r.slotExceptions || []).some(e => (e.jobs || []).includes(o.id) && (e.jobs || []).includes(job.id));
    if (!exc) h.push(`Same 15-minute slot as ${o.id} (${fmtSched(o.schedule)}). Refused if they run on the same date.`);
  }
  if ((r.laterOnlyGroups || []).includes(job.group) && job.schedule?.at && (s.type !== job.schedule.type || m < mins(job.schedule.at))) h.push(`${job.group} may only move LATER on the same date. The agent will refuse this.`);
  return h;
}

// ---------------------------------------------------------------- formatting
// BRAND-2.10 (framework): a real instant (a run, an audit entry, a check) is shown in the VIEWER's own time zone (the
// browser's), never a fixed one - fmtT, srDay and the "updated" time. Schedules are DEFINED in Copenhagen wall-clock
// time: fmtHM / fmtDT show such a wall-clock Date (already Copenhagen) as it is, and the schedule pages say "Copenhagen".
const fmtT = iso => iso ? new Date(iso).toLocaleString('da-DK', { day: '2-digit', month: '2-digit', hour: '2-digit', minute: '2-digit' }) : '';
const fmtHM = d => d.toLocaleTimeString('da-DK', { timeZone: 'UTC', hour: '2-digit', minute: '2-digit' });
const fmtDT = d => d.toLocaleString('da-DK', { timeZone: 'UTC', weekday: 'short', day: '2-digit', month: '2-digit', hour: '2-digit', minute: '2-digit' });
// BRAND-2.6 (1.2.21): every number a person reads goes through ONE formatter, in the viewer's own Number format (the
// status bar's choice, kept in this browser; not chosen = the install's default for everyone, Settings > Web app, 1.2.21;
// Automatic = the browser's language). sitCore.numberLocale / fmtNumber are the tested rules (portal-core.js). Exports
// (CSV) keep plain numbers.
const NUMFMT_KEY = 'sit.numberFormat';
// the person's own choice ('' = not chosen: the install's default applies)
function numChoice() { try { return localStorage.getItem(NUMFMT_KEY) || ''; } catch { return ''; } }
S.numDefault = 'auto';
const numLocaleNow = () => sitCore.numberLocale(numChoice(), navigator.languages || [navigator.language], S.numDefault);
S.numLocale = numLocaleNow();
const fmtNum = (n, digits = 0) => sitCore.fmtNumber(n, S.numLocale, digits);
function dur(s) { if (s == null || s === '') return ''; s = Number(s); const h = Math.floor(s / 3600), m = Math.floor(s % 3600 / 60), x = s % 60; return h ? `${h}:${String(m).padStart(2, '0')}:${String(x).padStart(2, '0')}` : `${m}:${String(x).padStart(2, '0')}`; }
const badge = (st, txt) => `<span class="badge b-${esc(st)}">${esc(txt ?? st)}</span>`;
const BAD = ['Failed', 'Refused', 'TimedOut', 'Blocked'];   // Blocked: a wait-for that was not met in time (phase 5)
// a failed run is RECOVERED (grey, not red) once a later run of the same job went fine - red = still failing (owner 2026-11-19)
function isRecovered(r, more = []) {
  if (!BAD.includes(r.Status)) return false;
  return [...S.runs, ...more].some(x => x.JobId === r.JobId && x.StartUtc > r.StartUtc && ['Succeeded', 'Warning'].includes(x.Status));
}
const runBadge = (r, more) => isRecovered(r, more) ? badge('Recovered', `${r.Status} · recovered`) : badge(r.Status);
const runCls = (r, more) => isRecovered(r, more) ? 'rec' : BAD.includes(r.Status) ? 'bad' : r.Status === 'Warning' ? 'warn' : 'ok';
const lastRun = id => S.runs.filter(r => r.JobId === id).sort((a, b) => a.StartUtc < b.StartUtc ? 1 : -1)[0];
// Developer (ADMIN-UX-1 phase 4) reads like a Reader; it saves package versions (canAuthor) and never approves or runs jobs
const ROLE_RANK = { Reader: 0, Developer: 0, Operator: 1, SuperAdmin: 2 };
const can = role => (ROLE_RANK[S.me?.role] ?? -1) >= ROLE_RANK[role];
const canAuthor = () => ['Developer', 'SuperAdmin'].includes(S.me?.role);

// ---------------------------------------------------------------- version + "a new release is out"
// framework PUB-8: the badge names the MINOR ("v 1.2"); the full version and the commit are in its tooltip
const minorOf = v => { const m = /^(\d+)\.(\d+)/.exec(v || ''); return m ? `${m[1]}.${m[2]}` : (v || ''); };
// a release = its version AND its deploy time: a portal redeploy is announced even at the same version
const relKey = r => `${r.version}|${r.releasedUtc || ''}`;
function showRelease(r) {
  $('#ver').textContent = 'v ' + minorOf(r.version);
  // an image update (a four-part version) shows as its release + "a Microsoft base image update", never the four-part number
  $('#ver').title = `ScheduleIT ${relBase(r.version)}${/^\d+\.\d+\.\d+\.\d+$/.test(r.version || '') ? ' with a Microsoft base image update' : ''}${r.commit ? ' (' + r.commit + ')' : ''}${r.releasedUtc ? ', released ' + fmtT(r.releasedUtc) : ''}\n\nWhat's new:\n- ${(r.notes || []).join('\n- ')}`;
}
// framework UPDATE-NOTICE-1 (owner 2026-12-02: "it would be great to show if it is fx security img patching or new feature
// update"): an image-only patch - a 4-part version of the same release (1.2.15 -> 1.2.15.1), or the same version
// redeployed - is a security update with no feature changes; anything else is a feature update to its version
const relBase = v => (/^(\d+\.\d+\.\d+)/.exec(v || '') || [])[1] || (v || '');
const isImagePatch = (from, to) => to === from || (/^\d+\.\d+\.\d+\.\d+$/.test(to || '') && relBase(to) === relBase(from));
function checkRelease(r) {
  if (!r) return;
  if (!S.release) { S.release = r; showRelease(r); return; }   // the version this page was loaded with
  if (relKey(r) === relKey(S.release) || S.dismissed === relKey(r)) return;
  const b = $('#newver'), patch = isImagePatch(S.release.version, r.version);
  const when = r.releasedUtc ? `, released ${esc(fmtT(r.releasedUtc))}` : '';
  // a patch carries no feature notes (the notes are the release's own); a feature update lists them
  // the image update is never named by its four-part number (owner 2026-12-08, SEC-LANGUAGE-1): the version stays a key
  b.innerHTML = patch
    ? `<div class="nv-icon" aria-hidden="true">🛡</div><div><b>Security update: Microsoft base image patch (no feature changes)</b>${when}
      <div class="nv-sub">Reload to use the patched version.</div></div><span class="grow"></span><button id="nv-reload">Reload now</button><button class="x" id="nv-later">Later</button>`
    : `<div class="nv-icon" aria-hidden="true">🚀</div><div><b>Feature update to ${esc(r.version)}</b> (from ${esc(S.release.version)})${when}
      <ul>${(r.notes || []).slice(0, 6).map(n => `<li>${esc(n)}</li>`).join('')}</ul></div><span class="grow"></span><button class="ghost" id="nv-wn">What's new</button><button id="nv-reload">Reload now</button><button class="x" id="nv-later">Later</button>`;
  b.classList.toggle('patch', patch);
  b.classList.remove('hidden');
  $('#nv-reload').onclick = () => location.reload();
  $('#nv-later').onclick = () => { S.dismissed = relKey(r); b.classList.add('hidden'); };
}
// the Help area (help.js, a module): open a tab, or leave it for the module to open once it has loaded
function openHelp(tab) { if (window.sitHelp) window.sitHelp.open(tab); else window.sitHelpPending = tab || 'guide'; }
const openWhatsNew = () => { show('help'); openHelp('whatsnew'); };
// the version pill opens What's new (WHATS-NEW-1); its tooltip keeps the version, commit and release time
document.addEventListener('click', e => { if (e.target.id === 'ver' || e.target.id === 'nv-wn') openWhatsNew(); });

// ---------------------------------------------------------------- load
async function refresh() {
  try {
    const [st, hosts] = await Promise.all([api('/api/state'), api('/api/hosts').catch(() => [])]);
    S.list = st.list; S.runs = st.runs; S.agents = st.agents; S.hosts = hosts; S.commands = st.commands || [];   // commands: NO-SILENT-ACTION-1 (pending / refused)
    await followTick();
    checkRelease(st.release);
    render();
  } catch (e) { toast(esc(e.message), 'bad', 10000); }
}
function render() {
  if (S.view === 'today') renderToday(); if (S.view === 'jobs') renderJobs(); if (S.view === 'agents') { renderAgents(); renderMaintenance(); renderServerPanel(); } if (S.view === 'settings') renderScheduleRules();
  // the open job panel follows the refresh only while nothing in it is being edited, and only on its read-only tabs
  // (ADMIN-UX-1, review: the 10 s refresh wiped what an admin typed and jumped to the top; Runs reloaded 90 days)
  if (S.drawerJob && !S.drawerDirty && ['overview', 'tasks'].includes(S.drawerTab)) renderDrawer();
  statusBar();   // the status bar's counts follow every refresh
  pendBadges();   // PENDING-1: the menu counts follow every refresh too
  if (S.agents.length) {
    const silent = S.agents.filter(a => (Date.now() - new Date(a.HeartbeatUtc)) / 1000 >= 90 && !isOnDemand(a.RowKey));   // an on-demand test server is not silent
    $('#today-updated').textContent = `${S.agents.length} server${S.agents.length > 1 ? 's' : ''}: ${silent.length ? 'SILENT: ' + silent.map(a => `${a.RowKey} (${Math.round((Date.now() - new Date(a.HeartbeatUtc)) / 60000)} min)`).join(', ') : 'all online'} · updated ${new Date().toLocaleTimeString('da-DK', { hour: '2-digit', minute: '2-digit' })}`;
  }
}

// ---------------------------------------------------------------- TODAY
function renderToday() {
  const now = cphNow(), today = wallDay(now), off = +now - Date.now();   // Copenhagen wall clock, whatever the browser's zone; its offset once per render
  const q = $('#today-search').value.toLowerCase(), hideOk = $('#today-hideok').checked;
  const dayKey = d => `${d.getUTCFullYear()}${String(d.getUTCMonth() + 1).padStart(2, '0')}${String(d.getUTCDate()).padStart(2, '0')}`;
  const todays = S.runs.filter(r => r.PartitionKey === dayKey(today));
  const rows = [];
  for (const j of S.list.jobs) {
    if (q && !(`${j.id} ${j.name} ${j.group}`.toLowerCase().includes(q))) continue;
    const jr = todays.filter(r => r.JobId === j.id).sort((a, b) => a.StartUtc < b.StartUtc ? -1 : 1);
    if (j.schedule.type === 'interval') {
      const last = jr[jr.length - 1], bad = jr.filter(r => BAD.includes(r.Status)).length;
      rows.push({ g: j.group, t: fmtSched(j.schedule), sort: '00:00', j, st: !j.enabled ? 'inactive' : last ? last.Status : 'Planned', run: last, info: `${jr.length} run(s) today${bad ? `, <b style="color:var(--danger)">${bad} failed</b>` : ''}${last ? ', last ' + fmtHM(cph(last.StartUtc)) : ''}` });
      continue;
    }
    const planned = j.enabled ? timesOn(j.schedule, today, calOf(j)) : [];
    if (j.enabled && calOf(j) && !planned.length) for (const p of timesOn(j.schedule, today))   // skipped for a holiday / a day off in its calendar
      rows.push({ g: j.group, t: fmtHM(p), sort: fmtHM(p), j, st: 'Holiday', run: null, info: `skipped: ${esc(holidayName(today, calOf(j)) || 'holiday')}` });
    const since = j.enabledSinceUtc ? cph(j.enabledSinceUtc) : null;
    for (const p of planned) {
      const r = jr.find(r => { const s = cph(r.StartUtc); return s >= new Date(p - 120000) && s <= new Date(+p + 1800000) && r.Trigger === 'schedule'; });
      let st = 'Planned', info = '';
      const mw = maintenanceAt(j, p, S.list.rules, off);
      if (r) { st = r.Status; info = r.Status === 'Running' ? `running ${dur((Date.now() - new Date(r.StartUtc)) / 1000 | 0)} · ${esc(r.CurrentTask || '')}` : esc(r.Message || ''); }
      else if (mw) { st = 'Maintenance'; info = maintenanceInfo(mw); }
      else if (since && p < since) { st = 'none'; info = 'ran in VisualCron (before the move to ScheduleIT)'; }
      else if (p < new Date(now - 5 * 60000)) { const hg = hostGapAt(j, p); st = hg ? hg.st : 'Missed'; info = hg ? hg.info : 'no run recorded'; }
      rows.push({ g: j.group, t: fmtHM(p), sort: fmtHM(p), j, st, run: r, info });
    }
    // ONE row per job for its manual runs (the latest; earlier ones counted). A manual run after a slot ScheduleIT did not
    // run (VisualCron's / missed) is that slot's catch-up: it fills that row instead of adding one.
    const man = jr.filter(r => r.Trigger !== 'schedule');
    if (man.length) {
      const r = man[man.length - 1], rt = fmtHM(cph(r.StartUtc));
      const info = `${esc(r.Trigger)} by ${esc(r.TriggeredBy)} at ${rt}${man.length > 1 ? ` (${man.length} manual runs today)` : ''}`;
      // ... and a rerun after a FAILED slot is that slot's second attempt (owner 2026-11-20: "why does some job exist twice")
      // ... and a catch-up after a maintenance window is that window's skipped slot (phase 5)
      const slot = rows.filter(x => x.j === j && (x.st === 'none' || x.st === 'Missed' || BAD.includes(x.st) || (x.st === 'Maintenance' && r.Trigger === 'catchup')) && x.sort <= rt).pop();
      if (slot) {
        const was = slot.st === 'none' ? 'VisualCron ran it' : slot.st === 'Missed' ? 'missed' : slot.st === 'Maintenance' ? 'skipped by a maintenance window' : `${slot.st.toLowerCase()} at ${slot.t}${slot.run?.Message ? ' (' + esc(slot.run.Message) + ')' : ''}`;
        slot.info = `${was}; rerun ${info}`; slot.st = r.Status; slot.run = r;
      }
      else rows.push({ g: j.group, t: rt, sort: rt, j, st: r.Status, run: r, info });
    }
  }
  // needs attention (ADMIN-UX-1): failed / missed today and not recovered by a later good run
  const attn = rows.filter(r => (BAD.includes(r.st) && !(r.run && isRecovered(r.run))) || r.st === 'Missed' || r.st === 'Silent');
  const nowHM = fmtHM(now), inHour = fmtHM(new Date(+now + 3600000));
  const isNext = r => r.st === 'Planned' && r.sort >= nowHM && (inHour < nowHM || r.sort <= inHour);
  const TF = { attn: r => attn.includes(r), Running: r => r.st === 'Running', next: isNext, done: r => ['Succeeded', 'Warning'].includes(r.st), inactive: r => r.st === 'inactive' };
  const tiles = [['attn', 'Needs attention', attn.length, attn.length ? 'bad' : 'ok'], ['Running', 'Running', rows.filter(TF.Running).length, 'run'], ['next', 'Next hour', rows.filter(isNext).length, ''], ['done', 'Done', rows.filter(TF.done).length, 'ok'], ['inactive', 'Inactive jobs', S.list.jobs.filter(j => !j.enabled).length + ' / ' + S.list.jobs.length, '']];
  $('#today-tiles').innerHTML = tiles.map(([k, l, n, c]) => `<button type="button" class="tile ${c}" data-tf="${k}" ${k === 'inactive' ? 'title="Open the inactive jobs in Jobs"' : `aria-pressed="${S.todayFilter === k}" title="${S.todayFilter === k ? 'Show everything again' : 'Show only these'}"`}><div class="n">${n}</div><div class="l">${l}</div></button>`).join('');
  $('#today-attn').innerHTML = attn.length ? `<div class="card attn"><h4>Needs attention</h4>${attn.map(r => `<div class="attn-row" data-job="${esc(r.j.id)}">${badge(r.st)} <span class="mono">${esc(r.t)}</span> <b>${esc(r.j.name)}</b> <span class="muted det">${esc(new DOMParser().parseFromString(String(r.info), 'text/html').body.textContent.slice(0, 140))}</span><span class="grow"></span>${r.run ? `<button type="button" data-attn="log" data-pk="${r.run.PartitionKey}" data-rk="${esc(r.run.RowKey)}">☰ Log</button>` : ''}${can('Operator') ? '<button type="button" data-attn="run">▶ Run again</button>' : ''}</div>`).join('')}</div>` : '';
  const groups = [...new Set(rows.map(r => r.g))].sort();
  $('#today-groups').innerHTML = groups.map(g => {
    let gr = rows.filter(r => r.g === g).sort((a, b) => a.sort.localeCompare(b.sort));
    if (hideOk) gr = gr.filter(r => r.st !== 'Succeeded');
    if (S.todayFilter && TF[S.todayFilter]) gr = gr.filter(TF[S.todayFilter]);
    if (!gr.length) return '';
    const sum = ['Running', 'Failed', 'Missed', 'Succeeded'].map(k => { const n = gr.filter(r => r.st === k).length; return n ? badge(k, `${n} ${k.toLowerCase()}`) : ''; }).join('');
    const col = S.collapsed.has('t:' + g), gIds = [...new Set(gr.map(r => r.j.id))], allSel = gIds.length && gIds.every(id => S.sel.has(id));
    return `<div class="group ${col ? 'collapsed' : ''}" data-g="t:${esc(g)}"><div class="ghead"><span class="caret">${col ? '▸' : '▾'}</span><input type="checkbox" class="gsel" data-group="${esc(g)}" ${allSel ? 'checked' : ''} title="Select every job in ${esc(g)}"><h3>${esc(g)}</h3><span class="sum">${sum}</span></div><div class="gbody">
      <table class="grid"><colgroup><col style="width:38px"><col style="width:110px"><col><col style="width:130px"><col style="width:90px"><col style="width:34%"></colgroup>
      <thead><tr><th class="c"></th><th>Time</th><th>Job</th><th>Status</th><th>Duration</th><th>Details</th></tr></thead><tbody>
      ${gr.map(r => `<tr data-job="${esc(r.j.id)}" class="${S.sel.has(r.j.id) ? 'sel' : ''}" ${r.run ? `data-pk="${r.run.PartitionKey}" data-rk="${esc(r.run.RowKey)}"` : ''} title="${r.run ? 'Click to open the log' : 'Click to open the job'}"><td class="c"><input type="checkbox" class="jsel" ${S.sel.has(r.j.id) ? 'checked' : ''}></td><td class="time">${esc(r.t)}</td><td title="Job id: ${esc(r.j.id)}"><div class="jn">${esc(r.j.name)}</div><div class="jid">${esc(whereTxt(r.j))}</div></td><td>${stateCell(r)}</td><td class="time">${dur(r.run?.DurationSec)}</td><td class="det" title="${esc(String(r.info).replace(/<[^>]+>/g, ''))}">${r.info}</td></tr>`).join('') || '<tr><td colspan="6" class="muted">Nothing to show</td></tr>'}
      </tbody></table></div></div>`;
  }).join('');
}

// a slot still to come shows the job's LAST result with the next time beside it (owner 2026-12-01: "people think a
// gray planned means it is off/disabled ... it should show last state"); grey is kept for inactive jobs only
function stateCell(r) {
  if (r.st !== 'Planned') return badge(r.st, { none: 'VisualCron', inactive: 'Inactive', Paused: 'Server paused', Silent: 'Server silent' }[r.st] || r.st);
  const lr = lastRun(r.j.id);
  return lr ? `${badge(lr.Status)}<div class="jid">last ${esc(fmtT(lr.StartUtc))} · next ${esc(r.t)}</div>` : badge('Planned', 'Next ' + r.t);
}
const whereTxt = j => j.runner === 'cloud' ? '☁ Azure' : `🖥 ${j.host || ''}${j.runAs && j.runAs !== 'SYSTEM' ? ' · ' + j.runAs : ''}`;
// a slot with no run on a server that is PAUSED (on purpose, since its pause) or SILENT (no heartbeat for 5 min, the slot
// after its last report) is that server's state, not a missed run (ADMIN-UX-1 phase 2). wall = a Copenhagen wall Date.
function hostGapAt(j, wall) {
  if (j.runner !== 'local' || !j.host) return null;
  const n = String(j.host).toLowerCase(), h = (S.hosts || []).find(x => x.RowKey === n), a = (S.agents || []).find(x => x.RowKey === n);
  if (h?.State === 'Paused' || a?.Paused === true) {
    const since = h?.State === 'Paused' && h.ChangedUtc ? cph(h.ChangedUtc) : null;
    if (!since || wall >= since) return { st: 'Paused', info: `server ${esc(n)} is paused${since ? ' since ' + esc(fmtDT(since)) : ''} - nothing runs there until it is resumed under Servers` };
  }
  if (a?.HeartbeatUtc && Date.now() - new Date(a.HeartbeatUtc) > 5 * 60000) {
    const hb = cph(a.HeartbeatUtc);
    if (wall >= new Date(+hb - 5 * 60000)) return { st: 'Silent', info: `server ${esc(n)} has not reported since ${esc(fmtDT(hb))} - its runs show here once it reports again` };
  }
  return null;
}
$('#today-tiles').addEventListener('click', e => {
  const t = e.target.closest('[data-tf]'); if (!t) return;
  if (t.dataset.tf === 'inactive') { for (const id of ['#jobs-search', '#jobs-where', '#jobs-group', '#jobs-host', '#jobs-runas', '#jobs-type']) $(id).value = ''; $('#jobs-status').value = 'inactive'; show('jobs'); return; }
  S.todayFilter = S.todayFilter === t.dataset.tf ? null : t.dataset.tf; renderToday(); updateActionbar();
});
$('#today-attn').addEventListener('click', e => {
  const b = e.target.closest('button[data-attn]'); if (!b) return; const id = b.closest('[data-job]').dataset.job;
  if (b.dataset.attn === 'log') openRun(b.dataset.pk, b.dataset.rk, id); else doAct('run', [id]);
});

// ---------------------------------------------------------------- JOBS
function jobState(j) { const r = lastRun(j.id); if (r?.Status === 'Running') return 'Running'; return r ? r.Status : 'none'; }
// ADMIN-UX-1: one sortable, filterable list (BRAND-2.7) - filters by where it runs, server, account, type, group, status;
// click a column to sort; group by group on or off; CSV of what is shown; no internal id up front (it is in the tooltip)
const JCOLS = [['name', 'Job'], ['group', 'Group'], ['sched', 'Schedule'], ['next', 'Next run'], ['last', 'Last run'], ['where', 'Runs on'], ['on', 'Active']];
function jobRow(j) {
  const r = lastRun(j.id), nx = j.enabled ? nextRuns(j.schedule, 1, cphNow(), calOf(j))[0] : null;
  return { j, r, nx, name: j.name.toLowerCase(), group: j.group, sched: fmtSched(j.schedule), next: nx ? +nx : Infinity, last: r ? r.StartUtc : '', where: whereTxt(j), on: j.enabled ? 0 : 1 };
}
function jobsFiltered() {
  const q = $('#jobs-search').value.toLowerCase(), f = $('#jobs-status').value, w = $('#jobs-where').value, h = $('#jobs-host').value, ra = $('#jobs-runas').value, ty = $('#jobs-type').value, gr = $('#jobs-group').value;
  return S.list.jobs.filter(j => (!q || `${j.id} ${j.name} ${j.group} ${(j.tasks || []).map(t => t.path || t.package).join(' ')}`.toLowerCase().includes(q))
    && (!f || (f === 'active' && j.enabled) || (f === 'inactive' && !j.enabled) || (f === 'failed' && BAD.includes(jobState(j))) || (f === 'running' && jobState(j) === 'Running'))
    && (!w || (w === 'cloud') === (j.runner === 'cloud'))
    && (!h || j.host === h) && (!ra || j.runAs === ra) && (!gr || j.group === gr)
    && (!ty || (ty === 'package') === (j.tasks || []).some(t => t.type === 'package')));
}
function fillJobFilters() {
  // never rebuilt while one of them is open or focused (the 10 s refresh would close it)
  const opt = (sel, vals, all) => { const el = $(sel), cur = el.value; if (document.activeElement === el) return; el.innerHTML = `<option value="">${all}</option>` + vals.map(v => `<option ${v === cur ? 'selected' : ''}>${esc(v)}</option>`).join(''); };
  opt('#jobs-group', [...new Set(S.list.jobs.map(j => j.group))].sort(), 'Any group');
  opt('#jobs-host', [...new Set(S.list.jobs.filter(j => j.runner !== 'cloud').map(j => j.host))].sort(), 'Any server');
  opt('#jobs-runas', [...new Set(S.list.jobs.map(j => j.runAs).filter(Boolean))].sort(), 'Any account');
}
function renderJobs() {
  fillJobFilters();
  const s = S.jobSort || { k: 'name', d: 1 }, rows = jobsFiltered().map(jobRow);
  rows.sort((a, b) => (a[s.k] < b[s.k] ? -1 : a[s.k] > b[s.k] ? 1 : a.name.localeCompare(b.name)) * s.d);
  const byGroup = $('#jobs-bygroup').checked;
  const head = `<thead><tr><th class="c"></th>${JCOLS.filter(([k]) => !(byGroup && k === 'group')).map(([k, l]) => `<th><button type="button" class="sorth" data-sort="${k}" aria-sort="${s.k === k ? (s.d > 0 ? 'ascending' : 'descending') : 'none'}">${l}${s.k === k ? (s.d > 0 ? ' ▲' : ' ▼') : ''}</button></th>`).join('')}<th style="width:40px"></th></tr></thead>`;
  const tr = x => { const j = x.j, r = x.r;
    return `<tr data-job="${esc(j.id)}" class="${S.sel.has(j.id) ? 'sel' : ''}" title="Job id: ${esc(j.id)}"><td class="c"><input type="checkbox" class="jsel" aria-label="Tick ${esc(j.name)}" ${S.sel.has(j.id) ? 'checked' : ''}></td>
      <td><div class="jn">${esc(j.name)}</div>${(j.tasks || []).length > 1 ? `<div class="jid">${j.tasks.length} tasks</div>` : ''}</td>
      ${byGroup ? '' : `<td>${esc(j.group)}</td>`}<td>${esc(x.sched)}</td><td class="mono">${x.nx ? fmtDT(x.nx) : '<span class="muted">-</span>'}</td>
      <td>${r ? `${badge(isRecovered(r) ? 'Recovered' : r.Status)} <span class="mono muted">${fmtT(r.StartUtc)} · ${dur(r.DurationSec)}</span>` : '<span class="muted">no run yet</span>'}</td>
      <td>${esc(x.where)}</td>
      <td><span class="sw ${j.enabled ? 'on' : ''} ${can('Operator') ? '' : 'ro'}" role="switch" aria-checked="${j.enabled}" title="${j.enabled ? 'Active - click to deactivate' : 'Inactive - click to activate'}"></span></td>
      <td><button type="button" class="kebab ghost" title="Actions" aria-label="Actions for ${esc(j.name)}">⋯</button></td></tr>`; };
  if (!byGroup) {
    $('#jobs-groups').innerHTML = rows.length ? `<div class="group" data-g="j:*"><div class="gbody"><table class="grid sticky">${head}<tbody>${rows.map(tr).join('')}</tbody></table></div></div>` : '<div class="card muted">No jobs match. <button type="button" class="ghost" id="jobs-clear">Clear filters</button></div>';
  } else {
    const groups = [...new Set(rows.map(x => x.group))].sort();
    $('#jobs-groups').innerHTML = groups.map(g => {
      const gr = rows.filter(x => x.group === g), gj = gr.map(x => x.j);
      const allSel = gj.every(j => S.sel.has(j.id)), col = S.collapsed.has('j:' + g);
      const act = gj.filter(j => j.enabled).length, bad = gj.filter(j => BAD.includes(jobState(j))).length, run = gj.filter(j => jobState(j) === 'Running').length;
      return `<div class="group ${col ? 'collapsed' : ''}" data-g="j:${esc(g)}"><div class="ghead"><span class="caret">${col ? '▸' : '▾'}</span><input type="checkbox" class="gsel" data-group="${esc(g)}" aria-label="Tick the shown jobs in ${esc(g)}" ${allSel ? 'checked' : ''}><h3>${esc(g)}</h3>
        <span class="sum">${badge('none', `${gj.length} jobs`)}${badge('Succeeded', `${act} active`)}${run ? badge('Running', `${run} running`) : ''}${bad ? badge('Failed', `${bad} failed`) : ''}</span></div><div class="gbody">
        <table class="grid sticky">${head}<tbody>${gr.map(tr).join('')}</tbody></table></div></div>`;
    }).join('') || '<div class="card muted">No jobs match. <button type="button" class="ghost" id="jobs-clear">Clear filters</button></div>';
  }
  updateActionbar();
}
function jobsCsv() {
  // a cell that starts like a formula is prefixed with ' so a spreadsheet shows it as text (review 1.2.15)
  const q = v => { let s = String(v ?? ''); if (/^[=+\-@\t\r]/.test(s)) s = "'" + s; return `"${s.replace(/"/g, '""')}"`; };
  const lines = [['Name', 'Group', 'Schedule', 'Next run', 'Last status', 'Last run', 'Runs on', 'Active', 'Id'].map(q).join(',')];
  for (const x of jobsFiltered().map(jobRow)) lines.push([x.j.name, x.j.group, x.sched, x.nx ? fmtDT(x.nx) : '', x.r?.Status || '', x.r ? fmtT(x.r.StartUtc) : '', x.where, x.j.enabled ? 'yes' : 'no', x.j.id].map(q).join(','));
  return lines.join('\r\n');
}function updateActionbar() {
  // ADMIN-UX-1 point 5: the bar exists only while jobs are ticked (and only for people who can act); it names ticked
  // jobs the current filter hides, so nothing is acted on unseen
  const n = S.sel.size, show = n > 0 && ['today', 'jobs'].includes(S.view) && can('Operator') && !S.drawerJob;   // never under an open job panel
  const shown = new Set($$(`#view-${S.view} tr[data-job]`).map(tr => tr.dataset.job)), hidden = [...S.sel].filter(id => !shown.has(id)).length;
  $('#sel-count').textContent = `${n} job${n > 1 ? 's' : ''} ticked${hidden ? ` (${hidden} hidden by the filter)` : ''}`;
  $('#actionbar').classList.toggle('hidden', !show); document.body.classList.toggle('has-sel', show);
  const cl = $('#actionbar [data-act="clone"]'); if (cl) { cl.disabled = n !== 1; cl.title = n === 1 ? '' : 'Clone works on one job at a time'; }
}
function selected() { return [...S.sel].filter(id => S.list.jobs.some(j => j.id === id)); }
const jobById = id => S.list.jobs.find(j => j.id === id);

// NO-SILENT-ACTION-1 point 1 (1.2.19): the same rule as the server's RunGuard (web/src/RunGuard.cs), at the click - a run
// on a paused server, a start of a running job or a stop of a job that is not running is never queued to be refused
function runBlock(act, id) {
  // M2 (product review of 858ff23): the SAME rule as the server's RunGuard - sitCore.runRefusal (portal-core.js, tested),
  // with the server's freshness limit (RunGuard.FreshMinutes, sent in /api/me)
  const j = jobById(id); if (!j) return null;
  const host = j.runner === 'cloud' ? '' : String(j.host || '').toLowerCase(), hs = (S.hosts || []).find(h => h.RowKey === host)?.State || '';
  const row = S.runs.filter(r => r.JobId === id && r.Status === 'Running').sort((a, b) => String(b.HeartbeatUtc || '').localeCompare(String(a.HeartbeatUtc || '')))[0] || null;
  return sitCore.runRefusal(act, j, hs, row, Date.now(), S.me?.runFreshMinutes);
}
async function doAct(act, ids) {
  if (!ids.length) return;
  if (['run', 'runopts', 'stop'].includes(act)) {
    const why = ids.map(id => runBlock(act, id)).filter(Boolean);
    if (why.length === ids.length) { toast(why.map(esc).join('<br>'), 'bad', 12000); return; }
    if (why.length) { toast(`Not sent for ${why.length} job${why.length > 1 ? 's' : ''}:<br>${why.map(esc).join('<br>')}`, 'info', 12000); ids = ids.filter(id => !runBlock(act, id)); }
  }
  const one = ids.length === 1 ? jobById(ids[0]) : null;
  try {
    switch (act) {
      case 'run': if (await confirmDlg('Run now', `Start <b>${ids.length === 1 ? esc(one.name) : ids.length + ' jobs'}</b> now? Jobs already running are skipped.`)) await command('run', ids); break;
      case 'runopts': {
        const ps = one?.policy?.params || [], dry = await dryRunInfo(one);   // dry run: phase 4
        if (!ps.length && !dry.ok) { toast('This job declares no parameters - add them under Rules → Run with options.', 'info', 8000); break; }
        const ok = await dialog(`Run with options - ${one.name}`, `<div class="form">${ps.map(p => `<label>${esc(p.name)}</label>${p.values?.length
          ? `<select data-p="${esc(p.name)}">${p.values.map(v => `<option>${esc(v)}</option>`).join('')}</select>`
          : `<input data-p="${esc(p.name)}" placeholder="${esc(p.pattern || '')}">`}`).join('')}</div>${dry.ok ? '<label class="tog"><input type="checkbox" id="ro-dry"> Dry run: read everything, change nothing - the changes it would make are listed under "Planned changes"</label>' : ''}<p class="muted">Only the values above are accepted; the server checks them again before it starts.</p>`, '▶ Run');
        if (ok) await command($('#ro-dry')?.checked ? 'dryrun' : 'run', ids, { parameters: Object.fromEntries($$('#dlg-body [data-p]').map(x => [x.dataset.p, x.value])) });
        break;
      }
      case 'stop': if (await confirmDlg('Stop', `Stop <b>${ids.length === 1 ? esc(one.name) : ids.length + ' jobs'}</b>? The whole process tree is killed; the run is recorded as Stopped.`)) await command('stop', ids); break;
      case 'enable': await edit('enable', ids); break;
      case 'disable': { const r = await promptDlg('Deactivate', `Deactivate ${ids.length} job(s)? Their schedule stops; run-now still works.`, 'Reason (optional)'); if (r !== null) await edit('disable', ids, {}, r); break; }
      case 'schedule': scheduleDlg(ids); break;
      case 'group': await groupDlg(ids); break;
      case 'clone': cloneDlg(ids[0]); break;
      case 'rehash': if (await confirmDlg('Re-approve scripts', `Record the CURRENT SHA-256 of the scripts of ${ids.length} job(s)? Do this only after checking that a script change is intended - ScheduleIT refuses a changed script until it is re-approved.`)) await edit('rehash', ids); break;
      case 'remove': { const r = await promptDlg('Delete', `<div class="errbox">Delete ${ids.length} job(s) from ScheduleIT? Their history stays.</div>`, 'Reason (required)'); if (r) await edit('remove', ids, {}, r); else if (r === '') toast('A reason is required to delete.', 'bad'); break; }
      case 'log': { const r = lastRun(ids[0]); if (r) openViewer(r.PartitionKey, r.RowKey, true); else toast('No run yet.', 'info'); break; }
      case 'history': $('#hist-job').value = ids[0]; show('history'); loadHistory(); break;
      case 'open': openDrawer(ids[0]); break;
    }
  } catch (e) { toast(esc(e.message), 'bad', 10000); }
}

// context menu (VisualCron right-click parity)
function ctxMenu(ev, id) {
  ev.preventDefault();
  if (!S.sel.has(id)) { S.sel.clear(); S.sel.add(id); render(); updateActionbar(); }
  const ids = selected(), j = jobById(id), many = ids.length > 1, op = can('Operator'), adm = can('SuperAdmin');
  const items = [
    ['open', '✎ Open / edit job', !many], ['log', '☰ Show last log', !many], ['history', '🕘 Log history', !many], null,
    ['run', `▶ Run ${many ? ids.length + ' jobs' : 'job'} now`, op], ['runopts', '▶ Run with options…', op && !many && ((j.policy?.params || []).length > 0 || ((j.tasks || []).length > 0 && (j.tasks || []).every(t => t.type === 'package')))], ['stop', `■ Stop ${many ? ids.length + ' jobs' : 'job'}`, op], null,
    ['enable', `✓ Activate${many ? ' selected' : ''}`, op], ['disable', `⏸ Deactivate${many ? ' selected' : ''}`, op], ['schedule', '🕑 Change schedule…', op], ['group', '⧉ Move to group…', op], ['clone', '⎘ Clone job…', op && !many], null,
    ['rehash', '⟳ Re-approve scripts', adm], ['remove', `🗑 Delete${many ? ' selected' : ' job'}`, adm]];
  const m = $('#ctxmenu');
  m.innerHTML = `<div class="muted" style="padding:4px 14px 6px;font-size:12px">${esc(many ? ids.length + ' jobs selected' : j.name)}</div>` + items.map(i => i ? `<a data-act="${i[0]}" class="${i[2] ? '' : 'dis'}">${i[1]}</a>` : '<hr>').join('');
  m.classList.remove('hidden');
  const x = Math.min(ev.clientX, innerWidth - 250), y = Math.min(ev.clientY, innerHeight - m.offsetHeight - 8);
  m.style.left = x + 'px'; m.style.top = y + 'px';
  m.onclick = e => { const a = e.target.closest('a[data-act]'); if (!a) return; m.classList.add('hidden'); doAct(a.dataset.act, ids); };
}
document.addEventListener('click', e => { if (!e.target.closest('#ctxmenu')) $('#ctxmenu').classList.add('hidden'); });

// ---------------------------------------------------------------- dialogs
// onOk (optional): async () => null when done, or an error text. The dialog then STAYS OPEN with the error shown and
// everything typed kept (ADMIN-UX-1). Without onOk, OK closes at once (confirmations).
// While the server checks, Cancel is disabled: the change is already sent and cannot be called back. Each dialog has
// its own token, so a check that ends late can never close or relabel a dialog opened after it (review 1.2.15, M1).
let dlgSeq = 0;
function dialog(title, html, okText = 'OK', onOk = null) {
  return new Promise(res => {
    const me = ++dlgSeq, ok = $('#dlg-ok'), cancel = $('#dlg-cancel'), err = $('#dlg-err');
    $('#dlg-title').textContent = title; $('#dlg-body').innerHTML = html; ok.textContent = okText; ok.disabled = cancel.disabled = false; $('#dialog').classList.remove('hidden');
    err.textContent = ''; err.classList.add('hidden');
    const done = v => { if (me !== dlgSeq) return res(v); $('#dialog').classList.add('hidden'); ok.onclick = cancel.onclick = null; ok.disabled = cancel.disabled = false; res(v); };
    ok.onclick = async () => {
      if (!onOk) return done(true);
      ok.disabled = cancel.disabled = true; ok.textContent = 'Checking…'; err.classList.add('hidden');
      let e = null; try { e = await onOk(); } catch (x) { e = x.message; }
      if (me !== dlgSeq) return;   // another dialog is open now
      ok.disabled = cancel.disabled = false; ok.textContent = okText;
      if (e) { err.textContent = e; err.classList.remove('hidden'); err.scrollIntoView({ block: 'nearest' }); } else done(true);
    };
    cancel.onclick = () => done(false);
  });
}
const confirmDlg = (t, h) => dialog(t, `<p>${h}</p>`);
async function promptDlg(t, h, ph) { const ok = await dialog(t, `<p>${h}</p><input id="dlg-in" style="width:100%" placeholder="${esc(ph)}">`); return ok ? $('#dlg-in').value.trim() : null; }


function schedForm(s, job) {
  s = s || { type: 'daily', at: '08:00' };
  const days = Array.from({ length: 31 }, (_, i) => `<label><input type="checkbox" name="md" value="${i + 1}" ${(s.days || []).map(Number).includes(i + 1) ? 'checked' : ''}>${i + 1}</label>`).join('');
  const wds = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'].map(d => `<label style="width:44px"><input type="checkbox" name="wd" value="${d}" ${(s.days || []).includes(d) ? 'checked' : ''}>${d}</label>`).join('');
  return `<div class="form" id="sf">
    <label>Frequency</label><select id="sf-type" data-ss>${[['daily', 'Daily at a time'], ['interval', 'Every N minutes'], ['weekly', 'Weekly on days'], ['monthDays', 'Days of the month'], ['firstWorkday', 'First workday of the month'], ['lastWorkday', 'Last workday of the month'], ['manual', 'Manual only']].map(([v, l]) => `<option value="${v}" ${s.type === v ? 'selected' : ''}>${l}</option>`).join('')}</select>
    <label class="sf-at">Time</label><input class="sf-at" id="sf-at" type="time" value="${esc(s.at || '08:00')}">
    <label class="sf-int">Every (minutes)</label><input class="sf-int" id="sf-every" type="number" min="1" max="1440" value="${esc(s.everyMinutes || 10)}">
    <label class="sf-int">Only between</label><div class="sf-int" style="display:flex;gap:6px"><input id="sf-from" type="time" value="${esc(s.from || '')}"><span>and</span><input id="sf-to" type="time" value="${esc(s.to || '')}"></div>
    <label class="sf-wd">Days</label><div class="days sf-wd">${wds}</div>
    <label class="sf-md">Days of month</label><div class="days sf-md">${days}</div>
  </div><div class="card" style="margin-top:12px"><h4>Next 5 runs</h4><ul class="next" id="sf-next"></ul><div id="sf-hints"></div></div>`;
}
function readSched() {
  const t = $('#sf-type').value;
  if (t === 'manual') return { type: 'manual' };
  if (t === 'interval') { const s = { type: 'interval', everyMinutes: Number($('#sf-every').value) }; if ($('#sf-from').value && $('#sf-to').value) { s.from = $('#sf-from').value; s.to = $('#sf-to').value; } return s; }
  if (t === 'weekly') return { type: 'weekly', days: $$('input[name=wd]:checked').map(x => x.value), at: $('#sf-at').value };
  if (t === 'monthDays') return { type: 'monthDays', days: $$('input[name=md]:checked').map(x => Number(x.value)), at: $('#sf-at').value };
  return { type: t, at: $('#sf-at').value };
}
function wireSched(job) {
  const upd = () => {
    const t = $('#sf-type').value;
    $$('.sf-at').forEach(e => e.classList.toggle('hidden', ['manual', 'interval'].includes(t))); $$('.sf-int').forEach(e => e.classList.toggle('hidden', t !== 'interval'));
    $$('.sf-wd').forEach(e => e.classList.toggle('hidden', t !== 'weekly')); $$('.sf-md').forEach(e => e.classList.toggle('hidden', t !== 'monthDays'));
    const s = readSched(); $('#sf-next').innerHTML = nextRuns(s, 5, cphNow(), calOf(job)).map(d => `<li>${fmtDT(d)}</li>`).join('') || '<li class="muted">never (manual)</li>';
    $('#sf-hints').innerHTML = job ? ruleHints(job, s).map(h => `<div class="warnbox">⚠ ${esc(h)}</div>`).join('') : '';
  };
  $('#sf').addEventListener('input', upd); $('#sf').addEventListener('change', upd); upd();
}


const TASKTYPES = [['package', 'Approved package (Packages page)'], ['pwsh', 'PowerShell 7.x script (.ps1)'], ['powershell', 'Windows PowerShell 5.1 script (.ps1)'], ['python', 'Python script (.py)'], ['azcli', 'Azure CLI - one az command per line (.azcli)'], ['cmd', 'Batch file (.cmd / .bat)'], ['exe', 'Program (.exe)']];
const typeLabel = t => (TASKTYPES.find(x => x[0] === t) || [t, t])[1];
function typeSelect(id, cur = 'pwsh') { return `<select id="${id}" data-ss>${TASKTYPES.map(([v, l]) => `<option value="${v}" ${v === cur ? 'selected' : ''}>${l}</option>`).join('')}</select>`; }
const SCRIPT_PH = { pwsh: 'C:\\ScheduleIT\\Jobs\\job.ps1', powershell: 'C:\\ScheduleIT\\Jobs\\legacy.ps1', python: 'C:\\ScheduleIT\\Jobs\\job.py', azcli: 'C:\\ScheduleIT\\Jobs\\job.azcli', cmd: 'C:\\ScheduleIT\\Jobs\\job.cmd', exe: 'C:\\ScheduleIT\\Jobs\\tool.exe', package: '' };
const RUNAS_HELP = 'SYSTEM: work on the server itself, and Azure or Microsoft 365 through the server\'s own managed identity (no password). A gMSA (DOMAIN\\name$): anything that needs a domain account - Active Directory, or file shares on other servers.';
// a form shows only the fields of the chosen type (ADMIN-UX-1 point 4): .f-pkg for packages, .f-script / .f-args for scripts
function showTypeFields(root, type) {
  const pkg = type === 'package';
  $$('.f-pkg', root).forEach(e => e.classList.toggle('hidden', !pkg)); $$('.f-script,.f-args', root).forEach(e => e.classList.toggle('hidden', pkg));
  const sc = $('.f-script input', root) || $('input.f-script', root); if (sc) sc.placeholder = SCRIPT_PH[type] || '';
}
document.addEventListener('change', e => {
  if (!['ad-type', 'ta-type'].includes(e.target.id)) return;
  showTypeFields(e.target.closest('.form'), e.target.value);
  if (e.target.value === 'powershell') toast('Windows PowerShell 5.1: the 03:00 PowershellModuleManagement task ends powershell.exe processes - keep 5.1 jobs out of 02:45-05:00.', 'info', 9000);
});
// the id is made from the name (ADMIN-UX-1 point 2: "why define a job id that is internal"); unique by a suffix
const slug = s => String(s || '').toLowerCase().replace(/æ/g, 'ae').replace(/ø/g, 'oe').replace(/å/g, 'aa').normalize('NFKD').replace(/[\u0300-\u036f]/g, '').replace(/[^a-z0-9]+/g, '-').replace(/^-+|-+$/g, '').slice(0, 56).replace(/-+$/, '');
function freeId(name) { let b = slug(name); if (b.length < 2) b = 'job-' + (b || 'new'); let id = b, n = 2; while (S.list.jobs.some(j => j.id === id)) id = `${b}-${n++}`; return id; }
// group: a list of the groups that exist, plus "New group…"
const groupPick = (id, cur = '') => { const gs = [...new Set(S.list.jobs.map(j => j.group))].sort(); return `<select id="${id}" data-ss="new" data-ss-ph="Search groups, or type a new one">${cur ? '' : '<option value="">Choose a group…</option>'}${gs.map(g => `<option ${g === cur ? 'selected' : ''}>${esc(g)}</option>`).join('')}</select>`; };   // a new group: type its name (the searchable list takes it)
const groupVal = id => ($('#' + id).value || '').trim();
// approved job packages and their versions (the newest approved runs unless a version is chosen)
async function approvedPackages() {
  if (!S.packages) { try { S.packages = (await api('/api/packages?nowake=1')).versions || []; } catch { S.packages = []; } }
  const ok = S.packages.filter(v => v.Decision === 'Approved' && !v.Withdrawn && (v.Kind || 'job') === 'job'), by = {};
  for (const v of ok) (by[v.PackageId] ||= []).push(v.Version);
  for (const k in by) by[k].sort((a, b) => cmpVer(b, a));
  return by;
}
const pkgOptions = by => Object.keys(by).length ? Object.keys(by).sort().map(id => `<option value="${esc(id)}">${esc(id)}</option>`).join('') : '<option value="" disabled selected>No approved packages yet - see Packages</option>';
const verOptions = (by, id, cur = '') => `<option value="">Newest approved${by[id]?.length ? ' (' + esc(by[id][0]) + ')' : ''}</option>` + (by[id] || []).map(v => `<option ${v === cur ? 'selected' : ''}>${esc(v)}</option>`).join('');
function validateSched(s) {
  if (s.type === 'weekly' && !(s.days || []).length) return 'Pick at least one weekday, or the job never runs.';
  if (s.type === 'monthDays' && !(s.days || []).length) return 'Pick at least one day of the month, or the job never runs.';
  if (s.type === 'interval' && !(s.everyMinutes >= 1 && s.everyMinutes <= 1440)) return 'Every N minutes must be between 1 and 1440.';
  if (s.type === 'interval' && (!!$('#sf-from')?.value) !== (!!$('#sf-to')?.value)) return 'Give both "only between" times, or neither.';
  if (!['manual', 'interval'].includes(s.type) && !s.at) return 'Give the time of day.';
  return null;
}
async function scheduleDlg(ids) {
  const j = jobById(ids[0]), one = ids.length === 1;
  const p = dialog(`Schedule - ${one ? j.name : ids.length + ' jobs'}`, (one ? '' : `<p class="muted">The schedule below replaces the schedule of all ${ids.length} ticked jobs.</p>`) + schedForm(one ? j.schedule : { type: 'daily', at: '08:00' }, j) + `<input id="dlg-in" style="width:100%;margin-top:10px" placeholder="Reason (optional)">`, 'Save schedule',
    () => { const s = readSched(); return validateSched(s) || editErr('set-schedule', ids, { schedule: s }, $('#dlg-in').value); });
  wireSched(j); await p;
}
async function cloneDlg(id) {
  const j = jobById(id);
  // an Azure job's copy would share its container and never be deployed (review 1.2.15, M2): not offered until the
  // shared Azure runner (ADMIN-UX-1 phase 3) gives every Azure job its place without a container of its own
  // (a job on the shared Azure runner, ADMIN-UX-1 phase 3, has no container of its own: its copy runs on the same runner)
  if (j.runner === 'cloud' && !(j.cloud?.profile && !j.containerJob)) { toast('Cloning an Azure job is not available yet.', 'info', 8000); return; }
  const p = dialog('Clone job', `<div class="form"><label>New name</label><input id="cl-name" value="${esc(j.name)} (copy)"><label>Id</label><div class="muted">made from the name: <span class="mono" id="cl-id"></span></div></div><p class="muted">The copy starts inactive.</p>`, 'Clone',
    () => { const nm = $('#cl-name').value.trim(); if (!nm) return 'Give the copy a name.'; return editErr('clone', [id], { newId: freeId(nm), newName: nm }); });
  const upd = () => { $('#cl-id').textContent = freeId($('#cl-name').value); }; $('#cl-name').oninput = upd; upd();
  await p;
}
async function groupDlg(ids) {
  return dialog('Move to group', `<p>Move ${ids.length} job(s) to:</p><div class="form">${groupPick('dlg-g')}</div>`, 'Move', async () => {
    const g = groupVal('dlg-g'); if (!g) return 'Choose a group, or name a new one.';
    const errs = []; for (const id of ids) { const e = await editErr('set-props', [id], { group: g }); if (e) errs.push(`${jobName(id)}: ${e}`); }
    return errs.length ? errs.join(' · ') : null;
  });
}
// preset (ADMIN-UX-1 phase 4, "Create job from this package"): { package, version, name, params } - the form opens with
// type package, that package and version chosen; the package's run parameters are copied into the job's policy.params
async function addDlg(preset = null) {
  S.packages = null;   // read the approved versions fresh each time the form opens
  const by = await approvedPackages(), hosts = activeHosts();
  const draft = { id: '', group: '' }, cx = await cloudAddData();
  const p = dialog('New job', `<div class="form" id="ad-form">
    <label>Where it runs</label><div class="seg"><label class="tog"><input type="radio" name="ad-where" value="server" checked> On a server</label><label class="tog"><input type="radio" name="ad-where" value="cloud"> In Azure (container)</label></div>${cloudAddRows(cx)}
    <label>Server</label><div><select id="ad-host" data-ss>${hosts.map(h => `<option>${esc(h)}</option>`).join('')}</select><div class="hint" id="ad-roots"></div></div>
    <label>What runs</label>${typeSelect('ad-type', preset || Object.keys(by).length ? 'package' : 'pwsh')}
    <label class="f-pkg">Package</label><select class="f-pkg" id="ad-pkg" data-ss>${pkgOptions(by)}</select>
    <label class="f-pkg">Version</label><select class="f-pkg" id="ad-ver" data-ss></select>
    <label class="f-script">Script file</label><input class="f-script" id="ad-script">
    <label class="f-args">Arguments</label><input class="f-args" id="ad-args" placeholder="optional, e.g. -Mode Full">
    <label>Run as</label><div><select id="ad-runas" data-ss>${runAsOptions(hosts[0]).html}</select><div class="hint">${esc(RUNAS_HELP)} <span id="ad-runas-note">${esc(runAsOptions(hosts[0]).note)}</span></div></div>
    <label>Name</label><div><input id="ad-name" placeholder="e.g. Backup of the file server"><div class="hint">Id: <span class="mono" id="ad-id">-</span> (made from the name)</div></div>
    <label>Group</label><div>${groupPick('ad-group')}</div>
    <label>Timeout (min)</label><input id="ad-tm" type="number" min="1" max="1440" value="120">
    <label>Description</label><input id="ad-desc" placeholder="optional"></div><h4>Schedule</h4>` + schedForm({ type: 'daily', at: '08:00' }, null) +
    `<p class="muted">A script must already be on the chosen server, under one of its allowed folders; the server records its SHA-256. The job starts inactive - you activate it when you are ready.</p>`, 'Create job', async () => {
      if (cloudChosen()) return cloudAddSubmit(cx, draft);   // ADMIN-UX-1 phase 3: In Azure, on the shared runner
      const name = $('#ad-name').value.trim(), group = groupVal('ad-group'), type = $('#ad-type').value, s = readSched(), tm = Number($('#ad-tm').value);
      if (!name) return 'Give the job a name.';
      if (!group) return 'Choose a group, or name a new one.';
      if (type === 'package' && !$('#ad-pkg').value) return 'Choose an approved package.';
      if (type !== 'package' && !$('#ad-script').value.trim()) return 'Give the full path of the script on the server.';
      if (!(tm >= 1 && tm <= 1440)) return 'The timeout must be 1 to 1440 minutes.';
      const bad = validateSched(s); if (bad) return bad;
      const id = freeId(name);
      const fields = { host: $('#ad-host').value, type, name, group, runAs: $('#ad-runas').value, timeoutMinutes: tm, description: $('#ad-desc').value, schedule: s };
      if (type === 'package') { fields.package = $('#ad-pkg').value; fields.version = $('#ad-ver').value; } else { fields.script = $('#ad-script').value.trim(); fields.arguments = $('#ad-args').value; }
      const e = await editErr('add', [id], fields); if (e) return e;
      draft.created = id;
      if (preset) await presetParams(id, preset, fields.package);
      return null;
    });
  const fm = $('#ad-form');
  const syncPkg = () => { $('#ad-ver').innerHTML = verOptions(by, $('#ad-pkg').value); };
  const syncRoots = () => { const h = (S.hosts || []).find(x => x.RowKey === $('#ad-host').value), rs = capsOf($('#ad-host').value)?.allowedRoots?.join('; ') || h?.AllowedRoots; $('#ad-roots').textContent = rs ? 'Allowed script folders: ' + rs : ''; };
  // the Run as list follows the chosen server: SYSTEM + the accounts THAT server verified (ADMIN-UX-1 phase 2)
  const syncRunAs = () => { const o = runAsOptions($('#ad-host').value, $('#ad-runas').value); $('#ad-runas').innerHTML = o.html; $('#ad-runas-note').textContent = o.note; };
  $('#ad-pkg').onchange = syncPkg; $('#ad-host').onchange = () => { syncRoots(); syncRunAs(); }; syncPkg(); syncRoots();
  if (preset) presetFill(preset, syncPkg);
  $('#ad-name').oninput = () => { $('#ad-id').textContent = $('#ad-name').value.trim() ? freeId($('#ad-name').value) : '-'; };
  $('#ad-group').addEventListener('change', () => { draft.group = groupVal('ad-group'); $('#sf').dispatchEvent(new Event('change')); });
  showTypeFields(fm, $('#ad-type').value);
  wireSched(draft);
  wireCloudAdd(fm, cx);
  if (await p && draft.created) openDrawer(draft.created, 'new');
}
// ---------------------------------------------------------------- New job "In Azure" (ADMIN-UX-1 phase 3)
// A job in Azure runs on the SHARED runner of its rights profile: no server, no run-as account, no script - an approved
// package whose manifest allows a container and asks for that profile. The profiles, their rights in plain language and
// the cost rate (when the install configured one) come from /api/rights-profiles; prices are never in this code.
async function rightsProfiles() {
  if (!S.rightsProfiles) { try { S.rightsProfiles = await api('/api/rights-profiles'); } catch { S.rightsProfiles = { profiles: [], rate: null }; } }
  return S.rightsProfiles;
}
const pkgRunsOn = v => { try { const a = JSON.parse(v.RunsOn || '[]'); return Array.isArray(a) ? a.map(String) : []; } catch { return []; } };
async function cloudAddData() {
  const rp = await rightsProfiles(), byPkg = {};
  // approved job packages whose manifest allows a container (newest first), each version with the profile it asks for
  for (const v of (S.packages || []).filter(v => v.Decision === 'Approved' && !v.Withdrawn && (v.Kind || 'job') === 'job' && pkgRunsOn(v).includes('container')))
    (byPkg[v.PackageId] ||= []).push({ version: v.Version, profile: v.Profile || 'none', limit: +v.LimitMinutes || 0 });
  for (const k in byPkg) byPkg[k].sort((a, b) => cmpVer(b.version, a.version));
  return { profiles: rp.profiles || [], rate: rp.rate || null, byPkg };
}
const profileOf = (cx, name) => (cx.profiles || []).find(p => p.name === name) || null;
const profileRightsHtml = p => p ? `${esc(p.plain)}${(p.rights || []).length ? `<ul class="hint">${p.rights.map(r => `<li>${esc(r)}</li>`).join('')}</ul>` : ''}` : '';
function cloudAddRows(cx) {
  const pk = Object.keys(cx.byPkg).sort();
  return `
    <label class="f-cloud hidden">Package</label><select class="f-cloud hidden" id="ad-cpkg">${pk.length ? pk.map(id => `<option value="${esc(id)}">${esc(id)}</option>`).join('') : '<option value="" disabled selected>No approved package runs in a container yet - see Packages</option>'}</select>
    <label class="f-cloud hidden">Version</label><select class="f-cloud hidden" id="ad-cver"></select>
    <label class="f-cloud hidden">Rights profile</label><div class="f-cloud hidden"><select id="ad-prof" data-ss>${(cx.profiles || []).map(p => `<option value="${esc(p.name)}" ${p.deployed ? '' : 'disabled'}>${esc(p.name)}${p.deployed ? '' : ' (not set up yet)'}</option>`).join('')}</select><div class="hint" id="ad-prof-rights"></div><div class="hint" id="ad-prof-warn"></div></div>
    <label class="f-cloud hidden">Estimated cost</label><div class="f-cloud hidden hint" id="ad-cost"></div>`;
}
const cloudChosen = () => $('input[name=ad-where][value=cloud]')?.checked === true;
// the chosen version (or the newest approved), the profile it asks for
function cloudPick(cx) {
  const vs = cx.byPkg[$('#ad-cpkg')?.value] || [], ver = $('#ad-cver')?.value || '';
  return { versions: vs, ver, v: ver ? vs.find(x => x.version === ver) : vs[0] };
}
// an Azure job's monthly cost at most: runs in the next 30 days x its timeout x the profile's size x the configured rate
// (the same rule as Get-SitCloudCostEstimate); no rate configured -> runs and minutes only
function cloudCost(s, cal, tm, prof, rate) {
  let runs = 0; const today = cphNow();
  if (s && s.type !== 'manual') for (let i = 0; i < 30; i++) runs += timesOn(s, wallDay(today, i), cal).length;
  const minutes = runs * tm;
  const cost = rate && prof && (rate.perVcpuSecond > 0 || rate.perGibSecond > 0) ? Math.round(minutes * 60 * ((prof.cpu || 0) * (rate.perVcpuSecond || 0) + (prof.memoryGiB || 0) * (rate.perGibSecond || 0)) * 100) / 100 : null;
  return { runs, minutes, cost, currency: rate?.currency || null };
}
function cloudCostText(c) {
  const base = `${c.runs} run${c.runs === 1 ? '' : 's'} a month, at most ${c.minutes} minutes in all`;
  return c.cost == null ? `${base}. No price is configured for this installation, so no amount is shown.` : `At most ${esc(fmtNum(c.cost, 2))} ${esc(c.currency)} a month (${base}; every run counted at its full timeout).`;
}
function wireCloudAdd(fm, cx) {
  // the server-only rows: Server, What runs (+ its package / script / arguments rows), Run as, and the server note
  const srv = [];
  for (const id of ['ad-host', 'ad-type', 'ad-pkg', 'ad-ver', 'ad-script', 'ad-args', 'ad-runas']) {
    let el = $('#' + id, fm); if (!el) continue; if (el.parentElement !== fm) el = el.parentElement;
    srv.push(el); if (el.previousElementSibling?.tagName === 'LABEL') srv.push(el.previousElementSibling);
  }
  const note = [...$$('p.muted', $('#dlg-body'))].pop(); if (note) srv.push(note);
  const syncVer = () => { const vs = cx.byPkg[$('#ad-cpkg').value] || []; $('#ad-cver').innerHTML = `<option value="">Newest approved${vs.length ? ' (' + esc(vs[0].version) + ')' : ''}</option>` + vs.map(x => `<option>${esc(x.version)}</option>`).join(''); };
  const upd = () => {
    const on = cloudChosen();
    srv.forEach(e => e.classList.toggle('f-off', on));
    $$('.f-cloud', fm).forEach(e => e.classList.toggle('hidden', !on));
    if (!on) return;
    const pick = cloudPick(cx), want = pick.v?.profile;
    if (want && profileOf(cx, want) && $('#ad-prof').dataset.auto !== $('#ad-cpkg').value + '|' + pick.ver) { $('#ad-prof').value = want; $('#ad-prof').dataset.auto = $('#ad-cpkg').value + '|' + pick.ver; }
    const prof = profileOf(cx, $('#ad-prof').value);
    $('#ad-prof-rights').innerHTML = prof ? 'Runs with: ' + profileRightsHtml(prof) : '';
    $('#ad-prof-warn').textContent = want && prof && want !== prof.name ? `This package asks for the rights profile "${want}".` : (prof && !prof.deployed ? 'This rights profile is not set up in Azure yet.' : '');
    const tm = Number($('#ad-tm').value) || 0;
    $('#ad-cost').innerHTML = cloudCostText(cloudCost(readSched(), null, tm, prof, cx.rate));
  };
  $('#ad-cpkg').onchange = () => { syncVer(); upd(); };
  fm.addEventListener('change', upd); fm.addEventListener('input', upd); $('#sf')?.addEventListener('change', upd); $('#sf')?.addEventListener('input', upd);
  syncVer(); upd();
}
async function cloudAddSubmit(cx, draft) {
  const name = $('#ad-name').value.trim(), group = groupVal('ad-group'), s = readSched(), tm = Number($('#ad-tm').value), prof = $('#ad-prof').value;
  if (!name) return 'Give the job a name.';
  if (!group) return 'Choose a group, or name a new one.';
  const pick = cloudPick(cx);
  if (!$('#ad-cpkg').value || !pick.v) return 'Choose an approved package that runs in a container.';
  if (!profileOf(cx, prof)?.deployed) return 'Choose a rights profile that is set up in Azure.';
  if (pick.v.profile !== prof) return `${$('#ad-cpkg').value} ${pick.v.version} asks for the rights profile "${pick.v.profile}" - choose that one, or another version.`;
  if (!(tm >= 1 && tm <= 240)) return 'An Azure job\'s timeout is 1 to 240 minutes.';
  if (pick.v.limit && tm > pick.v.limit) return `${$('#ad-cpkg').value} ${pick.v.version} allows at most ${pick.v.limit} minutes.`;
  const bad = validateSched(s); if (bad) return bad;
  const id = freeId(name);
  const e = await editErr('cloud-add', [id], { name, group, package: $('#ad-cpkg').value, version: pick.ver, profile: prof, timeoutMinutes: tm, description: $('#ad-desc').value, schedule: s });
  if (e) return e;
  draft.created = id; return null;
}
// the package approval screen: what an approved container package will be able to do (its rights profile, plain language)
async function runsWithHtml(v) {
  let m = {}; try { m = JSON.parse(v.Manifest || '{}') || {}; } catch { }
  if (!(Array.isArray(m.runsOn) && m.runsOn.includes('container'))) return '';
  const name = m.profile || 'none', p = (await rightsProfiles()).profiles?.find(x => x.name === name);
  return `<div class="card"><p><b>In Azure this package will run with:</b> ${p ? profileRightsHtml(p) : `the rights profile "${esc(name)}", which this installation does not know - it cannot run in Azure here.`}</p></div>`;
}
// ---------------------------------------------------------------- drawer
function openDrawer(id, banner = '') { S.drawerJob = id; S.drawerTab = 'overview'; S.drawerDirty = false; S.drawerBanner = banner; $('#drawer').classList.remove('hidden'); renderDrawer(); updateActionbar(); }
async function renderDrawer() {
  const j = jobById(S.drawerJob); if (!j) { $('#drawer').classList.add('hidden'); S.drawerJob = null; return; }
  $('#dr-group').textContent = j.group; $('#dr-title').textContent = j.name; $('#dr-id').textContent = j.id;
  $$('#dr-tabs a').forEach(a => a.classList.toggle('active', a.dataset.tab === S.drawerTab));
  const r = lastRun(j.id), b = $('#dr-body'), op = can('Operator'), adm = can('SuperAdmin');
  if (S.drawerTab === 'overview') {
    const banner = S.drawerBanner === 'new' && !j.enabled ? `<div class="okbox"><b>The job is created.</b> It is inactive: check the details below, then <button class="primary" data-a="enable">✓ Activate</button></div>` : '';
    b.innerHTML = `${banner}<div class="bar">${op ? `<button class="primary" data-a="run">▶ Run now</button>${(j.policy?.params || []).length || ((j.tasks || []).length && (j.tasks || []).every(t => t.type === 'package')) ? '<button data-a="runopts">▶ Run with options…</button>' : ''}<button data-a="stop">■ Stop</button><button data-a="${j.enabled ? 'disable' : 'enable'}">${j.enabled ? '⏸ Deactivate' : '✓ Activate'}</button><button data-a="clone">⎘ Clone</button>` : ''}${r ? '<button data-a="log">☰ Last log</button>' : ''}</div>
    <div class="kv"><div>Status</div><div>${j.enabled ? badge('Succeeded', 'Active') : badge('inactive', 'Inactive')} ${r ? '· last run ' + badge(r.Status) + ' ' + fmtT(r.StartUtc) + ' (' + dur(r.DurationSec) + ')' : ''}</div>
    ${(() => {   // NO-SILENT-ACTION-1 point 2 (1.2.20 lane l4): this job's run / stop commands still waiting or refused, live
      const open = commandRuns(j.id, '', S.commands || []).filter(c => CMD_WAIT.includes(c.Status) || Date.now() - Date.parse(c.QueuedUtc) < 86400000).sort((a, b) => String(b.QueuedUtc).localeCompare(String(a.QueuedUtc))).slice(0, 3);
      return open.length ? `<div>Commands</div><div>${open.map(c => { const o = sitCore.cmdOutcome(c, hostStateOf(c.PartitionKey));
        return `${sitCore.cmdOpen(o.state) ? badge('Running', o.state === 'accepted' ? 'Starting' : 'Waiting') : badge('Refused', o.state === 'lost' ? 'Will not start' : 'Refused')} ${esc(c.Action)} ${esc(fmtT(c.QueuedUtc))}: ${esc(o.state === 'waiting' ? 'waiting for ' + c.PartitionKey : o.why)}`; }).join('<br>')}</div>` : '';
    })()}
    <div>Schedule</div><div>${esc(fmtSched(j.schedule))}</div>
    <div>Next 5 runs</div><div>${j.enabled ? nextRuns(j.schedule, 5, cphNow(), calOf(j)).map(fmtDT).join('<br>') || '-' : '<span class="muted">inactive</span>'}</div>
    <div>Runs on</div><div>${j.runner === 'cloud' ? (j.cloud?.profile && !j.containerJob ? `☁ In Azure, on the shared runner with rights profile ${esc(j.cloud.profile)}` : '☁ In Azure, in its own container') : '🖥 ' + esc(j.host) + ' as ' + esc(j.runAs)}</div>
    <div>Timeout</div><div>${esc(j.timeoutMinutes)} min</div><div>Description</div><div>${esc(j.description || '')}${j.note ? `<div class="muted">${esc(j.note)}</div>` : ''}</div>
    ${j.enabledSinceUtc ? `<div>Active since</div><div>${fmtT(j.enabledSinceUtc)}</div>` : ''}<div>Id</div><div class="mono muted">${esc(j.id)}</div></div>
    ${op ? `<div class="card"><h4>Properties</h4><div class="form"><label>Name</label><input id="pp-name" value="${esc(j.name)}"><label>Group</label><div>${groupPick('pp-group', j.group)}</div><label>Description</label><input id="pp-desc" value="${esc(j.description || '')}"><label>Timeout (min)</label><input id="pp-tm" type="number" min="1" max="1440" value="${esc(j.timeoutMinutes)}"></div><div class="bar" style="margin-top:10px"><span class="grow"></span><button class="primary" data-a="props">Save properties</button></div></div>` : ''}
    ${adm && j.runner === 'local' ? '<div class="bar"><button data-a="move">⇄ Move to another server or account…</button><span class="muted">The scripts must be on the new server; it checks and records them.</span></div>' : ''}`;
  } else if (S.drawerTab === 'schedule') {
    b.innerHTML = schedForm(j.schedule, j) + (op ? `<div class="bar" style="margin-top:12px"><input id="sf-reason" class="search" placeholder="Reason (optional)"><span class="grow"></span><button class="primary" data-a="sched">Save schedule</button></div>` : '');
    wireSched(j);
  } else if (S.drawerTab === 'tasks') {
    const local = j.runner === 'local', by = adm && local ? await approvedPackages() : {};
    if (S.drawerJob !== j.id || S.drawerTab !== 'tasks') return;   // the person moved on while the packages loaded
    const scriptTypes = TASKTYPES.filter(([v]) => v !== 'package');
    b.innerHTML = (j.tasks || []).map((t, i) => {
      const pk = t.type === 'package', n = esc(t.name);
      const what = pk ? `<div>Package</div><div><b>${esc(t.package)}</b> ${t.version ? 'version ' + esc(t.version) : '<span class="muted">newest approved version</span>'} · <a href="#packages" data-pkg="${esc(t.package)}">open in Packages</a></div>`
        : `<div>Script</div><div class="mono">${esc(t.path)}</div><div>SHA-256</div><div class="mono muted">${esc((t.sha256 || '').slice(0, 16))}…</div>${(t.dependencies || []).length ? `<div>Also pinned</div><div class="mono muted">${t.dependencies.map(d => esc(d.path.split(/[\\/]/).pop()) + ' ' + esc((d.sha256 || '').slice(0, 8)) + '…').join('<br>')}</div>` : ''}`;
      const edit = !local || !op ? `${pk ? '' : `<div class="kv"><div>Arguments</div><div class="mono">${esc(t.arguments || '')}</div></div>`}` :
        `<details class="tedit"${S.drawerOpenTask === t.name ? ' open' : ''}><summary>Edit this task</summary><div class="form" data-task="${n}">
          ${!pk && adm ? `<label>Type</label><select data-f="type">${scriptTypes.map(([v, l]) => `<option value="${v}" ${v === t.type ? 'selected' : ''}>${l}</option>`).join('')}</select>
          <label>Script file</label><input data-f="script" value="${esc(t.path)}"><div></div><div class="hint">A new path is checked on the server and its SHA-256 recorded (SuperAdmin).</div>` : ''}
          ${pk ? '' : `<label>Arguments</label><input data-f="arguments" value="${esc(t.arguments || '')}">`}
          <label>On error</label><label class="tog"><input type="checkbox" data-f="continueOnError" ${t.continueOnError ? 'checked' : ''}> continue with the next task</label></div>
          <div class="bar" style="margin-top:8px"><span class="grow"></span><button class="primary" data-a="taskset" data-t="${n}">Save task</button></div></details>`;
      return `<div class="card"><h4>${adm && local ? taskButtons(t.name, i, (j.tasks || []).length, !capsOf(j.host)) : ''}${i + 1}. ${n} <span class="muted" style="font-weight:400">${esc(typeLabel(t.type))}${t.continueOnError ? ' · continues on error' : ''}</span></h4><div class="kv">${what}</div>${edit}</div>`;
    }).join('')
      + (!local ? `<div class="card"><h4>☁ Runs in Azure, not on a server</h4>
        <div class="kv">
          <div>Script</div><div class="mono">${esc(j.cloud?.script || '-')} <span class="muted">(from the released job code; its SHA-256 is checked at every run)</span></div>
          <div>Runs as</div><div>its own managed identity <span class="muted">(no password, no secret)</span></div>
          <div>May do</div><div>${esc(j.cloud?.rights || '-')}</div>
          <div>Alerts</div><div>A failed run is mailed to the job's alert recipients.</div></div>
        <p class="muted" style="margin:8px 0 0">Run now, Stop, activate, schedule, name, group and timeout work from this page. A change to the script itself, or to what its identity may do, is delivered by a ScheduleIT release.</p></div>` : '')
      + (adm && local ? `<div class="card"><h4>Add task</h4><div class="form" id="ta-form"><label>Name</label><input id="ta-name" placeholder="e.g. step2"><label>What runs</label>${typeSelect('ta-type', 'pwsh')}
          <label class="f-pkg">Package</label><select class="f-pkg" id="ta-pkg" data-ss>${pkgOptions(by)}</select><label class="f-pkg">Version</label><select class="f-pkg" id="ta-ver" data-ss>${verOptions(by, Object.keys(by).sort()[0] || '')}</select>
          <label class="f-script">Script file</label><input class="f-script" id="ta-script"><label class="f-args">Arguments</label><input class="f-args" id="ta-args">
          <label>On error</label><label class="tog"><input type="checkbox" id="ta-coe"> continue with the next task</label></div><div class="bar" style="margin-top:10px"><span class="grow"></span><button class="primary" data-a="taskadd">Add task</button></div></div>` : '');
    if (adm && local) { showTypeFields($('#ta-form'), 'pwsh'); $('#ta-pkg').onchange = () => { $('#ta-ver').innerHTML = verOptions(by, $('#ta-pkg').value); }; }  } else if (S.drawerTab === 'policy') {
    const P = j.policy || {}, op = can('Operator'), adm = can('SuperAdmin'), dis = op ? '' : 'disabled';
    // a chain may start a job on a server or one on the shared Azure runner (cloud.profile, no own container: the
    // agent enqueues it there); a job in its own Azure container cannot be chained (review 1.2.16 M)
    const chainable = o => o.runner === 'local' || (o.runner === 'cloud' && !!o.cloud?.profile && !o.containerJob);
    const others = S.list.jobs.filter(o => o.id !== j.id && chainable(o)).sort((a, b) => a.name.localeCompare(b.name));
    const multi = (id, sel) => `<select id="${id}" multiple size="5" data-ss data-ss-ph="Search jobs to start" ${dis} style="width:100%">${others.map(o => `<option value="${esc(o.id)}" ${(sel || []).includes(o.id) ? 'selected' : ''}>${esc(o.group)} · ${esc(o.name)}</option>`).join('')}</select>`;
    const save = k => op ? `<div class="bar" style="margin-top:8px"><span class="grow"></span><button data-a="clr" data-k="${k}" class="ghost">Clear</button><button class="primary" data-a="pol" data-k="${k}">Save</button></div>` : '';
    const rows = (id, items, cols) => `<div class="rowlist" id="${id}">${(items.length ? items : [{}]).map(it => `<div class="row" style="grid-template-columns:${cols.map(c => c[2] || '1fr').join(' ')} 28px">${cols.map(c => `<input data-f="${c[0]}" placeholder="${esc(c[1])}" value="${esc(Array.isArray(it[c[0]]) ? it[c[0]].join(', ') : (it[c[0]] ?? ''))}" ${dis}>`).join('')}<a data-a="rowdel" title="Remove">✕</a></div>`).join('')}</div>${op ? `<a data-a="rowadd" data-list="${id}">+ add</a>` : ''}`;
    b.innerHTML = `
      <div class="card"><h4>🔁 Retry</h4><p class="muted">A failed or timed-out run is tried again before it counts as failed (and alerts). A refused or stopped run is never retried.</p>
        <div class="form"><label>Extra attempts</label><input id="rp-count" type="number" min="0" max="10" value="${esc(P.retry?.count ?? 0)}" ${dis}><label>Wait between (min)</label><input id="rp-delay" type="number" min="1" max="240" value="${esc(P.retry?.delayMinutes ?? 5)}" ${dis}></div>${save('retry')}</div>
      <div class="card"><h4>⛓ Chain - start other jobs afterwards</h4><p class="muted">Search and pick one or more jobs. On failure fires after the last retry.</p>
        <div class="form"><label>On success</label>${multi('ch-ok', P.chain?.onSuccess)}<label>On failure</label>${multi('ch-bad', P.chain?.onFailure)}<label>Always</label>${multi('ch-all', P.chain?.onFinish)}</div>${save('chain')}</div>
      <div class="card"><h4>📅 Calendar</h4><div class="form">${calNamePick(P.calendar?.name, dis)}<label>Public holidays</label><label class="tog"><input type="checkbox" id="cal-dk" ${P.calendar?.holidays === 'dk' ? 'checked' : ''} ${dis}> Skip Danish public holidays (first/last workday then also skips them)</label>
        <label>Extra days off</label><input id="cal-extra" placeholder="12-24, 12-31, 06-05" value="${esc((P.calendar?.extraDays || []).join(', '))}" ${dis}></div>${save('calendar')}</div>
      <div class="card"><h4>🎛 Run with options - parameters</h4><p class="muted">Values a person may choose at <b>Run with options</b>. PowerShell tasks get them as <span class="mono">-Name value</span>, every task also as <span class="mono">SIT_PARAM_NAME</span>. Only listed values or values matching the pattern are accepted.</p>
        ${rows('pp-list', P.params || [], [['name', 'Name', '1fr'], ['values', 'Allowed values (comma separated)', '2fr'], ['pattern', 'or a pattern, e.g. [0-9]{1,4}', '1.5fr']])}${save('params')}</div>
      <div class="card"><h4>🔔 Alerts ${infoBtn('jobAlertQuiet')}</h4><div class="form"><label>Also mail</label>${mailSelect('al-to', P.alerts?.to || [], dis)}
        <label>Quiet hours</label><div style="display:flex;gap:6px;align-items:center"><input id="al-qf" type="time" value="${esc(P.alerts?.quietFrom || '')}" ${dis}><span>to</span><input id="al-qt" type="time" value="${esc(P.alerts?.quietTo || '')}" ${dis}><span class="muted">held, sent when they end</span></div>
        <label>Digest only</label><label class="tog"><input type="checkbox" id="al-dig" ${P.alerts?.digestOnly ? 'checked' : ''} ${dis}> no mail per failure - only the 07:00 daily digest</label>
        <label>Slow-run alert</label><div style="display:flex;gap:6px;align-items:center"><input id="al-df" type="number" step="0.5" min="1.5" value="${esc(P.alerts?.durationFactor ?? 3)}" style="width:90px" ${dis}><span class="muted">× its median duration</span></div></div>${save('alerts')}</div>
      <div class="card"><h4>🔐 Secrets</h4><p class="muted">Key Vault secrets the job gets as environment variables at run time, read with the server's own identity (grant it <b>Key Vault Secrets User</b> on the secret). Values never appear in the job list or the logs.</p>
        ${rows('sc-list', P.secrets || [], [['vault', 'Key Vault name', '1fr'], ['name', 'Secret name', '1fr'], ['env', 'ENV_VARIABLE', '1fr']])}${save('secrets')}</div>`;
    b.insertAdjacentHTML('beforeend', rulesDepthCards(j));   // wait-for + finish by (phase 5)
  } else if (S.drawerTab === 'runs') {
    b.innerHTML = '<p class="muted">Loading…</p>';
    // NO-SILENT-ACTION-1 point 2 (1.2.20 lane l4): the job page also lists this job's run / stop commands that never became
    // a run - waiting, taken up, refused with the reason, or never to start - not only History
    const [runs, cmds] = await Promise.all([api(`/api/runs?job=${encodeURIComponent(j.id)}&days=90`).then(x => x.sort((a, b) => a.StartUtc < b.StartUtc ? 1 : -1)),
      api(`/api/commands/notrun?days=90&job=${encodeURIComponent(j.id)}`).catch(() => [])]);
    if (S.drawerJob !== j.id || S.drawerTab !== 'runs') return;   // the person moved on while it loaded
    const notRun = notRunRows(commandRuns(j.id, '', cmds || []), (c, stb, o) => `<td class="mono">${fmtT(c.QueuedUtc)}</td><td>${stb} <span class="muted">${esc(c.Action)}</span></td><td></td><td></td><td>${esc(c.RequestedBy || '')}</td><td class="muted">${esc(o.state === 'waiting' ? 'waiting for ' + c.PartitionKey : o.why)}</td>`);
    const mx = Math.max(1, ...runs.map(r => r.DurationSec || 0));
    b.innerHTML = `<div class="chart">${runs.slice(0, 60).reverse().map(r => `<div class="${runCls(r, runs)}" style="height:${Math.max(4, (r.DurationSec || 0) / mx * 100)}%" title="${fmtT(r.StartUtc)} ${r.Status} ${dur(r.DurationSec)}"></div>`).join('')}</div>
      <table class="grid"><thead><tr><th>Started</th><th>Status</th><th>Duration</th><th>Exit</th><th>By</th><th>CPU / MB</th></tr></thead><tbody>${notRun}${runs.map(r => `<tr data-pk="${r.PartitionKey}" data-rk="${esc(r.RowKey)}" style="cursor:pointer"><td class="mono">${fmtT(r.StartUtc)}</td><td>${runBadge(r, runs)}</td><td class="mono">${dur(r.DurationSec)}</td><td class="mono">${esc(r.ExitCode ?? '')}</td><td>${esc(r.Trigger)}${r.Trigger !== 'schedule' ? ' · ' + esc(r.TriggeredBy) : ''}</td><td class="mono muted">${esc(fmtNum(r.CpuSec, 1))} / ${esc(fmtNum(r.PeakWorkingSetMB))}</td></tr>`).join('') || '<tr><td colspan="6" class="muted">No runs in 90 days</td></tr>'}</tbody></table>`;
  }
}
$('#dr-tabs').onclick = e => { const a = e.target.closest('a[data-tab]'); if (a) { S.drawerTab = a.dataset.tab; S.drawerDirty = false; renderDrawer(); } };
$('#dr-close').onclick = () => { S.drawerJob = null; S.drawerDirty = false; S.drawerOpenTask = null; $('#drawer').classList.add('hidden'); updateActionbar(); };
// opening a task's edit form also holds the refresh, so it does not fold shut (review 1.2.15)
$('#dr-body').addEventListener('toggle', e => {
  if (!e.target.matches?.('details.tedit')) return;
  S.drawerDirty = !!$('details.tedit[open]', $('#dr-body'));
  const t = e.target.querySelector('[data-task]')?.dataset.task; if (e.target.open && t) S.drawerOpenTask = t;
}, true);
// typing in the panel holds the refresh until it is saved, the tab changes or the panel closes
$('#dr-body').addEventListener('input', () => { S.drawerDirty = true; });
$('#dr-body').addEventListener('change', () => { S.drawerDirty = true; });
// a save from the panel: on success the panel shows the new state; on failure what was typed stays
async function drawerSave(p) { const r = await p; if (r?.ok) { S.drawerDirty = false; renderDrawer(); } return r; }
$('#dr-body').addEventListener('click', async e => {
  const tr = e.target.closest('tr[data-rk]'); if (tr) return openRun(tr.dataset.pk, tr.dataset.rk, S.drawerJob);
  const pl = e.target.closest('a[data-pkg]'); if (pl) { e.preventDefault(); $('#dr-close').click(); show('packages'); return; }
  const ra = e.target.closest('a[data-a="rowadd"]');
  if (ra) { const l = $('#' + ra.dataset.list), last = l.lastElementChild, n = last.cloneNode(true); $$('input', n).forEach(i => i.value = ''); l.append(n); return; }
  const rd = e.target.closest('a[data-a="rowdel"]');
  if (rd) { const row = rd.closest('.row'); if (row.parentElement.children.length > 1) row.remove(); else $$('input', row).forEach(i => i.value = ''); return; }
  const a = e.target.closest('button[data-a]'); if (!a) return; const id = S.drawerJob;
  try {
    switch (a.dataset.a) {
      case 'run': case 'runopts': case 'stop': case 'enable': case 'disable': case 'clone': case 'log': return doAct(a.dataset.a, [id]);
      case 'move': return moveDlg(id);
      case 'tdel': case 'tup': case 'tdown': return taskOrderAct(a.dataset.a, id, a.dataset.t);
      case 'props': {
        const nm = $('#pp-name').value.trim(), g = groupVal('pp-group'), tm = Number($('#pp-tm').value);
        if (!nm) return toast('A job needs a name.', 'bad'); if (!g) return toast('Choose a group, or name a new one.', 'bad'); if (!(tm >= 1 && tm <= 1440)) return toast('The timeout must be 1 to 1440 minutes.', 'bad');
        return drawerSave(edit('set-props', [id], { name: nm, group: g, description: $('#pp-desc').value, timeoutMinutes: tm }));
      }
      case 'sched': { const s = readSched(), bad = validateSched(s); if (bad) return toast(esc(bad), 'bad', 8000); return drawerSave(edit('set-schedule', [id], { schedule: s }, $('#sf-reason').value)); }
      case 'taskset': {
        const fm = $(`.form[data-task="${CSS.escape(a.dataset.t)}"]`), v = k => $(`[data-f="${k}"]`, fm), t0 = (jobById(id).tasks || []).find(t => t.name === a.dataset.t) || {}, fields = { taskName: a.dataset.t };
        if (v('arguments')) fields.arguments = v('arguments').value;
        if (v('type') && v('type').value !== t0.type) fields.type = v('type').value;
        if (v('script') && v('script').value.trim() !== (t0.path || '')) fields.script = v('script').value.trim();
        // a type change alone never re-sends the path: that would re-pin a changed script without Re-approve (review 1.2.15
        // round 2); the server checks the type against the pinned script
        fields.continueOnError = v('continueOnError').checked;
        S.drawerOpenTask = a.dataset.t; const res = await drawerSave(edit('task-set', [id], fields)); if (res?.ok) S.drawerOpenTask = null; return;
      }
      case 'pol': case 'clr': {
        const k = a.dataset.k, clear = a.dataset.a === 'clr', csv = s => s.split(',').map(x => x.trim()).filter(Boolean);
        const sel = i => $$(`#${i} option:checked`).map(o => o.value);
        const read = list => $$(`#${list} .row`).map(r => Object.fromEntries($$('input', r).map(x => [x.dataset.f, x.value.trim()]))).filter(o => Object.values(o).some(Boolean));
        const v = clear ? null : ({
          retry: () => ({ count: Number($('#rp-count').value), delayMinutes: Number($('#rp-delay').value) }),
          chain: () => ({ onSuccess: sel('ch-ok'), onFailure: sel('ch-bad'), onFinish: sel('ch-all') }),
          calendar: () => ({ ...($('#cal-name')?.value ? { name: $('#cal-name').value } : {}), holidays: $('#cal-dk').checked ? 'dk' : 'none', extraDays: csv($('#cal-extra').value) }),
          params: () => read('pp-list').map(p => ({ name: p.name, ...(p.values ? { values: csv(p.values) } : {}), ...(p.pattern ? { pattern: p.pattern } : {}) })),
          // failAfter (ALERT-QUIET-1) has no field on this form yet: the job's own value is kept (correctness review 1.2.29, L1)
          alerts: () => ({ to: ssVals('al-to'), quietFrom: $('#al-qf').value, quietTo: $('#al-qt').value, digestOnly: $('#al-dig').checked, durationFactor: Number($('#al-df').value), ...(jobById(id)?.policy?.alerts?.failAfter != null ? { failAfter: jobById(id).policy.alerts.failAfter } : {}) }),
          secrets: () => read('sc-list'),
        })[k]();
        return drawerSave(edit('set-policy', [id], { policy: { [k]: v } }));   // NO-SILENT-ACTION-1: redrawn from the store after it landed
      }
      case 'taskadd': {
        const ty = $('#ta-type').value, fields = { taskName: $('#ta-name').value.trim(), type: ty, continueOnError: $('#ta-coe').checked };
        if (ty === 'package') { if (!$('#ta-pkg').value) return toast('Choose an approved package.', 'bad'); fields.package = $('#ta-pkg').value; fields.version = $('#ta-ver').value; }
        else { if (!$('#ta-script').value.trim()) return toast('Give the full path of the script on the server.', 'bad'); fields.script = $('#ta-script').value.trim(); fields.arguments = $('#ta-args').value; }
        return drawerSave(edit('task-add', [id], fields));
      }
    }
  } catch (err) { toast(esc(err.message), 'bad', 10000); }
});

// ---------------------------------------------------------------- run viewer
const V = { pk: null, rk: null, off: 0, lines: [], run: null, timer: null, stream: 'all', hits: [], hit: -1 };
function lvl(l) { return /ACTION REQ|\[ERROR\]|^\[stderr\]|\bFAILED\b|REFUSED|\[ERR /.test(l) ? 'err' : /\[WARN/.test(l) ? 'warn' : /\[OK|SUCCESS/.test(l) ? 'ok' : /\[scheduleit\]/.test(l) ? 'sit' : /\[DEBUG/.test(l) ? 'dbg' : ''; }
// follow = opened as the job's LAST log ("Last log"): when that run has finished, keep checking (every 3 s while the
// viewer is open) for a NEWER run of the same job and switch to its live tail (owner 2026-11-24: "i expected the log
// viewer to automatically update when a running job was in progress"). A run opened from history stays put.
async function openViewer(pk, rk, follow = false) {
  Object.assign(V, { pk, rk, off: 0, lines: [], run: null, hits: [], hit: -1, follow }); clearTimeout(V.timer);
  $('#v-log').innerHTML = ''; $('#v-find').value = ''; $('#viewer').classList.remove('hidden'); await pullLog();
}
const viewerOpen = () => !$('#viewer').classList.contains('hidden');
// a run clicked on Today or in the job's drawer: the job's NEWEST known run opens following, so a run started since (Run
// now, or a schedule) takes over the viewer live; an older run stays put (owner 2026-11-27: "i see the old job history
// and it never refreshes dynamically")
function openRun(pk, rk, jobId) { const last = lastRun(jobId); return openViewer(pk, rk, !last || last.RowKey === rk); }
async function pullLog() {
  try {
    const r = await api(`/api/log?pk=${V.pk}&rk=${encodeURIComponent(V.rk)}&offset=${V.off}`);
    V.run = r.run; V.off = r.offset;
    if (r.text) { const parts = r.text.split('\n'); if (V.lines.length && V.partial) { V.lines[V.lines.length - 1] += parts.shift(); } V.partial = !r.text.endsWith('\n'); if (!V.partial) parts.pop(); V.lines.push(...parts); }
    drawViewer();
    if (!viewerOpen()) return;
    if (V.run.Status === 'Running') V.timer = setTimeout(pullLog, 2000);
    else if (V.follow) V.timer = setTimeout(checkNewerRun, 3000);
  } catch (e) { toast(esc(e.message), 'bad'); }
}
async function checkNewerRun() {
  if (!viewerOpen() || !V.follow || !V.run) return;
  const was = V.rk;
  try {
    const runs = await api(`/api/runs?job=${encodeURIComponent(V.run.JobId)}&days=0`);
    const next = runs.filter(x => x.StartUtc > V.run.StartUtc).sort((a, b) => a.StartUtc < b.StartUtc ? 1 : -1)[0];
    if (next && viewerOpen() && V.rk === was) { toast('A new run started - showing it live.', 'info', 4000); return openViewer(next.PartitionKey, next.RowKey, true); }
  } catch { }
  if (viewerOpen() && V.follow && V.rk === was) V.timer = setTimeout(checkNewerRun, 3000);
}
function drawViewer() {
  const r = V.run, icon = { Succeeded: '✓', Running: '⟳', Failed: '✕', Refused: '⛔', TimedOut: '⏱', Stopped: '■', Blocked: '⧗' }[r.Status] || '?';
  $('#v-stat').className = 'vstat s-' + r.Status; $('#v-stat').textContent = icon;
  $('#v-title').textContent = `${r.JobName} - ${r.Status}${r.DryRun ? ' (dry run)' : ''}${r.Test || r.Trigger === 'test' ? ' (test run)' : ''}`;
  $('#v-sub').innerHTML = `${esc(r.JobId)} · started ${fmtT(r.StartUtc)} · ${r.Status === 'Running' ? 'running ' + dur((Date.now() - new Date(r.StartUtc)) / 1000 | 0) : 'took ' + dur(r.DurationSec)} · exit ${esc(r.ExitCode ?? '-')} · ${esc(r.Trigger)}${r.Trigger !== 'schedule' ? ' by ' + esc(r.TriggeredBy) : ''} · ${esc(r.Host)} as ${esc(r.RunAs)}${r.Message ? ` · <b>${esc(r.Message)}</b>` : ''}`;
  $('#v-stop').classList.toggle('hidden', r.Status !== 'Running'); $('#v-rerun').classList.toggle('hidden', r.Status === 'Running' || !can('Operator'));   // Azure jobs too: Run now works for them
  const box = $('#v-log');
  if (V.stream === 'tasks') {
    let tr = []; try { tr = JSON.parse(r.TaskResults || '[]'); } catch { }
    box.innerHTML = `<table class="grid" style="background:var(--surface-card)"><thead><tr><th>Task</th><th>Status</th><th>Exit</th><th>Duration</th></tr></thead><tbody>${tr.map(t => `<tr><td>${esc(t.name)}</td><td>${badge(t.status)}</td><td>${esc(t.exitCode ?? '')}</td><td>${dur(t.durationSec)}</td></tr>`).join('') || '<tr><td colspan="4">No task results yet</td></tr>'}</tbody></table>`; return;
  }
  if (V.stream === 'json') {   // the run record as stored (owner screenshot 2026-11-19: "JSON view")
    box.innerHTML = `<pre class="vjson">${esc(JSON.stringify(r, null, 2))}</pre>`; return;
  }
  if (V.stream === 'trend') { drawTrend(box, r); return; }
  if (V.stream === 'plan') { drawPlanned(box); return; }   // phase 4: a dry run's planned changes
  const q = $('#v-find').value.toLowerCase(); V.hits = [];
  const html = V.lines.map((l, i) => {
    const isErr = l.startsWith('[stderr]') || lvl(l) === 'err';
    if (V.stream === 'err' && !isErr) return ''; if (V.stream === 'out' && l.startsWith('[stderr]')) return '';
    let t = esc(l); const hit = q && l.toLowerCase().includes(q);
    if (hit) { V.hits.push(i); t = t.replace(new RegExp(q.replace(/[.*+?^${}()|[\]\\]/g, '\\$&').replace(/[&<>"']/g, c => esc(c)), 'gi'), m => `<mark>${m}</mark>`); }
    return `<div class="l lv-${lvl(l)} ${hit ? 'hit' : ''}" id="ln${i + 1}"><span class="ln">${i + 1}</span><span>${t}</span></div>`;
  }).join('');
  box.innerHTML = html || '<div class="l"><span class="ln"></span><span>(no output yet)</span></div>';
  $('#v-hits').textContent = q ? `${V.hits.length} hit(s)` : '';
  if ($('#v-follow').checked && r.Status === 'Running') box.scrollTop = box.scrollHeight;
}
// ---- trend: the last 30 finished runs of this job - duration and CPU as TWO charts (never one dual-axis chart),
// one hue for normal runs, the status colour + "failed" in the tooltip for bad ones, stats + a table under them
async function drawTrend(box, cur) {
  box.innerHTML = '<p class="muted" style="padding:12px">Loading the last 30 runs…</p>';
  let runs = [];
  try { runs = (await api(`/api/runs?job=${encodeURIComponent(cur.JobId)}&days=90`)).filter(x => x.Status !== 'Running').sort((a, b) => a.StartUtc < b.StartUtc ? -1 : 1).slice(-30); }
  catch (e) { box.innerHTML = `<p class="muted" style="padding:12px">${esc(e.message)}</p>`; return; }
  if (V.stream !== 'trend') return;
  if (!runs.length) { box.innerHTML = '<p class="muted" style="padding:12px">No finished runs in the last 90 days.</p>'; return; }
  const q = (a, p) => { const s = [...a].sort((x, y) => x - y); return s.length ? s[Math.min(s.length - 1, Math.floor(p * s.length))] : 0; };
  const d = runs.map(x => +x.DurationSec || 0), ok = runs.filter(x => ['Succeeded', 'Warning'].includes(x.Status)).length;
  const tiles = [['Median duration', dur(q(d, 0.5))], ['Slowest 10%', dur(q(d, 0.9))], ['Succeeded', `${fmtNum(ok)} of ${fmtNum(runs.length)}`], ['Median CPU', `${fmtNum(q(runs.map(x => +x.CpuSec || 0), 0.5), 1)} s`]];
  const chart = (title, val, fmt) => {
    const W = 640, H = 120, pad = 4, n = runs.length, bw = Math.max(4, Math.floor((W - pad * 2) / n) - 2), mx = Math.max(1, ...runs.map(val));
    const bars = runs.map((x, i) => {
      const v = val(x), h = Math.max(2, Math.round(v / mx * (H - 18))), X = pad + i * (bw + 2), cls = BAD.includes(x.Status) ? 'tbad' : x.RowKey === cur.RowKey ? 'tcur' : 'tok';
      const tip = `${fmtT(x.StartUtc)} · ${x.Status}${BAD.includes(x.Status) ? ' (failed)' : ''} · ${fmt(v)}${x.RowKey === cur.RowKey ? ' · this run' : ''}`;
      return `<g class="tbar" data-rk="${esc(x.RowKey)}" data-pk="${esc(x.PartitionKey)}"><rect x="${X - 1}" y="0" width="${bw + 2}" height="${H}" fill="transparent"/><path class="${cls}" d="M${X},${H} V${H - h + 4} q0,-4 4,-4 h${Math.max(0, bw - 8)} q4,0 4,4 V${H} Z"><title>${esc(tip)}</title></path></g>`;
    }).join('');
    return `<div class="tchart"><div class="tch-h">${esc(title)} <span class="muted">· max ${esc(fmt(mx))}</span></div><svg viewBox="0 0 ${W} ${H}" preserveAspectRatio="none" role="img" aria-label="${esc(title)}, last ${runs.length} runs">${bars}<line x1="0" y1="${H}" x2="${W}" y2="${H}" class="taxis"/></svg></div>`;
  };
  box.innerHTML = `<div class="trend">
    <div class="tiles">${tiles.map(([l, v]) => `<div class="tile"><div class="n">${esc(v)}</div><div class="l">${esc(l)}</div></div>`).join('')}</div>
    ${chart('Duration per run', x => +x.DurationSec || 0, v => dur(v))}
    ${chart('CPU per run', x => +x.CpuSec || 0, v => `${fmtNum(v, 1)} s`)}
    <p class="muted" style="margin:4px 0 8px">Oldest left, newest right. Red = failed; the outlined bar is the run you opened. Click a bar to open that run.</p>
    <table class="grid" style="background:var(--surface-card)"><thead><tr><th>Started</th><th>Status</th><th>Duration</th><th>CPU</th><th>MB</th></tr></thead><tbody>
    ${[...runs].reverse().map(x => `<tr data-pk="${esc(x.PartitionKey)}" data-rk="${esc(x.RowKey)}" style="cursor:pointer"><td class="mono">${fmtT(x.StartUtc)}</td><td>${runBadge(x, runs)}</td><td class="mono">${dur(x.DurationSec)}</td><td class="mono">${esc(fmtNum(x.CpuSec, 1))}</td><td class="mono">${esc(fmtNum(x.PeakWorkingSetMB ?? x.PeakMB))}</td></tr>`).join('')}</tbody></table></div>`;
}
$('#v-log').addEventListener('click', e => { if (V.stream !== 'trend') return; const t = e.target.closest('[data-rk]'); if (t && t.dataset.rk !== V.rk) openViewer(t.dataset.pk, t.dataset.rk).then(() => { V.stream = 'trend'; drawViewer(); }); });
$('#v-stream').onclick = e => { const a = e.target.closest('a[data-s]'); if (!a) return; V.stream = a.dataset.s; $$('#v-stream a').forEach(x => x.classList.toggle('active', x === a)); drawViewer(); };
$('#v-find').oninput = () => { V.hit = -1; drawViewer(); };
$('#v-next').onclick = () => { if (!V.hits.length) return; V.hit = (V.hit + 1) % V.hits.length; $('#ln' + (V.hits[V.hit] + 1))?.scrollIntoView({ block: 'center' }); };
$('#v-goto').onchange = e => { $('#ln' + e.target.value)?.scrollIntoView({ block: 'center' }); };
$('#v-close').onclick = () => { clearTimeout(V.timer); $('#viewer').classList.add('hidden'); };
$('#v-copy').onclick = async () => { await navigator.clipboard.writeText(V.lines.join('\n')); toast('Log copied.', 'ok', 2500); };
$('#v-export').onclick = () => { const a = document.createElement('a'); a.href = URL.createObjectURL(new Blob([V.lines.join('\r\n')], { type: 'text/plain' })); a.download = `${V.rk}.log`; a.click(); };
$('#v-rerun').onclick = () => doAct('run', [V.run.JobId]);
$('#v-stop').onclick = () => doAct('stop', [V.run.JobId]);

// ---------------------------------------------------------------- history, audit, agents, users
async function loadHistory() {
  const job = $('#hist-job').value, st = $('#hist-status').value, days = $('#hist-days').value;
  const runs = (await api(`/api/runs?days=${days}${job ? '&job=' + encodeURIComponent(job) : ''}${st ? '&status=' + st : ''}`)).sort((a, b) => a.StartUtc < b.StartUtc ? 1 : -1);
  // the run commands that never became a run, also older than 2 hours (NO-SILENT-ACTION-1; product review L4)
  S.histCmds = await api(`/api/commands/notrun?days=${Math.max(1, +days)}${job ? '&job=' + encodeURIComponent(job) : ''}`).catch(() => null);
  $('#hist-count').textContent = `${runs.length} run(s)`;
  const mx = Math.max(1, ...runs.map(r => r.DurationSec || 0));
  $('#hist-chart').innerHTML = runs.slice(0, 150).reverse().map(r => `<div class="${runCls(r, runs)}" style="height:${Math.max(4, (r.DurationSec || 0) / mx * 100)}%" title="${esc(r.JobName || jobName(r.JobId))} ${fmtT(r.StartUtc)} ${r.Status} ${dur(r.DurationSec)}"></div>`).join('');
  $('#hist-table').innerHTML = `<thead><tr><th>Started</th><th>Job</th><th>Group</th><th>Status</th><th>Duration</th><th>Exit</th><th>Started by</th><th>Message</th></tr></thead><tbody>${notRunRows(commandRuns(job, st), (c, stb, o) => `<td class="mono">${fmtT(c.QueuedUtc)}</td><td>${esc(jobName(c.JobId))}</td><td></td><td>${stb}</td><td></td><td></td><td>${esc(c.RequestedBy || '')}</td><td>${esc(o.state === 'waiting' ? '' : o.why)}</td>`)}${runs.map(r => `<tr data-pk="${r.PartitionKey}" data-rk="${esc(r.RowKey)}" style="cursor:pointer"><td class="mono">${fmtT(r.StartUtc)}</td><td title="Job id: ${esc(r.JobId)}">${esc(r.JobName || jobName(r.JobId))}</td><td>${esc(r.Group)}</td><td>${runBadge(r, runs)}${runKindTag(r)}</td><td class="mono">${dur(r.DurationSec)}</td><td class="mono">${esc(r.ExitCode ?? '')}</td><td>${esc(r.Trigger)}${r.Trigger !== 'schedule' ? ' · ' + esc(r.TriggeredBy) : ''}</td><td>${esc(r.Message || '')}</td></tr>`).join('')}</tbody>`;
}
// the Audit view (framework AUDIT-1.4; SuperAdmin - the API answers 403 below it): newest first, paged on the server; the
// search, window, category and outcome are the server's filter. Typing waits 400 ms before it asks (never a download per
// keystroke - review); a sort click flips the column. Export CSV and Print as evidence take the WHOLE filtered result and
// are recorded in the audit by the server.
S.auditQ = { page: 1, sort: 'TsUtc', dir: 'desc' };
const auditParams = (extra = {}) => {
  const p = new URLSearchParams({ months: $('#audit-months').value, sort: S.auditQ.sort, dir: S.auditQ.dir, page: S.auditQ.page, size: 100, ...extra });
  for (const [k, id] of [['q', '#audit-search'], ['category', '#audit-category'], ['outcome', '#audit-outcome']]) { const v = $(id).value.trim(); if (v) p.set(k, v); }
  // BRAND-2.10 inputs (1.2.21 review J3): the From / To days are the person's LOCAL days, sent as UTC instants
  const f = sitCore.localDayToUtc($('#audit-from').value, false), t = sitCore.localDayToUtc($('#audit-to').value, true);
  if (f) p.set('from', f); if (t) p.set('to', t);
  return p.toString();
};
const AUDIT_OUT = { ok: 'Succeeded', error: 'Failed', refused: 'Refused', held: 'Late' };
// BRAND-2.10 (1.2.21 review J1-J2): every audit time through ONE ISO local formatter with its zone label (sitCore.fmtTime,
// PIM's rule) - on screen and in the evidence print; the UTC instant as a tooltip
const fmtAuditT = iso => sitCore.fmtTime(iso, { seconds: true, zone: true });
const auditUtcTip = iso => iso ? `UTC ${String(iso).replace('T', ' ').replace(/\.\d+/, '').replace(/Z$/, '')}` : '';
const auditRow = r => `<tr title="${esc(r.CorrelationId ? 'Correlation id: ' + r.CorrelationId : '')}"><td class="mono" title="${esc(auditUtcTip(r.TsUtc))}">${esc(fmtAuditT(r.TsUtc))}</td><td>${esc(r.Actor)}<div class="muted">${esc(r.ActorSource || '')}</div></td><td>${badge('none', r.Action)}${r.WhatIf ? ' ' + badge('Late', 'plan') : ''}</td><td>${esc(r.Target)}</td><td>${badge(AUDIT_OUT[r.Outcome] || 'none', r.Outcome)}${r.Error ? `<div class="muted">${esc(r.Error)}</div>` : ''}</td><td>${esc(r.Details)}${r.Change ? `<div class="audit-change">${esc(r.Change)}</div>` : ''}</td><td>${esc(r.Reason || '')}</td></tr>`;
const auditHead = cols => `<thead><tr>${cols.map(([k, l]) => k ? `<th class="sorth" data-asort="${k}" style="cursor:pointer">${l}${S.auditQ.sort === k ? (S.auditQ.dir === 'desc' ? ' ▾' : ' ▴') : ''}</th>` : `<th>${l}</th>`).join('')}</tr></thead>`;
const AUDIT_COLS = [['TsUtc', 'When'], ['Actor', 'Who'], ['Action', 'Action'], ['Target', 'Target'], ['Outcome', 'Outcome'], ['', 'What changed'], ['', 'Reason']];
async function loadAudit(reload = true) {
  clearTimeout(S.auditTimer);
  if (!reload) { S.auditTimer = setTimeout(() => { S.auditQ.page = 1; loadAudit(); }, 400); return; }
  let res;
  try { res = await api(`/api/audit?${auditParams()}`); }
  catch (e) { $('#audit-table').innerHTML = `<tbody><tr><td class="muted">${esc(e.status === 403 ? 'The audit trail is for SuperAdmins.' : e.message)}</td></tr></tbody>`; $('#audit-count').textContent = ''; return; }
  const cat = $('#audit-category'), cur = cat.value;
  if (cat.options.length <= 1) cat.innerHTML = '<option value="">All categories</option>' + (res.categories || []).map(c => `<option value="${esc(c)}">${esc(c)}</option>`).join('');
  cat.value = cur;
  const pages = Math.max(1, Math.ceil(res.total / res.size));
  // BRAND-2.6 (1.2.21 review): the count and the pages through the one number formatter
  $('#audit-count').textContent = `${fmtNum(res.total)} event(s)`;
  $('#audit-page').textContent = `page ${fmtNum(res.page)} of ${fmtNum(pages)}`;
  $('#audit-prev').disabled = res.page <= 1; $('#audit-next').disabled = res.page >= pages;
  $('#audit-table').innerHTML = auditHead(AUDIT_COLS) + `<tbody>${res.rows.map(auditRow).join('') || '<tr><td colspan="7" class="muted">Nothing matches the filter.</td></tr>'}</tbody>`;
}
async function auditCsv() {
  const r = await fetch(`/api/audit/export?format=csv&${auditParams()}`, { credentials: 'same-origin', headers: { 'X-Requested-With': 'XMLHttpRequest' } });
  if (!r.ok) { toast(esc(r.status === 403 ? 'The audit trail is for SuperAdmins.' : `Export failed (HTTP ${r.status})`), 'bad'); return; }
  const a = document.createElement('a'); a.href = URL.createObjectURL(await r.blob()); a.download = `scheduleit-audit-${cphNow().toISOString().slice(0, 10)}.csv`; a.click(); setTimeout(() => URL.revokeObjectURL(a.href), 5000);
}
async function auditPrint() {
  let res; try { res = await api(`/api/audit/export?format=print&${auditParams()}`); } catch (e) { toast(esc(e.message), 'bad'); return; }
  const f = res.filter || {}, win = `${f.fromUtc ? fmtAuditT(f.fromUtc) : 'the beginning'} to ${f.toUtc ? fmtAuditT(f.toUtc) : 'now'}`;
  const said = [['Search', f.Q], ['Category', f.Category], ['Outcome', f.Outcome]].filter(([, v]) => v).map(([k, v]) => `${k}: ${esc(v)}`).join(' · ') || 'none';
  $('#audit-printout').innerHTML = `<h2>ScheduleIT audit trail</h2><p>Time range: ${esc(win)}<br>Filter: ${said}<br>${esc(fmtNum(res.total))} event(s), sorted by ${esc(f.sort)} ${esc(f.dir)}<br>Printed by ${esc(res.printedBy)} at ${esc(fmtAuditT(res.printedUtc))}</p>`
    + `<table><thead><tr><th>#</th><th>When</th><th>Who</th><th>Source</th><th>Action</th><th>Target</th><th>Outcome</th><th>What changed</th><th>Reason</th><th>Correlation</th></tr></thead><tbody>${res.rows.map(r => `<tr><td>${esc(r.Id ?? '')}</td><td title="${esc(auditUtcTip(r.TsUtc))}">${esc(fmtAuditT(r.TsUtc))}</td><td>${esc(r.Actor)}</td><td>${esc(r.ActorSource || '')}</td><td>${esc(r.Action)}${r.WhatIf ? ' (plan)' : ''}</td><td>${esc(r.Target)}</td><td>${esc(r.Outcome)}${r.Error ? ': ' + esc(r.Error) : ''}</td><td>${esc(r.Details)}${r.Change ? ' - ' + esc(r.Change) : ''}</td><td>${esc(r.Reason || '')}</td><td>${esc(r.CorrelationId || '')}</td></tr>`).join('')}</tbody></table>`;
  document.body.classList.add('audit-print');
  window.addEventListener('afterprint', () => document.body.classList.remove('audit-print'), { once: true });
  window.print();
}
// ---------------------------------------------------------------- servers (hosts + agent heartbeats)
function hostList() {
  // the first server predates the hosts table: show every server that has a heartbeat or a hosts row
  const names = [...new Set([...S.hosts.map(h => h.RowKey), ...S.agents.map(a => a.RowKey)])].sort();
  return names.map(n => { const h = S.hosts.find(x => x.RowKey === n) || { RowKey: n, State: 'Active', Kind: 'vm' }, a = S.agents.find(x => x.RowKey === n); return { ...h, agent: a }; });
}
function activeHosts() { return hostList().filter(h => h.State === 'Active').map(h => h.RowKey); }
// an on-demand TEST server: a SuperAdmin's flag on its HOSTS row (never the agent's channel - that would let a dead
// production canary hide). Offline, it is "test server - offline until needed", not silent.
const flagOn = v => v === true || v === 'true' || v === 'True';
const isOnDemand = n => (S.hosts || []).some(h => h.RowKey === String(n || '').toLowerCase() && flagOn(h.OnDemand));
const offlineBadge = (n, age) => isOnDemand(n) ? badge('inactive', 'test server - offline until needed') : badge('Failed', `silent ${Math.round(age / 60)} min`);
function renderAgents() {
  const st = { Active: 'Succeeded', Paused: 'Stopped', Pending: 'Planned', Enrolling: 'Running', Removing: 'Running', Uninstalled: 'Running', Revoke: 'Running', Removed: 'inactive' };
  const rows = hostList().filter(h => h.State !== 'Removed' || S.showRemoved);
  $('#agents-table').innerHTML = `<colgroup><col style="width:170px"><col style="width:120px"><col style="width:90px"><col style="width:210px"><col style="width:110px"><col style="width:70px"><col><col style="width:260px"></colgroup>
    <thead><tr><th>Server</th><th>State</th><th>Type</th><th>Heartbeat</th><th>Agent</th><th>Jobs</th><th>Details</th><th></th></tr></thead><tbody>${rows.map(h => {
      const a = h.agent, age = a ? (Date.now() - new Date(a.HeartbeatUtc)) / 1000 : null, jobs = S.list.jobs.filter(j => (j.host || '').toLowerCase() === h.RowKey).length;
      const live = a ? (age < 90 ? badge('Succeeded', 'online') : offlineBadge(h.RowKey, age)) : '<span class="muted">-</span>';
      const det = h.State === 'Pending' ? `waiting for the installer (code valid until ${fmtT(h.CodeExpiresUtc)})` : h.State === 'Enrolling' ? 'enrolled - access is being granted' : h.State === 'Removing' ? 'the agent is removing ScheduleIT from the server' : h.State === 'Uninstalled' ? 'removed from the server - access is being revoked' : a?.LastError ? `<span style="color:var(--danger)">${esc(a.LastError)}</span>` : esc([a?.OS, a?.PwshVersion ? 'pwsh ' + a.PwshVersion : ''].filter(Boolean).join(' · '));
      const op = can('Operator'), adm = can('SuperAdmin'), n = esc(h.RowKey);
      const btn = [h.State === 'Active' && op ? `<button data-h="${n}" data-a="pause">⏸ Pause</button>` : '', h.State === 'Paused' && op ? `<button data-h="${n}" data-a="resume" class="primary">▶ Resume</button>` : '',
        ['Active', 'Paused'].includes(h.State) && adm ? `<button data-h="${n}" data-a="remove" class="danger">Remove</button>` : '',
        ['Pending', 'Removing', 'Enrolling'].includes(h.State) && adm ? `<button data-h="${n}" data-a="force-remove" class="danger" title="Revoke now - use when the server is gone">Force remove</button>` : ''].join(' ');
      return `<tr style="cursor:default"><td><a data-srv="${n}" title="Open ${n}: run-as accounts, script folders, jobs"><b>${n}</b></a></td><td>${badge(st[h.State] || 'none', h.State)} ${h.State === 'Active' || h.State === 'Paused' ? live : ''}</td><td>${h.Kind === 'arc' ? 'Azure Arc' : 'Azure VM'}</td>
        <td class="mono">${a ? fmtT(a.HeartbeatUtc) + ` (${Math.round(age)} s)` : '-'}</td><td class="mono">${esc(a?.AgentVersion || '')}</td><td>${jobs}</td><td class="det" title="${esc(String(det).replace(/<[^>]+>/g, ''))}">${det}</td><td style="text-align:right">${btn}</td></tr>`; }).join('')}</tbody>`;
}
// ---- maintenance windows (rules.maintenance) -----------------------------------------------------------------------
function renderMaintenance() {
  const ws = (S.list.rules?.maintenance || []).filter(Boolean), now = new Date();
  $('#mw-table').innerHTML = `<thead><tr><th>Scope</th><th>From</th><th>To</th><th>Reason</th><th style="width:120px"></th></tr></thead><tbody>${ws.map(w => {
    if (w.repeat) return repeatWindowRow(w, can('Operator'));   // a repeating window (phase 5; added under Settings > Schedules & what runs)
    const live = now >= new Date(w.fromUtc) && now < new Date(w.toUtc);
    return `<tr style="cursor:default"><td>${badge(live ? 'Maintenance' : 'Planned', live ? 'active now' : 'planned')} ${esc(w.scope === 'all' ? 'Everything' : w.scope + ': ' + w.name)}</td><td class="time">${fmtT(w.fromUtc)}</td><td class="time">${fmtT(w.toUtc)}</td><td>${esc(w.reason)}</td><td>${can('Operator') ? `<a data-mwdel="${esc(w.id)}">Remove</a>` : ''}</td></tr>`; }).join('') || '<tr><td colspan="5" class="muted">No maintenance windows.</td></tr>'}</tbody>`;
  const sc = $('#mw-scope').value, nm = $('#mw-name');
  nm.classList.toggle('hidden', sc === 'all');
  const opts = sc === 'group' ? [...new Set(S.list.jobs.map(j => j.group))].sort() : hostList().filter(h => ['Active', 'Paused'].includes(h.State)).map(h => h.RowKey);
  if (nm.dataset.sc !== sc) { nm.innerHTML = opts.map(o => `<option>${esc(o)}</option>`).join(''); nm.dataset.sc = sc; }
}
const wallToUtcIso = v => new Date(Date.parse(v + ':00Z') - (+cphNow() - Date.now())).toISOString();   // datetime-local value = Copenhagen wall time
$('#mw-scope').onchange = renderMaintenance;
$('#mw-add').onclick = async () => {
  const f = $('#mw-from').value, t = $('#mw-to').value;
  if (!f || !t) { toast('Pick a from and a to time.', 'bad'); return; }
  const sc = $('#mw-scope').value;
  await command('edit', ['-'], { edit: { op: 'set-maintenance', window: { scope: sc, name: sc === 'all' ? '' : $('#mw-name').value, fromUtc: wallToUtcIso(f), toUtc: wallToUtcIso(t), reason: $('#mw-reason').value } } }).catch(e => toast(esc(e.message), 'bad'));
};
$('#mw-table').addEventListener('click', async e => { const id = e.target.dataset.mwdel; if (id && await confirmDlg('Remove maintenance window', 'Remove this window? Schedules run normally again.')) await command('edit', ['-'], { edit: { op: 'set-maintenance', removeId: id } }); });

$('#agents-table').addEventListener('click', async e => {
  const b = e.target.closest('button[data-h]'); if (!b) return; const n = b.dataset.h, a = b.dataset.a;
  const msg = { pause: `Pause <b>${esc(n)}</b>? Every schedule on it stops and run-now is refused until you resume. Nothing is deleted.`, resume: `Resume <b>${esc(n)}</b>? Its schedules are switched back on.`,
    remove: `<div class="errbox">Remove ScheduleIT from <b>${esc(n)}</b>? The agent deletes its tasks and itself, then the server's access is revoked. Logs stay.</div>`, 'force-remove': `<div class="errbox">Force remove <b>${esc(n)}</b>? Use this when the server is gone: its access is revoked now without waiting for the agent.</div>` }[a];
  if (!await confirmDlg({ pause: 'Pause server', resume: 'Resume server', remove: 'Remove server', 'force-remove': 'Force remove' }[a], msg)) return;
  try { const r = await api(`/api/hosts/${encodeURIComponent(n)}/${a}`, { method: 'POST', body: '{}' }); toast(`${esc(n)}: ${esc(r.state)}`, 'ok'); await refresh(); } catch (err) { toast(esc(err.message), 'bad', 15000); }
});
$('#btn-addhost').onclick = async () => {
  // the request runs in the dialog's OK: a refusal (a bad name, a folder) is shown IN the dialog, which keeps what was
  // typed (review 1.2.16 L)
  let r = null;
  const ok = await dialog('Add server', `<div class="form"><label>Computer name</label><input id="ah-name" placeholder="e.g. srv-app01">
    <label>Script folders</label><div><textarea id="ah-roots" rows="3" style="width:100%">C:\\ScheduleIT\\Jobs</textarea><div class="hint">One folder per line. Jobs on this server may only run scripts from these folders. The installer creates a folder that does not exist, writable by administrators only.</div></div></div>
    <p class="muted">The server must be an <b>Azure VM</b> (with its system-assigned identity on) or <b>Azure Arc-enabled</b>, with PowerShell 7.5+. You get a one-time code (valid 60 minutes) and the command to run on the server as an administrator.</p>`, 'Create enrollment code', async () => {
      try { r = await api('/api/hosts', { method: 'POST', body: JSON.stringify({ name: $('#ah-name').value, allowedRoots: $('#ah-roots').value }) }); return null; }
      catch (e) { return e.message; }
    });
  if (!ok || !r) return;
  try {
    const shown = dialog(`Enroll ${r.name}`, `<ol style="padding-left:18px;line-height:1.7">
      <li><a href="${esc(r.installer)}" download>Download Install-SitAgent.ps1</a> and copy it to <b>${esc(r.name)}</b>.</li>
      <li>On ${esc(r.name)}, in an <b>elevated</b> PowerShell 7.5+ in that folder, run:<pre class="mono" id="ah-cmd" style="white-space:pre-wrap;background:var(--code-bg);padding:8px;border-radius:6px">${esc(r.command)}</pre><button type="button" id="ah-copy">⧉ Copy command</button></li>
      <li>Sign in when the browser opens (SuperAdmin). The installer enrolls the server's managed identity, installs the agent and waits for access.</li>
      <li>${esc(r.name)} turns <b>Active</b> here within a few minutes. Then pick it as the server when you create a job.</li></ol>
      <p class="muted">The code is valid until ${fmtT(r.expiresUtc)} and works once. Jobs on ${esc(r.name)} may run scripts from <span class="mono">${esc((r.allowedRoots || []).join('; ') || 'C:\\ScheduleIT\\Jobs')}</span>. To run jobs as a gMSA, open ${esc(r.name)} here once it is Active: Run-as accounts.</p>`, 'Done');
    // Copy the whole command line (owner 2026-12-01: "add a copy buttom for the add server cmdline"); if the browser
    // refuses the clipboard, the command is selected for Ctrl+C
    $('#ah-copy').onclick = async () => {
      const b = $('#ah-copy');
      try { await navigator.clipboard.writeText(r.command); b.textContent = '✓ Copied'; }
      catch { const s = getSelection(), rg = document.createRange(); rg.selectNodeContents($('#ah-cmd')); s.removeAllRanges(); s.addRange(rg); b.textContent = 'Selected - press Ctrl+C'; }
      setTimeout(() => { b.textContent = '⧉ Copy command'; }, 3000);
    };
    await shown;
    await refresh();
  } catch (e) { toast(esc(e.message), 'bad', 12000); }
};
// ---------------------------------------------------------------- servers: run-as accounts, folders, moves (ADMIN-UX-1 phase 2)
// A server's agent reports Capabilities in its heartbeat: the script folders, the package opt-in and its run-as accounts
// with the result of the server's own checks. An agent from before phase 2 reports none (capsOf = null).
function capsOf(host) {
  const a = (S.agents || []).find(x => x.RowKey === String(host || '').toLowerCase());
  if (!a?.Capabilities) return null;
  try { return typeof a.Capabilities === 'string' ? JSON.parse(a.Capabilities) : a.Capabilities; } catch { return null; }
}
const verifiedRunAs = host => { const c = capsOf(host); return c ? (c.runAs || []).filter(x => x.state === 'Verified').map(x => x.account) : null; };
// Scheduling depth on an older server (review 1.2.16 H1): an agent before 1.2.16 refuses the WHOLE job list when it meets
// wait-for, finish by, a named calendar, a repeating window or catch-up mode. While any server with a heartbeat in the
// last 7 days reports an older AgentVersion, those settings are disabled here; the portal and the agent refuse them too
// (Program.cs NeedsAgentsAt, Assert-SitAgentsForEdit) - the same rule everywhere.
const DEPTH_MIN = '1.2.16';
const verAtLeast = (v, min) => { if (!/^\d+(\.\d+){1,3}$/.test(v)) return false; const x = v.split('.').map(Number), y = min.split('.').map(Number); for (let i = 0; i < 4; i++) { const d = (x[i] || 0) - (y[i] || 0); if (d) return d > 0; } return true; };
function oldAgents(min = DEPTH_MIN) {
  return (S.agents || []).filter(a => a.HeartbeatUtc && Date.now() - new Date(a.HeartbeatUtc) <= 7 * 864e5 && !verAtLeast(String(a.AgentVersion || '').trim(), min)).map(a => a.RowKey).sort();
}
const depthHint = () => { const o = oldAgents(); return o.length ? `Needs every server on ScheduleIT ${DEPTH_MIN} or newer - update ${o.join(', ')} first.` : ''; };
// Run as: SYSTEM + the accounts THAT server verified; an older agent (no capabilities) keeps today's rule, said so
function runAsOptions(host, cur = 'SYSTEM') {
  const v = verifiedRunAs(host), h = String(host || '');
  const list = v ?? [...new Set(S.list.jobs.map(j => j.runAs).filter(r => r && r !== 'SYSTEM'))].sort();
  const html = ['SYSTEM', ...list].map(r => `<option ${r === cur ? 'selected' : ''}>${esc(r)}</option>`).join('');
  const note = !h ? '' : v ? (v.length ? `The gMSAs ${h} has verified.` : `${h} has no verified gMSA yet.`) + ` A SuperAdmin adds one under Servers → ${h} → Run-as accounts.`
    : `${h} runs an older agent: the list shows the accounts ScheduleIT already uses (the agent updates itself within 30 minutes of a release).`;
  return { html, note };
}
const CHECKNAMES = { 'account-found': 'Found in the domain', 'service-account': 'Managed service account this server may use', 'batch-logon-right': "'Log on as a batch job'", 'probe-ran': 'A test task ran as the account', 'folder-write': 'Writes its logs and run records', 'script-folders-read': 'Reads the job list and the script folders' };
const runAsBadge = s => s === 'Verified' ? badge('Succeeded', 'Verified') : s === 'Failed' ? badge('Failed', 'Failed') : badge('Running', 'Checking…');
// the run-as edits go to the server itself (it keeps the list and verifies); null = done, else the reason
const runAsCmd = async (op, host, account) => { const r = await command('edit', ['-'], { edit: { op, host, account } }, true); return r.ok ? null : r.errors.join(' · '); };
const SRVTABS = [['overview', 'Overview'], ['runas', 'Run-as accounts'], ['folders', 'Script folders'], ['jobs', 'Jobs']];
function openServer(n, tab = 'overview') { S.srv = n; S.srvTab = tab; renderServerPanel(); $('#srv-panel')?.scrollIntoView({ block: 'nearest' }); }
function renderServerPanel() {
  const box = $('#srv-panel'); if (!box) return;
  const h = S.srv ? hostList().find(x => x.RowKey === S.srv) : null;
  if (!h) { box.classList.add('hidden'); box.innerHTML = ''; return; }
  const a = h.agent, c = capsOf(h.RowKey), adm = can('SuperAdmin'), n = esc(h.RowKey), tab = S.srvTab || 'overview';
  const old = '<p class="muted">This server runs an agent from before run-as accounts: it does not report its folders and accounts yet. It updates itself within 30 minutes of a release.</p>';
  const jobs = S.list.jobs.filter(j => j.runner === 'local' && (j.host || '').toLowerCase() === h.RowKey);
  let body = '';
  if (tab === 'overview') {
    const pk = c?.packages;
    const od = flagOn(h.OnDemand);
    body = `<div class="kv"><div>State</div><div>${esc(h.State)}${a ? ' · ' + ((Date.now() - new Date(a.HeartbeatUtc)) / 1000 < 90 ? badge('Succeeded', 'online') : od ? badge('inactive', 'test server - offline until needed') : badge('Failed', 'silent since ' + fmtT(a.HeartbeatUtc))) : ''}</div>
      <div>Always on</div><div>${od ? 'No - an on-demand test server: offline until needed, never counted as silent' : 'Yes - it counts as silent when it stops reporting'}${adm ? ` <button data-sa="${od ? 'always-on' : 'ondemand'}">${od ? 'Make it always on' : 'Mark as on-demand test server'}</button>` : ''} ${infoBtn('serverOnDemand')}</div>
      <div>Type</div><div>${h.Kind === 'arc' ? 'Azure Arc-enabled server' : 'Azure VM'}</div>
      <div>Agent</div><div class="mono">${esc(c?.agentVersion || a?.AgentVersion || '-')}${a?.Channel === 'canary' ? ' · canary' : ''}</div>
      <div>PowerShell / .NET</div><div class="mono">${esc(c?.pwsh || a?.PwshVersion || '-')} · ${esc(c?.dotnet || '-')}</div>
      <div>Windows</div><div class="mono">${esc(a?.OS || '-')}</div>
      <div>Jobs</div><div>${jobs.length} (${jobs.filter(j => j.enabled).length} active)</div>
      <div>Script packages</div><div>${!c ? '-' : pk?.enabled ? 'allowed, as ' + esc((pk.runAs || []).join(', ') || 'nobody listed') : 'not allowed on this server'}</div>
      ${a?.LastError ? `<div>Last error</div><div style="color:var(--danger)">${esc(a.LastError)}</div>` : ''}</div>${c ? '' : old}`;
  } else if (tab === 'runas') {
    const rows = c ? (c.runAs || []) : [...new Set(jobs.map(j => j.runAs).filter(r => r && r !== 'SYSTEM'))].map(x => ({ account: x, state: 'in use' }));
    body = `<p class="muted">The accounts jobs on ${n} may run as. <b>SYSTEM</b> is always there (the server itself, and Azure through its managed identity). A <b>gMSA</b> is for Active Directory and file shares on other servers: the server checks it before any job may use it.</p>
      ${c ? '' : old}
      <table class="grid"><colgroup><col style="width:220px"><col style="width:120px"><col style="width:130px"><col><col style="width:190px"></colgroup>
      <thead><tr><th>Account</th><th>State</th><th>Checked</th><th>Checks</th><th></th></tr></thead><tbody>
      <tr style="cursor:default"><td class="mono">SYSTEM</td><td>${badge('Succeeded', 'Always')}</td><td></td><td class="muted">the server's own identity</td><td></td></tr>
      ${rows.map(x => `<tr style="cursor:default"><td class="mono">${esc(x.account)}</td><td>${x.state === 'in use' ? badge('none', 'in use') : runAsBadge(x.state)}</td><td class="mono">${esc(fmtT(x.checkedUtc))}</td>
        <td class="srv-checks">${(x.checks || []).map(k => `<div>${k.ok ? '✓' : '<b>✕</b>'} ${esc(CHECKNAMES[k.name] || k.name)}${k.ok ? '' : ': ' + esc(k.detail)}</div>`).join('') || (x.state === 'Pending' ? '<span class="muted">the server checks it now</span>' : '')}</td>
        <td style="text-align:right">${adm && c ? `<button data-sa="verify" data-acct="${esc(x.account)}">Verify again</button> <button data-sa="remove" data-acct="${esc(x.account)}" class="danger">Remove</button>` : ''}</td></tr>`).join('')}</tbody></table>
      ${adm && c ? '<div class="bar" style="margin-top:10px"><span class="grow"></span><button class="primary" data-sa="addgmsa">+ Add gMSA</button></div>' : ''}`;
  } else if (tab === 'folders') {
    const roots = c?.allowedRoots || (h.AllowedRoots ? String(h.AllowedRoots).split(/;\s*/) : []);
    body = `<p class="muted">A job on ${n} may only run scripts from these folders (writable by its administrators only). Each script's SHA-256 is recorded when it is added; a changed script is refused until a SuperAdmin re-approves it.</p>
      ${roots.length ? `<ul>${roots.map(r => `<li class="mono">${esc(r)}</li>`).join('')}</ul>` : '<p class="muted">Not reported yet.</p>'}${c ? '' : old}
      <p class="muted">To change them, an administrator of ${n} edits <span class="mono">allowedRoots</span> in <span class="mono">C:\\ProgramData\\ScheduleIT\\config\\agent.json</span> and restarts the scheduled task <span class="mono">\\ScheduleIT\\System\\Agent</span>. The portal cannot change them: a server decides what may run on it.</p>`;
  } else {
    body = jobs.length ? `<table class="grid"><thead><tr><th>Job</th><th>Group</th><th>Runs as</th><th>Active</th></tr></thead><tbody>${jobs.sort((x, y) => x.name.localeCompare(y.name)).map(j => `<tr data-job="${esc(j.id)}" title="Open the job"><td>${esc(j.name)}</td><td>${esc(j.group)}</td><td class="mono">${esc(j.runAs)}</td><td>${j.enabled ? badge('Succeeded', 'Active') : badge('inactive', 'Inactive')}</td></tr>`).join('')}</tbody></table>`
      : `<p class="muted">No job runs on ${n}.</p>`;
  }
  box.innerHTML = `<div class="bar"><h3 style="margin:0">🖥 ${n}</h3><span class="grow"></span><button class="ghost" data-sa="close">Close</button></div>
    <div class="tabs srv-tabs">${SRVTABS.map(([k, l]) => `<a data-st="${k}"${k === tab ? ' class="active"' : ''}>${l}</a>`).join('')}</div><div class="srv-body">${body}</div>`;
  box.classList.remove('hidden');
}
$('#agents-table').addEventListener('click', e => { const s = e.target.closest('a[data-srv]'); if (s) openServer(s.dataset.srv); });
$('#srv-panel').addEventListener('click', async e => {
  const t = e.target.closest('a[data-st]'); if (t) { S.srvTab = t.dataset.st; renderServerPanel(); return; }
  const jr = e.target.closest('tr[data-job]'); if (jr) { openDrawer(jr.dataset.job); return; }
  const b = e.target.closest('button[data-sa]'); if (!b) return;
  const host = S.srv, acct = b.dataset.acct;
  try {
    if (b.dataset.sa === 'close') { S.srv = null; renderServerPanel(); return; }
    if (b.dataset.sa === 'addgmsa') return gmsaDlg(host);
    if (b.dataset.sa === 'ondemand' || b.dataset.sa === 'always-on') {   // SuperAdmin, audited on the server
      const on = b.dataset.sa === 'ondemand';
      if (!await confirmDlg(on ? 'On-demand test server' : 'Always on', on ? `Mark <b>${esc(host)}</b> as an on-demand test server? While it is offline it shows as "test server - offline until needed" and is not counted as silent. Use it only for a server that is switched off on purpose.${await infoRisk('serverOnDemand')}` : `Make <b>${esc(host)}</b> always on? It counts as silent again when it stops reporting.`)) return;
      await api(`/api/hosts/${encodeURIComponent(host)}/${b.dataset.sa}`, { method: 'POST', body: '{}' });
      toast(`${esc(host)}: ${on ? 'on-demand test server' : 'always on'}`, 'ok'); await refresh(); return;
    }
    if (b.dataset.sa === 'verify') {
      b.disabled = true; toast(`Checking <b>${esc(acct)}</b> on ${esc(host)} - this takes up to a minute.`, 'info', 6000);
      const r = await runAsCmd('runas-verify', host, acct);
      toast(r ? `✕ ${esc(r)}` : `✓ <b>${esc(acct)}</b> is verified on ${esc(host)}.`, r ? 'bad' : 'ok', r ? 20000 : 6000); return;
    }
    if (b.dataset.sa === 'remove') {
      if (!await confirmDlg('Remove run-as account', `Remove <b>${esc(acct)}</b> from <b>${esc(host)}</b>? New jobs and moves can no longer use it there; a job that still runs as it must be moved first. The account itself stays in Active Directory.`)) return;
      const r = await runAsCmd('runas-remove', host, acct);
      toast(r ? `✕ ${esc(r)}` : `${esc(acct)} removed from ${esc(host)}.`, r ? 'bad' : 'ok', 12000);
    }
  } catch (err) { toast(esc(err.message), 'bad', 10000); }
});
// the exact steps for a gMSA, with the server's and the account's names filled in (ScheduleIT never grants the batch right)
function gmsaSteps(host, dom, name, grp) {
  const H = esc(String(host).toUpperCase()), N = esc(name || '<name>'), D = esc(dom || '<DOMAIN>'), G = esc(grp), who = grp ? `'${G}'` : `'${H}$'`;
  const pre = s => `<pre class="mono" style="white-space:pre-wrap;background:var(--code-bg);padding:8px;border-radius:6px;margin:4px 0">${s}</pre>`;
  return `<h4>On a domain controller, or a PC with the Active Directory tools, as a domain admin</h4><ol style="padding-left:18px;line-height:1.6">
    <li><b>KDS root key</b> (once per domain). If this lists nothing, add one and wait 10 hours for it to replicate before step 2:${pre('Get-KdsRootKey\nAdd-KdsRootKey -EffectiveImmediately')}</li>
    <li><b>Create the gMSA</b>; ${grp ? `members of ${G} may use it:` : `only ${H} may use it:`}${pre(`New-ADServiceAccount -Name ${N} -DNSHostName "${N}.$((Get-ADDomain).DNSRoot)" -PrincipalsAllowedToRetrieveManagedPassword ${who}` + (grp ? `\nAdd-ADGroupMember -Identity '${G}' -Members '${H}$'` : ''))}
      If it exists already, set every server or group that uses it (the list is replaced):${pre(`Set-ADServiceAccount -Identity ${N} -PrincipalsAllowedToRetrieveManagedPassword ${who}, '&lt;the others&gt;'`)}</li>
    <li><b>Log on as a batch job</b> by Group Policy, in the policy that applies to ${H}: Computer Configuration › Policies › Windows Settings › Security Settings › Local Policies › User Rights Assignment › <i>Log on as a batch job</i>: add <span class="mono">${D}\\${N}$</span> and keep the entries that are there. ScheduleIT checks this right and never grants it.</li>
    <li>Give the account what its jobs need (an AD delegation, share permissions) - nothing more.</li></ol>
    <h4>On ${H}, in an elevated PowerShell</h4><ol start="5" style="padding-left:18px;line-height:1.6">
    <li>Take the new group membership and the policy now (or restart ${H}):${pre('klist -li 0x3e7 purge\ngpupdate /target:computer /force')}</li></ol>
    <p class="muted">Then press <b>Add and verify</b>. ${H} checks that the account exists, that it may use it, its effective batch right, and runs a short test task as the account (its groups, writing its logs, reading the script folders). Only then may a job run as it.</p>`;
}
async function gmsaDlg(host) {
  const known = [...(capsOf(host)?.runAs || []).map(x => x.account), ...S.list.jobs.map(j => j.runAs)].filter(r => r && r.includes('\\'));
  const p = dialog(`Add a gMSA to ${host}`, `<div class="form" id="gm-form"><label>Domain</label><div><select id="gm-dom" data-ss="new" data-ss-ph="Search the domains in use, or type one, e.g. CONTOSO">${[...new Set(known.map(k => k.split('\\')[0].toUpperCase()))].map((d, i) => `<option ${i === 0 ? 'selected' : ''}>${esc(d)}</option>`).join('')}</select><div class="hint">The NetBIOS name of the domain.</div></div>
    <label>gMSA name</label><div><input id="gm-name" maxlength="15" placeholder="e.g. gmsa-sit-ad"><div class="hint">At most 15 characters. The account: <span class="mono" id="gm-acct">-</span></div></div>
    <label>Who may use it</label><div><input id="gm-grp" placeholder="optional: an AD group of servers"><div class="hint">Empty = only ${esc(host)}. A group is easier when several servers use the same account.</div></div></div>
    <div id="gm-steps"></div>`, 'Add and verify', async () => {
      const dom = $('#gm-dom').value.trim(), name = $('#gm-name').value.trim().replace(/\$$/, ''), acct = `${dom}\\${name}$`;
      if (!/^[A-Za-z0-9.-]{1,64}$/.test(dom)) return 'Give the domain (its NetBIOS name, e.g. CONTOSO).';
      if (!/^[A-Za-z0-9._-]{1,15}$/.test(name)) return 'Give the gMSA name: at most 15 letters, digits, . _ or -.';
      if (!(capsOf(host)?.runAs || []).some(x => x.account.toLowerCase() === acct.toLowerCase())) {
        const e1 = await runAsCmd('runas-add', host, acct);
        if (e1 && !/already a run-as account/.test(e1)) return e1;
      }
      return runAsCmd('runas-verify', host, acct);
    });
  const upd = () => {
    const dom = $('#gm-dom').value.trim(), name = $('#gm-name').value.trim().replace(/\$$/, '');
    $('#gm-acct').textContent = dom && name ? `${dom}\\${name}$` : '-';
    $('#gm-steps').innerHTML = gmsaSteps(host, dom, name, $('#gm-grp').value.trim());
  };
  $('#gm-form').addEventListener('input', upd); $('#gm-form').addEventListener('change', upd); upd();   // change: the domain list
  if (await p) { S.srvTab = 'runas'; renderServerPanel(); toast(`✓ The gMSA is verified on ${esc(host)}: jobs there may run as it.`, 'ok', 8000); }
}
// Move: the target server, and as whom (SYSTEM + that server's verified accounts); the TARGET agent checks and pins
async function moveDlg(id) {
  const j = jobById(id), hosts = activeHosts(), cur = (j.host || '').toLowerCase();
  const p = dialog(`Move - ${j.name}`, `<div class="form"><label>Server</label><select id="mv-host" data-ss>${hosts.map(h => `<option ${h === cur ? 'selected' : ''}>${esc(h)}</option>`).join('')}</select>
    <label>Run as</label><div><select id="mv-runas" data-ss></select><div class="hint" id="mv-note"></div></div></div>
    <p class="muted">Every script of the job must already be on the chosen server, at the same path and under one of its script folders: that server checks each one and records its SHA-256 again. The old server removes its task within a minute. The job keeps its schedule, rules and history.</p>`, 'Move job', async () => {
      const h = $('#mv-host').value, ra = $('#mv-runas').value;
      if (!h) return 'Choose the server.';
      if (h === cur && ra === j.runAs) return 'That is where and as whom it runs now - choose another server or account.';
      if (!capsOf(h)) return `${h} runs an older agent that cannot take a moved job yet; it updates itself within 30 minutes of a release.`;
      return editErr('move', [id], { host: h, runAs: ra });
    });
  const sync = () => { const o = runAsOptions($('#mv-host').value, j.runAs); $('#mv-runas').innerHTML = o.html; $('#mv-note').textContent = o.note; };
  $('#mv-host').onchange = sync; sync();
  if (await p) toast(`✓ <b>${esc(j.name)}</b> now runs on ${esc($('#mv-host').value)}.`, 'ok', 6000);
}
// a task's Delete / ↑ / ↓ (SuperAdmin: they change what runs)
// old = the job's server runs an agent without Capabilities (before 1.2.16): it would refuse task-remove / task-move
const OLD_AGENT_TIP = 'The server runs an older agent: it updates itself within 30 minutes of a release';
const taskButtons = (name, i, n, old = false) => `<span class="tbtns"${old ? ` title="${esc(OLD_AGENT_TIP)}"` : ''}><button data-a="tup" data-t="${esc(name)}" title="Run it earlier" ${i === 0 || old ? 'disabled' : ''}>↑</button><button data-a="tdown" data-t="${esc(name)}" title="Run it later" ${i === n - 1 || old ? 'disabled' : ''}>↓</button><button data-a="tdel" data-t="${esc(name)}" class="danger" title="Delete this task" ${n < 2 || old ? 'disabled' : ''}>Delete</button></span>`;
async function taskOrderAct(a, id, tn) {
  const host = jobById(id)?.host; if (!capsOf(host)) return toast(`${esc(host)}: ${esc(OLD_AGENT_TIP)}.`, 'info', 8000);
  if (a === 'tdel') {
    if (!await confirmDlg('Delete task', `Delete the task <b>${esc(tn)}</b> from <b>${esc(jobName(id))}</b>? Its script stays on the server; the job's other tasks keep running.`)) return;
    return drawerSave(edit('task-remove', [id], { taskName: tn }));
  }
  return drawerSave(edit('task-move', [id], { taskName: tn, to: a === 'tup' ? 'up' : 'down' }));
}
// a deep link from an alert mail: /?run=<day>-<run id>#run-<day>-<run id> opens that run's log (ADMIN-UX-1 phase 2)
function runFromLocation() {
  const rx = /^(\d{8})-(\d{8}-\d{6}-[a-z0-9-]+)$/;
  const m = rx.exec(location.hash.replace(/^#run-/, '')) || rx.exec(new URLSearchParams(location.search).get('run') || '');
  return m && (location.hash.startsWith('#run-') || location.search) ? { pk: m[1], rk: m[2] } : null;
}
function openRunFromLocation() {
  const r = runFromLocation(); if (!r) return false;
  history.replaceState(null, '', location.pathname + '#today');   // the link opens once; a reload shows Today
  show('today'); openViewer(r.pk, r.rk).catch(e => toast(esc(e.message), 'bad', 10000));
  return true;
}
window.addEventListener('hashchange', () => { if (S.me?.role) openRunFromLocation(); });

// WEBAPP-ONDEMAND-1: the portal's availability; a SuperAdmin's choice is applied by the updater within ~15 min (WEBAPP-ALWAYSON-APPLY-1)
async function loadWebApp() {
  try {
    const w = await api('/api/settings/webapp');
    $('#wa-now').textContent = `Now: ${w.alwaysOn ? '24x7' : 'on demand'}`;
    $('#wa-choice').value = (w.chosen ?? w.alwaysOn) ? 'true' : 'false';
    if (w.chosen !== null && w.chosen !== undefined && w.chosen !== w.alwaysOn) $('#wa-now').textContent += ` - chosen: ${w.chosen ? '24x7' : 'on demand'}, applied within about 15 minutes`;
    // the update job's last result (1.2.21 review K1): its right on the web app not granted yet, or a failed apply - in
    // the job's plain words, with when it was recorded
    const st = $('#wa-state'), a = w.applyState;
    const say = a && (a.state === 'not-granted' || a.state === 'failed') && a.message;
    st.classList.toggle('hidden', !say);
    st.textContent = say ? `The update job reported${a.atUtc ? ' at ' + sitCore.fmtTime(a.atUtc, { zone: true }) : ''}: ${a.message}.` : '';
    return w;
  } catch (e) { $('#wa-now').textContent = 'not readable'; return null; }
}
// NO-SILENT-ACTION-1 point 3 on the Settings page (SETTINGS-PAGE-1, 1.2.21): a card's save reads the value back from the
// store and says on the card what was stored - or that it did not land, or the server's reason with its code
$('#wa-save').onclick = async () => {
  const want = $('#wa-choice').value === 'true';
  try {
    const r = await api('/api/settings/webapp', { method: 'POST', body: JSON.stringify({ alwaysOn: want }) });
    const back = await loadWebApp();   // read back
    if (!back || back.chosen !== want) { cardSay('#wa-card', `Not saved: the store does not hold ${want ? '24x7' : 'on demand'} - try again`, false); return; }
    cardSay('#wa-card', `Saved: ${back.chosen ? '24x7' : 'on demand'} - it takes effect ${r.appliesAt}.`, true);
  } catch (e) { cardSay('#wa-card', `Not saved: ${e.message}`, false); toast(esc(e.message), 'bad'); }
};
// CUSTOMER-TRUST-LAYER-1 v4 point 7 (owner 2026-12-09: "no gui option, but info and alerts should be shown in gui"; lane l40a):
// the customer trust layer READ ONLY - on / off, each certificate's subject, SHA-256 thumbprint and expiry, and its alerts, in
// the framework's shared words the server returns (web/src/TrustLayer.cs). No switch and no save: only Invardia support sets it
// (support/Set-ScheduleITCustomerTrustCa.ps1). Every value is escaped.
async function loadTrustLayer() {
  const now = $('#tl-now'), body = $('#tl-body'); if (!now || !body) return;
  try {
    const t = await api('/api/settings/trustlayer');
    now.textContent = t.now || '';
    now.classList.toggle('warnbox', t.state === 'unreadable');
    const alerts = (t.alerts || []).map(a => `<p class="${a.severity === 'red' ? 'warnbox' : 'muted'}" role="status">${esc(a.text)}</p>`).join('');
    const cols = t.columns || [];
    const rows = (t.certs || []).map(c => `<tr><td>${esc(c.subject)}</td><td class="mono">${esc(c.thumbprint)}</td><td class="${c.stage === 'expired' ? 'bad' : ''}">${esc(c.expires)}</td></tr>`).join('');
    body.innerHTML = alerts + (rows ? `<table><thead><tr>${cols.map(c => `<th>${esc(c)}</th>`).join('')}</tr></thead><tbody>${rows}</tbody></table>` : '');
  } catch (e) { now.textContent = 'not readable'; body.innerHTML = ''; }
}async function loadRoles() {
  loadWebApp();
  loadTrustLayer();
  const rows = await api('/api/roles');
  $('#roles-table').innerHTML = `<thead><tr><th>User</th><th>Role</th><th>Set by</th><th></th></tr></thead><tbody>${rows.map(r => `<tr><td>${esc(r.RowKey)}${r.Pending ? ' <span class="muted" title="Keyed by the address until this person first signs in, then by the Entra object id">(not signed in yet)</span>' : ''}${r.Duplicate ? ' <span class="badge b-Warning" title="Two rows show this address: one may be left from a renamed sign-in address or a failed clean-up. Remove the one that is wrong.">duplicate</span>' : ''}</td><td>${badge(r.Role === 'SuperAdmin' ? 'Running' : 'none', r.Role)}</td><td class="muted">${esc(r.By || '')}</td><td>${(r.Oid ? r.Oid !== S.me.oid : r.RowKey !== S.me.upn) ? `<a data-del="${esc(r.RowKey)}" data-oid="${esc(r.Oid || '')}">Remove</a>` : '<span class="muted">you</span>'}</td></tr>`).join('')}</tbody>`;
  return rows;
}
$('#role-save').onclick = async () => {
  const upn = ($('#role-upn').value || '').trim().toLowerCase(), role = $('#role-role').value;
  try {
    await api('/api/roles', { method: 'POST', body: JSON.stringify({ upn, role }) });
    const got = (await loadRoles()).find(r => r.RowKey === upn)?.Role;   // read back
    if (got !== role) { cardSay('#roles-card', `Not saved: ${upn} is ${got ? 'still ' + got : 'not listed'} - the change did not land`, false); return; }
    cardSay('#roles-card', `Saved: ${upn} is ${got}.`, true); $('#role-upn').value = '';
  } catch (e) { cardSay('#roles-card', `Not saved: ${e.message}`, false); toast(esc(e.message), 'bad'); }
};
$('#roles-table').onclick = async e => {   // NO-SILENT-ACTION-1: a refusal is shown, and the list is read back from the store
  const d = e.target.dataset.del, oid = e.target.dataset.oid || ''; if (!d || !await confirmDlg('Remove user', `Remove <b>${esc(d)}</b> from ScheduleIT?`)) return;
  try { await api('/api/roles', { method: 'POST', body: JSON.stringify(oid ? { upn: d, role: '', oid } : { upn: d, role: '', row: 'pending' }) }); } catch (err) { toast(`${esc(d)} was not removed: ${esc(err.message)}`, 'bad', 15000); return; }
  await loadRoles(); if ($$('#roles-table [data-del]').some(x => x.dataset.del === d && (x.dataset.oid || '') === oid)) toast(`${esc(d)} is still listed - the change did not land`, 'bad', 15000); else toast(`${esc(d)} removed`, 'ok');
};

// ---------------------------------------------------------------- health (the watcher's setup checks = what Invardia sees)
async function loadHealth() {
  let h; try { h = await api('/api/health'); } catch (e) { toast(esc(e.message), 'bad'); return; }
  const steps = h.steps || [], bad = steps.filter(s => s.state === 'missing').length, unk = steps.filter(s => s.state === 'unknown').length;
  const db = h.database ? `${h.database.usedMb} MB of ${Math.round(h.database.maxMb / 1024)} GB` : 'not reachable';
  const tiles = [[bad ? `${bad} missing` : 'All set', 'Setup', bad ? 'bad' : unk ? 'warn' : 'ok'], [db, 'Database (SQL)', h.database ? '' : 'warn'],
    [h.agentVersion || '-', 'Latest agent', ''], [(h.agents || []).map(a => `${a.name} ${a.version || '?'}`).join(', ') || '-', 'Agents running', (h.agents || []).some(a => a.version && h.agentVersion && a.version !== h.agentVersion) ? 'warn' : '']]
    // AUDIT-1.3: an audit row the portal could not write is never silent
    .concat(h.auditWriteFailures ? [[String(h.auditWriteFailures), 'Audit rows not written (since the portal started)', 'bad']] : []);
  $('#health-tiles').innerHTML = tiles.map(([n, l, c]) => `<div class="tile ${c}"><div class="n" style="font-size:18px">${esc(n)}</div><div class="l">${esc(l)}</div></div>`).join('');
  $('#health-at').textContent = h.checkedAt ? ` · checked ${fmtT(h.checkedAt)} by the watcher` : ' · the watcher has not reported yet';
  const st = s => ({ ok: badge('Succeeded', 'ok'), missing: badge('Failed', 'missing'), 'n/a': badge('none', 'not used'), unknown: badge('Late', 'unknown') }[s] || badge('none', s));
  $('#health-table').innerHTML = `<thead><tr><th>Check</th><th>State</th><th>Details</th><th>Fixed by</th></tr></thead><tbody>${steps.map(s => `<tr><td>${esc(s.title)}</td><td>${st(s.state)}</td><td class="muted">${esc(s.detail || '')}</td><td class="muted">${esc({ customer: 'you', updater: 'the updater', 'support-app': 'Invardia' }[s.how] || s.how || '')}</td></tr>`).join('') || '<tr><td colspan="4" class="muted">No checks yet</td></tr>'}</tbody>`;
  // ALERT-MAIL-1 point 4: every alert, also one the alert level did not mail (it says so), and those resolved in 7 days
  const ast = a => ({ mailed: badge('Failed', 'Open - mailed'), filtered: badge('Late', 'Open - recorded, not mailed (alert level)'), pending: badge('Late', 'Open - mail waiting'), resolved: badge('Succeeded', 'Resolved'), closed: badge('none', 'Closed') }[a.state] || badge('Late', 'Open'));
  const alv = { critical: 'Critical', standard: 'Standard', everything: 'Everything' };
  const ha = $('#health-alerts');
  if (ha) ha.innerHTML = `<thead><tr><th>Problem</th><th>Level</th><th>State</th><th>First seen</th><th>Times</th><th>Last mail</th></tr></thead><tbody>${(h.alerts || []).map(a => `<tr style="cursor:default"><td>${esc(a.subject || a.key)}</td><td>${esc(alv[a.level] || a.level || '')}</td><td>${ast(a)}${a.resolvedUtc ? ` <span class="muted">${esc(fmtT(a.resolvedUtc))}</span>` : ''}</td><td>${a.firstUtc ? esc(fmtT(a.firstUtc)) : ''}</td><td>${esc(fmtNum(+a.count || 0))}</td><td>${a.lastMailUtc ? esc(fmtT(a.lastMailUtc)) : '<span class="muted">none</span>'}</td></tr>`).join('') || '<tr><td colspan="6" class="muted">No open alerts, and none resolved in the last 7 days.</td></tr>'}</tbody>`;
}
$('#health-refresh').onclick = loadHealth;

// ---------------------------------------------------------------- SECURITY IMAGE RELEASE OVERVIEW (SEC-RELEASE-TIMELINE-1)
// One row per image-patch task, built only from the steps caj-sit-imagepatch recorded; a step without a time is
// "not recorded", never guessed. Elapsed = from the step before it that has a time.
const SR_STEPS = [['detected', 'Detected'], ['started', 'Work started'], ['built', 'Built'], ['live', 'Live on this install']];
const gapTxt = ms => { const m = Math.round(ms / 60000); return m < 60 ? `${m} min` : m < 2880 ? `${Math.floor(m / 60)} h ${m % 60} min` : `${Math.round(m / 1440)} days`; };
// The Base images card (ADMIN-UX-1 point 7): each part's pinned Microsoft image against the tag's current one, as the
// portal's deploy read it from Microsoft's registry (/api/base-images; the portal itself never calls out).
const srDay = iso => iso ? new Date(iso).toLocaleDateString('da-DK', { day: '2-digit', month: '2-digit', year: 'numeric' }) : '';   // an instant's date: the viewer's zone (BRAND-2.10)
const srNet = p => [p.sdk && `SDK ${p.sdk}`, p.aspnet ? `ASP.NET Core ${p.aspnet}` : p.dotnet && `.NET ${p.dotnet}`].filter(Boolean).join(' · ') || '-';
function renderBaseImages(bi) {
  const el = $('#secrel-base'), parts = (bi && bi.parts) || [];
  S.baseImagesAt = bi?.checkedUtc || null;
  const between = 'Between deploys, a newer Microsoft image is detected by Invardia\'s image-patch notice, which starts the patch.';
  if (!parts.length) {
    el.innerHTML = `<h4>Base images</h4><p class="sr-head warn">⚠ Not checked: ${bi && bi.error ? 'Microsoft\'s registry could not be read when this portal was deployed' : 'the base images are recorded at the next portal deploy'}.</p><p class="muted" style="margin:0">${between}</p>`;
    return 'unknown';
  }
  const behind = parts.filter(p => p.state === 'behind'), unk = parts.filter(p => p.state !== 'current' && p.state !== 'behind');
  const newest = parts.map(p => p.published).filter(Boolean).sort().pop();
  const head = behind.length ? `<p class="sr-head warn">⚠ ${behind.length} of ${parts.length} parts run on an older Microsoft image than the newest one; the image patch brings them up to date.</p>`
    : unk.length ? `<p class="sr-head warn">⚠ ${unk.length} of ${parts.length} parts could not be checked against Microsoft's registry; the others run on Microsoft's newest .NET images.</p>`
    : `<p class="sr-head ok">✓ Up to date as of ${esc(fmtT(bi.checkedUtc))}: every part ran on Microsoft's newest .NET images (published ${esc(srDay(newest))}).</p>`;
  const st = p => p.state === 'current' ? badge('Succeeded', 'Up to date') : p.state === 'behind' ? badge('Warning', `Behind since ${srDay(p.newestPublished) || 'a newer image'}`)
    : `<span title="${esc(p.error || '')}">${badge('none', 'Not checked')}</span>`;
  const rows = parts.map(p => `<tr><td>${esc(p.label || p.part)}</td><td class="mono">${esc(p.image || '-')}</td><td class="mono">${esc(p.digest || '-')}</td><td>${esc(srNet(p))}</td><td>${esc(srDay(p.published) || '-')}</td><td>${st(p)}</td></tr>`).join('');
  el.innerHTML = `<h4>Base images</h4>${head}<table class="grid"><thead><tr><th>Part</th><th>Image</th><th>Digest</th><th>.NET</th><th>Published by Microsoft</th><th>State</th></tr></thead><tbody>${rows}</tbody></table>
    <p class="muted" style="margin:8px 0 0">Checked ${esc(fmtT(bi.checkedUtc))}, when this portal was deployed. ${between}</p>`;
  return behind.length ? 'behind' : unk.length ? 'unknown' : 'current';
}
async function loadSecRel() {
  const [rows, bi, hist] = await Promise.all([
    api('/api/security-releases').catch(e => { toast(esc(e.message), 'bad'); return null; }),
    api('/api/base-images').then(r => r && r.images).catch(() => null),
    fetch('/security-history.json', { credentials: 'same-origin' }).then(r => r.ok ? r.json() : {}).catch(() => ({}))]);
  const baseState = renderBaseImages(bi);
  if (rows === null) return;
  const by = new Map();
  for (const r of rows || []) {
    if (!by.has(r.TaskId)) by.set(r.TaskId, {});
    const t = by.get(r.TaskId), cur = t[r.Step];
    if (!cur || r.AtUtc < cur.AtUtc) t[r.Step] = r;   // the first time a step was recorded counts
  }
  const tasks = [...by.entries()];   // the rows come newest first, so the newest patch is on top
  const nr = '<span class="muted">not recorded</span>';
  const body = tasks.map(([id, t]) => {
    let prev = null;
    const cells = SR_STEPS.map(([k]) => {
      const s = t[k]; if (!s) return `<td>${nr}</td>`;
      const at = new Date(s.AtUtc), g = prev ? ` <span class="muted">(+${gapTxt(at - prev)})</span>` : ''; prev = at;
      return `<td>${esc(fmtT(s.AtUtc))}${g}</td>`;
    });
    const outcome = t.live && t.rolledback ? badge('Failed', 'Conflict: live and rolled back both recorded') : t.live ? badge('Succeeded', 'Live') : t.rolledback ? badge('Failed', 'Rolled back') : t.nothing ? badge('none', 'Nothing to release') : badge('none', 'No end recorded');   // only what was recorded: never "in progress" for a patch whose end was not written
    const end = t.live || t.rolledback || t.nothing, start = t.detected || t.started;
    const total = end && start ? gapTxt(new Date(end.AtUtc) - new Date(start.AtUtc)) : nr;
    return `<tr><td class="mono" title="Invardia image-patch task">${esc(id.slice(0, 8))}</td>${cells.join('')}<td>${outcome}</td><td>${total}</td></tr>`;
  });
  // the patches from before the timeline was recorded (2026-11-29): from the release history, marked as such
  const past = ((hist && hist.patches) || []).filter(h => !tasks.some(([id]) => id.slice(0, 8).toUpperCase() === String(h.task).toUpperCase()));
  for (const h of past) {
    const live = h.liveUtc.length <= 10 ? srDay(h.liveUtc) : fmtT(h.liveUtc);
    // an image update is named by Microsoft's image + .NET version + release date, never by a four-part number (owner
    // 2026-12-08, SEC-LANGUAGE-1): h.version stays a machine key of the file and is not shown
    const ms = `Microsoft's ${esc(h.image)}${h.dotnet ? ` (.NET ${esc(h.dotnet)}${h.published ? `, released by Microsoft ${esc(srDay(h.published))}` : ''})` : ''}`;
    body.push(`<tr><td><span class="mono">${esc(h.task)}</span></td><td colspan="3" class="muted">Recorded afterwards from the release history: ${esc(h.parts)} on ${ms} → ${esc(h.digest)}…</td><td>${esc(live)}</td><td>${badge('Succeeded', 'Live')}</td><td>${nr}</td></tr>`);
  }
  // the last patch that went live: no patch since then was needed while every base image is Microsoft's newest
  const lastLive = [...tasks.map(([, t]) => t.live && t.live.AtUtc), ...past.map(h => h.liveUtc)].filter(Boolean).map(x => new Date(x).toISOString()).sort().pop();
  // the base-image check is from the portal's deploy: state "no newer image" only while that check is under a day old
  // (review 1.2.15, M3: between deploys, Invardia's image-patch notice is what detects a newer image)
  $('#secrel-since').textContent = baseState === 'current' && lastLive ? `No patch was needed since ${srDay(lastLive)}${S.baseImagesAt && Date.now() - new Date(S.baseImagesAt) < 864e5 ? ': Microsoft had not published a newer image when last checked.' : '.'}` : '';
  $('#secrel-table').innerHTML = `<thead><tr><th>Patch</th>${SR_STEPS.map(([, h]) => `<th>${h}</th>`).join('')}<th>Outcome</th><th>Detected to end</th></tr></thead><tbody>${body.join('') || '<tr><td colspan="7" class="muted">No security image patch recorded.</td></tr>'}</tbody>`;
}
$('#secrel-refresh').onclick = loadSecRel;

// ---------------------------------------------------------------- PACKAGES (part 2d)
// The portal only saves versions and records decisions; the database refuses what breaks a rule and its words are shown.
const P = { versions: [], singleAdmin: false, open: null };
const vstate = v => v.ValidationState === 'Passed' ? badge('Succeeded', 'Checked ✓') : v.ValidationState === 'Failed' ? badge('Failed', 'Check failed') : badge('Running', 'Checking…');
const dstate = v => v.Withdrawn ? badge('Failed', 'Withdrawn') : !v.Decision ? '<span class="muted">not approved</span>' : v.Decision === 'Approved' ? badge('Succeeded', 'Approved' + (v.SingleAdmin ? ' (single admin)' : '')) : badge(v.Decision === 'Rejected' ? 'Failed' : 'Warning', v.Decision);
// where a package is managed (one source per package): only a portal package gets a new version here
const srcName = s => ({ github: 'GitHub', vendor: 'ScheduleIT managed', portal: 'portal' }[s] || 'portal');
const srcNote = s => s === 'github' ? 'Managed in GitHub: change it in the package repo; a push saves the new version here for approval.'
  : s === 'vendor' ? 'A ScheduleIT managed package: it changes only with its release. Set its values here.' : '';
const cmpVer = (a, b) => { const x = a.split('.').map(Number), y = b.split('.').map(Number); for (let i = 0; i < 3; i++) if (x[i] !== y[i]) return x[i] - y[i]; return 0; };
async function loadPackages() {
  try {
    const r = await api('/api/packages');
    P.versions = r.versions || []; P.singleAdmin = !!r.singleAdmin; P.values = r.values || []; P.needs = r.needs || [];
    S.packages = P.versions;   // New job / Add task offer the versions approved since (review 1.2.15, L2)
    $('#pk-mode').innerHTML = P.singleAdmin ? '⚠ Single-admin mode is on: a SuperAdmin may approve their own versions (shown on each approval)' : '';
    const byPkg = {}; for (const v of P.versions) (byPkg[v.PackageId] ||= []).push(v);
    const rows = Object.keys(byPkg).sort().map(id => {
      const vs = byPkg[id].sort((a, b) => cmpVer(b.Version, a.Version)); const v = vs[0];
      const live = vs.find(x => x.Decision === 'Approved' && x.ValidationState === 'Passed' && !x.Withdrawn);
      // ONE plain status per package (owner 2026-11-29: the columns mixed the newest version with the one that runs):
      // what runs now, and what a newer version waits for
      // what RUNS: the newest approved version that is also ready (a job's values all set); never one that still waits
      const approved = vs.filter(x => x.Decision === 'Approved' && x.ValidationState === 'Passed' && !x.Withdrawn);
      const running = approved.find(x => x.Kind !== 'job' || (needsOf(id, x.Version) || null)?.length === 0);
      const now = v.Withdrawn ? badge('Failed', 'Withdrawn')
        : running ? badge('Succeeded', running.Kind === 'job' ? 'Live' : 'Approved') + ` <span class="mono">${esc(running.Version)}</span>`
        : approved.length ? badge('Warning', 'nothing ready yet') : '<span class="muted">nothing approved yet</span>';
      const newer = running && cmpVer(v.Version, running.Version) <= 0 ? null : v;
      const nd = newer ? needsOf(id, newer.Version) : null;
      const next = !newer || v.Withdrawn ? '<span class="muted">-</span>'
        : `<span class="mono">${esc(newer.Version)}</span> ` + (newer.ValidationState === 'Pending' ? badge('Running', 'being checked')
          : newer.ValidationState === 'Failed' ? badge('Failed', 'failed its check')
          : newer.Decision === 'Approved' ? (nd === null ? badge('Running', 'checking its values') : badge('Warning', `approved, needs input (${nd.length})`))
          : newer.Decision === 'Rejected' ? badge('Failed', 'rejected')
          : newer.Decision === 'Revoked' ? badge('Failed', 'revoked')
          : badge('Warning', 'waits for approval'));
      return `<tr data-pk="${esc(id)}" data-ver="${esc(v.Version)}"><td><b>${esc(id)}</b><div class="muted">${esc(v.Kind)} · ${esc(srcName(v.Source))}</div></td><td>${now}</td><td>${next}</td><td class="muted">${esc(v.SavedBy)}<br>${fmtT(v.SavedUtc)}</td></tr>`;
    });
    $('#pk-table').innerHTML = `<thead><tr><th>Package</th><th>Runs now</th><th>Newer version</th><th>Last saved</th></tr></thead><tbody>${rows.join('') || '<tr><td colspan="4" class="muted">No packages yet</td></tr>'}</tbody>`;
    $('#pk-shared').innerHTML = sharedValuesHtml();
    if (P.open) openPackage(P.open.id, P.open.ver, true);
  } catch (e) { $('#pk-table').innerHTML = `<tbody><tr><td class="muted">${esc(e.message)}</td></tr></tbody>`; }
}
// ---- the package's files: a browser, a compare with another version, "Used by" (ADMIN-UX-1 point 9, owner 2026-12-01:
// "whee can i see the complete lib of scripts in the package"). Every file's text comes with /api/packages/{id}/{version}.
P.cache = {}; P.view = null;
// a saved version never changes, so a version fetched for a compare is kept
const pkFetch = async (id, ver) => P.cache[`${id}@${ver}`] ||= await api(`/api/packages/${encodeURIComponent(id)}/${encodeURIComponent(ver)}`);
// LIVE = the newest approved, checked, not withdrawn version (the compare's default)
const pkLive = id => P.versions.filter(x => x.PackageId === id && x.Decision === 'Approved' && x.ValidationState === 'Passed' && !x.Withdrawn).sort((a, b) => cmpVer(b.Version, a.Version))[0] || null;
const pkManText = d => (d?.files || []).find(f => f.path === 'sit-package.json')?.text || '';
const pkManifest = d => { try { return JSON.parse(pkManText(d) || '{}') || {}; } catch { return {}; } };
const pkSize = n => (n = +n || 0) < 1024 ? `${fmtNum(n)} B` : n < 1048576 ? `${fmtNum(n / 1024, 1)} KB` : `${fmtNum(n / 1048576, 1)} MB`;
const pkList = v => Array.isArray(v) ? v.map(String) : v == null || v === '' ? [] : [String(v)];
const pkUses = m => (Array.isArray(m.uses) ? m.uses : []).map(u => `${u.library} ${u.major}.x`);
const pkVars = m => (Array.isArray(m.variables) ? m.variables : []).map(v => `${v.name}: ${v.type || 'string'}${v.required ? ' (required)' : ''}${v.shared ? ' (shared)' : ''}`);
const pkPills = a => a.length ? a.map(x => `<span class="pill mono">${esc(x)}</span>`).join('') : '<span class="muted">none</span>';
const pkLines = t => String(t ?? '').split(/\r?\n/);
// the jobs whose tasks run a package (also the approval guide's "who picks it up")
const jobTasksOf = id => (S.list?.jobs || []).flatMap(j => (j.tasks || []).filter(t => t.type === 'package' && t.package === id).map(t => ({ j, t })));
// the job package versions whose manifest 'uses' a library (major = null: any major)
const libUsersOf = (id, major, approvedOnly) => P.versions.filter(x => x.Kind === 'job' && !x.Withdrawn && (!approvedOnly || x.Decision === 'Approved') && (() => { try { return (JSON.parse(x.Uses || '[]') || []).some(u => u.library === id && (major == null || +u.major === major)); } catch { return false; } })());
// a line diff (longest common subsequence after the common head and tail): rows of { t: ' ' | '+' | '-', o: old line, n: new line, s }
function pkDiff(a, b) {
  const x = pkLines(a), y = pkLines(b);
  let s = 0; while (s < x.length && s < y.length && x[s] === y[s]) s++;
  let e = 0; while (e < x.length - s && e < y.length - s && x[x.length - 1 - e] === y[y.length - 1 - e]) e++;
  const xm = x.slice(s, x.length - e), ym = y.slice(s, y.length - e), n = xm.length, m = ym.length;
  if (n * m > 4e6) return null;
  const L = Array.from({ length: n + 1 }, () => new Int32Array(m + 1));
  for (let i = n - 1; i >= 0; i--) for (let j = m - 1; j >= 0; j--) L[i][j] = xm[i] === ym[j] ? L[i + 1][j + 1] + 1 : Math.max(L[i + 1][j], L[i][j + 1]);
  const out = [];
  for (let k = 0; k < s; k++) out.push({ t: ' ', o: k + 1, n: k + 1, s: x[k] });
  let i = 0, j = 0;
  while (i < n || j < m) {
    if (i < n && j < m && xm[i] === ym[j]) { out.push({ t: ' ', o: s + i + 1, n: s + j + 1, s: xm[i] }); i++; j++; }
    else if (j < m && (i >= n || L[i][j + 1] >= L[i + 1][j])) { out.push({ t: '+', o: 0, n: s + j + 1, s: ym[j] }); j++; }
    else { out.push({ t: '-', o: s + i + 1, n: 0, s: xm[i] }); i++; }
  }
  for (let k = 0; k < e; k++) out.push({ t: ' ', o: x.length - e + k + 1, n: y.length - e + k + 1, s: x[x.length - e + k] });
  return out;
}
// the search: case-insensitive, every hit marked (escaped piece by piece)
function pkHl(s, q) {
  if (!q) return esc(s);
  const ci = s.toLowerCase().length === s.length, lo = ci ? s.toLowerCase() : s, ql = ci ? q.toLowerCase() : q;
  let out = '', p = 0, k;
  while ((k = lo.indexOf(ql, p)) >= 0) { out += esc(s.slice(p, k)) + '<mark>' + esc(s.slice(k, k + q.length)) + '</mark>'; p = k + q.length; }
  return out + esc(s.slice(p));
}
// this version's files against another version's: added / removed / changed (the tree lists those first)
function pkEntries(d, od) {
  if (!od) return d.files.map(f => ({ path: f.path, f, o: null, st: '' }));
  const om = new Map(od.files.map(f => [f.path, f])), seen = new Set();
  const es = d.files.map(f => { seen.add(f.path); const o = om.get(f.path) || null; return { path: f.path, f, o, st: !o ? 'added' : (o.text !== f.text || o.size !== f.size) ? 'changed' : '' }; });
  for (const o of od.files) if (!seen.has(o.path)) es.push({ path: o.path, f: null, o, st: 'removed' });
  return es;
}
const PK_ST = { added: 'added', removed: 'removed', changed: 'changed' };
function pkTree(es, sel, cmp) {
  const btn = (e, i, full) => `<button type="button" class="pk-fb${e.path === sel ? ' sel' : ''}" data-pkf="${i}" title="${esc(e.path)}"${e.path === sel ? ' aria-current="true"' : ''}>${e.st ? `<span class="pk-st ${e.st}">${PK_ST[e.st]}</span>` : ''}<span class="nm mono">${esc(full ? e.path : e.path.split('/').pop())}</span><span class="muted">${pkSize((e.f || e.o).size)}</span></button>`;
  const parts = [];
  if (cmp) {
    const ch = es.map((e, i) => [e, i]).filter(([e]) => e.st).sort((a, b) => ['added', 'removed', 'changed'].indexOf(a[0].st) - ['added', 'removed', 'changed'].indexOf(b[0].st) || a[0].path.localeCompare(b[0].path));
    parts.push(`<div class="pk-dir">Changed since ${esc(cmp)} (${ch.length})</div>${ch.map(([e, i]) => btn(e, i, true)).join('') || '<div class="pk-dir muted">no file changed</div>'}`);
  }
  const groups = {};
  es.forEach((e, i) => { if (e.st === 'removed') return; const k = e.path.includes('/') ? e.path.slice(0, e.path.lastIndexOf('/') + 1) : ''; (groups[k] ||= []).push([e, i]); });
  for (const k of Object.keys(groups).sort()) parts.push(`<div class="pk-dir">${k ? esc(k) : 'Package root'}</div>${groups[k].sort((a, b) => a[0].path.localeCompare(b[0].path)).map(([e, i]) => btn(e, i, false)).join('')}`);
  return parts.join('');
}
// sit-package.json as a readable summary, above the raw JSON
function pkManHtml(d) {
  const m = pkManifest(d), row = (k, v) => `<tr><td>${k}</td><td>${v}</td></tr>`;
  return `<table class="grid pk-man"><tbody>${[
    row('Kind', esc(m.kind || '-')),
    m.kind === 'library' ? row('Exports', pkPills(pkList(m.exports))) : row('Entry script', m.entry ? `<button type="button" class="linkbtn mono" data-pkgo="${esc(m.entry)}" data-line="0">${esc(m.entry)}</button>` : '<span class="muted">none</span>'),
    row('Runs on', pkPills(pkList(m.runsOn))),
    row('Rights profile', m.profile ? `<span class="mono">${esc(m.profile)}</span>` : '<span class="muted">none</span>'),
    row('Web hosts it may call', pkPills(pkList(m.egress))),
    row('Server reach', pkPills(pkList(m.hostRequires))),
    row('Uses libraries', pkPills(pkUses(m))),
    row('Variables', pkPills(pkVars(m))),
  ].join('')}</tbody></table>
  <details><summary>Raw sit-package.json</summary><pre class="vjson">${esc(pkManText(d))}</pre></details>`;
}
// what changed that matters for security, from sit-package.json: compare version -> this version
function pkSecHtml(od, d, from, to) {
  const a = pkManifest(od), b = pkManifest(d), items = [];
  const set = (label, x, y) => {
    const add = y.filter(v => !x.includes(v)), rem = x.filter(v => !y.includes(v));
    if (add.length) items.push(`<li><b>${label}</b> added: ${pkPills(add)}</li>`);
    if (rem.length) items.push(`<li><b>${label}</b> removed: ${pkPills(rem)}</li>`);
  };
  const one = (label, x, y) => { if ((x || '') !== (y || '')) items.push(`<li><b>${label}</b>: <span class="mono">${esc(x || 'none')}</span> → <span class="mono">${esc(y || 'none')}</span></li>`); };
  set('Runs on', pkList(a.runsOn), pkList(b.runsOn));
  one('Rights profile', a.profile, b.profile);
  set('Web hosts it may call (egress)', pkList(a.egress), pkList(b.egress));
  set('Server reach (hostRequires)', pkList(a.hostRequires), pkList(b.hostRequires));
  set('Uses libraries', pkUses(a), pkUses(b));
  set('Variables', pkVars(a), pkVars(b));
  one('Entry script', a.entry, b.entry);
  return `<div class="card pk-sec"><b>What changed that matters for security</b> <span class="muted">(sit-package.json, ${esc(from)} → ${esc(to)})</span>${items.length ? `<ul>${items.join('')}</ul>`
    : '<p class="muted">Nothing: the run targets, rights profile, web hosts, server reach, libraries and variables are the same.</p>'}</div>`;
}
// "Used by": the jobs whose tasks run this package; for a library, the job packages whose manifest uses it
function pkUsedHtml(id, ver) {
  const meta = P.versions.find(x => x.PackageId === id && x.Version === ver) || {};
  const jobs = ts => ts.map(x => esc(x.j.name || x.j.id) + (x.t.version ? ` <span class="muted mono">(fixed to ${esc(x.t.version)})</span>` : '')).join(', ');
  const noList = S.list ? '' : '<p class="muted">The job list is not loaded yet.</p>';
  if (meta.Kind === 'library') {
    const major = +String(ver).split('.')[0];
    const us = libUsersOf(id, null, false).sort((a, b) => a.PackageId.localeCompare(b.PackageId) || cmpVer(b.Version, a.Version));
    if (!us.length) return `<p class="muted">No job package uses ${esc(id)}.</p>${noList}`;
    const majors = x => { try { return (JSON.parse(x.Uses || '[]') || []).filter(u => u.library === id).map(u => `${u.major}.x`); } catch { return []; } };
    return `${noList}<table class="grid pk-man"><thead><tr><th>Job package</th><th>Version</th><th>Uses</th><th>State</th><th>Jobs that run it</th></tr></thead><tbody>${us.map(x => `<tr><td><button type="button" class="linkbtn" data-pkopen="${esc(x.PackageId)}" data-ver="${esc(x.Version)}">${esc(x.PackageId)}</button></td><td class="mono">${esc(x.Version)}</td><td class="mono">${esc(majors(x).join(', '))}${majors(x).includes(`${major}.x`) ? ' <span class="muted">(this major)</span>' : ''}</td><td>${dstate(x)}</td><td>${jobs(jobTasksOf(x.PackageId)) || '<span class="muted">none</span>'}</td></tr>`).join('')}</tbody></table>`;
  }
  const ts = jobTasksOf(id);
  const mk = meta.Decision === 'Approved' && !meta.Withdrawn && can('SuperAdmin') ? ' <button type="button" class="linkbtn" data-pa="createjob">Create a job from it</button>' : '';   // phase 4
  return ts.length ? `<p>${jobs(ts)}</p>${mk ? `<p class="muted">Another job:${mk}</p>` : ''}` : `<p class="muted">No job in the job list runs ${esc(id)}.${mk}</p>${noList}`;
}
// a finding's "File:Line" opens that file at that line
const pkFileLink = (d, file, line) => {
  const t = esc(file) + (line ? ':' + esc(line) : ''), want = String(file || '').replace(/\\/g, '/').toLowerCase();
  const f = file && (d.files.find(x => x.path === file) || d.files.find(x => x.path.toLowerCase() === want));
  return f ? `<button type="button" class="linkbtn mono" data-pkgo="${esc(f.path)}" data-line="${+line || 0}" title="Open ${esc(f.path)}${line ? ' at line ' + esc(line) : ''}">${t}</button>` : t;
};
async function pkSetCmp(cmp) {
  const V = P.view; if (!V) return;
  V.cmp = cmp; V.od = null; V.full = false;
  if (cmp) {
    $('#pk-sec').innerHTML = `<p class="muted">Loading ${esc(cmp)}…</p>`;
    try { V.od = await pkFetch(V.id, cmp); } catch (e) { toast(esc(e.message), 'bad'); V.cmp = ''; }
  }
  if (P.view !== V || !$('#pk-text')) return;   // another version was opened meanwhile
  $('#pk-cmp').value = V.cmp;
  V.es = pkEntries(V.d, V.od);
  $('#pk-sec').innerHTML = V.od ? pkSecHtml(V.od, V.d, V.cmp, V.ver) : '';
  pkShow();
}
// the selected file, with line numbers (or its changes against the compare version)
function pkShow() {
  const V = P.view, box = $('#pk-text'); if (!V || !box) return;
  const e = V.es.find(x => x.path === V.path) || V.es.find(x => x.f) || V.es[0];
  V.path = e?.path || null;
  $('#pk-tree').innerHTML = pkTree(V.es, V.path, V.cmp);
  const diff = !!V.od && V.show === 'diff';
  $$('#pk-show [data-pkshow]').forEach(b => { b.classList.toggle('active', b.dataset.pkshow === (diff ? 'diff' : 'file')); b.disabled = !V.od; });
  box.classList.toggle('wrap', !!V.wrap);
  if (!e) { $('#pk-cur').textContent = ''; box.innerHTML = '<p class="muted pk-gap">This version has no files.</p>'; return; }
  $('#pk-cur').textContent = e.path + (e.st ? ` (${PK_ST[e.st]} since ${V.cmp})` : '');
  const q = V.q || '', ln = n => `<span class="ln">${n || ''}</span>`;
  const cur = e.f ? e.f.text : null, old = e.o ? e.o.text : null;
  let html = '', note = '';
  const plain = (text, cls) => pkLines(text).map((s, i) => `<div class="l${cls ? ' ' + cls : ''}" data-n="${i + 1}">${ln(i + 1)}<span class="tx">${pkHl(s, q) || ' '}</span></div>`).join('');
  if (diff && e.st) {
    if ((e.f && cur == null) || (e.o && old == null)) note = 'Not a text file: it changed, its text cannot be compared here.';
    else if (e.st === 'added') { note = `New in ${V.ver}.`; html = plain(cur, 'd-add'); }
    else if (e.st === 'removed') { note = `Removed: it was in ${V.cmp} only.`; html = plain(old, 'd-del'); }
    else {
      const rows = pkDiff(old, cur);
      if (!rows) note = 'Too large to compare here. Open it with File.';
      else {
        // the changes with 3 lines around them; the unchanged runs are folded (Show all unfolds them)
        const keep = new Uint8Array(rows.length);
        rows.forEach((r, i) => { if (r.t !== ' ') for (let k = Math.max(0, i - 3); k <= Math.min(rows.length - 1, i + 3); k++) keep[k] = 1; });
        const out = []; let gap = 0;
        const flush = () => { if (gap) out.push(`<div class="pk-gap">⋯ ${gap} unchanged line${gap === 1 ? '' : 's'} <button type="button" class="linkbtn" data-pkx>Show all</button></div>`); gap = 0; };
        rows.forEach((r, i) => {
          if (!V.full && !keep[i]) { gap++; return; }
          flush();
          out.push(`<div class="l${r.t === '+' ? ' d-add' : r.t === '-' ? ' d-del' : ''}" data-n="${r.n || ''}">${ln(r.o)}${ln(r.n)}<span class="sg">${r.t}</span><span class="tx">${pkHl(r.s, q) || ' '}</span></div>`);
        });
        flush(); html = out.join('');
      }
    }
  } else if (cur == null && old == null) note = `Not a text file (${pkSize((e.f || e.o).size)}).`;
  else {
    if (diff) note = `Unchanged since ${V.cmp}.`;
    else if (!e.f) note = `Removed: this is the file as it was in ${V.cmp}.`;
    html = plain(cur ?? old, '');
  }
  box.innerHTML = (note ? `<div class="pk-gap">${esc(note)}</div>` : '') + html;
  // the search: every line with a hit is marked; Enter goes to the next one
  const hits = q ? $$('.l', box).filter(l => l.querySelector('mark')) : [];
  hits.forEach(l => l.classList.add('hit'));
  $('#pk-find-n').textContent = q ? `${hits.length} line${hits.length === 1 ? '' : 's'}` : '';
  if (V.line) {
    const t = box.querySelector(`.l[data-n="${V.line}"]`);
    if (t) { t.classList.add('target'); box.scrollTop = t.offsetTop - box.clientHeight / 3; }
    V.line = 0;
  }
}
function pkGoHit(dir) {
  const box = $('#pk-text'), hits = $$('.l.hit', box); if (!hits.length) return;
  const V = P.view; V.hi = ((V.hi ?? -1) + dir + hits.length) % hits.length;
  hits.forEach(h => h.classList.remove('target')); hits[V.hi].classList.add('target');
  box.scrollTop = hits[V.hi].offsetTop - box.clientHeight / 3;
}
function pkOpenFile(path, line) {
  const V = P.view; if (!V) return;
  V.path = path; V.show = 'file'; V.line = line || 0;
  pkShow(); $('#pk-files')?.scrollIntoView({ behavior: 'smooth', block: 'start' });
}
// set up the browser for the version just opened; a refresh of the same version keeps the file, compare and search
function pkBrowser(id, ver, d, keep) {
  const prev = P.view?.id === id ? P.view : null, same = keep && prev?.ver === ver;
  const live = pkLive(id), others = P.versions.filter(x => x.PackageId === id && x.Version !== ver).sort((a, b) => cmpVer(b.Version, a.Version));
  const cmp = same ? prev.cmp : live && live.Version !== ver ? live.Version : '';
  P.view = { id, ver, d, cmp: '', od: null, es: [], path: prev?.path || pkManifest(d).entry || d.files[0]?.path, show: same ? prev.show : 'diff', q: same ? prev.q : '', wrap: prev?.wrap || false, line: 0, hi: -1, full: false };
  $('#pk-cmp').innerHTML = `<option value="">nothing (show the files)</option>${others.map(x => `<option value="${esc(x.Version)}">${esc(x.Version)}${live && x.Version === live.Version ? ' (live)' : ''}${x.Withdrawn ? ' (withdrawn)' : x.Decision ? ` (${esc(x.Decision.toLowerCase())})` : ''}</option>`).join('')}`;
  $('#pk-cmp').value = cmp; $('#pk-find').value = P.view.q; $('#pk-wrap').checked = P.view.wrap;
  $('#pk-cmp-note').textContent = live && live.Version === ver ? 'This is the live version.' : live ? '' : 'No version is live.';
  $('#pk-cmp').onchange = () => pkSetCmp($('#pk-cmp').value);
  $('#pk-find').oninput = () => { P.view.q = $('#pk-find').value; P.view.hi = -1; pkShow(); };
  $('#pk-find').onkeydown = ev => { if (ev.key === 'Enter') { ev.preventDefault(); pkGoHit(ev.shiftKey ? -1 : 1); } };
  $('#pk-wrap').onchange = () => { P.view.wrap = $('#pk-wrap').checked; $('#pk-text').classList.toggle('wrap', P.view.wrap); };
  return pkSetCmp(cmp);
}
async function pkCopy() {
  const V = P.view, e = V?.es.find(x => x.path === V.path); const t = e && (e.f ? e.f.text : e.o?.text);
  if (t == null) return toast('Nothing to copy: not a text file', 'bad');
  try { await navigator.clipboard.writeText(t); toast(`${esc(e.path)} copied.`, 'ok', 2500); } catch { toast('The browser did not allow the copy', 'bad'); }
}
async function openPackage(id, ver, quiet = false) {
  try {
    const d = await api(`/api/packages/${encodeURIComponent(id)}/${encodeURIComponent(ver)}`);
    P.open = { id, ver, d };
    const v = d.version, meta = P.versions.find(x => x.PackageId === id && x.Version === ver) || {};
    const findings = (() => { try { return JSON.parse(v.ValidationFindings || '[]'); } catch { return []; } })();
    const allVers = P.versions.filter(x => x.PackageId === id).sort((a, b) => cmpVer(b.Version, a.Version));
    const mine = (v.SavedBy || '').toLowerCase() === (S.me?.upn || '').toLowerCase();
    $('#pk-detail').classList.remove('hidden');
    $('#pk-detail').innerHTML = `
      <div class="bar"><h3>${esc(id)} <select id="pk-ver" data-ss>${allVers.map(x => `<option ${x.Version === ver ? 'selected' : ''}>${esc(x.Version)}</option>`).join('')}</select></h3><span class="grow"></span>
        <button data-pa="edit" class="dev-only" ${meta.Source && meta.Source !== 'portal' ? `disabled title="${esc(srcNote(meta.Source))}"` : ''}>✎ New version…</button>
        ${meta.Kind === 'job' && meta.Decision === 'Approved' && v.ValidationState === 'Passed' && !meta.Withdrawn ? '<button data-pa="createjob" class="primary admin-only">＋ Create job from this package</button>' : ''}
        ${meta.Kind === 'job' && !meta.Decision && !meta.Withdrawn ? `<button data-pa="testrun" class="dev-only" ${testRunWhy(v, meta, pkManifest(d)) ? `disabled title="${esc(testRunWhy(v, meta, pkManifest(d)))}"` : ''}>▶ Test run…</button>` : ''}
        <button data-pa="Approved" class="primary admin-only" ${v.ValidationState !== 'Passed' || meta.Withdrawn ? 'disabled' : ''}>✓ Approve</button>
        <button data-pa="Rejected" class="admin-only">✗ Reject</button>
        <button data-pa="Revoked" class="admin-only" ${meta.Decision !== 'Approved' ? 'disabled' : ''}>⦸ Revoke</button>
        <button data-pa="withdraw" class="danger admin-only" ${meta.Withdrawn ? 'disabled' : ''}>Withdraw package</button>
        <button class="ghost" data-pa="close">✕</button></div>
      ${srcNote(meta.Source) ? `<p class="muted">${esc(srcNote(meta.Source))}</p>` : ''}
      <p>${vstate(v)} ${dstate(meta)} <span class="muted">saved by ${esc(v.SavedBy)}${mine ? ' (you - a second SuperAdmin approves)' : ''}</span></p>
      <p class="muted mono" title="The approval is bound to exactly this hash">Package hash ${esc(v.PackageHash)}</p>
      ${findings.length ? `<table class="grid"><thead><tr><th>Level</th><th>Rule</th><th>Finding</th><th>File</th></tr></thead><tbody>${findings.map(f => `<tr><td>${f.Level === 'block' ? badge('Failed', 'blocks') : badge('Warning', 'warning')}</td><td class="mono">${esc(f.Rule)}</td><td>${esc(f.Message)}</td><td class="mono muted">${pkFileLink(d, f.File, f.Line)}</td></tr>`).join('')}</tbody></table>` : v.ValidationState === 'Passed' ? '<p class="muted">No findings.</p>' : ''}
      <h4 id="pk-files">Files <span class="muted">(${d.files.length} file${d.files.length === 1 ? '' : 's'}, ${pkSize(d.files.reduce((s, f) => s + (+f.size || 0), 0))})</span></h4>
      ${pkManHtml(d)}
      <div class="bar"><label class="tog" for="pk-cmp">Compare with</label><select id="pk-cmp"></select><span class="muted" id="pk-cmp-note"></span></div>
      <div id="pk-sec"></div>
      <div class="pk-browser">
        <nav class="pk-tree" id="pk-tree" aria-label="The files in this version"></nav>
        <div class="pk-view">
          <div class="bar"><b class="mono" id="pk-cur"></b><span class="grow"></span>
            <span class="pk-seg" id="pk-show"><button type="button" data-pkshow="diff">Changes</button><button type="button" data-pkshow="file">File</button></span>
            <input type="search" id="pk-find" placeholder="Search in file" aria-label="Search in file"><span class="muted" id="pk-find-n"></span>
            <label class="tog"><input type="checkbox" id="pk-wrap"> Wrap</label>
            <button type="button" data-pkcopy>Copy</button></div>
          <div class="pk-code" id="pk-text" tabindex="0" aria-label="The selected file (read-only)"></div>
        </div>
      </div>
      <h4>Used by</h4><div id="pk-used">${pkUsedHtml(id, ver)}</div>
      <h4>Variables</h4>${variablesHtml(id, ver, pkManifest(d))}
      <h4>Decisions</h4>
      <table class="grid"><tbody>${d.decisions.map(x => `<tr><td>${dstate({ Decision: x.Decision, SingleAdmin: x.SingleAdmin })}</td><td>${esc(x.DecidedBy)}</td><td class="muted">${fmtT(x.DecidedUtc)}</td><td class="muted">${x.Mfa ? 'MFA' : ''}</td><td>${esc(x.Reason || '')}</td></tr>`).join('') || '<tr><td class="muted">None yet</td></tr>'}</tbody></table>`;
    pkBrowser(id, ver, d, quiet);
    $('#pk-ver').onchange = () => openPackage(id, $('#pk-ver').value);
    if (!quiet) $('#pk-detail').scrollIntoView({ behavior: 'smooth' });
  } catch (e) { toast(esc(e.message), 'bad'); }
}
// what the approver sees before approving: who picks the version up, what it still needs, every warning to tick off
function approvalGuide(id, ver, v) {
  const meta = P.versions.find(x => x.PackageId === id && x.Version === ver) || {};
  let findings = []; try { findings = JSON.parse(v.ValidationFindings || '[]'); } catch { }
  const warns = findings.filter(f => f.Level === 'warn');
  const parts = [];
  // 1. who picks it up
  if (meta.Kind === 'library') {
    const major = +String(ver).split('.')[0];
    const users = libUsersOf(id, major, true);
    parts.push(users.length ? `<p><b>Jobs that use ${esc(id)} ${major}.x:</b> ${users.map(x => esc(`${x.PackageId} ${x.Version}`)).join(', ')}. Each takes this version only when you approve that job again.</p>`
      : `<p><b>Jobs:</b> no approved job uses ${esc(id)} ${major}.x yet.</p>`);
  } else {
    const tasks = jobTasksOf(id);
    const pinned = tasks.filter(x => x.t.version && x.t.version !== ver), takes = tasks.filter(x => !x.t.version || x.t.version === ver);
    parts.push(tasks.length ? `<p><b>Jobs that run ${esc(id)}:</b> ${takes.map(x => esc(x.j.name || x.j.id)).join(', ') || 'none'}${takes.length ? ' - they run this version from their next run when it is the newest ready one' : ''}.${pinned.length ? ` Fixed to another version, so unchanged: ${pinned.map(x => esc(`${x.j.name || x.j.id} (${x.t.version})`)).join(', ')}.` : ''}</p>`
      : `<p><b>Jobs:</b> no job in the job list runs ${esc(id)} yet.</p>`);
  }
  // 2. what it still needs (worked out by the worker for every passed version)
  const need = needsOf(id, ver);
  parts.push(need === null ? '<p><b>Needs input:</b> <span class="muted">not checked yet - the worker checks it within a minute of the save</span></p>'
    : need.length ? `<p><b>Still needs</b> (it waits until these are set; the newest ready version keeps running): ${need.map(n => esc(`${n.Name}: ${n.Reason}`)).join('; ')}</p>`
    : '<p><b>Needs input:</b> nothing - it is ready to run.</p>');
  // 3. every warning, ticked off by the approver and recorded with the approval
  if (warns.length) parts.push(`<p><b>Tick off each warning</b> (recorded with the approval):</p>${warns.map((w, i) => `<label class="tog" style="display:block"><input type="checkbox" class="pk-ack" data-i="${i}"> <span class="mono">${esc(w.Rule)}</span> ${esc(w.Message)} <span class="muted mono">${esc(w.File || '')}${w.Line ? ':' + esc(w.Line) : ''}</span></label>`).join('')}`);
  return { html: `<div class="card">${parts.join('')}</div>`, warns };
}
async function decide(decision) {
  const { id, ver, d } = P.open; const v = d.version;
  const mine = (v.SavedBy || '').toLowerCase() === (S.me?.upn || '').toLowerCase();
  const single = decision === 'Approved' && mine && P.singleAdmin;
  let uses = []; try { uses = (JSON.parse(v.Manifest || '{}').uses || []).map(u => `${u.library} ${u.major}.x`); } catch { }
  const libNote = decision === 'Approved' && uses.length ? `<p>It uses ${esc(uses.join(', '))}. The library versions approved now are recorded with this approval, and a run uses no other: a library version approved later is used only after you approve this version again.</p>` : '';
  // the guided approval (design review 2026-11-28, lifecycle 3 + 4): who picks it up, what it still needs, the warnings
  const guide = decision === 'Approved' ? approvalGuide(id, ver, v) : { html: '', warns: [] };
  const runsWith = decision === 'Approved' ? await runsWithHtml(v) : '';   // ADMIN-UX-1 phase 3: the rights it gets in Azure
  const ok = await dialog(`${decision === 'Approved' ? 'Approve' : decision === 'Rejected' ? 'Reject' : 'Revoke'} ${id} ${ver}`,
    `<p>Package hash <span class="mono">${esc(v.PackageHash)}</span></p>${decision === 'Approved' ? '<p>Approving lets every server that opted in run exactly this version.</p>' : ''}${runsWith}${libNote}${guide.html}
     ${single ? '<p>⚠ You saved this version. Single-admin mode is on, so you may approve it yourself: the approval is marked as a single-admin approval.</p>' : ''}
     <input id="pk-reason" style="width:100%" placeholder="Reason${decision === 'Approved' ? ' (optional)' : ''}">`, decision === 'Approved' ? 'Approve' : 'Save');
  if (!ok) return;
  if (guide.warns.length && $$('.pk-ack').some(c => !c.checked)) { toast('Tick off every warning to approve (each one is recorded with the approval)', 'bad'); return; }
  try {
    await api(`/api/packages/${encodeURIComponent(id)}/${encodeURIComponent(ver)}/decision`, { method: 'POST', body: JSON.stringify({ decision, packageHash: v.PackageHash, reason: $('#pk-reason')?.value || '', singleAdmin: single,
      acknowledged: guide.warns.map(w => ({ Rule: w.Rule, File: w.File || '', Line: +w.Line || 0 })) }) });
    toast(`${esc(id)} ${esc(ver)}: ${esc(decision)}`, 'ok'); loadPackages();
  } catch (e) { toast(esc(e.message), 'bad', 12000); }
}
// the editor: the manifest's fields + the files as text; the portal writes the files list and the hashes
function bumpPatch(v) { const p = (v || '0.9.9').split('.').map(Number); p[2]++; return p.join('.'); }
async function editorDlg(base, fresh = false) {
  const isNewVer = !!base && !fresh;
  const m = base?.manifest || { id: '', version: '1.0.0', kind: 'job', entry: '', runsOn: ['server'], limits: { timeoutMinutes: 60, concurrency: 'skip' }, variables: [] };
  const files = (base?.files || [{ path: 'Main.ps1', text: "[CmdletBinding()]\nparam()\n\nWrite-Output 'hello'\n" }]).filter(f => f.path !== 'sit-package.json');
  const fileRow = (f, i) => `<div class="pk-f" data-i="${i}"><input class="pk-path mono" value="${esc(f.path)}" style="width:60%"> <button class="ghost pk-del" type="button">remove</button><textarea class="pk-src mono" rows="12" style="width:100%" spellcheck="false">${esc(f.text ?? '')}</textarea></div>`;
  const html = `<div class="form">
    <label>Package id <input id="pe-id" class="mono" value="${esc(m.id)}" ${isNewVer ? 'readonly' : ''} placeholder="get-report"></label>
    <label>Version <input id="pe-ver" class="mono" value="${esc(isNewVer ? bumpPatch(base.version) : m.version)}"></label>
    <label>Kind <select id="pe-kind"><option ${m.kind === 'job' ? 'selected' : ''}>job</option><option ${m.kind === 'library' ? 'selected' : ''}>library</option></select></label>
    <label>Exports (library, comma-separated) <input id="pe-exports" class="mono" value="${esc((m.exports || []).join(', '))}"></label>
    <label>Runs on <label class="tog"><input type="checkbox" id="pe-server" ${(m.runsOn || []).includes('server') ? 'checked' : ''}> server</label><label class="tog"><input type="checkbox" id="pe-container" ${(m.runsOn || []).includes('container') ? 'checked' : ''}> container</label></label>
    <label>Timeout (minutes) <input id="pe-timeout" class="num" value="${esc(m.limits?.timeoutMinutes ?? 60)}"></label>
    <label>Web hosts it may call (comma-separated) <input id="pe-egress" class="mono" value="${esc((m.egress || []).join(', '))}" placeholder="graph.microsoft.com"></label>
    ${mfFormHtml(m)}
    <h4>Files</h4><div id="pe-files">${files.map(fileRow).join('')}</div><button type="button" id="pe-add" class="ghost">＋ Add file</button></div>`;
  // the manifest as a form (phase 4): the naming rules are checked as the person types; a broken name keeps it open
  const p = dialog(isNewVer ? `New version of ${m.id}` : 'New package', html, 'Save version', async () => mfProblems().filter(x => !/a warning in the check/.test(x))[0] || null);
  $('#dlg-body').closest('.modal-box').classList.add('wide');
  mfWire(m.entry || files.find(f => /\.ps1$/i.test(f.path))?.path || '');
  $('#pe-add').onclick = () => $('#pe-files').insertAdjacentHTML('beforeend', fileRow({ path: 'New.ps1', text: '' }, $$('.pk-f').length));
  $('#pe-files').onclick = e => { if (e.target.closest('.pk-del')) e.target.closest('.pk-f').remove(); };
  if (!await p) { $('#dlg-body').closest('.modal-box').classList.remove('wide'); return; }
  $('#dlg-body').closest('.modal-box').classList.remove('wide');
  const list = s => s.split(',').map(x => x.trim()).filter(Boolean);
  const vars = mfReadVars(), prm = mfReadParams();
  const kind = $('#pe-kind').value;
  const man = { ...m, id: $('#pe-id').value.trim(), version: $('#pe-ver').value.trim(), kind, runsOn: [$('#pe-server').checked && 'server', $('#pe-container').checked && 'container'].filter(Boolean), variables: vars };
  delete man.files; delete man.parameters; delete man.supportsDryRun;
  if (kind === 'job') { man.entry = $('#pe-entry').value.trim(); man.limits = { ...(m.limits || {}), timeoutMinutes: Number($('#pe-timeout').value) || 60 }; delete man.exports; if (prm.length) man.parameters = prm; if ($('#pe-dry').checked) man.supportsDryRun = true; }
  else { delete man.entry; man.exports = list($('#pe-exports').value); }
  if ($('#pe-profile').value.trim()) man.profile = $('#pe-profile').value.trim(); else delete man.profile;
  const eg = list($('#pe-egress').value); if (eg.length) man.egress = eg; else delete man.egress;
  const fl = $$('.pk-f', document).map(x => ({ path: x.querySelector('.pk-path').value.trim(), text: x.querySelector('.pk-src').value }));
  await savePackage({ manifest: man, files: fl });
}
async function savePackage(body) {
  try {
    const r = await api('/api/packages', { method: 'POST', body: JSON.stringify(body) });
    toast(`${esc(r.id)} ${esc(r.version)} saved - checking it now`, 'ok');
    P.open = { id: r.id, ver: r.version }; await loadPackages();
    for (let i = 0; i < 12; i++) { await sleep(5000); const v = P.versions.find(x => x.PackageId === r.id && x.Version === r.version); if (v && v.ValidationState !== 'Pending') break; await loadPackages(); }
    pkFollowLater(r.id, r.version);   // NO-SILENT-ACTION-1: a check that takes longer is followed in the background to its result
  } catch (e) { toast(esc(e.message), 'bad', 15000); }
}
$('#pk-table').onclick = e => { const tr = e.target.closest('tr[data-pk]'); if (tr) openPackage(tr.dataset.pk, tr.dataset.ver); };
$('#pk-refresh').onclick = loadPackages;
$('#pk-new').onclick = () => editorDlg(null);
$('#pk-upload').onclick = () => $('#pk-file').click();
$('#pk-file').onchange = async e => {
  const f = e.target.files[0]; e.target.value = ''; if (!f) return;
  if (f.size > 10 * 1024 * 1024) return toast('The file is larger than 10 MB', 'bad');
  if (/\.zip$/i.test(f.name)) {
    const b = new Uint8Array(await f.arrayBuffer()); let s = ''; for (let i = 0; i < b.length; i += 0x8000) s += String.fromCharCode(...b.subarray(i, i + 0x8000));
    return savePackage({ zipBase64: btoa(s) });
  }
  // one script: open the editor with it (the customer never writes a manifest)
  const id = f.name.replace(/\.ps1$/i, '').replace(/([a-z0-9])([A-Z])/g, '$1-$2').replace(/[^A-Za-z0-9-]/g, '-').toLowerCase().replace(/^-+|-+$/g, '');
  editorDlg({ manifest: { id, version: '1.0.0', kind: 'job', entry: f.name, runsOn: ['server'], limits: { timeoutMinutes: 60, concurrency: 'skip' }, variables: [] }, files: [{ path: f.name, text: await f.text() }] }, true);
};
$('#pk-detail').onclick = async e => {
  // the file browser: a file in the tree, a finding's File:Line, Changes / File, Show all, Copy, a job package in Used by
  const t = e.target.closest('[data-pkf],[data-pkgo],[data-pkshow],[data-pkx],[data-pkcopy],[data-pkopen]');
  if (t && P.view) {
    if (t.dataset.pkf != null) { P.view.path = P.view.es[+t.dataset.pkf]?.path; P.view.line = 0; P.view.hi = -1; pkShow(); }
    else if (t.dataset.pkgo != null) pkOpenFile(t.dataset.pkgo, +t.dataset.line || 0);
    else if (t.dataset.pkshow) { P.view.show = t.dataset.pkshow; pkShow(); }
    else if (t.dataset.pkx != null) { P.view.full = true; pkShow(); }
    else if (t.dataset.pkcopy != null) pkCopy();
    else if (t.dataset.pkopen) openPackage(t.dataset.pkopen, t.dataset.ver);
    return;
  }
  const a = e.target.closest('[data-pa]')?.dataset.pa; if (!a || !P.open) return;
  if (a === 'close') { P.open = null; $('#pk-detail').classList.add('hidden'); return; }
  if (a === 'edit') { const d = P.open.d; const mf = d.files.find(f => f.path === 'sit-package.json'); let man = {}; try { man = JSON.parse(mf?.text || '{}'); } catch { } return editorDlg({ manifest: man, files: d.files.filter(f => f.text != null), version: d.version.Version }); }
  if (a === 'withdraw') {
    if (!await confirmDlg(`Withdraw ${esc(P.open.id)}?`, 'No server runs it again, it gets no new version, and this cannot be undone.')) return;
    try { await api(`/api/packages/${encodeURIComponent(P.open.id)}/withdraw`, { method: 'POST', body: '{}' }); toast('Withdrawn', 'ok'); loadPackages(); } catch (e2) { toast(esc(e2.message), 'bad'); }
    return;
  }
  if (a === 'createjob') return createJobFromPackage(P.open.id, P.open.ver, P.open.d);   // phase 4
  if (a === 'testrun') return testRunDlg();
  decide(a);
};

// ---------------------------------------------------------------- PACKAGES: variables + "needs input" (part 4)
const valOf = (scope, name) => (P.values || []).find(x => x.Scope === scope && x.Name === name);
const decodeVal = r => { if (!r || r.Value == null) return null; try { return JSON.parse(r.Value); } catch { return null; } };
const needsOf = (id, ver) => { const n = (P.needs || []).find(x => x.PackageId === id && x.Version === ver); if (!n) return null; try { return JSON.parse(n.Missing || '[]'); } catch { return null; } };   // unreadable = not checked, never "ready"
// Needs input -> Ready -> Live (the newest ready approved version is the one servers run)
function pkgStatus(id) {
  const vs = P.versions.filter(x => x.PackageId === id && x.Decision === 'Approved' && x.ValidationState === 'Passed' && !x.Withdrawn).sort((a, b) => cmpVer(b.Version, a.Version));
  if (!vs.length || vs[0].Kind !== 'job') return '';
  const live = vs.find(v => (needsOf(id, v.Version) || []).length === 0 && needsOf(id, v.Version) !== null);
  const top = needsOf(id, vs[0].Version);
  if (top === null) return '<span class="muted">checking…</span>';
  if (top.length) return badge('Warning', `Needs input (${top.length})`) + (live ? ` <span class="muted">${esc(live.Version)} live</span>` : '');
  return badge('Succeeded', 'Live');
}
function showVal(type, v) {
  if (v == null) return '<span class="muted">-</span>';
  if (type === 'secretRef') return `<span class="mono">🔑 ${esc(v.vault)}/${esc(v.name)}</span>`;
  if (type === 'connection') return `<span class="mono">${esc(v.kind)} → ${esc(v.target)}${v.profile ? ' (' + esc(v.profile) + ')' : ''}</span>`;
  if (Array.isArray(v)) return esc(v.join(', '));
  return esc(String(v));
}
function variablesHtml(id, ver, manifest) {
  const vars = manifest?.variables || [];
  const missing = needsOf(id, ver) || [];
  if (!vars.length && !missing.length) return '<p class="muted">This version declares no variables.</p>';
  const rows = vars.map(v => {
    const shared = v.shared || /^Customer\./.test(v.name); const scope = shared ? '#customer' : id;
    const r = valOf(scope, v.name); const type = v.type || r?.Type || 'string';
    const miss = missing.find(m => m.Name === v.name);
    return `<tr><td class="mono">${esc(v.name)}${shared ? ' <span class="muted">(shared)</span>' : ''}</td><td class="muted">${esc(type)}${v.enum ? ' ' + esc(v.enum) : ''}${v.required ? ' · required' : ''}</td>
      <td>${showVal(type, decodeVal(r))}${r == null && v.default != null ? ` <span class="muted">default ${esc(JSON.stringify(v.default))}</span>` : ''}</td>
      <td>${miss ? badge('Warning', miss.Reason) : (needsOf(id, ver) ? badge('Succeeded', 'ok') : '')}</td>
      <td><button class="ghost admin-only" data-setvar="${esc(JSON.stringify({ scope, name: v.name, type, enum: v.enum || null, choices: v.choices || null }))}">Set…</button></td></tr>`;
  });
  const libMiss = missing.filter(m => !vars.some(v => v.name === m.Name));
  return `<table class="grid"><thead><tr><th>Variable</th><th>Type</th><th>Value</th><th>Status</th><th></th></tr></thead><tbody>${rows.join('')}
    ${libMiss.map(m => `<tr><td class="mono">${esc(m.Name)} <span class="muted">(${esc(m.Scope)})</span></td><td class="muted">${esc(m.Type)}</td><td></td><td>${badge('Warning', m.Reason)}</td><td>${m.Type !== 'library' ? `<button class="ghost admin-only" data-setvar="${esc(JSON.stringify({ scope: m.Scope, name: m.Name, type: m.Type }))}">Set…</button>` : ''}</td></tr>`).join('')}</tbody></table>`;
}
async function setVarDlg(d) {
  const cur = decodeVal(valOf(d.scope, d.name));
  const enumVals = d.type === 'enum' && d.enum ? (decodeVal(valOf('#enum', d.enum)) || []) : null;
  let field;
  switch (d.type) {
    case 'bool': field = `<select id="sv-v" data-ss><option value="true" ${cur === true ? 'selected' : ''}>Yes</option><option value="false" ${cur === false ? 'selected' : ''}>No</option></select>`; break;
    case 'enum': field = enumVals?.length ? `<select id="sv-v" data-ss>${enumVals.map(x => `<option ${x === cur ? 'selected' : ''}>${esc(x)}</option>`).join('')}</select>` : `<p class="muted">The list ${esc(d.enum)} has no values yet - set it under Shared values first.</p><input id="sv-v" class="hidden">`; break;
    case 'choice': field = `<select id="sv-v" data-ss>${(d.choices || []).map(x => `<option ${x === cur ? 'selected' : ''}>${esc(x)}</option>`).join('')}</select>`; break;
    case 'secretRef': field = `<p class="muted">A reference only - the secret stays in Key Vault; the job's own identity reads it when it runs.</p><label>Key Vault <input id="sv-vault" class="mono" value="${esc(cur?.vault || '')}"></label><label>Secret name <input id="sv-name" class="mono" value="${esc(cur?.name || '')}"></label>`; break;
    case 'connection': field = `<label>Kind <select id="sv-kind" data-ss>${['Graph', 'Azure', 'SharePoint', 'KeyVault', 'SQL', 'AD'].map(k => `<option ${cur?.kind === k ? 'selected' : ''}>${k}</option>`).join('')}</select></label><label>Tenant / address <input id="sv-target" class="mono" value="${esc(cur?.target || '')}"></label><label>Rights profile or server <select id="sv-profile" data-ss data-ss-ph="Search the rights profiles and servers">${[['', 'None'], ...[...new Set([...((await rightsProfiles()).profiles || []).map(p => p.name), ...hostList().map(h => h.RowKey || h), ...(cur?.profile ? [cur.profile] : [])])].filter(Boolean).map(n => [n, n])].map(([v, l]) => `<option value="${esc(v)}" ${v === (cur?.profile || '') ? 'selected' : ''}>${esc(l)}</option>`).join('')}</select></label>`; break;
    case 'list': case 'enumList': field = `<textarea id="sv-v" rows="5" style="width:100%" placeholder="one value per line">${esc((cur || []).join('\n'))}</textarea>`; break;
    default: field = `<input id="sv-v" style="width:100%" value="${esc(cur ?? '')}">`;
  }
  const ok = await dialog(`${d.name}`, `<p class="muted">${d.scope === '#customer' ? 'Shared customer value - every package that declares it uses it.' : d.scope === '#enum' ? 'Shared list.' : 'Used by ' + esc(d.scope) + '.'} Type ${esc(d.type)}.</p><div class="form">${field}</div><label class="tog"><input type="checkbox" id="sv-clear"> Clear the value</label>`, 'Save');
  if (!ok) return;
  let value = null;
  if (!$('#sv-clear').checked) {
    switch (d.type) {
      case 'bool': value = $('#sv-v').value === 'true'; break;
      case 'int': value = Number($('#sv-v').value); if (!Number.isInteger(value)) return toast('Not a whole number', 'bad'); break;
      case 'secretRef': value = { vault: $('#sv-vault').value.trim(), name: $('#sv-name').value.trim() }; break;
      case 'connection': value = { kind: $('#sv-kind').value, target: $('#sv-target').value.trim(), profile: $('#sv-profile').value.trim() || undefined }; break;
      case 'list': case 'enumList': value = $('#sv-v').value.split('\n').map(x => x.trim()).filter(Boolean); break;
      default: value = $('#sv-v').value.trim();
    }
  }
  try { await api('/api/packages/values', { method: 'POST', body: JSON.stringify({ scope: d.scope, name: d.name, type: d.type, value }) }); toast(`${esc(d.name)} saved - re-checking the packages`, 'ok'); await loadPackages(); setTimeout(loadPackages, 8000); }
  catch (e) { toast(esc(e.message), 'bad', 12000); }
}
function sharedValuesHtml() {
  const cust = (P.values || []).filter(x => x.Scope === '#customer'), enums = (P.values || []).filter(x => x.Scope === '#enum');
  return `<h4>Shared values</h4><p class="muted">Customer.* values are entered once and used by every package that declares them. Lists (Enum.*) feed the enum variables.</p>
    <table class="grid"><tbody>${[...cust, ...enums].map(r => `<tr><td class="mono">${esc(r.Name)}</td><td class="muted">${esc(r.Type)}</td><td>${showVal(r.Type, decodeVal(r))}</td><td class="muted">${esc(r.UpdatedBy)} ${fmtT(r.UpdatedUtc)}</td><td><button class="ghost admin-only" data-setvar="${esc(JSON.stringify({ scope: r.Scope, name: r.Name, type: r.Type }))}">Set…</button></td></tr>`).join('') || '<tr><td class="muted">None yet</td></tr>'}</tbody></table>
    <div class="bar admin-only"><button class="ghost" id="sv-newcust">＋ Customer value</button><button class="ghost" id="sv-newenum">＋ List (Enum.*)</button></div>`;
}
document.addEventListener('click', async e => {
  const b = e.target.closest('[data-setvar]'); if (b) return setVarDlg(JSON.parse(b.dataset.setvar));
  if (e.target.id === 'sv-newcust') { const n = await promptDlg('New shared customer value', 'Name (Customer.Something)', 'Customer.TenantDomain'); if (n) setVarDlg({ scope: '#customer', name: n, type: 'string' }); }
  if (e.target.id === 'sv-newenum') { const n = await promptDlg('New shared list', 'Name (Enum.Something)', 'Enum.Environment'); if (n) setVarDlg({ scope: '#enum', name: n, type: 'enumList' }); }
});

// ---------------------------------------------------------------- SCHEDULE RULES (ADMIN-UX-1 phase 5)
// Settings > Schedules & what runs (SuperAdmin; the Settings page, SETTINGS-PAGE-1): maintenance windows (one-off and repeating) with a 14-day preview of the runs
// they skip or catch up, named calendars, and extra alert recipients per group. The job panel's Rules tab gets Wait for
// and Finish by. Every change is an edit the agent checks (Test-SitJobList), as everywhere else.
const MAILRX = /^[^@\s]+@[^@\s]+\.[a-z]{2,}$/i, MMDD = /^(0[1-9]|1[0-2])-(0[1-9]|[12]\d|3[01])$/, CALNAME = /^[A-Za-z0-9][A-Za-z0-9 _-]{0,39}$/;
const scopeTxt = w => w.scope === 'all' ? 'Everything' : `${w.scope === 'group' ? 'Group' : 'Server'} ${w.name}`;
function windowWhen(w) {
  const r = w.repeat;
  if (!r) return `${fmtT(w.fromUtc)} - ${fmtT(w.toUtc)}`;
  const tm = `${r.from}-${r.to}${mins(r.to) <= mins(r.from) ? ' (next day)' : ''}`;
  return r.type === 'weekly' ? `Every ${(r.days || []).join(', ')} ${tm}` : `Patch Tuesday${Number(r.offsetDays) ? ` + ${Number(r.offsetDays)} day${Number(r.offsetDays) > 1 ? 's' : ''}` : ''}, ${tm}`;
}
function nextOccurrence(w, from = cphNow()) {
  for (let i = -1; i < 62; i++) { const s = windowStart(w, wallDay(from, i)); if (s && windowEnd(w, s) > from) return s; }
  return null;
}
const modeTxt = w => windowMode(w) === 'catchup' ? 'catch up once at the end' : 'skip';
function maintenanceInfo(mw) {
  return `maintenance window: ${esc(mw.reason || scopeTxt(mw))}${mw.mode === 'catchup' && mw.toWall ? ` · catches up at ${esc(fmtHM(mw.toWall))}` : ''}`;
}
function repeatWindowRow(w, op) {
  const nx = nextOccurrence(w), live = nx && nx <= cphNow();
  return `<tr style="cursor:default"><td>${badge(live ? 'Maintenance' : 'Planned', live ? 'active now' : 'repeating')} ${esc(scopeTxt(w))}</td><td colspan="2">${esc(windowWhen(w))}${nx && !live ? ` <span class="muted">· next ${esc(fmtDT(nx))}</span>` : ''}</td><td>${esc(w.reason || '')}</td><td>${op ? `<a data-mwdel="${esc(w.id)}">Remove</a>` : ''}</td></tr>`;
}
function calNamePick(cur, dis) {
  const names = Object.keys(S.list.rules?.calendars || {}).sort(), hint = depthHint();
  if (!names.length && !cur) return '';
  // an older server refuses a named calendar (review 1.2.16 H1): the pick is disabled with the reason; it keeps the
  // current value, so saving the card never drops a name silently (the server refuses it with the same reason)
  if (hint) return `<label>Named calendar</label><div><select id="cal-name" data-ss disabled><option value="${esc(cur || '')}" selected>${esc(cur || 'None')}</option></select><div class="hint">${esc(hint)}</div></div>`;
  return `<label>Named calendar</label><div><select id="cal-name" data-ss ${dis}><option value="">None - use the settings below</option>${names.map(n => `<option ${n === cur ? 'selected' : ''}>${esc(n)}</option>`).join('')}${cur && !names.includes(cur) ? `<option selected value="${esc(cur)}">${esc(cur)} (missing)</option>` : ''}</select><div class="hint">A named calendar (Settings, Schedules &amp; what runs) decides the public holidays; its extra days off are added to the ones below.</div></div>`;
}
function previewRows(list, days = 14) {
  return maintenancePreview(days, cphNow(), list).sort((a, b) => a.first - b.first).map(p => {
    const j = (list.jobs || []).find(x => x.id === p.job) || { name: p.job }, w = (list.rules?.maintenance || []).find(x => x.id === p.window) || {};
    const eff = p.mode === 'catchup' ? `${badge('Maintenance', `${p.runs} run${p.runs > 1 ? 's' : ''} skipped`)} <span class="muted">caught up once at ${esc(fmtDT(p.catchUpAt))}</span>` : badge('Maintenance', `${p.runs} run${p.runs > 1 ? 's' : ''} skipped`);
    return `<tr style="cursor:default"><td class="time">${esc(fmtDT(p.first))}</td><td><div class="jn">${esc(j.name)}</div><div class="jid">${esc(j.group || '')}</div></td><td>${esc(w.id ? windowWhen(w) : 'new window')}</td><td>${eff}</td></tr>`;
  }).join('');
}
function renderScheduleRules() {
  if (!$('#view-settings')) return;
  // an older server refuses repeating windows, catch-up and set-rules (review 1.2.16 H1): those are disabled with the
  // reason; one-off windows that skip still work
  const hint = depthHint(), r = S.list.rules || {}, ws = (r.maintenance || []).filter(Boolean), adm = can('SuperAdmin') && !hint, op = can('Operator');
  const dh = $('#sr-depth'); if (dh) { dh.textContent = hint ? `Repeating windows, catch-up, calendars and recipients per group: ${hint}` : ''; dh.classList.toggle('hidden', !hint); }
  const ac = $('#sr-add-cal'); if (ac) { ac.disabled = !!hint; ac.title = hint; }
  $('#sr-windows').innerHTML = `<thead><tr><th>Applies to</th><th>When (Copenhagen)</th><th>Mode</th><th>Reason</th><th style="width:90px"></th></tr></thead><tbody>${ws.map(w => `<tr style="cursor:default"><td>${esc(scopeTxt(w))}</td><td>${esc(windowWhen(w))}</td><td>${esc(modeTxt(w))}</td><td>${esc(w.reason || '')}</td><td>${op ? `<a data-srdel="${esc(w.id)}">Remove</a>` : ''}</td></tr>`).join('') || '<tr><td colspan="5" class="muted">No maintenance windows.</td></tr>'}</tbody>`;
  const pv = previewRows(S.list);
  $('#sr-preview').innerHTML = `<thead><tr><th>First run</th><th>Job</th><th>Window</th><th>Effect</th></tr></thead><tbody>${pv || '<tr><td colspan="4" class="muted">No planned run falls in a maintenance window in the next 14 days.</td></tr>'}</tbody>`;
  const cals = r.calendars || {}, used = n => S.list.jobs.filter(j => j.policy?.calendar?.name === n).length;
  $('#sr-cals').innerHTML = `<thead><tr><th>Calendar</th><th>Public holidays</th><th>Extra days off</th><th>Used by</th><th style="width:120px"></th></tr></thead><tbody>${Object.keys(cals).sort().map(n => `<tr style="cursor:default"><td><b>${esc(n)}</b></td><td>${cals[n].holidays === 'dk' ? 'Danish' : 'none'}</td><td class="mono">${esc((cals[n].extraDays || []).join(', '))}</td><td>${used(n)} job${used(n) === 1 ? '' : 's'}</td><td>${adm ? `<a data-srcal="${esc(n)}">Edit</a> · <a data-srcaldel="${esc(n)}">Remove</a>` : ''}</td></tr>`).join('') || '<tr><td colspan="5" class="muted">No named calendars. A job can still set its own holidays and extra days under Rules.</td></tr>'}</tbody>`;
  const gr = r.alerting?.groups || {}, groups = [...new Set([...S.list.jobs.map(j => j.group), ...Object.keys(gr)])].sort();
  $('#sr-groups').innerHTML = `<thead><tr><th>Group</th><th>Also mail</th><th style="width:90px"></th></tr></thead><tbody>${groups.map(g => `<tr style="cursor:default"><td><b>${esc(g)}</b></td><td>${(gr[g]?.to || []).length ? esc(gr[g].to.join(', ')) : '<span class="muted">only the standard recipients</span>'}</td><td>${adm ? `<a data-srgrp="${esc(g)}">Edit</a>` : ''}</td></tr>`).join('')}</tbody>`;
}
// the window form: once / weekly / Patch Tuesday, with a live preview of what it would skip
function windowFromForm() {
  const kind = $('#wd-kind').value, scope = $('#wd-scope').value, w = { scope, name: scope === 'all' ? '' : $('#wd-name').value, mode: $('#wd-mode').value, reason: $('#wd-reason').value.trim() };
  if (kind === 'once') { const f = $('#wd-ofrom').value, t = $('#wd-oto').value; if (!f || !t) return { err: 'Pick a from and a to time.' }; w.fromUtc = wallToUtcIso(f); w.toUtc = wallToUtcIso(t); if (w.toUtc <= w.fromUtc) return { err: 'The window must end after it starts.' }; }
  else {
    const from = $('#wd-from').value, to = $('#wd-to').value; if (!from || !to) return { err: 'Give the from and to times.' };
    w.repeat = kind === 'weekly' ? { type: 'weekly', days: $$('input[name=wd-day]:checked').map(x => x.value), from, to } : { type: 'patchTuesday', offsetDays: Number($('#wd-off').value), from, to };
    if (kind === 'weekly' && !w.repeat.days.length) return { err: 'Pick at least one day.' };
    if (kind !== 'weekly' && !(w.repeat.offsetDays >= 0 && w.repeat.offsetDays <= 7)) return { err: 'Days after Patch Tuesday: 0 to 7.' };
  }
  if (scope !== 'all' && !w.name) return { err: `Choose the ${scope === 'group' ? 'group' : 'server'}.` };
  return { w };
}
async function windowDlg() {
  const wd = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'].map(d => `<label style="width:44px"><input type="checkbox" name="wd-day" value="${d}">${d}</label>`).join('');
  const hint = depthHint(), off = hint ? 'disabled' : '';   // an older server: once + skip only (review 1.2.16 H1)
  const p = dialog('Add maintenance window', `<div class="form" id="wd-form">
    <label>Repeats</label><div><select id="wd-kind" data-ss><option value="once">Once</option><option value="weekly" ${off}>Every week</option><option value="patchTuesday" ${off}>Every month, after Patch Tuesday</option></select>${hint ? `<div class="hint">Repeating windows and catch-up: ${esc(hint)}</div>` : ''}</div>
    <label>Applies to</label><div style="display:flex;gap:6px"><select id="wd-scope"><option value="all">Everything</option><option value="group">Group</option><option value="host">Server</option></select><select id="wd-name" class="hidden" data-ss></select></div>
    <label class="wd-once">From</label><input class="wd-once" id="wd-ofrom" type="datetime-local"><label class="wd-once">To</label><input class="wd-once" id="wd-oto" type="datetime-local">
    <label class="wd-wk">Days</label><div class="days wd-wk">${wd}</div>
    <label class="wd-pt">Days after Patch Tuesday</label><div class="wd-pt"><input id="wd-off" type="number" min="0" max="7" value="0" style="width:80px"><div class="hint">Patch Tuesday is the second Tuesday of the month; 0 = that Tuesday.</div></div>
    <label class="wd-rep">From - to</label><div class="wd-rep" style="display:flex;gap:6px;align-items:center"><input id="wd-from" type="time" value="22:00"><span>to</span><input id="wd-to" type="time" value="02:00"><span class="muted">an end before the start is the next day</span></div>
    <label>Skipped runs</label><div><select id="wd-mode"><option value="skip">Skip them</option><option value="catchup" ${off}>Catch up: run once when the window ends</option></select></div>
    <label>Reason</label><input id="wd-reason" placeholder="e.g. Windows patching"></div>
    <div class="card" style="margin-top:12px"><h4>Next 14 days with this window</h4><table class="grid" id="wd-preview"></table></div>
    <p class="muted">Times are Copenhagen time. Scheduled, chained, retried and caught-up starts are held; run now still works; the watcher stays quiet about held runs.</p>`, 'Add window', async () => {
      const { w, err } = windowFromForm(); if (err) return err;
      return editErr('set-maintenance', ['-'], { window: w });
    });
  const upd = () => {
    const k = $('#wd-kind').value, sc = $('#wd-scope').value, nm = $('#wd-name');
    $$('.wd-once').forEach(e => e.classList.toggle('hidden', k !== 'once')); $$('.wd-rep').forEach(e => e.classList.toggle('hidden', k === 'once'));
    $$('.wd-wk').forEach(e => e.classList.toggle('hidden', k !== 'weekly')); $$('.wd-pt').forEach(e => e.classList.toggle('hidden', k !== 'patchTuesday'));
    nm.classList.toggle('hidden', sc === 'all');
    if (nm.dataset.sc !== sc) { nm.innerHTML = (sc === 'group' ? [...new Set(S.list.jobs.map(j => j.group))].sort() : hostList().filter(h => ['Active', 'Paused'].includes(h.State)).map(h => h.RowKey)).map(o => `<option>${esc(o)}</option>`).join(''); nm.dataset.sc = sc; }
    const { w } = windowFromForm();
    const rows = w ? previewRows({ ...S.list, rules: { ...(S.list.rules || {}), maintenance: [{ ...w, id: '' }] } }) : '';
    $('#wd-preview').innerHTML = `<tbody>${rows || `<tr><td class="muted">${w ? 'No planned run falls in this window in the next 14 days.' : 'Fill in the window to see the runs it holds.'}</td></tr>`}</tbody>`;
  };
  $('#wd-form').addEventListener('input', upd); $('#wd-form').addEventListener('change', upd); upd();
  await p;
}
async function calDlg(name = '') {
  const c = (S.list.rules?.calendars || {})[name] || { holidays: 'dk', extraDays: [] };
  return dialog(name ? `Calendar ${name}` : 'New calendar', `<div class="form">
    <label>Name</label>${name ? `<div><b>${esc(name)}</b></div>` : '<input id="cd-name" placeholder="e.g. Finance">'}
    <label>Public holidays</label><label class="tog"><input type="checkbox" id="cd-dk" ${c.holidays === 'dk' ? 'checked' : ''}> Danish public holidays are days off</label>
    <label>Extra days off</label><div><input id="cd-extra" placeholder="12-24, 12-31, 06-05" value="${esc((c.extraDays || []).join(', '))}"><div class="hint">Month-day, comma separated. They count as days off whether or not Danish holidays are on.</div></div></div>
    <p class="muted">A job picks the calendar under Rules. On a day off its scheduled runs are skipped, and first / last workday move. Times are always Copenhagen time.</p>`, 'Save calendar', async () => {
      const n = name || $('#cd-name').value.trim(), extra = $('#cd-extra').value.split(',').map(x => x.trim()).filter(Boolean);
      if (!CALNAME.test(n)) return 'Name: letters, digits, space, _ and -, at most 40.';
      if (!name && (S.list.rules?.calendars || {})[n]) return `A calendar named ${n} exists already.`;
      const bad = extra.find(d => !MMDD.test(d)); if (bad) return `'${bad}' is not a month-day (MM-DD).`;
      return editErr('set-rules', ['-'], { calendars: { [n]: { holidays: $('#cd-dk').checked ? 'dk' : 'none', extraDays: extra } } });
    });
}
async function groupRcptDlg(g) {
  const cur = S.list.rules?.alerting?.groups?.[g]?.to || [];
  return dialog(`Alert recipients - ${g}`, `<div class="form"><label>Also mail</label><div>${mailSelect('gr-to', cur)}<div class="hint">Every alert about a job in ${esc(g)} also goes to these addresses, besides the standard recipients and the job's own. Empty = none.</div>${infoBtn('alertRecipientsPerGroup')}</div></div>`, 'Save', async () => {
    const to = ssVals('gr-to'), bad = to.find(m => !MAILRX.test(m));
    if (bad) return `'${bad}' is not a mail address.`; if (to.length > 20) return 'At most 20 addresses.';
    return editErr('set-rules', ['-'], { alertingGroups: { [g]: { to } } });
  });
}
$('#view-settings')?.addEventListener('click', async e => {
  const t = e.target, d = t.dataset || {};
  try {
    if (t.closest('#sr-add-window')) return windowDlg();
    if ((t.closest('#sr-add-cal') || d.srcal || d.srcaldel || d.srgrp) && depthHint()) return toast(esc(depthHint()), 'info', 10000);   // review 1.2.16 H1
    if (t.closest('#sr-add-cal')) return calDlg();
    if (d.srdel && await confirmDlg('Remove maintenance window', 'Remove this window? Schedules run normally again.')) return edit('set-maintenance', ['-'], { removeId: d.srdel });
    if (d.srcal) return calDlg(d.srcal);
    if (d.srcaldel && await confirmDlg('Remove calendar', `Remove the calendar <b>${esc(d.srcaldel)}</b>? A calendar still used by a job is refused.`)) return edit('set-rules', ['-'], { calendars: { [d.srcaldel]: null } });
    if (d.srgrp) return groupRcptDlg(d.srgrp);
  } catch (err) { toast(esc(err.message), 'bad', 10000); }
});

// ---- the job panel's Rules tab: Wait for + Finish by --------------------------------------------------------------
// a wait-for cycle (a waits for b, b for a) would block both: refused here and by the agent (Test-SitScheduleRules)
function waitCycle(id, after) {
  const g = new Map(S.list.jobs.map(j => [j.id, (j.policy?.after || []).map(a => a.job)])); g.set(id, after.map(a => a.job));
  const seen = new Set(), stack = [...g.get(id)];
  while (stack.length) { const n = stack.pop(); if (n === id) return true; if (seen.has(n)) continue; seen.add(n); stack.push(...(g.get(n) || [])); }
  return false;
}
function rulesDepthCards(j) {
  // an older server would refuse the whole job list with these (review 1.2.16 H1): read-only, with the reason (nothing
  // can be set while a server is older, so there is nothing to clear either)
  const hint = depthHint(), P = j.policy || {}, op = can('Operator') && !hint, dis = op ? '' : 'disabled', after = P.after || [];
  return (hint ? `<div class="card"><p class="hint">⧗ Wait for, ⏰ Finish by and a named calendar: ${esc(hint)}</p></div>` : '') + rulesDepthBody(j, P, op, dis, after);
}
function rulesDepthBody(j, P, op, dis, after) {
  const ticked = o => after.some(a => a.job === o.id);
  const others = S.list.jobs.filter(o => o.id !== j.id).sort((a, b) => (ticked(b) - ticked(a)) || (a.group + ' ' + a.name).localeCompare(b.group + ' ' + b.name));
  const row = o => { const a = after.find(x => x.job === o.id);
    return `<div class="wf-row" data-job="${esc(o.id)}" data-q="${esc((o.group + ' ' + o.name + ' ' + o.id).toLowerCase())}"><label class="tog"><input type="checkbox" data-f="on" ${a ? 'checked' : ''} ${dis}><span class="muted">${esc(o.group)} ·</span> ${esc(o.name)}</label>
      <select data-f="status" ${dis} aria-label="Needed result"><option value="Succeeded" ${a?.status !== 'Finished' ? 'selected' : ''}>has succeeded</option><option value="Finished" ${a?.status === 'Finished' ? 'selected' : ''}>has finished (any result)</option></select>
      <label class="wf-min">wait at most <input data-f="min" type="number" min="1" max="1440" value="${esc(a?.withinMinutes ?? 60)}" ${dis}> min</label></div>`; };
  return (j.runner === 'cloud' ? '<div class="card"><h4>⧗ Wait for other jobs</h4><p class="muted">Available for jobs on a server. A job in Azure starts at its time.</p></div>' : `<div class="card"><h4>⧗ Wait for other jobs</h4><p class="muted">A scheduled, chained, retried or caught-up start first waits until each ticked job's latest run (from the last 24 hours) has succeeded, or finished with any result. If that does not happen within the minutes given, the run is <b>Blocked</b>: no task starts, it counts as failed and alerts. Run now starts at once.</p>
    <input class="search" id="wf-q" placeholder="Search jobs…" aria-label="Search jobs to wait for"><div class="wf-list" id="wf-list">${others.map(row).join('') || '<p class="muted">No other jobs.</p>'}</div>
    ${op ? `<div class="bar" style="margin-top:8px"><span class="grow"></span><button data-a="p5-clr" data-k="after" class="ghost">Clear</button><button class="primary" data-a="p5-after">Save</button></div>` : ''}</div>`) + `
    <div class="card"><h4>⏰ Finish by</h4><p class="muted">The watcher sends a <b>LATE</b> alert when the day's first planned run has not finished successfully by this time (Copenhagen; the next day when it is earlier than the run). Quiet hours, digest only and the recipients work as for the other alerts.</p>
    <div class="form"><label>Finished by</label><input id="sla-fb" type="time" value="${esc(P.sla?.finishBy || '')}" ${dis}></div>${op ? `<div class="bar" style="margin-top:8px"><span class="grow"></span><button data-a="p5-clr" data-k="sla" class="ghost">Clear</button><button class="primary" data-a="p5-sla">Save</button></div>` : ''}</div>`;
}
$('#dr-body').addEventListener('input', e => {
  if (e.target.id !== 'wf-q') return; const q = e.target.value.trim().toLowerCase();
  $$('#wf-list .wf-row').forEach(r => r.classList.toggle('hidden', !!q && !r.dataset.q.includes(q)));
});
$('#dr-body').addEventListener('click', async e => {
  const a = e.target.closest('button[data-a^="p5-"]'); if (!a) return; const id = S.drawerJob;
  try {
    if (a.dataset.a === 'p5-clr') return drawerSave(edit('set-policy', [id], { policy: { [a.dataset.k]: null } }));
    if (a.dataset.a === 'p5-sla') { const fb = $('#sla-fb').value; if (!fb) return toast('Give the time, or Clear.', 'bad'); return drawerSave(edit('set-policy', [id], { policy: { sla: { finishBy: fb } } })); }
    if (a.dataset.a === 'p5-after') {
      const v = $$('#wf-list .wf-row').filter(r => $('[data-f="on"]', r).checked).map(r => ({ job: r.dataset.job, status: $('[data-f="status"]', r).value, withinMinutes: Number($('[data-f="min"]', r).value) }));
      const bad = v.find(x => !(x.withinMinutes >= 1 && x.withinMinutes <= 1440)); if (bad) return toast(`Wait for ${esc(jobName(bad.job))}: give 1 to 1440 minutes.`, 'bad', 8000);
      if (v.length > 10) return toast('Wait for at most 10 jobs.', 'bad');
      if (waitCycle(id, v)) return toast('These jobs already wait for this one, directly or through others: both would wait forever.', 'bad', 10000);
      return drawerSave(edit('set-policy', [id], { policy: { after: v.length ? v : null } }));
    }
  } catch (err) { toast(esc(err.message), 'bad', 10000); }
});
// ---------------------------------------------------------------- PACKAGES: from a script to a schedule (ADMIN-UX-1 phase 4)
// owner-approved 2026-12-01 ("i agree to phase 1-5"): Create job from a package, the manifest as a form, dry run, the
// author's test run, "Convert a script". The catalogue tab is NOT approved and not built.
// the manifest's variable types ($SitPackageTypes in src/ScheduleIT/ScheduleIT.Package.ps1 - the Convert suite compares them)
const MF_TYPES = ['string', 'int', 'bool', 'list', 'choice', 'enum', 'connection', 'secretRef'];
// the read-only rights profiles a container package may name (owner-approved 2026-12-01)
const MF_PROFILES = [['', 'no container (server only)'], ['none', 'none - no rights at all'], ['graph-read', 'graph-read - reads Microsoft 365 (Graph)'], ['intune-read', 'intune-read - reads Intune'], ['azure-reader', 'azure-reader - reads Azure'], ['mail-send', 'mail-send - sends mail from one mailbox']];
const MF_VAR_RX = /^[A-Z][A-Za-z0-9]*(\.[A-Z][A-Za-z0-9]*)+$|^[A-Z][A-Za-z0-9]*$/, MF_PARAM_RX = /^[A-Za-z][A-Za-z0-9_]{0,31}$/;
const mfList = s => String(s || '').split(',').map(x => x.trim()).filter(Boolean);
const mfEnums = () => (P.values || []).filter(x => x.Scope === '#enum').map(x => x.Name).sort();
function mfVarRow(v = {}) {
  const t = v.type || 'string', def = v.default == null ? '' : Array.isArray(v.default) ? v.default.join(', ') : String(v.default);
  return `<div class="mf-row mf-var"><input class="mono mf-name" value="${esc(v.name || '')}" placeholder="Area.Name" aria-label="Variable name">
    <select class="mf-type" aria-label="Type">${MF_TYPES.map(x => `<option ${x === t ? 'selected' : ''}>${x}</option>`).join('')}</select>
    <label class="tog"><input type="checkbox" class="mf-req" ${v.required ? 'checked' : ''}> required</label>
    <input class="mf-def" value="${esc(def)}" placeholder="default (optional)" aria-label="Default">
    <input class="mf-desc" value="${esc(v.description || '')}" placeholder="what it is for" aria-label="Description">
    <button type="button" class="ghost mf-del" aria-label="Remove variable">✕</button>
    <div class="mf-more"><select class="mf-enum" aria-label="Shared list"><option value="">list (Enum.*)…</option>${[...new Set([...mfEnums(), v.enum].filter(Boolean))].map(x => `<option ${x === v.enum ? 'selected' : ''}>${esc(x)}</option>`).join('')}</select>
      <input class="mf-choices" value="${esc((v.choices || []).join(', '))}" placeholder="choices, comma-separated" aria-label="Choices">
      <label class="tog"><input type="checkbox" class="mf-shared" ${v.shared ? 'checked' : ''}> shared customer value (Customer.*)</label></div></div>`;
}
function mfParamRow(p = {}) {
  return `<div class="mf-row mf-par"><input class="mono mf-pname" value="${esc(p.name || '')}" placeholder="Mode" aria-label="Parameter name">
    <input class="mf-pvals" value="${esc((p.values || []).join(', '))}" placeholder="allowed values, comma-separated" aria-label="Allowed values">
    <span class="muted">or</span><input class="mono mf-ppat" value="${esc(p.pattern || '')}" placeholder="pattern (regex)" aria-label="Pattern">
    <input class="mf-pdesc" value="${esc(p.description || '')}" placeholder="what it does" aria-label="Description">
    <button type="button" class="ghost mf-del" aria-label="Remove parameter">✕</button></div>`;
}
function mfShowMore(row) {   // only the fields the chosen type uses
  const t = $('.mf-type', row)?.value;
  $('.mf-enum', row)?.classList.toggle('hidden', t !== 'enum'); $('.mf-choices', row)?.classList.toggle('hidden', t !== 'choice');
  const d = $('.mf-def', row); if (d) { d.disabled = t === 'secretRef'; d.placeholder = t === 'secretRef' ? 'a secret has no default' : 'default (optional)'; }
}
function mfReadVars() {
  return $$('#pe-vars .mf-var').map(r => {
    const v = { name: $('.mf-name', r).value.trim(), type: $('.mf-type', r).value };
    if ($('.mf-req', r).checked) v.required = true;
    const d = $('.mf-def', r).value.trim();
    if (d !== '' && v.type !== 'secretRef') v.default = v.type === 'int' && /^-?\d+$/.test(d) ? Number(d) : v.type === 'bool' ? /^(true|yes|1)$/i.test(d) : v.type === 'list' ? mfList(d) : d;
    const ds = $('.mf-desc', r).value.trim(); if (ds) v.description = ds;
    if (v.type === 'enum') v.enum = $('.mf-enum', r).value;
    if (v.type === 'choice') v.choices = mfList($('.mf-choices', r).value);
    if ($('.mf-shared', r).checked) v.shared = true;
    return v;
  }).filter(v => v.name);
}
function mfReadParams() {
  return $$('#pe-params .mf-par').map(r => {
    const p = { name: $('.mf-pname', r).value.trim() }, vals = mfList($('.mf-pvals', r).value), pat = $('.mf-ppat', r).value.trim(), d = $('.mf-pdesc', r).value.trim();
    if (vals.length) p.values = vals; if (pat) p.pattern = pat; if (d) p.description = d;
    return p;
  }).filter(p => p.name);
}
// the names of the entry script's own param() block (a light read: the package check compares them properly)
function mfEntryParams() {
  const e = $('#pe-entry')?.value, f = $$('.pk-f').find(x => $('.pk-path', x).value.trim() === e), t = f ? $('.pk-src', f).value : '';
  const m = /\bparam\s*\(([\s\S]*?)\)\s*(\r?\n|$)/i.exec(t); return m ? [...m[1].matchAll(/\$([A-Za-z_][A-Za-z0-9_]*)/g)].map(x => x[1]) : [];
}
// the validator's naming rules, checked while the person types (the saved version is checked again by the worker)
function mfProblems() {
  const out = [], kind = $('#pe-kind')?.value, id = $('#pe-id')?.value.trim(), ver = $('#pe-ver')?.value.trim();
  if (!/^[a-z0-9][a-z0-9-]{1,62}$/.test(id || '')) out.push('Package id: 2-63 lower-case letters, digits or dashes.');
  if (!/^(0|[1-9]\d{0,5})\.(0|[1-9]\d{0,5})\.(0|[1-9]\d{0,5})$/.test(ver || '')) out.push('Version: major.minor.patch, e.g. 1.0.0.');
  if (kind === 'job' && !$('#pe-entry')?.value) out.push('A job names its entry script: choose one of its .ps1 files.');
  if (kind === 'job' && $('#pe-container')?.checked && !$('#pe-profile')?.value) out.push('A container job names its rights profile.');
  const seen = new Set();
  for (const v of mfReadVars()) {
    if (!MF_VAR_RX.test(v.name)) out.push(`Variable "${v.name}": PascalCase, Area.Name (e.g. Mail.SenderAddress).`);
    if (seen.has(v.name)) out.push(`Variable "${v.name}" is declared twice.`); seen.add(v.name);
    if (v.shared && !/^Customer\./.test(v.name)) out.push(`Variable "${v.name}": a shared value is a Customer.* name.`);
    if (v.type === 'enum' && !/^Enum\.[A-Z][A-Za-z0-9]*$/.test(v.enum || '')) out.push(`Variable "${v.name}": choose its list (Enum.*).`);
    if (v.type === 'choice' && !(v.choices || []).length) out.push(`Variable "${v.name}": list its choices.`);
    if ((v.description || '').length > 300) out.push(`Variable "${v.name}": the description has at most 300 characters.`);
  }
  const pseen = new Set(), entryPs = mfEntryParams();
  for (const p of (kind === 'job' ? mfReadParams() : [])) {
    if (!MF_PARAM_RX.test(p.name)) out.push(`Run parameter "${p.name}": letters, digits and _ (at most 32), starting with a letter.`);
    if (pseen.has(p.name.toLowerCase())) out.push(`Run parameter "${p.name}" is declared twice.`); pseen.add(p.name.toLowerCase());
    if (!(p.values || []).length && !p.pattern) out.push(`Run parameter "${p.name}": give its allowed values or a pattern.`);
    if ((p.values || []).length && p.pattern) out.push(`Run parameter "${p.name}": allowed values or a pattern, not both.`);
    if ((p.values || []).some(x => /["'`\r\n]/.test(x))) out.push(`Run parameter "${p.name}": no quotes in the allowed values.`);
    if (p.pattern) { try { new RegExp(`^(?:${p.pattern})$`); } catch { out.push(`Run parameter "${p.name}": the pattern is not a valid regular expression.`); } }
    if (entryPs.length && !entryPs.some(x => x.toLowerCase() === p.name.toLowerCase())) out.push(`Run parameter "${p.name}": the entry script's param() has no -${p.name} (a warning in the check).`);
  }
  return out;
}
function mfChecks() { const b = $('#pe-checks'); if (!b) return; const p = mfProblems(); b.innerHTML = p.length ? p.map(x => `<div class="mf-err">✕ ${esc(x)}</div>`).join('') : '<div class="mf-ok">✓ The names follow the rules. The saved version is checked again in full.</div>'; }
function mfEntryOptions(cur) {   // the entry is one of the package's own .ps1 files
  const s = $('#pe-entry'); if (!s) return; const want = cur ?? s.value;
  const ps = $$('.pk-f .pk-path').map(x => x.value.trim()).filter(x => /\.ps1$/i.test(x));
  s.innerHTML = `<option value="">choose…</option>` + ps.map(x => `<option ${x === want ? 'selected' : ''}>${esc(x)}</option>`).join('');
}
// the manifest form's HTML (variables, run parameters, profile, entry, dry run) - editorDlg puts it in its form
function mfFormHtml(m) {
  return `<label>Entry script (job) <select id="pe-entry" class="mono" data-ss></select></label>
    <label>Rights profile (container) <select id="pe-profile" data-ss>${MF_PROFILES.map(([v, l]) => `<option value="${v}" ${v === (m.profile || '') ? 'selected' : ''}>${esc(l)}</option>`).join('')}</select></label>
    <label class="tog"><input type="checkbox" id="pe-dry" ${m.supportsDryRun ? 'checked' : ''}> Supports a dry run: every change goes through Invoke-SitRest / Invoke-SitGraph, or is guarded by Test-SitDryRun</label>
    <h4>Variables <button type="button" class="ghost" id="pe-addvar">＋ Variable</button></h4>
    <div class="mf-rows" id="pe-vars"><div class="mf-row mf-head"><span>Name</span><span>Type</span><span>Required</span><span>Default</span><span>Description</span><span></span></div>${(m.variables || []).map(mfVarRow).join('')}</div>
    <h4>Run parameters <span class="muted">(Run with options; "Create job" copies them into the job)</span> <button type="button" class="ghost" id="pe-addpar">＋ Parameter</button></h4>
    <div class="mf-rows" id="pe-params">${(m.parameters || []).map(mfParamRow).join('')}</div>
    <div id="pe-checks" aria-live="polite"></div>`;
}
function mfWire(entry) {
  const root = $('#dlg-body .form');   // the editor's own form: made new for every dialog, so no listener outlives it
  mfEntryOptions(entry);
  $('#pe-addvar').onclick = () => { $('#pe-vars').insertAdjacentHTML('beforeend', mfVarRow()); $$('#pe-vars .mf-var').forEach(mfShowMore); mfChecks(); };
  $('#pe-addpar').onclick = () => { $('#pe-params').insertAdjacentHTML('beforeend', mfParamRow()); mfChecks(); };
  root.addEventListener('click', e => { const d = e.target.closest('.mf-del'); if (d) { d.closest('.mf-row').remove(); mfChecks(); } if (e.target.closest('#pe-add, .pk-del')) { mfEntryOptions(); mfChecks(); } });
  root.addEventListener('change', e => { if (e.target.classList.contains('mf-type')) mfShowMore(e.target.closest('.mf-var')); mfChecks(); });
  root.addEventListener('input', e => { if (e.target.classList.contains('pk-path')) mfEntryOptions(); mfChecks(); });
  $$('#pe-vars .mf-var').forEach(mfShowMore); mfChecks();
}

// "Create job from this package" (an approved job package): the New job form, pre-filled
function presetFill(preset, syncPkg) {
  const pk = $('#ad-pkg'); if (!pk) return;
  if ([...pk.options].some(o => o.value === preset.package)) { pk.value = preset.package; syncPkg(); }
  const ver = $('#ad-ver'); if (preset.version && [...ver.options].some(o => o.value === preset.version)) ver.value = preset.version;
  if (preset.name && !$('#ad-name').value) { $('#ad-name').value = preset.name; $('#ad-name').dispatchEvent(new Event('input')); }
  showTypeFields($('#ad-form'), 'package');
}
async function presetParams(id, preset, pkg) {
  const ps = (preset.params || []).filter(p => p && MF_PARAM_RX.test(p.name || '') && ((p.values || []).length || p.pattern)).map(p => (p.values || []).length ? { name: p.name, values: p.values } : { name: p.name, pattern: p.pattern });
  if (!ps.length || pkg !== preset.package) return;
  const e = await editErr('set-policy', [id], { policy: { params: ps } });
  toast(e ? `The job is created, but its run options were not copied: ${esc(e)}` : `Run options copied from ${esc(pkg)}: ${esc(ps.map(p => p.name).join(', '))}`, e ? 'bad' : 'ok', 9000);
}
function createJobFromPackage(id, ver, d) {
  const meta = P.versions.find(x => x.PackageId === id && x.Version === ver) || {};
  if (meta.Kind !== 'job' || meta.Decision !== 'Approved' || meta.ValidationState !== 'Passed' || meta.Withdrawn) return toast('Only an approved job package can become a job.', 'info');
  const m = pkManifest(d), live = pkLive(id);
  const name = id.split('-').map(w => w.charAt(0).toUpperCase() + w.slice(1)).join(' ');
  show('jobs');
  addDlg({ package: id, version: live && live.Version === ver ? '' : ver, name, params: m.parameters || [] }).catch(e => toast(esc(e.message), 'bad'));
}

// the author's test run (owner-approved 2026-12-01): ONE run of a checked version that waits for approval, by the person
// who saved it, on the shared runner without rights (profile none), never scheduled; History marks it "test"
function testRunWhy(v, meta, m) {
  if ((v.SavedBy || '').toLowerCase() !== (S.me?.upn || '').toLowerCase()) return 'only the person who saved this version can test-run it';
  if (v.ValidationState !== 'Passed') return 'its check has not passed';
  if (meta.Decision || meta.Withdrawn) return 'it has a decision already';
  if (m.kind !== 'job' || !pkList(m.runsOn).includes('container') || m.profile !== 'none') return 'a test run has no rights: the manifest must allow runsOn container with profile none';
  return null;
}
async function testRunDlg() {
  const { id, ver } = P.open;
  return dialog(`Test run - ${id} ${ver}`, `<p>Runs this version ONCE, before it is approved, on the shared runner <b>without any rights</b> (profile none). It is never scheduled, and History marks the run <b>test</b>.</p><p class="muted">One test run per version. A version with a decision cannot be test-run.</p>`, '▶ Start test run', async () => {
    try { const r = await api(`/api/packages/${encodeURIComponent(id)}/${encodeURIComponent(ver)}/test-run`, { method: 'POST', body: '{}' }); followLater(r.queued || []); toast(`Test run of ${esc(id)} ${esc(ver)} queued - followed in the Commands bar until the runner takes it, then in History`, 'ok', 9000); return null; }
    catch (e) { return e.message; }
  });
}

// dry run: a package job whose version supports it ("supportsDryRun": true) - reads run, changes are only listed
const runKindTag = r => `${r.DryRun ? ' <span class="pill">dry run</span>' : ''}${r.Test || r.Trigger === 'test' ? ' <span class="pill">test</span>' : ''}`;
async function dryRunInfo(j) {
  // a server job: its agent must know the dryrun action (Capabilities, like moveDlg); an older one would refuse it
  if (j && j.runner !== 'cloud' && !capsOf(j.host)) return { ok: false, why: `${j.host} runs an older agent that cannot do a dry run yet` };
  const ts = j?.tasks || [];
  if (!ts.length || ts.some(t => t.type !== 'package')) return { ok: false, why: 'only a job whose every task is a package can run as a dry run' };
  const by = await approvedPackages();
  for (const t of ts) {
    const ver = t.version || (by[t.package] || [])[0];
    if (!ver) return { ok: false, why: `${t.package} has no approved version` };
    try { if (pkManifest(await pkFetch(t.package, ver)).supportsDryRun !== true) return { ok: false, why: `${t.package} ${ver} does not support a dry run` }; }
    catch { return { ok: false, why: `${t.package} ${ver} could not be read` }; }
  }
  return { ok: true, why: '' };
}
function drawPlanned(box) {
  const ls = V.lines.map((l, i) => ({ l, i })).filter(x => /PLANNED CHANGE:/.test(x.l));
  box.innerHTML = `<div style="padding:10px 12px;background:var(--surface-alt)">${V.run?.DryRun ? '<p><b>Dry run:</b> nothing below was changed. Each line is a change the job would make.</p>' : '<p class="muted">Not a dry run: planned changes are listed only for a dry run.</p>'}
    ${ls.length ? `<table class="grid" style="background:var(--surface-card)"><thead><tr><th>Line</th><th>Would change</th></tr></thead><tbody>${ls.map(x => `<tr><td class="mono">${x.i + 1}</td><td class="mono">${esc(x.l.replace(/^.*PLANNED CHANGE:\s*/, ''))}</td></tr>`).join('')}</tbody></table>` : '<p class="muted">No planned change recorded.</p>'}</div>`;
}

// "Convert a script": upload -> the portal analyses a DRAFT (never a version) -> one review screen -> "Accept and save as
// a new version" (Pending, checked, then the normal two-person approval). Nothing is saved before Accept.
const readB64 = async f => { const b = new Uint8Array(await f.arrayBuffer()); let s = ''; for (let i = 0; i < b.length; i += 0x8000) s += String.fromCharCode(...b.subarray(i, i + 0x8000)); return btoa(s); };
function cvReviewHtml(r) {
  const p = r.placement || {}, sev = s => s === 'block' ? badge('Failed', 'blocks') : badge('Warning', 'rewrite');
  const diff = x => `<div class="cv-diff">${String(x.before || '').split('\n').filter(Boolean).map(l => `<div class="cv-del">- ${esc(l)}</div>`).join('')}${String(x.after || '').split('\n').map(l => `<div class="cv-add">+ ${esc(l)}</div>`).join('')}</div>`;
  return `${r.legacy ? '<div class="errbox">This job stays a legacy job: Exchange Online has no REST API. Run it as a pwsh task on a server; only parts without Exchange can become a package.</div>' : ''}
    <div class="form"><label>Package id <input id="cv-id" class="mono" value="${esc(r.id)}"></label><label>Version <input id="cv-ver" class="mono" value="1.0.0"></label></div>
    <h4>What blocks it (${(r.blocks || []).length})</h4>${(r.blocks || []).length ? `<table class="grid"><tbody>${r.blocks.map(b => `<tr><td>${sev(b.severity)}</td><td class="mono muted">${esc(b.file)}${b.line ? ':' + esc(b.line) : ''}</td><td>${esc(b.text)}</td></tr>`).join('')}</tbody></table>` : '<p class="muted">Nothing.</p>'}
    <h4>Variables it needs (${(r.variables || []).length})</h4>${(r.variables || []).length ? `<table class="grid"><tbody>${r.variables.map(v => `<tr><td class="mono">${esc(v.name)}</td><td class="muted">${v.shared ? 'shared customer value' : esc(v.type)}</td><td>${esc(v.description)}</td></tr>`).join('')}</tbody></table><p class="muted">Their values are set on the Packages page once the version is approved.</p>` : '<p class="muted">None.</p>'}
    <h4>Where it runs</h4><p>${pkPills(pkList(p.runsOn))}${p.profile ? ` rights profile <span class="mono">${esc(p.profile)}</span>` : ''}${pkList(p.hostRequires).length ? ` needs ${pkPills(pkList(p.hostRequires))}` : ''}${p.runAs ? ` run as <b>${esc(p.runAs)}</b>` : ''}</p><ul>${pkList(p.why).map(w => `<li>${esc(w)}</li>`).join('')}</ul>
    <h4>Rewrites in the draft (${(r.rewrites || []).length})</h4>${(r.rewrites || []).map(x => `<div class="muted mono">${esc(x.file)}:${esc(x.line)} - ${esc(x.rule)}</div>${diff(x)}`).join('') || '<p class="muted">None.</p>'}
    <p class="muted">Saved, the draft is a new version: checked automatically, and approved by a second person before anything runs. CONVERT.md in the package keeps this review.</p>`;
}
async function convertDlg() {
  let res = null, saved = null;
  const ok = await dialog('Convert a script', `<p>Upload a script (.ps1), with its function files if it uses any, or one .zip of them. ScheduleIT reads it and proposes a package: what blocks it, the variables it needs, where it should run, and the rewrites. Nothing is saved until you accept.</p>
    <div class="form"><label>Script files <input type="file" id="cv-file" multiple accept=".ps1,.psm1,.zip"></label></div>`, 'Analyse', async () => {
    const fs = [...($('#cv-file').files || [])];
    if (!fs.length) return 'Choose the script to convert.';
    if (fs.some(f => f.size > 3 * 1024 * 1024)) return 'A file is larger than 3 MB.';
    const zip = fs.find(f => /\.zip$/i.test(f.name));
    const body = zip ? { zipBase64: await readB64(zip) } : { files: await Promise.all(fs.map(async f => ({ path: f.name, text: await f.text() }))) };
    try { res = await api('/api/packages/convert', { method: 'POST', body: JSON.stringify(body) }); return null; } catch (e) { return e.message; }
  });
  if (!ok || !res) return;
  const review = dialog(`Review the draft - ${res.entry}`, cvReviewHtml(res), res.legacy ? 'Close' : 'Accept and save as a new version', res.legacy ? null : async () => {
    const man = { ...res.manifest, id: $('#cv-id').value.trim(), version: $('#cv-ver').value.trim() };
    try { const r = await api('/api/packages', { method: 'POST', body: JSON.stringify({ manifest: man, files: res.files }) }); saved = { id: r.id, ver: r.version }; return null; } catch (e) { return e.message; }
  });
  $('#dlg-body').closest('.modal-box')?.classList.add('wide');
  await review;
  $('#dlg-body').closest('.modal-box')?.classList.remove('wide');
  if (saved) { P.open = saved; toast(`${esc(saved.id)} ${esc(saved.ver)} saved - checking it now`, 'ok'); await loadPackages(); pkFollowLater(saved.id, saved.ver); }   // NO-SILENT-ACTION-1: followed to its check result
}
$('#pk-convert').onclick = () => convertDlg().catch(e => toast(esc(e.message), 'bad'));

// ---------------------------------------------------------------- SEARCHABLE LISTS (framework WIZARD-1; owner 2026-12-04
// "where is the dropdown"; 1.2.19). ONE component for every field with a known set of values: a <select data-ss> (the
// value holder every form already reads) is shown as a search box with a dropdown. data-ss="new" also takes a typed value
// that is not in the list (a new group, a new person's sign-in address) - the fallback; the server checks every value as
// before. A multiple select shows its choices as chips. Selects added later (dialogs, panels) are found by themselves.
const SS_LIVE = new Set();
function ssEnhance(sel) {
  if (sel.dataset.ssDone) return; sel.dataset.ssDone = '1';
  const multi = sel.multiple, allowNew = sel.dataset.ss === 'new';
  const box = document.createElement('div'); box.className = 'ss' + (multi ? ' ss-multi' : '');
  box.innerHTML = `${multi ? '<span class="ss-chips"></span>' : ''}<input class="ss-q" type="text" autocomplete="off" role="combobox" aria-autocomplete="list" aria-expanded="false" placeholder="${esc(sel.dataset.ssPh || (multi ? 'Type to search and add…' : 'Type to search…'))}"><div class="ss-list hidden" role="listbox"></div>`;
  sel.classList.add('ss-src'); sel.after(box);
  const q = $('.ss-q', box), list = $('.ss-list', box), chips = $('.ss-chips', box);
  if (sel.id) { q.id = sel.id + '-q'; const lab = sel.id && $(`label[for="${CSS.escape(sel.id)}"]`); if (lab) lab.htmlFor = q.id; }
  if (sel.getAttribute('aria-label')) q.setAttribute('aria-label', sel.getAttribute('aria-label'));
  const opts = () => [...sel.options];
  let shown = [], hi = 0;
  const sync = () => {
    q.disabled = sel.disabled; box.classList.toggle('hidden', sel.classList.contains('hidden') || sel.classList.contains('f-off'));   // f-off: New job "In Azure" (1.2.29)
    if (multi) chips.innerHTML = opts().filter(o => o.selected).map(o => `<span class="ss-chip">${esc(o.text)}<button type="button" data-ssx="${esc(o.value)}" aria-label="Remove ${esc(o.text)}" ${sel.disabled ? 'disabled' : ''}>×</button></span>`).join('');
    else if (document.activeElement !== q) { const o = sel.selectedOptions[0]; q.value = o && o.value !== '' ? o.text : ''; }
  };
  sel.ssSync = sync;
  const fire = () => sel.dispatchEvent(new Event('change', { bubbles: true }));
  const close = () => { list.classList.add('hidden'); q.setAttribute('aria-expanded', 'false'); };
  const draw = () => {
    const t = q.value.trim().toLowerCase(), cur = !multi && sel.selectedOptions[0]?.text.toLowerCase() === t;
    // PEOPLE-SEARCH-1 (1.2.21): a person field (data-ss-remote) also searches ScheduleIT's directory store
    if (sel.dataset.ssRemote && t.length >= 2 && sel._rq !== t && document.activeElement === q) { sel._rq = t; sel._note = ''; clearTimeout(sel._rt); sel._rt = setTimeout(() => ssRemote(t, 0), 350); }
    shown = opts().filter(o => !o.disabled && !(multi && o.selected) && (cur || !t || o.text.toLowerCase().includes(t) || o.value.toLowerCase().includes(t))).slice(0, 300); hi = 0;
    const typed = q.value.trim(), isNew = allowNew && typed && !opts().some(o => o.value.toLowerCase() === typed.toLowerCase() || o.text.toLowerCase() === typed.toLowerCase());
    // a choice that is not available (a Pro option on Community, a profile not set up) is shown greyed, with its reason in its text
    const off = opts().filter(o => o.disabled && (!t || o.text.toLowerCase().includes(t))).slice(0, 20).map(o => `<div class="ss-none" aria-disabled="true">${esc(o.text)}</div>`).join('');
    // the directory search's own line (looking it up / not granted / could not search) - never read as "nobody found"
    const note = sel._note && sel._rq === t ? `<div class="ss-none ss-note" role="status">${esc(sel._note)}</div>` : '';
    list.innerHTML = ((shown.map((o, i) => `<a data-i="${i}" role="option"${i === hi ? ' class="on"' : ''}>${esc(o.text)}</a>`).join('') + (isNew ? `<a data-new="1" class="ss-new">Use "${esc(typed)}"</a>` : '') + off) || (note ? '' : '<div class="ss-none">No match</div>')) + note;
    list.classList.remove('hidden'); q.setAttribute('aria-expanded', 'true');
  };
  // PEOPLE-SEARCH-1 (1.2.21): GET /api/directory/people searches ScheduleIT's own store (no Graph call from the portal).
  // While the engine looks a name up ("about a minute") the field asks again every 15 s, at most 6 times; the server's
  // note (looking it up / not granted yet / could not search) is shown in the list, never read as "nobody found".
  // WIZARD-1 v2 (1.2.47): a MAIL field (data-ss-value="mail": recipients, sender mailbox, mail check mailbox) takes the
  // person's MAIL address (a shared mailbox is a user object too) and offers only people with one; a person field takes
  // the sign-in address (UPN). data-ss-not: addresses the field must never offer (the mail check: the sender, recipients).
  const ssRemote = async (t, n) => {
    if (sel._rq !== t) return;   // the person typed on
    try {
      const r = await api(sel.dataset.ssRemote + '?q=' + encodeURIComponent(t));
      if (sel._rq !== t) return;
      const not = new Set(String(sel.dataset.ssNot || '').toLowerCase().split(',').filter(Boolean));
      for (const p of r.people || []) {
        const v = sel.dataset.ssValue === 'mail' ? p.mail : (p.upn || p.mail);
        if (!v || not.has(v.toLowerCase())) continue;
        const o = opts().find(x => x.value.toLowerCase() === v.toLowerCase());
        if (!o) sel.add(new Option(p.name ? `${p.name} - ${v}` : v, v));
        else if (p.name && o.text === o.value) { o.value = o.value; o.text = `${p.name} - ${o.value}`; }   // a known address gets its name (value pinned first: an <option> without one reads its text)
      }
      sel._note = r.note || '';
      if (r.lookupPending && n < 6) sel._rt = setTimeout(() => ssRemote(t, n + 1), 15000);
      else if (r.lookupPending) sel._note = `The directory has not answered yet - type the ${sel.dataset.ssValue === 'mail' ? 'mail' : 'sign-in'} address, or try again in a minute.`;
    } catch (e) { if (sel._rq === t) sel._note = e.message; }
    if (document.activeElement === q) draw();
  };
  const pick = o => { if (multi) { o.selected = true; q.value = ''; draw(); } else { sel.value = o.value; q.value = o.text; close(); } fire(); sync(); };
  const addNew = v => { let o = opts().find(x => x.value.toLowerCase() === v.toLowerCase()); if (!o) { o = new Option(v, v); sel.add(o); } pick(o); };
  // H1 (product review of 858ff23): what is typed is taken NOW - before any save reads the field (every button press runs
  // ssCommitAll first) and when the box is left. The rule is sitCore.ssCommit (portal-core.js, tested): an exact match,
  // else the typed text where new values are allowed (also when a longer entry starts with it).
  let nav = false;   // the person moved through the list with the arrow keys: Enter takes the highlighted choice
  sel.ssCommit = () => {
    const typed = q.value.trim();
    if (!typed || (!multi && typed === (sel.selectedOptions[0]?.text || ''))) return;
    const r = sitCore.ssCommit(opts().map(o => ({ value: o.value, text: o.text, disabled: o.disabled })), [], typed, multi, allowNew);
    if (r.taken) { const v = r.selected[r.selected.length - 1]; const o = opts().find(x => x.value.toLowerCase() === String(v).toLowerCase()); if (o) pick(o); else addNew(v); }
    if (multi) q.value = '';
  };
  q.addEventListener('focus', () => { nav = false; draw(); });
  q.addEventListener('input', () => { nav = false; draw(); });
  q.addEventListener('keydown', e => {
    const as = $$('a', list);
    if (e.key === 'ArrowDown' || e.key === 'ArrowUp') { e.preventDefault(); nav = true; if (list.classList.contains('hidden')) draw(); hi = (hi + (e.key === 'ArrowDown' ? 1 : as.length - 1)) % Math.max(1, as.length); as.forEach((a, i) => a.classList.toggle('on', i === hi)); as[hi]?.scrollIntoView({ block: 'nearest' }); }
    else if (e.key === 'Enter') {
      // M1: an EXACT match when one exists, else the typed text (where new values are allowed) - never the first partial
      // match; a choice the person moved to with the arrows, or the only match of a strict list, is taken as it is
      e.preventDefault(); const a = as[hi];
      if (nav && a) { if (a.dataset.new) addNew(q.value.trim()); else pick(shown[+a.dataset.i]); }
      else if (sitCore.ssResolve(opts().map(o => ({ value: o.value, text: o.text, disabled: o.disabled })), q.value, allowNew)) sel.ssCommit();
      else if (!allowNew && shown.length === 1) pick(shown[0]);
      nav = false;
    }
    else if (e.key === 'Escape' && !list.classList.contains('hidden')) { close(); e.stopPropagation(); }
    else if (e.key === 'Backspace' && multi && !q.value) { const last = opts().filter(o => o.selected).pop(); if (last) { last.selected = false; fire(); sync(); } }
  });
  // leaving the box: what is typed is taken by the same rule; a strict list without an exact match keeps its choice
  q.addEventListener('blur', () => setTimeout(() => { sel.ssCommit(); close(); sync(); }, 150));
  list.addEventListener('mousedown', e => { e.preventDefault(); const a = e.target.closest('a'); if (!a) return; if (a.dataset.new) addNew(q.value.trim()); else pick(shown[+a.dataset.i]); });
  box.addEventListener('click', e => { const x = e.target.closest('[data-ssx]'); if (x) { const o = opts().find(o => o.value === x.dataset.ssx); if (o) { o.selected = false; fire(); sync(); } } else if (!e.target.closest('.ss-list')) q.focus(); });
  sel.addEventListener('change', sync);
  new MutationObserver(sync).observe(sel, { childList: true, attributes: true, attributeFilter: ['disabled', 'class'] });
  SS_LIVE.add(sel); sync();
}
const ssScan = () => $$('select[data-ss]').forEach(ssEnhance);
// H1 (product review of 858ff23): every button press first commits what is typed into the searchable lists (capture
// phase, mousedown AND click - before any save, Save & next or dialog OK reads a field)
const ssCommitAll = () => { for (const s of SS_LIVE) if (s.isConnected && s.ssCommit) s.ssCommit(); };
// ... only for a button that saves or moves on: never a More info button or a list's own chip × (product round 2 of 9834d5f)
const ssCommits = e => { const b = e.target.closest('button'); return !!b && !b.closest('.ss') && !b.classList.contains('info-btn') && !b.hasAttribute('data-nocommit'); };
document.addEventListener('mousedown', e => { if (ssCommits(e)) ssCommitAll(); }, true);
document.addEventListener('click', e => { if (ssCommits(e)) ssCommitAll(); }, true);
new MutationObserver(ssScan).observe(document.body, { childList: true, subtree: true });
// code that sets a select's value directly (no change event) is followed too
setInterval(() => { for (const s of SS_LIVE) { if (!s.isConnected) SS_LIVE.delete(s); else s.ssSync(); } }, 700);
// the values of a multiple searchable list (the selected options)
const ssVals = id => $$(`#${id} option:checked`).map(o => o.value).filter(Boolean);
// the known mail addresses: the alert recipients already used anywhere (and the field's own values). Never the people
// ScheduleIT knows or the signed-in user: those are sign-in addresses (UPNs), which need not be anyone's MAIL address - a
// person is found by name through the directory search, which answers the mail address (1.2.48, 1.2.47 review B-L5)
function knownMail(extra = []) {
  const s = new Set(extra.filter(Boolean));
  for (const j of S.list.jobs || []) for (const m of j.policy?.alerts?.to || []) s.add(m);
  for (const g of Object.values(S.list.rules?.alerting?.groups || {})) for (const m of g?.to || []) s.add(m);
  return [...s].sort();
}
// WIZARD-1 v2 (framework, owner 2026-12-10 "a framework design requirement that i can use dropdown to select people";
// 1.2.47): EVERY person / mail field searches the directory store by name (PEOPLE-SEARCH-1) and still takes a typed
// address. A mail field's value is the person's MAIL address. web/tests/PeoplePickerTests.cs lists every such field.
const MAIL_PICK = 'data-ss-remote="/api/directory/people" data-ss-value="mail"';
const mailSelect = (id, cur, dis = '', attrs = '') => `<select id="${id}" multiple data-ss="new" ${MAIL_PICK} data-ss-ph="Type a name to search, or name@company.com" ${dis} ${attrs}>${knownMail(cur).map(m => `<option value="${esc(m)}" ${cur.includes(m) ? 'selected' : ''}>${esc(m)}</option>`).join('')}</select>`;
// the people ScheduleIT knows (its users, and who made a change in the last 3 months) - SuperAdmin reads only
async function loadPeople() {
  const known = new Set(S.people || []); let rows = [];
  try { rows = await api('/api/roles'); rows.forEach(r => known.add(r.RowKey)); } catch { }
  try { for (const a of (await api('/api/audit?months=3&size=500')).rows || []) { const w = String(a.Actor || ''); if (/^[^@\s]+@[^@\s]+$/.test(w)) known.add(w.toLowerCase()); } } catch { }
  S.people = [...known].sort();
  return rows;
}
async function fillRoleUpn() { const rows = await loadPeople(), s = $('#role-upn'); if (!s) return; const cur = s.value; s.innerHTML = '<option value=""></option>' + (S.people || []).map(u => { const r = rows.find(x => x.RowKey === u)?.Role; return `<option value="${esc(u)}">${esc(r ? `${u} - ${r}` : u)}</option>`; }).join(''); s.value = cur; }
const personSelect = (id, rows = []) => `<select id="${id}" data-ss="new" data-ss-remote="/api/directory/people" data-ss-ph="Type a name to search, or name@company.com"><option value=""></option>${(S.people || []).map(u => { const r = rows.find(x => x.RowKey === u)?.Role; return `<option value="${esc(u)}">${esc(r ? `${u} - ${r}` : u)}</option>`; }).join('')}</select>`;

// ---------------------------------------------------------------- ALERT MAIL (Invardia's ruling 2026-12-04; 1.2.19)
// The alert sender and the standard recipients are portal settings (POST /api/settings/alerts): Settings > Mail & notifications
// and Get Started's Alerts step show the same fields and save the same rows; the watcher uses them from its next run.
function alertMailFields(p, m, dis = '') {
  const froms = [...new Set([m.from, m.installFrom].filter(Boolean))];
  return `<div class="form"><label for="${p}-from">Sender mailbox</label><div><select id="${p}-from" data-ss="new" ${MAIL_PICK} data-ss-ph="Type the shared mailbox's name to search, or its address" ${dis}>${froms.map(x => `<option ${x === m.from ? 'selected' : ''}>${esc(x)}</option>`).join('')}</select>
      <div class="hint">Exchange lets ScheduleIT send from this one mailbox only (${esc(MAILCHECK[m.mailScope] || MAILCHECK['not-verified'])}). A new sender can be saved only once that check has passed, and it is used only after the next check has passed for it too.</div></div>
    <label for="${p}-to">Alert recipients</label><div>${mailSelect(`${p}-to`, m.to || [], dis)}<div class="hint">Who gets every alert${m.source === 'install' ? ' (today: the values given at install)' : ''}. A change reaches the watcher at its next run, within 5 minutes.</div></div>
    <span></span><div>${m.status ? `<span class="warnbox">${esc(m.status)}</span> ` : ''}${infoBtn('alertMail')}</div></div>`;
}
const alertMailBody = p => ({ from: ($('#' + p + '-from')?.value || '').trim(), to: ssVals(p + '-to') });
// the watcher's mail check in plain words (alerts/uplink/mailscope)
const MAILCHECK = { verified: 'the last check passed', failed: 'the last check found that ScheduleIT may send as ANY mailbox - an Exchange admin must limit it', 'not-allowed': 'the last check found that Exchange does not let ScheduleIT send from this mailbox', 'not-verified': 'not checked yet' };
// the mail check mailbox (Invardia 2026-12-05): ONE mailbox of the organisation that ScheduleIT may NOT send from - a
// searchable picker of the addresses ScheduleIT knows (never the sender or a recipient), or a typed address
function mailProbeField(p, m, dis = '') {
  const not = new Set([m.from, m.installFrom, m.scopeFrom, ...(m.to || [])].filter(Boolean).map(x => x.toLowerCase()));
  const opts = knownMail([m.probe]).filter(x => x && !not.has(x.toLowerCase()));
  return `<div class="form"><label for="${p}-probe">Mail check mailbox</label><div><select id="${p}-probe" data-ss="new" ${MAIL_PICK} data-ss-not="${esc([...not].join(','))}" data-ss-ph="Type a name to search a mailbox ScheduleIT may NOT send from, or its address" ${dis}><option value=""></option>${opts.map(x => `<option ${x === m.probe ? 'selected' : ''}>${esc(x)}</option>`).join('')}</select>
    <div class="hint">${m.probe ? '' : '<b>Not set:</b> the mail check cannot prove that ScheduleIT sends only from its own mailbox, and a new sender cannot be saved. '}One mailbox of your organisation that is NOT the sender and NOT a recipient: the mail check tries to send as it (nothing is ever delivered) and expects Exchange to refuse. ${infoBtn('mailScopeProbe')}</div></div></div>`;
}
async function loadAlertMail() {
  const box = $('#am-body'); if (!box) return;
  try {
    const m = await api('/api/settings/alerts'), adm = can('SuperAdmin');
    box.classList.remove('muted');
    box.innerHTML = alertMailFields('am', m, adm ? '' : 'disabled') + mailProbeField('am', m, adm ? '' : 'disabled') + (adm ? '<div class="bar"><span class="grow"></span><button id="am-probe-save">Save the mail check mailbox</button></div>' : '') + (adm ? '<div id="am-err" class="errbox hidden" role="alert"></div><div class="bar"><span class="grow"></span><button id="am-save" class="primary">Save</button></div>' : '<p class="muted">Only a SuperAdmin can change this.</p>');
  } catch (e) { box.textContent = e.message; }
}
$('#am-card')?.addEventListener('click', async e => {
  if (e.target.id === 'am-probe-save') {
    const eb = $('#am-err'); eb.classList.add('hidden');
    const want = ($('#am-probe')?.value || '').trim().toLowerCase();
    try {
      const r = await api('/api/settings/mailprobe', { method: 'POST', body: JSON.stringify({ probe: want }) });
      // read back (SETTINGS-PAGE-1 + NO-SILENT-ACTION-1): the answer is the stored value; the card shows it, then reloads
      if (String(r.probe || '').toLowerCase() !== want) { cardSay('#am-card', `Not saved: the store holds ${r.probe || 'no mailbox'} - the change did not land`, false); return; }
      cardSay('#am-card', `Saved: the mail check mailbox is ${r.probe} - ${r.appliesAt}.`, true); toast(`Saved: the mail check mailbox is ${esc(r.probe)} - ${esc(r.appliesAt)}.`, 'ok', 9000); loadAlertMail();
    }
    catch (err) { eb.textContent = err.message; eb.classList.remove('hidden'); cardSay('#am-card', 'Not saved - the reason is above.', false); }
    return;
  }
  if (e.target.id !== 'am-save') return;
  const eb = $('#am-err'), b = alertMailBody('am'); eb.classList.add('hidden');
  try {
    const r = await api('/api/settings/alerts', { method: 'POST', body: JSON.stringify({ from: b.from, to: b.to }) });
    // read back: the answer is what the store holds now
    if (String(r.from || '').toLowerCase() !== b.from.toLowerCase() || !sitCore.sameList(r.to, b.to)) { cardSay('#am-card', `Not saved: the store holds alerts from ${r.from || 'nobody'} to ${(r.to || []).join(', ') || 'nobody'} - the change did not land`, false); return; }
    cardSay('#am-card', `Saved: alerts from ${r.from} to ${r.to.join(', ')} - from ${r.appliesAt}.`, true);
    toast(`Saved: alerts from ${esc(r.from)} to ${esc(r.to.join(', '))} - from ${esc(r.appliesAt)}.`, 'ok', 9000); loadAlertMail();   // read back
  } catch (err) { eb.textContent = err.message; eb.classList.remove('hidden'); cardSay('#am-card', 'Not saved - the reason is above.', false); }   // the reasons under the fields, with the code
});
// ---------------------------------------------------------------- SETTINGS PAGE (framework SETTINGS-PAGE-1; 1.2.21)
// ONE page in SI's and PIM's model (SI: Pages/Admin/Settings + js/app/settings.js; PIM: pim-manager.html
// groupSettingsIntoCategories). The quick-link bar holds one link per area in the fixed order (sitCore.SETTINGS_AREAS; the
// sections of #view-settings follow it), with its count of cards, and Show all. A link shows that area alone and goes to
// the top of Settings (PIM's SETTINGS-CAT-SCROLL); the area shown last is remembered per browser; Show all shows every
// area and marks the one in view while scrolling. Deep links: #settings?area=<id> and #settings?card=<card id>; the old
// #admin / #rules addresses land on their area (sitCore.viewAlias). Each card saves through its own endpoint (no new
// one) and says on the card what was stored, or why not (cardSay, NO-SILENT-ACTION-1).
const SET_KEY = 'sit.settingsArea';
const SET = { area: '*' };
function setStored(v) { try { if (v === undefined) return localStorage.getItem(SET_KEY); localStorage.setItem(SET_KEY, v); } catch { } return null; }
const setCats = () => $$('#view-settings .set-cat');
function setBar() {
  const bar = $('#set-catbar'); if (!bar) return;
  bar.innerHTML = setCats().map(c => `<a href="#settings?area=${esc(c.dataset.cat)}" data-cat="${esc(c.dataset.cat)}">${esc(c.dataset.label)} <span class="cnt">${esc(fmtNum($$('.card', c).length))}</span></a>`).join('')
    + '<a href="#settings?area=all" data-cat="*">Show all</a>';
}
function setMark(id) { $$('#set-catbar a[data-cat]').forEach(a => a.setAttribute('aria-current', a.dataset.cat === id ? 'true' : 'false')); }
function setShow(want, remember) {
  const cats = setCats(), area = sitCore.settingsArea(want, cats.map(c => c.dataset.cat), setStored());
  SET.area = area;
  cats.forEach(c => c.classList.toggle('hidden', area !== '*' && c.dataset.cat !== area));
  if (remember) setStored(area);
  if (area === '*') setSpy(); else setMark(area);
  return area;
}
// Show all: the area whose heading has passed the bottom of the quick-link bar is marked (sitCore.sectionInView)
function setSpy() {
  if (S.view !== 'settings' || SET.area !== '*') return;
  const cats = setCats(), bar = $('#set-catbar'); if (!cats.length || !bar) return;
  const i = sitCore.sectionInView(cats.map(c => c.getBoundingClientRect().top), bar.getBoundingClientRect().bottom);
  setMark(cats[i].dataset.cat);
}
let setSpyQueued = false;
window.addEventListener('scroll', () => { if (setSpyQueued || S.view !== 'settings') return; setSpyQueued = true; requestAnimationFrame(() => { setSpyQueued = false; setSpy(); }); }, { passive: true });
const setTop = () => window.scrollTo({ top: 0 });   // the top of Settings: the page starts right under the header
$('#set-catbar')?.addEventListener('click', e => {
  const a = e.target.closest('a[data-cat]'); if (!a) return;
  e.preventDefault();
  const area = setShow(a.dataset.cat, true);
  history.replaceState(null, '', area === '*' ? '#settings' : `#settings?area=${encodeURIComponent(area)}`);
  setTop();
});
// open Settings on an area or a card (a deep link, an old address): the card's area is shown, then the card scrolled to
function showSettings(q) {
  setBar();
  const card = q?.get('card') ? document.getElementById(q.get('card')) : null, cat = card?.closest('.set-cat');
  setShow(cat ? cat.dataset.cat : q?.get('area') === 'all' ? '*' : q?.get('area'), !!(cat || q?.get('area')));
  fillRoleUpn(); loadAlertMail(); loadAlertLevel(); loadNumDefault(); loadRoles().catch(e => toast(esc(e.message), 'bad'));
  if (card) setTimeout(() => card.scrollIntoView({ block: 'start' }), 0); else setTop();
}
// the answer of a card's save, ON the card (green when stored, red with the reason when not); text only, never HTML
function cardSay(card, text, ok) {
  const c = typeof card === 'string' ? $(card) : card; if (!c) return;
  let m = $('.bar .set-msg', c) || $(':scope > .set-msg', c);
  if (!m) { m = document.createElement('p'); m.className = 'set-msg'; m.setAttribute('role', 'status'); m.setAttribute('aria-live', 'polite'); c.append(m); }
  m.textContent = text || ''; m.classList.toggle('ok', ok === true); m.classList.toggle('bad', ok === false);
}

// ---- the viewer's own Number format (BRAND-2.6) and the time zone the times are shown in (BRAND-2.10), in the status bar.
// Kept in this browser only; a change is read back from the browser's storage and every number is drawn again.
function numFmtInit() {
  const sel = $('#numfmt'); if (!sel) return;
  numFmtOptions();
  sel.onchange = () => {
    const want = sel.value;
    try { if (want) localStorage.setItem(NUMFMT_KEY, want); else localStorage.removeItem(NUMFMT_KEY); } catch { }
    if (numChoice() !== want) { toast('The number format could not be kept: this browser does not allow the portal to store it. It applies until you reload.', 'bad', 12000); }
    S.numLocale = sitCore.numberLocale(want, navigator.languages || [navigator.language], S.numDefault);   // '' = the install's default
    toast(`Numbers: ${esc(fmtNum(1234.5, 1))} (${esc(sel.selectedOptions[0]?.text || want)})`, 'ok', 4000);
    render(); if (S.view === 'settings') { setBar(); setShow(SET.area, false); }
  };
  let tz = ''; try { tz = Intl.DateTimeFormat().resolvedOptions().timeZone || ''; } catch { }
  const z = $('#st-tz'); if (z) { z.textContent = tz ? `Times: ${tz}` : ''; z.title = 'Times are shown in your browser\'s time zone. Schedules are always Copenhagen time.'; }
}
// the status bar's list: first "Default for everyone (<the install's default>)" = not chosen, then the formats
function numFmtOptions() {
  const sel = $('#numfmt'); if (!sel) return;
  const cur = numChoice(), label = v => (sitCore.NUMBER_FORMATS.find(f => f[0] === v) || [v, v])[1];
  sel.innerHTML = [['', `Default for everyone: ${label(S.numDefault)}`], ...sitCore.NUMBER_FORMATS].map(([v, t]) => `<option value="${esc(v)}" ${v === cur ? 'selected' : ''}>${esc(t)}</option>`).join('');
}
numFmtInit();
// the install's default for everyone (sit.settings NumberFormatDefault; every role reads it): read at start, and shown and
// changed on Settings > Web app (SuperAdmin) - a save reads the stored value back and says so on the card
async function loadNumDefault() {
  let r = null; try { r = await api('/api/settings/numberformat'); } catch (e) { const n = $('#nf-now'); if (n) n.textContent = `not readable: ${e.message}`; return null; }
  S.numDefault = r.value || 'auto'; S.numLocale = numLocaleNow(); numFmtOptions();
  const label = v => (sitCore.NUMBER_FORMATS.find(f => f[0] === v) || [v, v])[1], sel = $('#nf-choice');
  if (sel) { sel.innerHTML = sitCore.NUMBER_FORMATS.map(([v, t]) => `<option value="${esc(v)}" ${v === S.numDefault ? 'selected' : ''}>${esc(t)}</option>`).join(''); sel.disabled = !can('SuperAdmin'); }
  const n = $('#nf-now'); if (n) n.textContent = `Now: ${label(S.numDefault)} - for example ${fmtNum(1234.5, 1)} for someone who has not chosen`;
  return r;
}
$('#nf-save')?.addEventListener('click', async () => {
  const want = $('#nf-choice')?.value || '';
  try {
    const r = await api('/api/settings/numberformat', { method: 'POST', body: JSON.stringify({ value: want }) });
    await loadNumDefault(); render();   // read back: the answer is the stored value
    if (r.value !== want || S.numDefault !== want) { cardSay('#nf-card', `Not saved: the store holds ${r.value} - the change did not land`, false); return; }
    cardSay('#nf-card', `Saved: ${(sitCore.NUMBER_FORMATS.find(f => f[0] === r.value) || [r.value, r.value])[1]} for everyone who has not chosen their own format.`, true);
  } catch (e) { cardSay('#nf-card', `Not saved: ${e.message}`, false); toast(esc(e.message), 'bad'); }
});
// ALERT-MAIL-1 point 3 (1.2.22): the alert level (sit.settings AlertLevel) - one level for the installation, and optionally
// one per job group (a group "as the installation" has none of its own). Saved through /api/settings/alertlevel, read back.
const AL_LEVELS = [['critical', 'Critical only'], ['standard', 'Standard'], ['everything', 'Everything']];
const alLabel = v => (AL_LEVELS.find(x => x[0] === v) || [v, v])[1];
async function loadAlertLevel() {
  let r = null; try { r = await api('/api/settings/alertlevel'); } catch (e) { const n = $('#al-now'); if (n) n.textContent = `not readable: ${e.message}`; return null; }
  S.alertLevel = r; const adm = can('SuperAdmin');
  const sel = $('#al-choice'); if (sel) { sel.innerHTML = AL_LEVELS.map(([v, t]) => `<option value="${v}" ${v === r.level ? 'selected' : ''}>${esc(t)}</option>`).join(''); sel.disabled = !adm; }
  const n = $('#al-now'); if (n) n.textContent = `Now: ${alLabel(r.level)}${Object.keys(r.groups || {}).length ? ` - ${Object.keys(r.groups).length} group(s) with their own level` : ''}`;
  const groups = [...new Set([...(S.list.jobs || []).map(j => j.group).filter(Boolean), ...Object.keys(r.groups || {})])].sort();
  const opt = (g, cur) => `<select data-algrp="${esc(g)}" data-ss data-ss-ph="Search levels" aria-label="Alert level for ${esc(g)}" ${adm ? '' : 'disabled'}><option value="">As the installation</option>${AL_LEVELS.map(([v, t]) => `<option value="${v}" ${v === cur ? 'selected' : ''}>${esc(t)}</option>`).join('')}</select>`;
  const t = $('#al-groups'); if (t) t.innerHTML = `<thead><tr><th>Job group</th><th>Alert level</th></tr></thead><tbody>${groups.map(g => `<tr style="cursor:default"><td><b>${esc(g)}</b></td><td>${opt(g, (r.groups || {})[g] || '')}</td></tr>`).join('') || '<tr><td colspan="2" class="muted">No job groups yet.</td></tr>'}</tbody>`;
  return r;
}
$('#al-save')?.addEventListener('click', async () => {
  const want = $('#al-choice')?.value || 'standard', groups = {};
  $$('#al-groups select[data-algrp]').forEach(s => { if (s.value) groups[s.dataset.algrp] = s.value; });
  try {
    const r = await api('/api/settings/alertlevel', { method: 'POST', body: JSON.stringify({ level: want, groups }) });
    await loadAlertLevel();   // read back: the answer is the stored value
    const same = (a, b) => JSON.stringify(Object.entries(a || {}).filter(([, v]) => v !== r.level).sort()) === JSON.stringify(Object.entries(b || {}).filter(([, v]) => v !== want).sort());
    if (r.level !== want || !same(r.groups, groups)) { cardSay('#al-card', `Not saved: the store holds ${alLabel(r.level)} - the change did not land`, false); return; }
    const own = Object.entries(r.groups || {}).map(([g, v]) => `${g}: ${alLabel(v)}`).join(', ');
    cardSay('#al-card', `Saved: ${alLabel(r.level)}${own ? `; ${own}` : ''}. ScheduleIT uses it within 5 minutes.`, true);
  } catch (e) { cardSay('#al-card', `Not saved: ${e.message}`, false); toast(esc(e.message), 'bad'); }
});

// ---------------------------------------------------------------- GET STARTED (framework WIZARD-1 + PENDING-1; 1.2.19)
// ONE page, the step in the address (#getstarted?step=<key>). The steps, whether each is done and the menu badge come
// from GET /api/getstarted (web/src/GetStarted.cs: computed from the data on every read, never a stored tick). Each
// step's form saves through the SAME call as the step's normal page (web/tests/GetStartedTests.cs checks it):
//   admins       -> Settings > Users & roles: POST /api/roles
//   alerts       -> Settings > Mail & notifications: the alert mail (POST /api/settings/alerts) and the recipients per group (the set-rules edit, POST /api/commands)
//   server       -> Servers, Add server: POST /api/hosts (then the install command, as there)
//   availability -> Settings > Web app, portal availability: POST /api/settings/webapp
// profiles, licence and support are read-only. A refused save keeps the step, and what was typed, with the reasons under
// the fields; a save that went through reads the steps again (done follows the data) and moves on.
const GS = { data: null, step: null, extra: '' };
const gsStepFromHash = () => new URLSearchParams(location.hash.split('?')[1] || '').get('step');
function gsBadge(n) { const b = $('#gs-badge'); if (!b) return; b.textContent = n ? String(n) : ''; b.classList.toggle('hidden', !n); }
async function gsLoad() {
  try { GS.data = await api('/api/getstarted'); gsBadge(GS.data.openRequired); } catch { /* the badge keeps its last count */ }
  return GS.data;
}
const gsSteps = () => GS.data?.steps || [];
const gsCur = () => gsSteps().find(s => s.key === GS.step);
const gsGroups = () => [...new Set((S.list.jobs || []).map(j => j.group).filter(Boolean))].sort();
const gsOnlySuper = '<p class="muted">Only a SuperAdmin can change this. You see it as it is now.</p>';
const GS_FORMS = {
  async admins() {
    if (!can('SuperAdmin')) return gsOnlySuper + `<p>${infoBtn('packageApproval')}</p>`;
    const rows = await loadPeople();   // the people ScheduleIT already knows, found by typing part of a name or address
    return `<div class="form"><label for="gs-upn">Person</label><div>${personSelect('gs-upn', rows)}
        <div class="hint">Search the people ScheduleIT knows, or type the sign-in address of someone new. They must also be allowed to sign in to ScheduleIT in Entra ID.</div></div>
      <label for="gs-role">Role</label><select id="gs-role" data-ss data-ss-ph="Search roles"><option>SuperAdmin</option><option>Operator</option><option>Developer</option><option>Reader</option></select></div>
      <table class="grid"><thead><tr><th>Person</th><th>Role</th></tr></thead><tbody>${rows.map(r => `<tr><td>${esc(r.RowKey)}</td><td>${badge(r.Role === 'SuperAdmin' ? 'Running' : 'none', r.Role)}</td></tr>`).join('') || '<tr><td colspan="2" class="muted">Nobody yet</td></tr>'}</tbody></table><p>${infoBtn('packageApproval')}</p>`;
  },
  async alerts() {
    let mail = null; try { mail = ((await api('/api/health')).steps || []).find(s => s.key === 'mail-sender'); } catch { }
    const st = !mail ? badge('none', 'not checked yet') : mail.state === 'missing' ? badge('Failed', 'cannot send') : badge('Succeeded', 'set');
    const groups = gsGroups(), cur = g => S.list.rules?.alerting?.groups?.[g]?.to || [];
    const off = !can('SuperAdmin') || (window.sitPro && !window.sitPro.has('advanced-alerting'));
    try { GS.alertMail = await api('/api/settings/alerts'); } catch { GS.alertMail = null; }
    return `<div class="kv"><div>Mail check</div><div>${st} <span class="muted">${esc(mail?.detail || '')}</span></div></div>
      ${GS.alertMail ? alertMailFields('gs-am', GS.alertMail, can('SuperAdmin') ? '' : 'disabled') : '<p class="muted">The alert mail settings could not be read.</p>'}
      <h4>Who else hears about each group of jobs</h4><p>${infoBtn('alertRecipientsPerGroup')}</p>
      ${off && window.sitPro && !window.sitPro.has('advanced-alerting') ? window.sitPro.hint() : ''}${!can('SuperAdmin') ? gsOnlySuper : ''}
      ${groups.length ? `<div class="form">${groups.map((g, i) => `<label for="gs-grp-${i}">${esc(g)}</label><div>${mailSelect(`gs-grp-${i}`, cur(g), off ? 'disabled' : '', `data-g="${esc(g)}"`)}</div>`).join('')}</div>
        <div class="hint">Every alert about a job in that group also goes to these addresses, besides the standard recipients and the job's own. Empty = none.</div>`
        : '<p class="muted">No jobs yet: groups appear here once jobs exist.</p>'}`;
  },
  async server() {
    const hosts = S.hosts || [];
    const list = hosts.length ? `<table class="grid"><thead><tr><th>Server</th><th>State</th></tr></thead><tbody>${hosts.map(h => `<tr><td>${esc(h.RowKey)}</td><td>${badge(h.State === 'Active' ? 'Succeeded' : h.State === 'Pending' || h.State === 'Enrolling' ? 'Running' : 'none', h.State)}</td></tr>`).join('')}</tbody></table>` : '';
    if (GS.extra) return GS.extra + list;
    if (!can('SuperAdmin')) return list + gsOnlySuper;
    return `<div class="form"><label for="gs-host">Computer name</label><input id="gs-host" placeholder="e.g. srv-app01">
      <label for="gs-roots">Script folders</label><div><textarea id="gs-roots" rows="3" style="width:100%">C:\\ScheduleIT\\Jobs</textarea><div class="hint">One folder per line. Jobs on this server may only run scripts from these folders. The installer creates a folder that does not exist, writable by administrators only.</div></div></div>
      <p class="muted">The server must be an <b>Azure VM</b> (with its system-assigned identity on) or <b>Azure Arc-enabled</b>, with PowerShell 7.5+. Save gives you a one-time code (valid 60 minutes) and the command to run on the server as an administrator.</p>${list}`;
  },
  async mailprobe() {
    let m = null; try { m = await api('/api/settings/alerts'); } catch { }
    GS.mailProbe = m ? (m.probe || '') : null;
    return m ? mailProbeField('gs-mp', m, can('SuperAdmin') ? '' : 'disabled') + (can('SuperAdmin') ? '' : gsOnlySuper) : '<p class="muted">The mail settings could not be read.</p>';
  },
  async availability() {
    let w = null; try { w = await api('/api/settings/webapp'); } catch { }
    GS.alwaysOn = w ? !!(w.chosen ?? w.alwaysOn) : null;   // the choice saved (sit.settings), else what the last install applied
    return `<div class="form"><label for="gs-wa">Availability</label><div><select id="gs-wa" ${can('SuperAdmin') && w ? '' : 'disabled'}><option value="false" ${w && !GS.alwaysOn ? 'selected' : ''}>On demand</option><option value="true" ${GS.alwaysOn ? 'selected' : ''}>24x7</option></select>
      <div class="hint"><b>On demand</b> (the default): the portal starts on the first visit after a quiet period, which takes some seconds, and costs nothing while nobody uses it. <b>24x7</b>: one copy always runs, so every page opens at once, at a higher Azure cost. Your jobs run the same either way. A change takes effect within about 15 minutes, once ScheduleIT's update job has its right on the web app (an installation from before 1.2.21: run the installer again once).</div>${infoBtn('webAppAlwaysOn')}</div></div>${can('SuperAdmin') ? '' : gsOnlySuper}`;
  },
  async profiles() {
    let rp = { profiles: [] }; try { rp = await api('/api/rights-profiles'); } catch { }
    const ps = rp.profiles || [];
    return `${ps.length ? `<table class="grid"><thead><tr><th>Profile</th><th>What a job may reach</th><th>Set up</th></tr></thead><tbody>${ps.map(p => `<tr><td>${esc(p.name)}</td><td>${esc(p.plain || '')}</td><td>${p.deployed ? badge('Succeeded', 'yes') : badge('none', 'not yet')}</td></tr>`).join('')}</tbody></table>` : '<p class="muted">No rights profiles are known to this installation.</p>'}
      <p class="muted">Profiles are set up in Azure when ScheduleIT is installed or updated; ask Invardia's support to add one. A profile that sends mail sends only from the one shared mailbox chosen when it is set up.</p><p>${infoBtn('azureJobRights')}</p>`;
  },
  async licence() {
    let e = null; try { e = await api('/api/edition'); } catch { }
    const s = e?.servers || {};
    return `${e ? `<div class="kv"><div>Edition</div><div><b>${esc(gsCur()?.state || '')}</b></div>
        ${e.validTo ? `<div>Valid</div><div>${esc(e.validFrom || '-')} to ${esc(e.validTo)}</div>` : ''}
        <div>Servers</div><div>${esc(s.used ?? 0)}${s.limit != null ? ` of ${esc(s.limit)}` : ''} enrolled</div></div>` : ''}
      <p class="muted">Invardia assigns the licence. A Pro installation asks Invardia for its licence by itself; once Invardia approves it, it arrives here within about 15 minutes and nothing has to be pasted in. Without a licence ScheduleIT runs as Community. To get or extend Pro, contact Invardia.</p>`;
  },
  async support() {
    return `<p>Invardia's support works in your installation only as far as you allow: <b>none</b>, <b>read</b>, <b>troubleshoot</b> or <b>setup</b>. With troubleshoot or setup, support gets admin rights only during a support session, for at most 8 hours.</p>
      <p class="muted">You choose the level in the Invardia portal, under your installation. A new level reaches ScheduleIT within about 15 minutes. It cannot be changed here.</p><p>${infoBtn('supportLevel')}</p>`;
  },
};
// the saves: null = saved (or nothing to save), { stay } = saved, stay on the step (the server's install command), else the reasons
const GS_SAVES = {
  async admins() {
    const upn = ($('#gs-upn')?.value || '').trim(); if (!upn) return null;
    try { await api('/api/roles', { method: 'POST', body: JSON.stringify({ upn, role: $('#gs-role').value }) }); return null; }
    catch (e) { return e.message.startsWith('upn (code:') ? 'Type a sign-in address such as name@company.com, or pick a person from the list.' : e.message; }
  },
  async alerts() {
    // the sender and the standard recipients: the Settings page's own save (the same rows), only when changed
    const am = alertMailBody('gs-am'), was = GS.alertMail;
    if (was && $('#gs-am-from') && !$('#gs-am-from').disabled && (am.from !== (was.from || '') || [...am.to].sort().join(',') !== [...(was.to || [])].sort().join(','))) {
      try { await api('/api/settings/alerts', { method: 'POST', body: JSON.stringify({ from: am.from, to: am.to }) }); } catch (e) { return e.message; }
    }
    const changed = $$('#gs-card select[data-g]').filter(i => !i.disabled).map(i => ({ g: i.dataset.g, to: ssVals(i.id) }))
      .filter(x => [...x.to].sort().join(',') !== [...(S.list.rules?.alerting?.groups?.[x.g]?.to || [])].sort().join(','));
    if (!changed.length) return null;
    if (depthHint()) return depthHint();   // the same check as the Settings page's recipients per group (review 1.2.16 H1)
    for (const { g, to } of changed) {
      const bad = to.find(m => !MAILRX.test(m)); if (bad) return `${g}: '${bad}' is not a mail address.`;
      if (to.length > 20) return `${g}: at most 20 addresses.`;
      const err = await editErr('set-rules', ['-'], { alertingGroups: { [g]: { to } } }); if (err) return `${g}: ${err}`;
    }
    return null;
  },
  async server() {
    const name = ($('#gs-host')?.value || '').trim(); if (!name) return null;
    let r; try { r = await api('/api/hosts', { method: 'POST', body: JSON.stringify({ name, allowedRoots: $('#gs-roots').value }) }); } catch (e) { return e.message; }
    GS.extra = `<ol style="padding-left:18px;line-height:1.7">
      <li><a href="${esc(r.installer)}" download>Download Install-SitAgent.ps1</a> and copy it to <b>${esc(r.name)}</b>.</li>
      <li>On ${esc(r.name)}, in an <b>elevated</b> PowerShell 7.5+ in that folder, run:<pre class="mono gs-cmd" id="gs-cmd">${esc(r.command)}</pre><button type="button" id="gs-copy">⧉ Copy command</button></li>
      <li>Sign in when the browser opens (SuperAdmin). The installer enrolls the server, installs the agent and waits for access.</li>
      <li>${esc(r.name)} turns <b>Active</b> within a few minutes, and this step is then done.</li></ol>
      <p class="muted">The code is valid until ${fmtT(r.expiresUtc)} and works once.</p>`;
    GS.command = r.command;
    await refresh();
    return { stay: true };
  },
  async mailprobe() {
    const v = ($('#gs-mp-probe')?.value || '').trim(); if (!v || GS.mailProbe === null || v === GS.mailProbe || $('#gs-mp-probe')?.disabled) return null;
    try { await api('/api/settings/mailprobe', { method: 'POST', body: JSON.stringify({ probe: v }) }); return null; } catch (e) { return e.message; }
  },
  async availability() {
    const v = $('#gs-wa'); if (!v || v.disabled || GS.alwaysOn === null || (v.value === 'true') === GS.alwaysOn) return null;
    try { const r = await api('/api/settings/webapp', { method: 'POST', body: JSON.stringify({ alwaysOn: v.value === 'true' }) }); toast(`Saved: ${r.saved ? '24x7' : 'on demand'} - it takes effect ${esc(r.appliesAt)}.`, 'ok'); return null; }
    catch (e) { return e.message; }
  },
};
function gsPaint() {
  const d = GS.data, steps = gsSteps(), i = steps.findIndex(s => s.key === GS.step), s = steps[i];
  $('#gs-count').textContent = `${d.done} of ${d.total} steps done`;
  $('#gs-open').textContent = d.openRequired ? `${d.openRequired} required step${d.openRequired > 1 ? 's' : ''} still open` : 'Every required step is done';
  $('#gs-fill').style.width = `${d.total ? Math.round(100 * d.done / d.total) : 0}%`;
  $('#gs-bar').setAttribute('aria-valuemax', d.total); $('#gs-bar').setAttribute('aria-valuenow', d.done);
  $('#gs-rail').innerHTML = steps.map((x, n) => {
    const cls = x.done === true ? 'done' : x.required ? 'todo' : '';
    const mark = x.done === true ? '✓' : x.required ? '!' : '';
    return `<a class="gs-chip ${cls}${x.key === GS.step ? ' cur' : ''}" data-gs="${esc(x.key)}" title="${esc(x.state)}">${mark ? `<span class="m">${mark}</span>` : ''}${n + 1}. ${esc(x.title)}</a>`;
  }).join('');
  const editable = !!s.save && can('SuperAdmin'), last = i === steps.length - 1;
  $('#gs-card').innerHTML = `<p class="gs-stepno">Step ${i + 1} of ${steps.length}${s.required ? ' · required' : ' · optional'}</p><h3>${esc(s.title)}</h3><p class="gs-sentence">${esc(s.sentence)}</p>
    <p class="gs-state">${s.done === true ? badge('Succeeded', 'done') : s.done === false ? badge(s.required ? 'Failed' : 'none', 'not done') : badge('none', 'not known')} ${esc(s.state)}</p>
    <div class="gs-fields" id="gs-fields"><p class="muted">Loading…</p></div>
    <div class="errbox hidden" id="gs-err" role="alert"></div>
    <div class="gs-foot"><button type="button" class="ghost" data-gsgo="prev" ${i === 0 ? 'disabled' : ''}>Previous</button><span class="grow"></span>
      <button type="button" data-gsgo="exit">${editable ? 'Save & exit' : 'Exit'}</button><button type="button" class="primary" data-gsgo="next">${editable ? (last ? 'Save & finish' : 'Save & next') : (last ? 'Finish' : 'Next')}</button></div>`;
}
async function gsFields() {
  const box = $('#gs-fields'), key = GS.step;
  try { const h = await GS_FORMS[key](); if (GS.step === key && box.isConnected) box.innerHTML = h; }
  catch (e) { if (box.isConnected) box.innerHTML = `<p class="errbox">${esc(e.message)}</p>`; }
  $('#gs-copy')?.addEventListener('click', async () => {
    const b = $('#gs-copy');
    try { await navigator.clipboard.writeText(GS.command); b.textContent = '✓ Copied'; }
    catch { const sel = getSelection(), rg = document.createRange(); rg.selectNodeContents($('#gs-cmd')); sel.removeAllRanges(); sel.addRange(rg); b.textContent = 'Selected - press Ctrl+C'; }
    setTimeout(() => { b.textContent = '⧉ Copy command'; }, 3000);
  });
}
async function gsGo(key) {
  if (key !== GS.step) GS.extra = '';
  GS.step = key; history.replaceState(null, '', `#getstarted?step=${encodeURIComponent(key)}`);
  gsPaint(); await gsFields();
}
async function showGetStarted(want) {
  if (!await gsLoad()) { $('#gs-card').innerHTML = '<p class="errbox">The setup steps could not be read. Try again in a moment.</p>'; return; }
  const steps = gsSteps();
  const key = steps.some(s => s.key === want) ? want : (steps.find(s => s.required && s.done !== true) || steps.find(s => s.done !== true) || steps[0]).key;
  GS.extra = ''; await gsGo(key);
}
$('#view-getstarted').addEventListener('click', async e => {
  const chip = e.target.closest('a[data-gs]'); if (chip) return gsGo(chip.dataset.gs);
  const b = e.target.closest('button[data-gsgo]'); if (!b) return;
  const steps = gsSteps(), i = steps.findIndex(s => s.key === GS.step), go = b.dataset.gsgo;
  if (go === 'prev') return gsGo(steps[Math.max(0, i - 1)].key);
  const s = steps[i];
  if (s.save && can('SuperAdmin') && GS_SAVES[s.key]) {
    const btns = $$('#gs-card .gs-foot button').filter(x => !x.disabled);
    btns.forEach(x => { x.disabled = true; });
    $('#gs-err').classList.add('hidden');
    const r = await GS_SAVES[s.key]().catch(err => err.message);
    btns.forEach(x => { x.disabled = false; });
    if (typeof r === 'string') { const eb = $('#gs-err'); eb.textContent = r; eb.classList.remove('hidden'); return; }   // refused: same step, reasons under the fields
    await gsLoad();   // done follows the data
    if (r?.stay) { gsPaint(); return gsFields(); }
  }
  if (go === 'exit' || i === steps.length - 1) return show('today');
  return gsGo(steps[i + 1].key);
});

// ---------------------------------------------------------------- navigation + wiring
// ---- areas (BRAND-2.13): the top row holds AREAS; an area with several pages shows them as tabs under it (wide) or as
// a grouped menu (narrow, tap to open; BRAND-2.9). The current page AND its area are marked.
// ---- PENDING-1 (framework 12.5): what waits for a person, as a COUNT in the attention colour on the menu item AND its
// submenu item, computed from the data on every refresh: package versions waiting for a second SuperAdmin's approval on
// Packages; today's runs that failed (and did not recover) on the Jobs area and its Today tab. Zero = no badge.
function todayFailed() { const day = cphNow().toISOString().slice(0, 10); return S.runs.filter(r => r.StartUtc && cph(r.StartUtc).toISOString().slice(0, 10) === day && BAD.includes(r.Status) && !isRecovered(r)).length; }
const pendCounts = () => { const f = todayFailed(); return { packages: (S.pending || []).length, jobs: f, today: f }; };
function pendBadges() {
  const c = pendCounts();
  $$('[data-cnt]').forEach(b => { const n = c[b.dataset.cnt] || 0; b.textContent = n ? String(n) : ''; b.classList.toggle('hidden', !n); });
}
// ---- SETTING-INFO-1 (framework 12.9): every setting has a "More info" button next to its control. The text comes ONLY
// from /settings-catalog.json (what it does, when on / off, risk, requires, default + recommended, the long page on
// invardia.com); nothing per setting is written here. web/tests/SettingsCatalogTests.cs: every key complete and used.
let SETINFO = null;
async function settingInfo(key) {
  if (!SETINFO) { try { SETINFO = (await (await fetch('/settings-catalog.json', { credentials: 'same-origin' })).json()).settings || []; } catch { SETINFO = null; return null; } }
  return SETINFO.find(s => s.key === key) || null;
}
const infoBtn = key => `<button type="button" class="ghost info-btn" data-info="${esc(key)}" aria-expanded="false">More info</button>`;
// ScheduleIT is internal only (Invardia 2026-12-04): there are no public settings pages yet, so the panel shows the text
// INLINE and links nothing on invardia.com - ONE switch for later (a page that 404s is never shown)
const PUBLIC_DOCS = false;
function infoHtml(s) {
  const i = s.info, row = (t, v) => `<dt>${esc(t)}</dt><dd>${esc(v)}</dd>`, [on, off] = s.type === 'boolean' ? ['When enabled', 'When disabled'] : ['When set', 'When blank or default'];
  return `<div class="info-panel" role="note"><b>${esc(s.label)}</b><dl class="gloss">${row('What it does', i.what)}${row(on, i.enabled)}${row(off, i.disabled)}${row('Risk and security', i.risk)}${row('Requires', i.requires)}${row('Default and recommended', `${s.default}. ${i.recommended}`)}</dl>${PUBLIC_DOCS && i.docUrl ? `<a href="${esc(i.docUrl)}" target="_blank" rel="noopener">Read more on invardia.com</a>` : ''}</div>`;
}
document.addEventListener('click', async e => {
  const b = e.target.closest('button[data-info]'); if (!b) return;
  e.preventDefault(); e.stopPropagation();
  if (b.nextElementSibling?.classList.contains('info-panel')) { b.nextElementSibling.remove(); b.setAttribute('aria-expanded', 'false'); return; }
  const s = await settingInfo(b.dataset.info); if (!s) { toast('The setting\'s description could not be read. Try again.', 'bad'); return; }
  b.insertAdjacentHTML('afterend', infoHtml(s)); b.setAttribute('aria-expanded', 'true');
}, true);
// the consequence of switching a security-reducing setting ON, shown in its confirmation (SETTING-INFO-1)
// the switch-on confirmation from the catalogue (confirm.on: its note, else the risk) - SETTING-INFO-1
const infoRisk = async key => { const s = await settingInfo(key); return s ? `<p class="warnbox">${esc(s.confirm?.on?.note || s.info.risk)}</p>` : ''; };
// ---- SETTING-OFF-BAR-1 (framework, owner 2026-12-07: "it is important that all pages show if a setting is off"): ONE bar
// at the top of every page that depends on a setting which is off - the ONE shared component is setting-off.js (the
// mapping page -> settings -> text, and the bar); this only reads the states and draws it. The states are read from the
// store on EVERY page load (GET /api/settings/off; nothing kept between loads), so the bar is gone on the next load after
// the setting is turned on. The setting's name is its label in settings-catalog.json, the Settings page's own words.
async function settingOffBar(v) {
  const bar = $('#off-bar'); if (!bar) return;
  const clear = () => { bar.innerHTML = ''; bar.classList.add('hidden'); };
  if (!sitOff.hasPage(v)) { clear(); return; }
  let f = null; try { f = await api('/api/settings/off'); } catch { clear(); return; }   // the page works without the bar
  if (S.view !== v) return;   // the person moved on while it loaded
  const c = cphNow(), items = sitOff.offItems(v, f, { nowMs: Date.now(), cphMinutes: c.getUTCHours() * 60 + c.getUTCMinutes(), repeatNow: w => !!windowAt(w, c) });
  const labels = {}; for (const it of items) labels[it.key] = (await settingInfo(it.key))?.label || it.key;
  if (S.view !== v) return;
  bar.innerHTML = sitOff.offBarHtml(items, labels, can('SuperAdmin'));
  bar.classList.toggle('hidden', !items.length);
}
// the bar's link opens the setting: a Settings card, a Get Started step, a server list or a job's Rules
$('#off-bar')?.addEventListener('click', e => {
  const a = e.target.closest('a[data-off-go]'); if (!a) return;
  e.preventDefault();
  const href = a.getAttribute('href'), [v, q] = href.slice(1).split('?'), p = new URLSearchParams(q || '');
  history.replaceState(null, '', href); show(v);
  const job = p.get('job'); if (v === 'jobs' && job && jobById(job)) { openDrawer(job); S.drawerTab = p.get('tab') || 'overview'; renderDrawer(); }
});
function areaOf(v) { const a = $(`#nav a[data-view="${v}"]`); return a ? a.closest('.area') : null; }
function markNav(v) {
  $$('#nav a[data-view]').forEach(a => a.classList.toggle('active', a.dataset.view === v));
  const area = areaOf(v);
  $$('#nav .area').forEach(x => { x.classList.toggle('active', x === area); x.classList.remove('open'); });
  const tabs = area ? $$('.area-menu a[data-view]', area).filter(a => !a.closest('.admin-only') || can('SuperAdmin')) : [];
  $('#subtabs').innerHTML = tabs.length > 1 ? tabs.map(a => `<a data-view="${esc(a.dataset.view)}"${a.dataset.view === v ? ' class="active"' : ''}>${a.innerHTML}</a>`).join('') : '';
  $('#subtabs').classList.toggle('hidden', tabs.length < 2);
  chromeHeight();
}
// what sticks below the header (action bar, drawer, banner, grouped menus) sits under it: --chrome-h follows its height
function chromeHeight() { const h = $('#chrome')?.getBoundingClientRect().height; if (h) document.documentElement.style.setProperty('--chrome-h', Math.round(h) + 'px'); }
if (window.ResizeObserver) new ResizeObserver(chromeHeight).observe($('#chrome'));
$('#nav').addEventListener('click', e => {
  const btn = e.target.closest('.area-btn');
  if (btn) {
    const area = btn.closest('.area');
    // narrow (grouped menus): a tap opens / closes the area's menu; wide: go to the area's first page (or stay in it)
    if (matchMedia('(max-width:880px)').matches) { const open = !area.classList.contains('open'); $$('#nav .area').forEach(x => x.classList.remove('open')); area.classList.toggle('open', open); return; }
    const first = $('.area-menu a[data-view]', area); if (first && !area.classList.contains('active')) show(first.dataset.view);
    return;
  }
  const a = e.target.closest('a[data-view]'); if (a) show(a.dataset.view);
});
$('#subtabs').addEventListener('click', e => { const a = e.target.closest('a[data-view]'); if (a) show(a.dataset.view); });
document.addEventListener('click', e => { if (!e.target.closest('#nav')) $$('#nav .area.open').forEach(x => x.classList.remove('open')); if (!e.target.closest('.hsearch')) $('#gresults').classList.add('hidden'); });
$$('[data-goto]').forEach(a => a.addEventListener('click', () => show(a.dataset.goto)));

// ---- the THEME switch (BRAND-2.5): theme.js applied the choice before first paint; this only changes it
if (window.sitTheme) { $('#theme').value = window.sitTheme.get(); $('#theme').onchange = e => window.sitTheme.set(e.target.value); }

// ---- the header's context groups (BRAND-2.2): environment + ring, health, pending approvals
async function headerContext() {
  try {
    const h = await api('/api/health');
    const steps = h.steps || [], bad = steps.filter(s => s.state === 'missing').length, unk = steps.filter(s => s.state === 'unknown').length;
    const stale = (h.agents || []).filter(a => !a.onDemand && a.heartbeatUtc && Date.now() - Date.parse(a.heartbeatUtc) > 15 * 60000).length;   // on-demand test servers are not counted
    const cls = bad || stale ? 'bad' : unk ? 'warn' : 'ok';
    $('#h-dot').className = 'dot ' + cls;
    $('#h-health').textContent = bad ? `${bad} missing` : stale ? `${stale} server${stale > 1 ? 's' : ''} silent` : unk ? `${unk} unknown` : 'All good';
  } catch { $('#h-dot').className = 'dot'; $('#h-health').textContent = 'not known'; }
  try {
    const r = await api('/api/packages?nowake=1');
    // waiting for a second SuperAdmin: a checked version without a decision (never withdrawn)
    // ... and newer than the version that runs (an older one skipped by a later approval is not waiting; review low)
    const vs = r.versions || [], liveOf = id => vs.filter(x => x.PackageId === id && x.Decision === 'Approved' && x.ValidationState === 'Passed' && !x.Withdrawn).map(x => x.Version).sort((a, b) => cmpVer(b, a))[0];
    S.pending = vs.filter(v => v.ValidationState === 'Passed' && !v.Decision && !v.Withdrawn && (!liveOf(v.PackageId) || cmpVer(v.Version, liveOf(v.PackageId)) > 0));
    $('#h-pending').textContent = S.pending.length ? `${S.pending.length} approval${S.pending.length > 1 ? 's' : ''}` : 'None';
    S.packages = r.versions || [];
  } catch { $('#h-pending').textContent = '-'; }
  statusBar();
  pendBadges();
}

// ---- global search (BRAND-2.2): jobs, servers and packages in one box; Enter opens the first hit
function searchHits(q) {
  q = q.trim().toLowerCase(); if (!q) return [];
  const hit = s => String(s || '').toLowerCase().includes(q), out = [];
  for (const j of S.list.jobs) if (hit(j.name) || hit(j.id) || hit(j.group)) out.push({ k: 'Job', t: j.name, go: () => { show('jobs'); openDrawer(j.id); } });
  for (const h of S.hosts || []) { const n = h.RowKey || h.name; if (hit(n)) out.push({ k: 'Server', t: n, go: () => show('agents') }); }
  for (const id of [...new Set((S.packages || []).map(v => v.PackageId))]) if (hit(id)) out.push({ k: 'Package', t: id, go: () => { show('packages'); } });
  return out.slice(0, 12);
}
function drawSearch() {
  const hits = searchHits($('#gsearch').value), box = $('#gresults');
  S.hits = hits; S.hit = 0;
  if (!$('#gsearch').value.trim()) { box.classList.add('hidden'); return; }
  box.innerHTML = hits.length ? hits.map((h, i) => `<a data-i="${i}"${i === 0 ? ' class="on"' : ''}><span class="k">${esc(h.k)}</span>${esc(h.t)}</a>`).join('') : '<div class="none">Nothing found</div>';
  box.classList.remove('hidden');
}
$('#gsearch').addEventListener('input', drawSearch);
$('#gsearch').addEventListener('keydown', e => {
  if (e.key === 'Enter' && S.hits?.length) { S.hits[S.hit || 0].go(); $('#gresults').classList.add('hidden'); e.target.blur(); }
  if (e.key === 'ArrowDown' || e.key === 'ArrowUp') { if (!S.hits?.length) return; e.preventDefault(); S.hit = (S.hit + (e.key === 'ArrowDown' ? 1 : S.hits.length - 1)) % S.hits.length; $$('#gresults a').forEach((a, i) => a.classList.toggle('on', i === S.hit)); }
  if (e.key === 'Escape') { $('#gresults').classList.add('hidden'); e.target.blur(); e.stopPropagation(); }
});
$('#gresults').addEventListener('click', e => { const a = e.target.closest('a[data-i]'); if (a) { S.hits[+a.dataset.i].go(); $('#gresults').classList.add('hidden'); } });

// ---- the status bar (BRAND-2.3): counts left (danger / warning / accent), the refresh time and version right
function statusBar() {
  const today = cphNow().toISOString().slice(0, 10);
  const runsToday = S.runs.filter(r => r.StartUtc && cph(r.StartUtc).toISOString().slice(0, 10) === today);
  const failed = runsToday.filter(r => BAD.includes(r.Status) && !isRecovered(r)).length, running = S.runs.filter(r => r.Status === 'Running').length;
  const pend = (S.pending || []).length;
  $('#st-counts').innerHTML = [
    `<span class="${running ? 'c-run' : ''}">${fmtNum(running)} running</span>`,
    `<span class="${failed ? 'c-bad' : ''}">${fmtNum(failed)} failed today</span>`,
    `<span class="${pend ? 'c-warn' : ''}">${fmtNum(pend)} pending approval${pend === 1 ? '' : 's'}</span>`].join(' · ');
  $('#st-right').textContent = `Updated ${new Date().toTimeString().slice(0, 5)} · ${S.me?.environment || ''} ring ${S.me?.ring ?? '?'} · ScheduleIT ${S.me?.release?.version || ''}`;
}

function show(v) {
  // SETTINGS-PAGE-1: the addresses of the old Users and Schedule rules pages (#admin, #rules) open their area of Settings
  const alias = sitCore.viewAlias(v); if (alias) { history.replaceState(null, '', `#settings?area=${alias.area}`); v = alias.view; }
  const gsWant = v === 'getstarted' ? gsStepFromHash() : null;   // Get Started: the step in the address, read before the address is reset
  const setWant = v === 'settings' ? new URLSearchParams(location.hash.split('?')[1] || '') : null;   // Settings: the area / card asked for
  S.view = v; markNav(v); $$('.view').forEach(s => s.classList.toggle('hidden', s.id !== 'view-' + v));
  history.replaceState(null, '', '#' + v);
  if (v === 'history') { const cur = $('#hist-job').value; $('#hist-job').innerHTML = '<option value="">All jobs</option>' + [...S.list.jobs].sort((a, b) => a.name.localeCompare(b.name)).map(j => `<option value="${esc(j.id)}" ${j.id === cur ? 'selected' : ''}>${esc(j.name)}</option>`).join(''); loadHistory(); }   // rebuilt every time: jobs added since show up
  // opening Packages wakes the worker, which collects GitHub pushes from the inbox: read again once it has
  if (v === 'packages') { loadPackages(); setTimeout(() => { if (S.view === 'packages') loadPackages(); }, 12000); }
  if (v === 'getstarted') showGetStarted(gsWant);
  // Settings: the quick links, the area or card asked for, and every card's values (the Person field searches the people
  // ScheduleIT knows and its directory store, PEOPLE-SEARCH-1; the alert sender and recipients; users and roles)
  if (v === 'settings') showSettings(setWant);
  if (v === 'help') openHelp(); if (v === 'audit') loadAudit(); if (v === 'health') loadHealth(); if (v === 'secrel') loadSecRel(); render(); updateActionbar();
  settingOffBar(v);   // SETTING-OFF-BAR-1: the settings this page depends on that are off, read from the store now
}
$('#today-search').oninput = renderToday; $('#today-hideok').onchange = renderToday;
$('#jobs-search').oninput = renderJobs;
for (const id of ['#jobs-status', '#jobs-where', '#jobs-group', '#jobs-host', '#jobs-runas', '#jobs-type', '#jobs-bygroup']) $(id).onchange = renderJobs;
$('#btn-csv').onclick = () => { const a = document.createElement('a'); a.href = URL.createObjectURL(new Blob(['﻿' + jobsCsv()], { type: 'text/csv;charset=utf-8' })); a.download = `scheduleit-jobs-${cphNow().toISOString().slice(0, 10)}.csv`; a.click(); setTimeout(() => URL.revokeObjectURL(a.href), 5000); };
$('#jobs-groups').addEventListener('click', e => {
  const sh = e.target.closest('.sorth'); if (sh) { const k = sh.dataset.sort, s = S.jobSort || { k: 'name', d: 1 }; S.jobSort = { k, d: s.k === k ? -s.d : 1 }; renderJobs(); e.stopPropagation(); return; }
  if (e.target.closest('#jobs-clear')) { for (const id of ['#jobs-search', '#jobs-status', '#jobs-where', '#jobs-group', '#jobs-host', '#jobs-runas', '#jobs-type']) $(id).value = ''; renderJobs(); e.stopPropagation(); }
}, true);
$('#hist-load').onclick = loadHistory; $('#audit-search').oninput = () => loadAudit(false);
for (const id of ['#audit-months', '#audit-from', '#audit-to', '#audit-category', '#audit-outcome']) $(id).onchange = () => { S.auditQ.page = 1; loadAudit(); };
$('#audit-prev').onclick = () => { S.auditQ.page = Math.max(1, S.auditQ.page - 1); loadAudit(); }; $('#audit-next').onclick = () => { S.auditQ.page++; loadAudit(); };
$('#audit-table').addEventListener('click', e => { const h = e.target.closest('[data-asort]'); if (!h) return; const k = h.dataset.asort; S.auditQ = { ...S.auditQ, page: 1, dir: S.auditQ.sort === k && S.auditQ.dir === 'desc' ? 'asc' : 'desc', sort: k }; loadAudit(); });
$('#audit-csv').onclick = auditCsv; $('#audit-print').onclick = auditPrint;
$('#btn-add').onclick = () => addDlg().catch(e => toast(esc(e.message), 'bad'));
$('#btn-expand').onclick = () => { $$('#jobs-groups .group').forEach(g => S.collapsed.delete(g.dataset.g)); saveCol(); renderJobs(); };
$('#btn-collapse').onclick = () => { $$('#jobs-groups .group').forEach(g => S.collapsed.add(g.dataset.g)); saveCol(); renderJobs(); };
const saveCol = () => localStorage.setItem('sit.collapsed', JSON.stringify([...S.collapsed]));
$('#actionbar').onclick = e => { const b = e.target.closest('button[data-act]'); if (!b) return; if (b.dataset.act === 'clear') { S.sel.clear(); render(); updateActionbar(); return; } doAct(b.dataset.act, selected()); };

for (const sec of ['#today-groups', '#jobs-groups']) {
  $(sec).addEventListener('click', e => {
    const head = e.target.closest('.ghead');
    if (head && !e.target.closest('input')) { const g = head.parentElement.dataset.g; S.collapsed.has(g) ? S.collapsed.delete(g) : S.collapsed.add(g); saveCol(); render(); return; }
    // a group tick takes only the jobs the filter SHOWS in that group (review: it took hidden jobs too)
    const gs = e.target.closest('.gsel'); if (gs) { const ids = [...new Set($$('tr[data-job]', gs.closest('.group')).map(tr => tr.dataset.job))]; ids.forEach(id => gs.checked ? S.sel.add(id) : S.sel.delete(id)); render(); updateActionbar(); return; }
    const tr = e.target.closest('tr[data-job]'); if (!tr) return; const id = tr.dataset.job;
    if (e.target.closest('.jsel')) {   // a job can appear on several Today rows: keep them all in step
      const on = e.target.checked; on ? S.sel.add(id) : S.sel.delete(id);
      $$(`tr[data-job="${CSS.escape(id)}"]`).forEach(x => { x.classList.toggle('sel', on); const cb = x.querySelector('.jsel'); if (cb) cb.checked = on; });
      updateActionbar(); return;
    }
    if (e.target.closest('.sw')) { if (can('Operator')) doAct(jobById(id).enabled ? 'disable' : 'enable', [id]); return; }
    if (e.target.closest('.kebab')) return ctxMenu(e, id);
    if (sec === '#today-groups' && tr.dataset.rk) return openRun(tr.dataset.pk, tr.dataset.rk, id);
    openDrawer(id);
  });
  $(sec).addEventListener('contextmenu', e => { const tr = e.target.closest('tr[data-job]'); if (tr) ctxMenu(e, tr.dataset.job); });
}
$('#hist-table').onclick = e => { const tr = e.target.closest('tr[data-rk]'); if (tr) openViewer(tr.dataset.pk, tr.dataset.rk); };
document.addEventListener('keydown', e => { if (e.key === 'Escape') { $('#ctxmenu').classList.add('hidden'); if (!$('#dialog').classList.contains('hidden')) $('#dlg-cancel').click(); else if (!$('#viewer').classList.contains('hidden')) $('#v-close').click(); else if (S.drawerJob) $('#dr-close').click(); else if (S.sel.size) { S.sel.clear(); render(); updateActionbar(); } } });

(async function init() {
  try {
    S.me = await api('/api/me');
    if (!S.me.role) { document.querySelector('main').innerHTML = `<div class="card"><h3>No access yet</h3><p>You are signed in as <b>${esc(S.me.upn)}</b>, but you have no ScheduleIT role. Ask a SuperAdmin to add you under Users.</p></div>`; $('#who-name').textContent = S.me.name; return; }
    document.body.classList.add('role-' + S.me.role);
    $('#who-name').textContent = S.me.name; $('#who-role').textContent = S.me.role;
    // ENVIRONMENT: the install's name and its own ring (framework UPDATE-1.7), from the deploy's settings
    $('#h-env').textContent = `${S.me.environment || 'unknown'} · ring ${S.me.ring ?? '?'}`;
    // ?getstarted=<step> (the daily setup mail's button: a query survives the sign-in, a hash does not) opens that step
    const gsQ = new URLSearchParams(location.search).get('getstarted'); if (/^[a-z]+$/.test(gsQ || '')) history.replaceState(null, '', location.pathname + '#getstarted?step=' + gsQ);
    // ?view=<page> and ?job=<id> (an alert mail's button, ALERT-MAIL-1: a query survives the sign-in, a hash does not)
    const lq = new URLSearchParams(location.search), viewQ = lq.get('view'), jobQ = lq.get('job');
    if (/^[a-z]+$/.test(viewQ || '')) history.replaceState(null, '', location.pathname + '#' + viewQ);
    if (/^[a-z0-9][a-z0-9-]{1,62}$/.test(jobQ || '')) history.replaceState(null, '', location.pathname + '#jobs');
    await refresh(); if (!openRunFromLocation()) show((location.hash || '#today').slice(1).split('?')[0] || 'today');   // #getstarted?step=<key>: the view, then its step
    if (jobQ && jobById(jobQ)) openDrawer(jobQ);
    headerContext(); gsLoad();   // the Get Started badge (PENDING-1), on every view
    loadNumDefault().then(r => { if (r) render(); });   // BRAND-2.6: the install's number format for whoever has not chosen
    $('#wa-card .bar')?.insertAdjacentHTML('afterend', infoBtn('webAppAlwaysOn'));   // SETTING-INFO-1 on Settings' portal availability
    setInterval(() => { if (!document.hidden) refresh(); }, 10000);
    setInterval(() => { if (!document.hidden) headerContext(); }, 120000);
    setInterval(() => { if (!document.hidden && S.view !== 'getstarted') gsLoad(); }, 120000);
  } catch (e) { toast(esc(e.message), 'bad', 20000); }
})();
