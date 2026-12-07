// edition.js - EDITIONS-1 (owner 2026-12-01: "Community + Pro as recommended"). The portal's edition: the header's Edition
// group, the Edition card under Settings, and the Pro parts of the pages shown disabled with ONE hint (HINT below).
// Loaded after app.js (a classic script: it uses app.js's api() and esc()).
// The server refuses a Pro action on Community anyway (error code "upgrade"); this only makes it visible before a click.
// Lapse: existing Pro settings stay visible and can be cleared; only new ones are blocked.
(function () {
  'use strict';
  const HINT = 'Available in ScheduleIT Pro';
  // NO-SILENT-ACTION-1 point 1 (1.2.19): the hint also says where the edition is seen and changed
  const WHERE = 'your edition and licence: Settings > Licence & updates';
  const WAITING = 'ScheduleIT Pro - waiting for its licence; Pro features start when it arrives.';
  const UNREADABLE = 'The licence could not be read - Pro features are paused until it can. Nothing was deleted and your jobs keep running.';
  let ED = null;   // /api/edition

  // the ONE reusable helper: does this edition have the feature, and the hint to show where it does not
  window.sitPro = {
    has: f => !ED || !ED.features || ED.features[f] !== false,   // unknown (not loaded yet) = no hint; the server decides
    hint: () => `<span class="pro-hint" title="${esc('See ' + WHERE)}">${esc(HINT)} - ${esc(WHERE)}</span>`,
    state: () => ED,
  };

  // where the Pro parts are. how: 'field' = disable the element; 'option' = disable the option; 'card' = the element's card:
  // its inputs disabled and the hint under its title (buttons stay, so existing settings can still be cleared);
  // 'banner' = the hint only; 'menu' = a context-menu entry
  const GATES = [
    ['packages', '#pk-new, #pk-upload, #pk-convert, button[data-pa="createjob"], button[data-pa="testrun"], button[data-pa="Approved"]', 'field'],
    ['packages', '#ad-type option[value="package"], #ta-type option[value="package"]', 'option'],
    ['packages', '#view-packages > .card:first-child > h3', 'banner'],
    ['cloud-jobs', 'input[name="ad-where"][value="cloud"]', 'field'],
    ['run-options', 'button[data-a="runopts"], #ro-dry', 'field'],
    ['run-options', '#ctxmenu a[data-act="runopts"]', 'menu'],
    ['run-options', '#pp-list', 'card'],
    ['advanced-scheduling', '#wf-list, #sla-fb, #sr-cals', 'card'],
    ['advanced-scheduling', '#cal-name, #sr-add-cal', 'field'],
    ['advanced-scheduling', '#wd-kind option[value="weekly"], #wd-kind option[value="patchTuesday"], #wd-mode option[value="catchup"]', 'option'],
    ['advanced-alerting', '#al-qf, #al-qt, #al-dig, #al-df', 'field'],
    ['advanced-alerting', '#sr-groups', 'card'],
  ];
  function hintAfter(el) {
    if (el.nextElementSibling?.classList.contains('pro-hint')) return;
    el.insertAdjacentHTML('afterend', window.sitPro.hint());
  }
  function gate(el, how) {
    if (el.dataset.proDone) return;
    el.dataset.proDone = '1';
    if (how === 'field') { el.disabled = true; el.title = `${HINT} - ${WHERE}`; const lab = el.closest('label'); hintAfter(lab || el); }
    else if (how === 'option') { el.disabled = true; el.textContent += ' - Pro'; }
    else if (how === 'menu') { el.classList.add('dis'); el.title = `${HINT} - ${WHERE}`; el.textContent += ' (Pro)'; }
    else if (how === 'banner') { hintAfter(el); }
    else if (how === 'card') {
      const card = el.closest('.card') || el;
      card.classList.add('pro-off');
      card.querySelectorAll('input, select, textarea').forEach(x => { x.disabled = true; });
      card.querySelectorAll('a[data-a="rowadd"]').forEach(x => x.classList.add('hidden'));
      const h = card.querySelector('h3, h4'); if (h) hintAfter(h);
    }
  }
  function apply() {
    if (!ED || ED.pro) return;
    for (const [f, sel, how] of GATES) if (!window.sitPro.has(f)) document.querySelectorAll(sel).forEach(el => gate(el, how));
  }
  let queued = false;
  const later = () => { if (queued) return; queued = true; requestAnimationFrame(() => { queued = false; apply(); }); };
  new MutationObserver(later).observe(document.body, { childList: true, subtree: true });

  const day = d => d ? esc(d) : '-';
  // the 60-day trial (framework SITE-PARITY-1 row 4; 1.2.29): a Pro licence whose sku says trial - Invardia issues it, the
  // install only reads it. The trial banner says when it ends, and that it ended; nothing else differs from Pro.
  // Invardia 2026-12-06: a trial is a PLAIN Pro licence (sku "Pro", no trial flag) whose validFrom -> validTo span is 59-60
  // days; a trial = a verified licence spanning 59-60 days (never a 44-day provisional licence of a paying order; release review 1.2.29, H1), or a sku that says trial. The same rule as the heartbeat
  // (Test-SitTrialSpan, src/ScheduleIT/ScheduleIT.psm1).
  const spanDays = () => { const f = Date.parse(String(ED.validFrom) + 'T00:00:00Z'), t = Date.parse(String(ED.validTo) + 'T00:00:00Z'); return isNaN(f) || isNaN(t) ? null : Math.round((t - f) / 86400000); };
  const isTrial = () => !!ED && (/trial/i.test(ED.sku || '') || (() => { const s = spanDays(); return s != null && s >= 59 && s <= 60; })());
  function daysLeft(validTo) {   // the licence is valid THROUGH validTo (yyyy-MM-dd, UTC)
    const end = Date.parse(`${validTo}T00:00:00Z`);
    if (isNaN(end)) return null;
    return Math.max(0, Math.ceil((end + 86400000 - Date.now()) / 86400000));
  }
  function trialText() {
    if (!isTrial() || ED.waiting || ED.unreadable || ED.edition === 'unknown') return '';
    if (ED.pro && !ED.inGrace) {
      const n = daysLeft(ED.validTo);
      return `ScheduleIT Pro trial: ends on ${day(ED.validTo)}${n == null ? '' : ` (${esc(n)} ${n === 1 ? 'day' : 'days'} left)`}. Pro features stop when it ends; your jobs keep running. To keep Pro, order a licence at invardia.com.`;
    }
    if (ED.pro && ED.inGrace) return `Your ScheduleIT Pro trial ended on ${day(ED.validTo)}. Pro features keep working until ${day(ED.graceUntil)}; order a licence at invardia.com to keep them.`;
    if (ED.lapsed) return 'Your ScheduleIT Pro trial has ended. Nothing was deleted and your jobs keep running; new Pro settings and Pro actions need a licence (invardia.com).';
    return '';
  }
  function label() {
    if (!ED) return '-';
    if (ED.edition === 'unknown') return 'Not read yet';   // no summary yet: nothing is refused (the server checks too)
    if (ED.waiting) return 'Pro · waiting for its licence';   // INSTALL-1: a Pro install before its licence - gates like Community
    if (ED.unreadable) return 'Community · licence not readable';   // N1: gates like Community until the licence can be read
    if (ED.pro) return isTrial() ? (ED.inGrace ? 'Pro trial · ended, in grace' : 'Pro trial') : (ED.inGrace ? 'Pro · in grace' : 'Pro');
    return ED.lapsed ? (isTrial() ? 'Community · trial ended' : 'Community · Pro ended') : 'Community';
  }
  function serversText() {
    const s = ED?.servers || {};
    if (s.limit == null) return `${esc(s.used ?? 0)} enrolled${ED?.pro ? ' (no limit in the licence)' : ''}`;
    // Community (and a lapsed, unreadable or waiting install): 2 servers; Pro: 5 + packs of 10. Servers over the limit keep running.
    const more = ED?.pro ? 'a new server needs a pack of 10 more' : 'Community includes 2 servers; a Pro licence includes 5';
    const warn = s.state === 'warn' ? ' - nearly all in use' : s.state === 'at' ? ` - all in use: ${more}` : s.state === 'over' ? ` - more than ${ED?.pro ? 'the licence includes' : 'Community includes'}; they keep running, a new one is not added` : '';
    return `${esc(s.used)} of ${esc(s.limit)} enrolled${esc(warn)}`;
  }
  function paint() {
    const h = document.getElementById('h-edition');
    if (h) { h.textContent = label(); h.parentElement.title = ED ? (ED.reason || '') : ''; }
    // the trial banner on every page (shown only for a trial licence): its end date, the days left, and once it ended
    const tb = document.getElementById('trial-banner');
    if (tb) { const t = ED ? trialText() : ''; tb.innerHTML = t; tb.classList.toggle('hidden', !t); tb.classList.toggle('trial-ended', !!t && !(ED.pro && !ED.inGrace)); }
    const b = document.getElementById('ed-body'); if (!b || !ED) return;
    const st = ED.waiting ? '<span class="badge b-Paused">waiting for its licence</span>' : ED.unreadable ? '<span class="badge b-Failed">licence not readable</span>' : ED.edition === 'unknown' ? '<span class="badge b-inactive">not read yet</span>' : ED.pro ? (ED.inGrace ? `<span class="badge b-Paused">in grace until ${day(ED.graceUntil)}</span>` : '<span class="badge b-Succeeded">valid</span>')
      : ED.lapsed ? '<span class="badge b-Failed">ended</span>' : '<span class="badge b-inactive">no licence needed</span>';
    b.innerHTML = `<div class="kv">
      <div>Edition</div><div><b>${esc(label())}</b> ${st}</div>
      ${ED.pro || ED.lapsed ? `<div>Valid</div><div>${day(ED.validFrom)} to ${day(ED.validTo)}${ED.graceUntil ? ` <span class="muted">(grace until ${day(ED.graceUntil)})</span>` : ''}</div>` : ''}
      <div>Servers</div><div>${serversText()}${ED.limitProblem ? ` <span class="pro-hint">${esc(ED.limitProblem)}</span>` : ''}</div>
      <div>Azure jobs</div><div class="muted">not counted</div>
      <div>Status</div><div class="muted">${esc(ED.reason || '')}</div></div>
      ${trialText() ? `<p class="warnbox">${trialText()}</p>` : ''}${ED.waiting ? `<p class="warnbox">${esc(WAITING)}</p>` : ''}${ED.unreadable ? `<p class="warnbox">${esc(UNREADABLE)}</p>` : ''}${ED.pro || ED.waiting || ED.unreadable || ED.edition === 'unknown' ? '' : `<p class="muted">${esc(ED.lapsed
        ? 'Your ScheduleIT Pro licence has ended. Nothing was deleted and nothing that runs was stopped: your jobs keep running as they are. New Pro settings and Pro actions need the licence again.'
        : 'ScheduleIT Community is a complete scheduler on up to 2 of your own Windows servers. ScheduleIT Pro adds script packages, Azure jobs, advanced scheduling and alerting, and run with options. The remote trigger is off (a replacement is being designed).')}</p>`}`;
  }
  async function load() {
    try { ED = await api('/api/edition'); } catch { return; }
    paint(); apply();
  }
  load();
  setInterval(() => { if (!document.hidden) load(); }, 300000);
})();
