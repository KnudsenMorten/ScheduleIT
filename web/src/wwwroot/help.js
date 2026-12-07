// ScheduleIT Help area (framework BRAND-2.13 point 5 + WHATS-NEW-1): Help + glossary, Documentation, Function library
// (ADMIN-UX-1 point 9), What's new.
// What's new is drawn by Invardia's ONE shared renderer (/whatsnew/whats-new.js, embedded unchanged); the cards are
// /whats-new/index.json, written at deploy from the repo's whats-new/<version>.json (one per released version).
import { renderWhatsNew, shouldShowNewBadge, markWhatsNewSeen } from '/whatsnew/whats-new.js';

const WN = { productName: 'ScheduleIT', product: 'scheduleit' };
const $ = (s, r = document) => r.querySelector(s), $$ = (s, r = document) => [...r.querySelectorAll(s)];
const esc = s => String(s ?? '').replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
let files = null, tab = 'guide', docs = null;

// the documents and cards are behind the role check: an expired sign-in token answers 401 (or a 403 without our JSON) -
// refresh the sign-in once and try again, as app.js does (review 2026-11-30)
async function getAuthed(path) {
  const go = () => fetch(path, { credentials: 'same-origin', cache: 'no-cache' });
  let r = await go();
  if (r.status === 401 || (r.status === 403 && !(r.headers.get('content-type') || '').includes('json'))) {
    try { await fetch('/.auth/refresh', { credentials: 'same-origin' }); } catch { }
    r = await go();
  }
  return r;
}
async function getJson(path) {
  const r = await getAuthed(path);
  if (!r.ok) throw new Error(`HTTP ${r.status}`);
  return r.json();
}
async function loadFiles() {
  if (files) return files;
  try { files = await getJson('/whats-new/index.json'); } catch { return []; }   // not cached: the next open tries again
  return files;
}
function badge() { const on = shouldShowNewBadge(files || [], WN); $$('[data-wn-badge]').forEach(b => b.classList.toggle('hidden', !on)); }

