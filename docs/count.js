// Counts visits to these pages by adding 1 to a few numbers at abacus.jasoncameron.dev, a free counter service.
// No cookies, no visitor ID, and nothing is stored in the browser. The numbers say how many visits a day, which page,
// roughly where from (for example "google") and how many clicks on Download. Like any web server, the service sees the
// visitor's IP address and browser type along with those.
// The numbers are shown at https://az-13.github.io/mirrorcord/stats/, which also has a button to not be counted.
(function () {
  'use strict';
  var site = 'https://az-13.github.io/mirrorcord/', space = 'mirrorcord-site';
  if (location.href.indexOf(site) !== 0) return;   // a copy on someone's own computer
  if (navigator.webdriver || /bot|crawl|spider|slurp|lighthouse|preview|headless/i.test(navigator.userAgent)) return;
  try { if (localStorage.getItem('mirrorcord-no-count')) return; } catch (e) { /* storage is off */ }

  var pages = {
    '': 'home', 'zh/': 'zh', 'iphone-mirroring-intel-mac/': 'intel', 'iphone-mirroring-eu/': 'eu',
    'scrcpy-for-iphone/': 'scrcpy', 'mirror-iphone-to-mac-usb/': 'usb',
    'de/iphone-synchronisierung-eu/': 'de', 'fr/recopie-iphone-europe/': 'fr'
  };
  var page = pages[(location.origin + location.pathname).slice(site.length).replace(/index\.html$/, '')];
  if (!page) return;

  function add(name) {
    var url = 'https://abacus.jasoncameron.dev/hit/' + space + '/' + name;
    // keepalive: a click on Download leaves the page before the answer comes.
    try {
      fetch(url, { mode: 'no-cors', credentials: 'omit', referrerPolicy: 'no-referrer', cache: 'no-store', keepalive: true })
        .catch(function () {});
    } catch (e) { /* an old browser: not counted */ }
  }

  function today() { return new Date().toISOString().slice(0, 10); }

  // Where the visitor came from, as one of a few names. null: from another page of this site.
  function source() {
    var tag = (/[?&](?:ref|utm_source)=([\w.-]+)/i.exec(location.search) || [])[1] || '', host = '';
    try { host = new URL(document.referrer).hostname; } catch (e) { /* none */ }
    if (host === location.hostname) return null;
    var from = (tag + ' ' + host).trim().toLowerCase();
    var known = [
      ['producthunt', /producthunt/], ['github', /github/],
      ['ai', /chatgpt|openai|perplexity|claude\.ai|gemini|copilot/], ['google', /(^|[ .])google/],
      ['search', /(^|[ .])bing([ .]|$)|duckduckgo|yahoo|ecosia|baidu|yandex|sogou|search\.brave|qwant|startpage|kagi|(^|[ .])so\.com/],
      ['x', /(^|[ .])(t\.co|x\.com)( |$)|^x( |$)|twitter/], ['reddit', /reddit/], ['facebook', /facebook|instagram|threads/],
      ['hackernews', /ycombinator|^hacker-?news/], ['youtube', /youtu/], ['china', /zhihu|v2ex|weibo|bilibili|douban|xiaohongshu/]
    ];
    for (var i = 0; i < known.length; i++) if (known[i][1].test(from)) return known[i][0];
    return host || tag ? 'other' : 'direct';
  }

  function count() {
    var entry = (performance.getEntriesByType && performance.getEntriesByType('navigation') || [])[0];
    if (!entry || entry.type === 'navigate' || entry.type === 'prerender') {   // not a reload, not the Back button
      add('views-' + today());
      add('page-' + page);
      var from = source();
      if (from) { add('visits-' + today()); add('from-' + from); }
    }
  }

  if (document.prerendering) document.addEventListener('prerenderingchange', count, { once: true });   // not seen yet
  else count();

  document.addEventListener('click', function (event) {
    // detail 2 is the second half of a double-click.
    var link = event.target.closest && event.target.closest('a[href*="/az-13/mirrorcord/releases"]');
    if (link && !(event.detail > 1)) { add('downloads-' + today()); add('download-' + page); }
  });
})();
