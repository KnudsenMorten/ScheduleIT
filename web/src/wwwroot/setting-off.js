// setting-off.js - framework SETTING-OFF-BAR-1 (owner 2026-12-07: "it is important that all pages show if a setting is
// off"; EPS 2.1.99 is the model). ONE shared component: a page that depends on a setting shows ONE bar at the top when that
// setting is off - the setting in the Settings page's words (its label in settings-catalog.json), what being off means on
// THIS page, and a link that opens the setting. The state comes from GET /api/settings/off, read from the store on every
// page load (app.js settingOffBar); nothing here is kept between loads. Pure: no page access, so tests/js/setting-off.test.js
// runs it as it is. A classic script loaded BEFORE app.js.
// The edition's Pro parts are NOT in this bar: edition.js shows them (the Pro hints and the trial banner), once.
(function (g) {
  'use strict';
  const esc = s => String(s ?? '').replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));

  // ---- THE MAPPING, in ONE place: page (the view's id in index.html) -> setting key (settings-catalog.json) -> what the
  // setting being off means on that page. tests/js/setting-off.test.js checks every key, page and link against the files.
  const OFF_PAGES = {
    today: {
      alertMail: 'A run on this board that fails, is late or is missed is not mailed to anyone: it is only seen here.',
      alertLevel: 'Missed and late runs on this board are not mailed; failed runs still are.',
      maintenanceWindows: 'Scheduled runs it covers do not start: they show as held on this board. Run now still works.',
      jobAlertQuiet: 'A failed run of these jobs is not mailed at once: the mail waits for the quiet hours to end, or for the 07:00 daily digest.',
    },
    jobs: {
      alertMail: 'No job sends an alert mail, also not to the addresses set on a job itself.',
      maintenanceWindows: 'The jobs it covers do not start on their schedule until it ends. Run now still works.',
      jobAlertQuiet: 'These jobs mail their alerts late: after their quiet hours, or only in the 07:00 daily digest.',
      azureJobRights: 'A new job cannot run in Azure: New job offers only your servers.',
    },
    history: {
      maintenanceWindows: 'The runs it holds do not start, so they are not in this list.',
    },
    packages: {
      packageApproval: 'A SuperAdmin may approve their own package version: no second person checks it before your servers run it.',
      userRoles: 'A saved package version waits for a second SuperAdmin to approve it, and there is none.',
      azureJobRights: 'A container package cannot run in Azure here: no rights profile is set up for it.',
    },
    agents: {
      alertMail: 'A server that stops reporting is shown here, but nobody is mailed.',
      serverOnDemand: 'No alert is sent when these servers stop reporting: they show as offline until needed.',
      maintenanceWindows: 'Scheduled runs on the servers it covers do not start until it ends. Run now still works.',
    },
    health: {
      alertMail: 'The alerts below are recorded, but none is mailed.',
      alertLevel: 'Missed and late runs, findings and warnings below are listed but not mailed.',
      mailScopeProbe: 'The mail check cannot prove that ScheduleIT sends only from its own mailbox, and a new alert sender cannot be saved.',
      serverOnDemand: 'These servers are not counted as silent: no silent-server alert is sent for them.',
      supportLevel: 'Invardia\'s support cannot look into a problem shown here.',
    },
  };
  // the pages with no bar, on purpose: Get Started IS the list of setup states, Settings shows each value on its own card,
  // and no setting changes what the security timeline, the audit trail or the help pages show
  const OFF_NONE = ['getstarted', 'settings', 'secrel', 'audit', 'help'];

  // where each setting is opened: a view, with a Settings card (#settings?card=), a Get Started step (#getstarted?step=)
  // or a job's Rules tab (#jobs?job=<the job the state names>&tab=policy)
  const OFF_LINKS = {
    alertMail: { view: 'settings', card: 'am-card' },
    alertLevel: { view: 'settings', card: 'al-card' },
    mailScopeProbe: { view: 'settings', card: 'am-card' },
    maintenanceWindows: { view: 'settings', card: 'sr-win-card' },
    userRoles: { view: 'settings', card: 'roles-card' },
    serverOnDemand: { view: 'agents' },
    jobAlertQuiet: { view: 'jobs', tab: 'policy' },
    packageApproval: { view: 'getstarted', step: 'admins' },
    supportLevel: { view: 'getstarted', step: 'support' },
    azureJobRights: { view: 'getstarted', step: 'profiles' },
  };

  // a repeating window is checked by the page's own window rule (x.repeatNow: app.js windowAt, the agent's rule); a
  // one-off window by its from / to
  function windowNow(w, x) {
    if (!w) return false;
    if (w.repeat) return !!(x && x.repeatNow && x.repeatNow(w));
    const f = Date.parse(w.fromUtc), t = Date.parse(w.toUtc);
    return !isNaN(f) && !isNaN(t) && x.nowMs >= f && x.nowMs < t;
  }
  const hm = s => { const m = /^(\d{1,2}):(\d{2})$/.exec(String(s || '')); return m ? +m[1] * 60 + +m[2] : null; };
  // quiet hours (Copenhagen wall time, x.cphMinutes): from-to, over midnight when to is earlier
  function quietNow(j, x) {
    const f = hm(j.quietFrom), t = hm(j.quietTo), m = x.cphMinutes;
    if (f === null || t === null || f === t || m == null) return false;
    return f < t ? m >= f && m < t : m >= f || m < t;
  }
  const scopeText = w => w.scope === 'all' ? 'everything' : `${w.scope === 'group' ? 'group' : 'server'} ${w.name || ''}`;
  const n = (k, one, many) => `${k} ${k === 1 ? one : many}`;

  // when each setting counts as off: f = GET /api/settings/off, x = { nowMs, cphMinutes, repeatNow }. null = on; else
  // { text } (the state in plain words) and, for a per-job setting, the job the link opens
  const OFF_STATE = {
    alertMail: f => !f.alertMail ? null : !f.alertMail.sender ? { text: 'no sender mailbox is set' } : !f.alertMail.recipients ? { text: 'no recipient is set' }
      : f.alertMail.senderState === 'missing' ? { text: 'the sender mailbox cannot send' } : null,
    alertLevel: f => f.alertLevel === 'critical' ? { text: 'set to Critical only' } : null,
    mailScopeProbe: f => f.mailProbeSet === false ? { text: 'not set' } : null,
    maintenanceWindows: (f, x) => {
      const on = (f.maintenance || []).filter(w => windowNow(w, x));
      if (!on.length) return null;
      return { text: on.length === 1 ? `a window holds runs now: ${scopeText(on[0])}${on[0].reason ? ` (${on[0].reason})` : ''}` : `${on.length} windows hold runs now: ${on.map(scopeText).join(', ')}` };
    },
    userRoles: f => f.superAdmins == null || f.superAdmins >= 2 || f.singleAdmin ? null : { text: f.superAdmins === 1 ? 'only one person has the SuperAdmin role' : 'nobody has the SuperAdmin role' },
    serverOnDemand: f => { const s = f.onDemandServers || []; return s.length ? { text: `${n(s.length, 'server is an on-demand test server', 'servers are on-demand test servers')}: ${s.join(', ')}` } : null; },
    jobAlertQuiet: (f, x) => {
      const js = f.jobAlerts || [], quiet = js.filter(j => quietNow(j, x)), dig = js.filter(j => j.digestOnly);
      if (!quiet.length && !dig.length) return null;
      const parts = [];
      if (quiet.length) parts.push(n(quiet.length, 'job is in its quiet hours now', 'jobs are in their quiet hours now'));
      if (dig.length) parts.push(`${n(dig.length, 'job mails', 'jobs mail')} only the daily digest`);
      const first = quiet[0] || dig[0];
      return { text: `${parts.join('; ')} (${[...new Set([...quiet, ...dig].map(j => j.name || j.id))].slice(0, 5).join(', ')})`, job: first.id };
    },
    packageApproval: f => f.singleAdmin ? { text: 'one-person approval is switched on' } : null,
    supportLevel: f => f.supportLevel === 'none' ? { text: 'None' } : null,
    azureJobRights: f => f.cloudJobs !== false && f.runnersDeployed === 0 ? { text: 'no rights profile is set up in Azure' } : null,
  };

  const hasPage = page => Object.prototype.hasOwnProperty.call(OFF_PAGES, page);
  // the settings that are off on this page, in the mapping's order: [{ key, state, meaning, link }]
  function offItems(page, f, x) {
    if (!hasPage(page) || !f) return [];
    const out = [];
    for (const [key, meaning] of Object.entries(OFF_PAGES[page])) {
      const st = OFF_STATE[key](f, x || {});
      if (st) out.push({ key, state: st.text, meaning, link: { ...OFF_LINKS[key], ...(st.job ? { job: st.job } : {}) } });
    }
    return out;
  }
  // the address that opens a setting
  function offHref(link) {
    if (link.card) return `#${link.view}?card=${encodeURIComponent(link.card)}`;
    if (link.step) return `#${link.view}?step=${encodeURIComponent(link.step)}`;
    if (link.job) return `#${link.view}?job=${encodeURIComponent(link.job)}&tab=${encodeURIComponent(link.tab || 'overview')}`;
    return `#${link.view}`;
  }
  // the bar's content ('' = nothing is off: no bar). labels = key -> the setting's label (settings-catalog.json);
  // admin = the person may open Settings (a SuperAdmin); others read where it is changed
  function offBarHtml(items, labels, admin) {
    if (!items || !items.length) return '';
    const head = items.length === 1 ? 'A setting this page depends on is off - this can be why something here does not work:' : `${items.length} settings this page depends on are off - this can be why something here does not work:`;
    return `<div class="off-bar-head">${esc(head)}</div><ul>${items.map(it => `<li><b>${esc((labels && labels[it.key]) || it.key)}</b>: ${esc(it.state)}. ${esc(it.meaning)} <a href="${esc(offHref(it.link))}" data-off-go="${esc(it.key)}">Open the setting</a>${it.link.view === 'settings' && !admin ? ' <span class="muted">(a SuperAdmin changes it)</span>' : ''}</li>`).join('')}</ul>`;
  }

  g.sitOff = { OFF_PAGES, OFF_NONE, OFF_LINKS, OFF_STATE, hasPage, offItems, offHref, offBarHtml, windowNow, quietNow };
})(typeof window !== 'undefined' ? window : globalThis);
if (typeof module !== 'undefined') module.exports = (typeof window !== 'undefined' ? window : globalThis).sitOff;
