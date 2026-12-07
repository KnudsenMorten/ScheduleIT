// ScheduleIT theme (framework BRAND-2.5): Auto (follows the OS) / Light / Dark, remembered per browser, applied BEFORE
// first paint - this file is a plain, non-deferred <script> in <head>, so nothing flashes. Every storage access is in
// try/catch (a locked-down browser simply gets Auto). app.js wires the header's THEME switch to window.sitTheme.
(function () {
  var KEY = 'sit.theme';
  var mq = window.matchMedia ? window.matchMedia('(prefers-color-scheme: dark)') : null;
  function choice() { try { var v = localStorage.getItem(KEY); return v === 'light' || v === 'dark' ? v : 'auto'; } catch (e) { return 'auto'; } }
  function apply(c) {
    var dark = c === 'dark' || (c === 'auto' && !!(mq && mq.matches));
    document.documentElement.setAttribute('data-theme', dark ? 'dark' : 'light');
    document.documentElement.setAttribute('data-theme-choice', c);
  }
  apply(choice());
  if (mq && mq.addEventListener) mq.addEventListener('change', function () { if (choice() === 'auto') apply('auto'); });
  window.sitTheme = {
    get: choice,
    set: function (c) { try { localStorage.setItem(KEY, c); } catch (e) { } apply(c); }
  };
})();