// ---- the docs: the install's own product docs, rendered here (Invardia 2026-11-30: in-app while ScheduleIT is internal)
// A small Markdown subset (headings, lists, tables, code, quotes, bold / italic / code / links). Everything is escaped
// FIRST; only these tags are produced, and a link keeps only http(s), a same-site path or an anchor.
function inline(t) {
  return esc(t)
    .replace(/`([^`]+)`/g, '<code>$1</code>')
    .replace(/\*\*([^*]+)\*\*/g, '<b>$1</b>')
    .replace(/(^|[\s(])\*([^*\s][^*]*)\*/g, '$1<i>$2</i>')
    .replace(/!\[[^\]]*\]\([^)]*\)/g, '')
    .replace(/\[([^\]]+)\]\(([^)\s]+)\)/g, (m, txt, href) => {
      const h = href.replace(/&amp;/g, '&');
      if (/^https:\/\//i.test(h)) return `<a href="${esc(h)}" target="_blank" rel="noopener noreferrer">${txt}</a>`;
      const d = /(?:^|\/)([A-Za-z]+)\.md(#.*)?$/.exec(h);
      if (d && docs && docs.some(x => x.file === d[1] + '.md')) return `<a data-doc="${esc(d[1] + '.md')}">${txt}</a>`;
      return txt;
    });
}
function markdown(src) {
  const out = [], lines = src.replace(/\r/g, '').split('\n');
  let i = 0;
  while (i < lines.length) {
    const l = lines[i];
    if (/^```/.test(l)) { const b = []; i++; while (i < lines.length && !/^```/.test(lines[i])) b.push(lines[i++]); i++; out.push(`<pre><code>${esc(b.join('\n'))}</code></pre>`); continue; }
    const h = /^(#{1,6})\s+(.*)$/.exec(l); if (h) { const n = Math.min(h[1].length + 1, 6); out.push(`<h${n}>${inline(h[2])}</h${n}>`); i++; continue; }
    if (/^\s*\|/.test(l)) {
      const rows = []; while (i < lines.length && /^\s*\|/.test(lines[i])) rows.push(lines[i++]);
      const cells = r => r.trim().replace(/^\||\|$/g, '').split('|').map(c => c.trim());
      const body = rows.filter((r, k) => !(k === 1 && /^[\s|:-]+$/.test(r)));
      out.push('<div class="tablewrap"><table class="grid">' + body.map((r, k) => `<tr>${cells(r).map(c => k === 0 ? `<th>${inline(c)}</th>` : `<td>${inline(c)}</td>`).join('')}</tr>`).join('') + '</table></div>');
      continue;
    }
    if (/^\s*>/.test(l)) { const b = []; while (i < lines.length && /^\s*>/.test(lines[i])) b.push(lines[i++].replace(/^\s*>\s?/, '')); out.push(`<blockquote>${inline(b.join(' '))}</blockquote>`); continue; }
    if (/^\s*([-*]|\d+\.)\s+/.test(l)) {
      const ol = /^\s*\d+\./.test(l), b = [];
      while (i < lines.length && (/^\s*([-*]|\d+\.)\s+/.test(lines[i]) || (/^\s{2,}\S/.test(lines[i]) && b.length))) {
        const m = /^(\s*)(?:[-*]|\d+\.)\s+(.*)$/.exec(lines[i]);
        if (m) b.push({ d: m[1].length, t: m[2] }); else b[b.length - 1].t += ' ' + lines[i].trim();
        i++;
      }
      out.push(`<${ol ? 'ol' : 'ul'}>` + b.map(x => `<li style="margin-left:${Math.floor(x.d / 2) * 18}px">${inline(x.t)}</li>`).join('') + `</${ol ? 'ol' : 'ul'}>`);
      continue;
    }
    if (/^\s*(-{3,}|\*{3,})\s*$/.test(l)) { out.push('<hr>'); i++; continue; }
    if (!l.trim()) { i++; continue; }
    const p = []; while (i < lines.length && lines[i].trim() && !/^(#|```|\s*\||\s*>|\s*([-*]|\d+\.)\s)/.test(lines[i])) p.push(lines[i++].trim());
    if (!p.length) { p.push(lines[i++].trim()); }
    out.push(`<p>${inline(p.join(' '))}</p>`);
  }
  return out.join('\n');
}
async function showDoc(file) {
  const body = $('#doc-body');
  $$('#doc-list a').forEach(a => a.classList.toggle('active', a.dataset.doc === file));
  try {
    const r = await getAuthed('/docs/' + encodeURIComponent(file));
    if (!r.ok) throw new Error(`HTTP ${r.status}`);
    body.innerHTML = markdown(await r.text());
  } catch (e) { body.innerHTML = `<p class="muted">This document could not be loaded (${esc(e.message)}).</p>`; }
}
async function loadDocs() {
  if (!docs) { try { docs = await getJson('/docs/index.json'); } catch { $('#doc-list').innerHTML = '<span class="muted">The documentation could not be loaded. Open the tab again to retry.</span>'; return; } }
  $('#doc-list').innerHTML = docs.length ? docs.map(d => `<a data-doc="${esc(d.file)}">${esc(d.title)}</a>`).join('') : '<span class="muted">No documentation is published with this version.</span>';
  if (docs.length && !$('#doc-body').innerHTML) showDoc(docs[0].file);
}

