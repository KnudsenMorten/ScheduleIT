// portal-core.js - the portal's pure rules (1.2.19, the product review of 858ff23): no page access, so the tests run them
// as they are (tests/js/portal-core.test.js with node --test, in the Azure test runner). A classic script loaded BEFORE
// app.js; app.js calls these.
(function (g) {
  'use strict';
  // a searchable list's typed text -> what it means (H1 + M1): an EXACT match (value or text, any case) wins; else the
  // typed text itself where new values are allowed - also when a longer entry starts with it; never the first partial
  // match. null = nothing (a strict list without an exact match).
  function ssResolve(options, typed, allowNew) {
    const t = String(typed == null ? '' : typed).trim(); if (!t) return null;
    const lc = t.toLowerCase();
    const exact = (options || []).find(o => !o.disabled && (String(o.value).toLowerCase() === lc || String(o.text).toLowerCase() === lc));
    if (exact) return { value: exact.value, isNew: false };
    return allowNew ? { value: t, isNew: true } : null;
  }
  // commit what is typed into a list BEFORE a save reads it (H1): the selection after the typed text is taken.
  // single: the value (or the old one when nothing matches); multiple: the selected values plus the typed one.
  function ssCommit(options, selected, typed, multi, allowNew) {
    const r = ssResolve(options, typed, allowNew), sel = (selected || []).slice();
    if (!r) return { selected: sel, added: null, taken: false };
    const added = r.isNew && !(options || []).some(o => String(o.value).toLowerCase() === r.value.toLowerCase()) ? r.value : null;
    if (multi) { if (!sel.some(v => String(v).toLowerCase() === r.value.toLowerCase())) sel.push(r.value); return { selected: sel, added, taken: true }; }
    return { selected: [r.value], added, taken: true };
  }
  // NO-SILENT-ACTION-1 point 1: the same rule as web/src/RunGuard.cs. A run counts as running when its row says Running
  // and its heartbeat is newer than RUN_FRESH_MIN minutes (the server's RunGuard.FreshMinutes, sent in /api/me); a Stop
  // is refused only when no run row says Running at all.
  const RUN_FRESH_MIN = 10;
  function runRefusal(act, job, hostState, runRow, nowMs, freshMin) {
    const fresh = runRow && runRow.Status === 'Running' && runRow.HeartbeatUtc && (nowMs - Date.parse(runRow.HeartbeatUtc)) < (freshMin || RUN_FRESH_MIN) * 60000;
    const any = !!(runRow && runRow.Status === 'Running');
    const host = job.runner === 'cloud' ? '' : String(job.host || '').toLowerCase(), name = job.name || job.id;
    if (['run', 'runopts', 'rerun', 'dryrun'].includes(act)) {
      if (hostState === 'Paused') return `${name} cannot start: its server ${host} is paused - resume it under Servers first`;
      if (['Removing', 'Revoke', 'Uninstalled', 'Removed', 'Pending', 'Enrolling'].includes(hostState)) return `${name} cannot start: its server ${host} is ${String(hostState).toLowerCase()} - see Servers, or move the job to an active server`;
      if (fresh) return `${name} is already running - wait for it to finish, or stop it first`;
    }
    if (act === 'stop' && !any) return `${name} is not running - there is nothing to stop`;
    return null;
  }
  // the Commands bar shows a person's OWN refused commands (L4); everyone sees them in History
  const cmdMine = (c, upn) => String(c.RequestedBy || '').toLowerCase().startsWith(String(upn || '').toLowerCase() + ' (');
  // NO-SILENT-ACTION-1 point 2 (1.2.20, lane l4): what a command's row means to the person who sent it.
  //   waiting  - Queued: no server or worker has taken it yet (followed on)
  //   accepted - Handling: a worker took it up and works on it (followed on; shown as "taken up")
  //   done     - Done
  //   refused  - any other status (the agents write Rejected) - the row's Result is the reason
  //   lost     - it will never be answered: its row is gone (c null), or it waits for a server that was removed (nothing
  //              takes a command there any more) - the follow ends and the person is told, never a follow without end
  const CMD_GONE = ['Removing', 'Revoke', 'Uninstalled', 'Removed'];
  function cmdOutcome(c, hostState) {
    if (!c) return { state: 'lost', why: 'the command is no longer recorded - look in History for a run it started' };
    if (c.Status === 'Done') return { state: 'done', why: c.Result || 'done' };
    if (c.Status === 'Queued' || c.Status === 'Handling') {
      if (CMD_GONE.includes(hostState)) return { state: 'lost', why: `its server ${c.PartitionKey} is ${String(hostState).toLowerCase()} - nothing will carry it out; send it again for a job on an active server` };
      return c.Status === 'Handling' ? { state: 'accepted', why: `taken up${c.ClaimedBy ? ' by ' + c.ClaimedBy : ''} - working on it` } : { state: 'waiting', why: 'waiting for a server' };
    }
    return { state: 'refused', why: c.Result || c.Status || 'refused' };
  }
  const cmdOpen = st => st === 'waiting' || st === 'accepted';

  // ---- SETTINGS-PAGE-1 (framework 12.4c, 1.2.21): ONE Settings page in SI's and PIM's model. Its areas, in this FIXED
  // order (SI's category order: Mail & notifications, Schedules & what runs, Licence & updates, then sign-in / users, then
  // Web app); index.html holds one section per area in the same order (web/tests/SettingsPageTests.cs checks both).
  const SETTINGS_AREAS = [
    ['mail', 'Mail & notifications'], ['schedules', 'Schedules & what runs'], ['licence', 'Licence & updates'],
    ['access', 'Users & roles'], ['webapp', 'Web app']];
  // which area to show: the one asked for (a quick link, a deep link), else the one this browser showed last, else all
  // ('*' = Show all). An unknown name never hides everything.
  function settingsArea(want, areas, stored) {
    const ok = a => a === '*' || (areas || []).includes(a);
    return ok(want) ? want : ok(stored) ? stored : '*';
  }
  // the pages Settings replaced (Settings > Users, Settings > Schedule rules): an old address or bookmark lands on the area
  // that holds them now
  function viewAlias(v) { return v === 'admin' ? { view: 'settings', area: 'access' } : v === 'rules' ? { view: 'settings', area: 'schedules' } : null; }
  // the scroll highlight (Show all): the area whose heading has passed the bottom of the quick-link bar is the current
  // one - the last section whose top is at or above that line; above the first section, the first one
  function sectionInView(tops, line) {
    let cur = 0;
    (tops || []).forEach((t, i) => { if (t <= line + 1) cur = i; });
    return cur;
  }
  // NO-SILENT-ACTION-1 point 3: a saved list reads back as what was sent (any order, any case)
  const sameList = (a, b) => (a || []).map(x => String(x).toLowerCase()).sort().join('\n') === (b || []).map(x => String(x).toLowerCase()).sort().join('\n');

  // ---- BRAND-2.6 (1.2.21): numbers in the VIEWER's regional format, the person's own choice, remembered per browser. The
  // choices and the "Automatic" rule are SecurityInsight's (its DisplayCulture rule): Automatic follows the browser's
  // LANGUAGE, which an English browser on a Danish PC gets wrong - that is why the choice exists.
  const NUMBER_FORMATS = [
    ['auto', 'Automatic (browser language)'], ['da-DK', 'Danish (1.234,5)'], ['en-US', 'English US (1,234.5)'],
    ['en-GB', 'English UK (1,234.5)'], ['de-DE', 'German (1.234,5)'], ['sv-SE', 'Swedish (1 234,5)'], ['nb-NO', 'Norwegian (1 234,5)']];
  const NUM_FALLBACK = 'en-US';
  const NUM_LANG = { da: 'da-DK', en: 'en-US', de: 'de-DE', sv: 'sv-SE', nb: 'nb-NO', no: 'nb-NO', nn: 'nb-NO' };
  // the locale every number is written with: a person's chosen format as it is; NOT chosen (nothing, or a value from
  // elsewhere) = the install's default for everyone when an admin set one (1.2.21, sit.settings NumberFormatDefault);
  // Automatic (chosen, or as the default) = the first browser language we have a format for (a full tag, else its
  // language), else English US
  function numberLocale(choice, langs, def) {
    const known = NUMBER_FORMATS.map(f => f[0]).filter(f => f !== 'auto');
    const canon = x => known.find(k => k.toLowerCase() === String(x || '').trim().toLowerCase());
    if (canon(choice)) return canon(choice);
    if (String(choice || '').trim().toLowerCase() !== 'auto' && canon(def)) return canon(def);
    for (const l of langs || []) { const c = canon(l) || NUM_LANG[String(l || '').toLowerCase().split('-')[0]]; if (c) return c; }
    return NUM_FALLBACK;
  }
  // ONE formatter for every number a person reads (BRAND-2.6); exports and APIs keep plain numbers
  function fmtNumber(n, locale, digits) {
    const v = Number(n); if (n === null || n === undefined || n === '' || !isFinite(v)) return '';
    const d = digits || 0;
    try { return new Intl.NumberFormat(locale || NUM_FALLBACK, { minimumFractionDigits: d, maximumFractionDigits: d }).format(v); }
    catch { return new Intl.NumberFormat(NUM_FALLBACK, { minimumFractionDigits: d, maximumFractionDigits: d }).format(v); }
  }
  // ---- BRAND-2.10 (1.2.21 review J1-J3): ONE ISO local time formatter, the same as PIM's fmtTime - yyyy-MM-dd HH:mm
  // (:ss with seconds), in the VIEWER's time zone, with its zone label when asked (zone). Used on screen AND in the
  // evidence print. A bare yyyy-MM-dd is a day and stays as it is; something that is not a time is shown as it came.
  function tzLabel(d) {
    try {
      const p = new Intl.DateTimeFormat('en-GB', { timeZoneName: 'short' }).formatToParts(d).find(x => x.type === 'timeZoneName');
      if (p && p.value) return p.value;
    } catch { }
    const off = -d.getTimezoneOffset(), a = Math.abs(off), pad = n => (n < 10 ? '0' : '') + n;
    return 'UTC' + (off < 0 ? '-' : '+') + pad(Math.floor(a / 60)) + ':' + pad(a % 60);
  }
  function fmtTime(value, opts) {
    if (value === null || value === undefined || value === '') return '';
    const o = opts || {};
    if (typeof value === 'string' && /^\s*\d{4}-\d{2}-\d{2}\s*$/.test(value)) return value.trim();
    const d = value instanceof Date ? value : new Date(value);
    if (isNaN(d.getTime())) return String(value);
    const p = n => (n < 10 ? '0' : '') + n;
    const day = d.getFullYear() + '-' + p(d.getMonth() + 1) + '-' + p(d.getDate());
    if (o.dateOnly) return day;
    let t = day + ' ' + p(d.getHours()) + ':' + p(d.getMinutes());
    if (o.seconds) t += ':' + p(d.getSeconds());
    if (o.zone) t += ' ' + tzLabel(d);
    return t;
  }
  // BRAND-2.10 inputs: a day a person PICKS ('yyyy-MM-dd', a LOCAL calendar day) -> the UTC instant the server compares
  // against: local 00:00 of that day (start), or local 00:00 of the NEXT day (end: the day counts whole, the server's bound
  // is exclusive). Empty / not a day -> ''.
  function localDayToUtc(day, end) {
    const m = /^\s*(\d{4})-(\d{2})-(\d{2})\s*$/.exec(String(day == null ? '' : day)); if (!m) return '';
    const d = new Date(+m[1], +m[2] - 1, +m[3] + (end ? 1 : 0), 0, 0, 0, 0);
    return isNaN(d.getTime()) ? '' : d.toISOString();
  }
  g.sitCore = { ssResolve, ssCommit, runRefusal, RUN_FRESH_MIN, cmdMine, cmdOutcome, cmdOpen, SETTINGS_AREAS, settingsArea, viewAlias, sectionInView, sameList, NUMBER_FORMATS, numberLocale, fmtNumber, fmtTime, tzLabel, localDayToUtc };
})(typeof window !== 'undefined' ? window : globalThis);
if (typeof module !== 'undefined') module.exports = (typeof window !== 'undefined' ? window : globalThis).sitCore;
