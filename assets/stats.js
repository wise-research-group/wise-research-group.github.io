/* Visit statistics for the WISE Research Group website.
   Counted with GoatCounter (assets/count.js): no cookies, no personal data, no
   stored IP addresses. What is recorded, besides each page visit:
     download/<file>          a PDF or other file link was clicked
     paper/<doi>              a paper link (DOI) was clicked
     out/<site>/<path>        another outside link was clicked
     email                    the email address was clicked
     film/play, film/half, film/end   the facility film was started, half watched, finished
     read-to-end/<page>       the reader reached the footer of a long page
     time/<page>/<range>      engaged time on the page, in ranges
   Engaged time counts only while the page is visible, and stops after 5 minutes
   without scrolling, clicking, typing or moving the pointer. It is sent once per
   page view, when the reader first leaves or hides the page. */
(function () {
  'use strict';
  var gc = window.goatcounter = window.goatcounter || {};
  gc.endpoint = 'https://wise-research-group.goatcounter.com/count';
  gc.no_events = true;                                   // events are sent below
  if (document.querySelector('meta[name="wise-404"]'))   // keep the missing address
    gc.path = location.pathname + location.search;

  function send(path, title, ref) {
    if (!gc.count) return;                               // script blocked or not loaded
    try {
      gc.count({path: path.slice(0, 200), title: (title || '').replace(/\s+/g, ' ').trim().slice(0, 150),
                referrer: ref || location.pathname, event: true});
    } catch (e) { /* never disturb the page */ }
  }
  function page() {
    var p = location.pathname.replace(/^.*\//, '').replace(/\.html$/, '');
    return p || 'index';
  }

  // Downloads, paper links, outside links and email
  var FILE = /\.(pdf|zip|tex|csv|xlsx?|docx?|pptx?|mp4|mov)$/i;
  function onClick(ev) {
    var a = ev.target && ev.target.closest ? ev.target.closest('a[href]') : null;
    if (!a) return;
    var href = a.getAttribute('href') || '', text = a.textContent || a.getAttribute('aria-label') || '';
    if (/^mailto:/i.test(href)) return send('email', 'Email link');
    var u;
    try { u = new URL(href, location.href); } catch (e) { return; }
    if (u.protocol !== 'http:' && u.protocol !== 'https:') return;
    var same = u.host === location.host;
    if (FILE.test(u.pathname)) return send('download/' + u.pathname.replace(/^.*\//, ''), text);
    if (same) return;
    var host = u.host.replace(/^www\./, '');
    if (host === 'doi.org' || host === 'dx.doi.org') {
      if (/^\s*(https?:|doi)/i.test(text)) {          // link shows the address: use the citation around it
        var c = a.closest('li, p, td, article');
        if (c) text = c.textContent;
      }
      return send('paper/' + decodeURIComponent(u.pathname.slice(1)), text);
    }
    send('out/' + host + u.pathname.replace(/\/$/, ''), text);
  }
  document.addEventListener('click', onClick, true);
  document.addEventListener('auxclick', function (ev) { if (ev.button === 1) onClick(ev); }, true);

  // The facility film (the only video with controls)
  function watchFilm() {
    var v = document.querySelector('video[controls]');
    if (!v) return;
    var sent = {};
    function once(k) { if (!sent[k]) { sent[k] = 1; send('film/' + k, 'Facility film: ' + k); } }
    v.addEventListener('play', function () { once('play'); });
    v.addEventListener('timeupdate', function () { if (v.duration && v.currentTime / v.duration >= 0.5) once('half'); });
    v.addEventListener('ended', function () { once('end'); });
  }

  // Reaching the end of a long page
  function watchEnd() {
    var f = document.querySelector('footer.site-footer');
    if (!f || !('IntersectionObserver' in window)) return;
    var io = new IntersectionObserver(function (es) {
      for (var i = 0; i < es.length; i++) if (es[i].isIntersecting) {
        io.disconnect();
        if (document.documentElement.scrollHeight > 1.5 * window.innerHeight)
          send('read-to-end/' + page(), 'Reached the end of the page');
      }
    });
    io.observe(f);
  }

  // Engaged time
  var IDLE = 300000, active = 0, last = performance.now(), lastInput = last, done = false;
  function tick() {
    var now = performance.now();
    if (document.visibilityState === 'visible') active += Math.max(0, Math.min(now, lastInput + IDLE) - Math.max(last, 0));
    last = now;
  }
  function input() { tick(); lastInput = performance.now(); }
  ['scroll', 'pointerdown', 'pointermove', 'keydown', 'touchstart', 'wheel'].forEach(function (t) {
    window.addEventListener(t, input, {passive: true, capture: true});
  });
  function range(ms) {
    var s = ms / 1000;
    return s < 10 ? '0-10s' : s < 30 ? '10-30s' : s < 60 ? '30-60s' : s < 180 ? '1-3min' : s < 600 ? '3-10min' : '10min+';
  }
  function finish() {
    if (done) return;
    tick();
    done = true;
    send('time/' + page() + '/' + range(active), 'Engaged time on ' + page() + ': ' + range(active));
  }
  document.addEventListener('visibilitychange', function () {
    if (document.visibilityState === 'hidden') finish(); else { last = performance.now(); }
  });
  window.addEventListener('pagehide', finish);

  if (document.readyState === 'loading')
    document.addEventListener('DOMContentLoaded', function () { watchFilm(); watchEnd(); });
  else { watchFilm(); watchEnd(); }
})();