// ---- the function library (ADMIN-UX-1 point 9, owner 2026-12-01: "where can i see the function lib to use etc") ----------
// /functions.json is generated from ScheduleIT.Common's source at each release (tools/Export-SitFunctionLib.ps1): what a
// package may call, by group, with the conventions and the module -> REST map. The library packages come from the
// install's own approved library versions (GET /api/packages, then each version's manifest "exports").
let lib = null, libs = null;
const usage = f => (f.examples && f.examples[0]) || f.signature;
function fnHtml(f) {
  const params = f.parameters.length ? `<div class="tablewrap"><table class="grid fl-params"><thead><tr><th>Parameter</th><th>Type</th><th>Required</th><th>Default</th><th>What it is</th></tr></thead><tbody>${f.parameters.map(p =>
    `<tr><td class="mono">-${esc(p.name)}</td><td class="mono">${esc(p.type)}</td><td>${p.mandatory ? (p.sets.length ? 'in set ' + esc(p.sets.join(' / ')) : 'yes') : (p.sets.length ? 'set ' + esc(p.sets.join(' / ')) : 'no')}</td><td class="mono">${esc(p.default ?? '')}</td><td>${esc(p.help)}${p.values.length ? ` <span class="muted">(${esc(p.values.join(', '))})</span>` : ''}</td></tr>`).join('')}</tbody></table></div>` : '';
  const ex = (f.examples || []).map(e => `<pre><code>${esc(e)}</code></pre>`).join('');
  return `<div class="fl-fn" data-fn="${esc(f.name)}" data-q="${esc([f.name, f.synopsis, f.description, ...f.parameters.map(p => p.name)].join(' ').toLowerCase())}">
    <div class="fl-head"><h4>${esc(f.name)}</h4><span class="grow"></span><button class="ghost" data-copy="${esc(f.name)}">Copy usage</button></div>
    <p>${esc(f.synopsis)}</p>${f.description ? `<p class="muted">${esc(f.description)}</p>` : ''}
    <pre class="fl-sig"><code>${esc(f.signature)}</code></pre>${params}${ex ? '<div class="fl-cap">Example</div>' + ex : ''}</div>`;
}
async function loadFunctions() {
  const root = $('#fl-root');
  if (!lib) { try { lib = await getJson('/functions.json'); } catch { root.innerHTML = '<p class="muted">The function library could not be loaded. Open the tab again to retry.</p>'; return; } }
  root.innerHTML = `<div class="card text"><h3>How a package uses the library</h3><dl class="gloss">${lib.conventions.map(c => `<dt>${esc(c.title)}</dt><dd>${esc(c.text)}</dd>`).join('')}</dl></div>`
    + lib.groups.map(g => `<div class="card fl-group"><h3>${esc(g.name)}</h3>${g.functions.map(fnHtml).join('')}</div>`).join('')
    + `<div class="card fl-group"><h3>Instead of a PowerShell module</h3><div class="tablewrap"><table class="grid fl-params"><thead><tr><th>Module</th><th>Its commands start with</th><th>Use instead</th></tr></thead><tbody>${lib.moduleMap.map(m =>
      `<tr data-q="${esc([m.module, m.use, ...m.prefixes].join(' ').toLowerCase())}"><td>${esc(m.module)}${m.retired ? ' <span class="muted">(retired)</span>' : ''}</td><td class="mono">${m.prefixes.map(p => '*-' + esc(p) + '*').join(', ')}</td><td>${esc(m.use)}</td></tr>`).join('')}</tbody></table></div></div>`
    + `<div class="card fl-group" id="fl-libs"><h3>Library packages</h3><p class="muted">Loading the approved library packages…</p></div>`;
  filterFunctions();
  loadLibraries();
}
// the approved library versions of this install, the newest per library and major (a job uses a library by its major)
async function loadLibraries() {
  const box = $('#fl-libs');
  const head = '<h3>Library packages</h3><p class="muted">Your own approved libraries. A job lists one in "uses" (library and major) in its sit-package.json and calls its exported functions.</p>';
  try {
    if (!libs) {
      const r = await getAuthed('/api/packages?nowake=1');   // a plain read: opening Help never wakes the commands job
      if (r.status === 501) { libs = []; } else {
        if (!r.ok) throw new Error(`HTTP ${r.status}`);
        const all = ((await r.json()).versions || []).filter(v => v.Kind === 'library' && v.Decision === 'Approved' && v.ValidationState === 'Passed' && !v.Withdrawn);
        const newest = new Map();
        const cmp = (a, b) => { const x = a.split('.').map(Number), y = b.split('.').map(Number); for (let i = 0; i < 3; i++) if (x[i] !== y[i]) return x[i] - y[i]; return 0; };
        for (const v of all) { const k = v.PackageId + '|' + v.Version.split('.')[0]; if (!newest.has(k) || cmp(v.Version, newest.get(k).Version) > 0) newest.set(k, v); }
        libs = await Promise.all([...newest.values()].sort((a, b) => a.PackageId.localeCompare(b.PackageId) || cmp(a.Version, b.Version)).map(async v => {
          try {
            const d = await getJson(`/api/packages/${encodeURIComponent(v.PackageId)}/${encodeURIComponent(v.Version)}`);
            const files = d.files || [];
            const mf = files.find(f => f.path === 'sit-package.json');
            const m = JSON.parse((mf && mf.text) || d.version?.Manifest || '{}');
            const exports = (Array.isArray(m.exports) ? m.exports : []).map(String).sort();
            const text = files.filter(f => /\.ps[m]?1$/i.test(f.path) && f.text).map(f => f.text).join('\n');
            return { id: v.PackageId, version: v.Version, description: m.description || '', fns: exports.map(n => ({ name: n, synopsis: synopsisOf(text, n) })) };
          } catch (e) { return { id: v.PackageId, version: v.Version, error: e.message, fns: [] }; }
        }));
      }
    }
    box.innerHTML = head + (libs.length ? libs.map(l => `<div class="fl-fn" data-q="${esc([l.id, l.description, ...l.fns.map(f => f.name + ' ' + f.synopsis)].join(' ').toLowerCase())}">
      <div class="fl-head"><h4>${esc(l.id)} <span class="muted">${esc(l.version)}</span></h4></div>${l.description ? `<p>${esc(l.description)}</p>` : ''}
      ${l.error ? `<p class="muted">Its manifest could not be read (${esc(l.error)}).</p>` : l.fns.length ? `<div class="tablewrap"><table class="grid fl-params"><thead><tr><th>Exported function</th><th>What it does</th></tr></thead><tbody>${l.fns.map(f => `<tr><td class="mono">${esc(f.name)}</td><td>${esc(f.synopsis) || '<span class="muted">no synopsis in its help</span>'}</td></tr>`).join('')}</tbody></table></div>` : '<p class="muted">It exports no functions.</p>'}</div>`).join('')
      : '<p class="muted">No library package is approved on this install yet.</p>');
  } catch (e) { libs = null; box.innerHTML = head + `<p class="muted">The library packages could not be loaded (${esc(e.message)}). Open the tab again to retry.</p>`; }
  filterFunctions();
}
// the .SYNOPSIS of a library function's comment-based help (a plain text match, nothing runs)
function synopsisOf(text, name) {
  const at = text.search(new RegExp('function\\s+' + name.replace(/[.*+?^${}()|[\]\\-]/g, '\\$&') + '\\b', 'i'));
  if (at < 0) return '';
  const m = /\.SYNOPSIS[ \t]*\r?\n\s*([^\r\n]+)/i.exec(text.slice(at, at + 4000));
  return m ? m[1].trim() : '';
}
function filterFunctions() {
  const q = ($('#fl-search')?.value || '').trim().toLowerCase();
  let n = 0;
  $$('#fl-root .fl-group').forEach(g => {
    let any = false;
    $$('[data-q]', g).forEach(x => { const on = !q || x.dataset.q.includes(q); x.classList.toggle('hidden', !on); if (on) { any = true; if (x.dataset.fn) n++; } });
    g.classList.toggle('hidden', !!q && !any && g.id !== 'fl-libs');
  });
  const c = $('#fl-count'); if (c && lib) c.textContent = q ? `${n} matching function${n === 1 ? '' : 's'}` : '';
}
async function copyUsage(btn) {
  const f = lib && lib.groups.flatMap(g => g.functions).find(x => x.name === btn.dataset.copy);
  if (!f) return;
  const text = usage(f);
  try { await navigator.clipboard.writeText(text); btn.textContent = 'Copied'; }
  catch {
    // no clipboard access (an older browser, or not allowed): select the usage so Ctrl+C copies it
    const box = btn.closest('.fl-fn'), code = box.querySelector('.fl-cap + pre code') || box.querySelector('.fl-sig code');
    const range = document.createRange(); range.selectNodeContents(code);
    const sel = getSelection(); sel.removeAllRanges(); sel.addRange(range);
    btn.textContent = 'Selected - press Ctrl+C';
  }
  setTimeout(() => { btn.textContent = 'Copy usage'; }, 2500);
}

async function open(t = tab) {
  tab = t;
  $$('#help-tabs a').forEach(a => a.classList.toggle('active', a.dataset.htab === t));
  $$('#view-help .helppane').forEach(p => p.classList.toggle('hidden', p.id !== 'help-' + t));
  if (t === 'docs') loadDocs();
  if (t === 'functions' && (!lib || !libs)) loadFunctions();
  if (t !== 'whatsnew' && !files) loadFiles().then(badge);   // a failed first load: opening Help tries again
  if (t === 'whatsnew') {
    await loadFiles();
    if (!files) { $('#wn-root').innerHTML = '<p class="muted">What\'s new could not be loaded. Open the tab again to retry.</p>'; return; }
    renderWhatsNew($('#wn-root'), files, { ...WN, markSeen: true });
    badge();
  }
}

$('#help-tabs').addEventListener('click', e => { const a = e.target.closest('a[data-htab]'); if (a) open(a.dataset.htab); });
$('#help-docs').addEventListener('click', e => { const a = e.target.closest('a[data-doc]'); if (a) { e.preventDefault(); showDoc(a.dataset.doc); } });
$('#help-functions').addEventListener('click', e => { const b = e.target.closest('button[data-copy]'); if (b) copyUsage(b); });
$('#fl-search').addEventListener('input', filterFunctions);
window.sitHelp = { open };
// the blue New badge: if the first load of the cards fails (even after the sign-in retry), try again after 1, 2 and 4
// minutes, so the badge does not stay hidden until What's new is opened or the page is reloaded (review 2026-11-30, low)
(function retryBadge(n) { loadFiles().then(() => { badge(); if (!files && n < 3) setTimeout(() => retryBadge(n + 1), 60000 * 2 ** n); }); })(0);
// the page was opened on #help (or app.js asked for Help before this module loaded)
if (location.hash === '#help' || window.sitHelpPending) open(window.sitHelpPending || 'guide');
