// Execute the shipped bootstrap without third-party test dependencies.
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { test } = require('node:test');

const root = path.resolve(__dirname, '../..');
const source = fs.readFileSync(path.join(root, 'app/web/cache_link_handoff.js'), 'utf8');
const signin = fs.readFileSync(path.join(root, 'server/src/pages/signin.html'), 'utf8');
const link = 'cachelink://link/CACHE-7KQF-M2XD-P4WN-R7TA-H3JC-V6YB-Q5LE-W2FS-ZQ';
const fragment = value => '#cachelink=' + encodeURIComponent(value);

function browser(address, options = {}) {
  let current = new URL(address);
  const listeners = new Map();
  const writes = [], cleanReloads = [];
  const originalState = { retained: 'router-state' };
  class Event {
    constructor(type, fields = {}) { this.type = type; Object.assign(this, fields); }
    stopImmediatePropagation() { this.stopped = true; }
  }
  const w = {
    Event,
    location: {
      get href() { return current.href; },
      get pathname() { return current.pathname; },
      get search() { return current.search; },
      get hash() { return current.hash; },
      replace(address) { cleanReloads.push(address); current = new URL(address, current); },
    },
    history: {
      state: originalState,
      replaceState(state, title, address) {
        if (options.rejectReplace) throw new Error('history unavailable');
        writes.push({ state, title, address });
        this.state = state;
        current = new URL(address, current);
      },
    },
    addEventListener(type, fn, capture) {
      const list = listeners.get(type) || [];
      list.push({ fn, capture: !!capture });
      listeners.set(type, list);
    },
    dispatchEvent(event) {
      const list = (listeners.get(event.type) || []).slice().sort((a, b) => Number(b.capture) - Number(a.capture));
      for (const { fn } of list) {
        fn(event);
        if (event.stopped) break;
      }
      return true;
    },
  };
  for (const name of ['localStorage', 'sessionStorage', 'navigator']) {
    Object.defineProperty(w, name, { get() { throw new Error('unexpected access: ' + name); } });
  }
  w.fetch = () => { throw new Error('unexpected network call'); };
  w.console = new Proxy({}, { get() { throw new Error('unexpected logging'); } });
  const context = vm.createContext({ window: w });
  const execute = () => vm.runInContext(source, context, { filename: 'cache_link_handoff.js' });
  if (options.before) options.before(w);
  execute();
  return {
    w, context, writes, cleanReloads, originalState, execute,
    get address() { return current.href; },
    navigate(hash, type = 'popstate') {
      const oldURL = current.href;
      current.hash = hash;
      const newURL = current.href;
      w.dispatchEvent(new Event(type, { oldURL, newURL, state: w.history.state }));
      return { oldURL, newURL };
    },
    queuedHash(fields) { w.dispatchEvent(new Event('hashchange', fields)); },
  };
}

test('cold handoff preserves the exact URI in RAM and removes it before delivery', () => {
  const mixed = 'CaChElInK://LiNk/CACHE1-AbCd234%2DXYZ';
  const b = browser('http://localhost:8443/cache/?view=wide' + fragment(mixed));
  assert.equal(b.address, 'http://localhost:8443/cache/?view=wide');
  assert.equal(b.w.cacheLinkHandoff.take(), mixed);
  assert.equal(b.w.cacheLinkHandoff.take(), null);
  assert.equal(b.w.history.state, b.originalState);
  assert.equal(b.writes.length, 1);
});

test('a desktop weather notice opens its place and alert once, even after sign-in', () => {
  const payload = {place: 'place:home', address: 'live:nws-alerts/at:43.5,-116/fire & wind'};
  const fragment = '#cachealert=' + encodeURIComponent(JSON.stringify(payload));
  const b = browser('https://localhost:8443/' + fragment);
  assert.equal(b.address, 'https://localhost:8443/');
  assert.equal(b.w.cacheLinkHandoff.take(), null);
  assert.equal(b.w.cacheLinkHandoff.restoreForReload(), true);
  const app = browser(b.address);
  assert.deepEqual(JSON.parse(app.w.cacheLinkHandoff.takeAlert()), payload);
  assert.equal(app.w.cacheLinkHandoff.takeAlert(), null);
  assert.equal(app.address, 'https://localhost:8443/');
  app.navigate('#cachealert=' + encodeURIComponent(JSON.stringify({place:'home', address:'https://other.example'})));
  assert.equal(app.w.cacheLinkHandoff.takeAlert(), null);
});

test('the maximum payload is accepted and an extra byte is rejected', () => {
  const exact = 'cachelink://link/' + 'A'.repeat(2048);
  assert.equal(exact.length, 2065);
  const b = browser('http://localhost/' + fragment(exact));
  assert.equal(b.w.cacheLinkHandoff.take(), exact);
  b.navigate(fragment(exact + 'A'));
  assert.equal(b.w.cacheLinkHandoff.take(), 'cachelink:');
});

const invalid = [
  '#cachelink=',
  '#cachelink=%ZZ',
  '#cachelink=%E0%A4',
  fragment('javascript:alert(1)'),
  fragment('CACHE-ABCD'),
  fragment('cachelink:CACHE1-X\nY'),
  fragment('cachelink:CACHE1-X\0Y'),
  fragment('cachelink:CACHE1-X\x7fY'),
  fragment('cachelink:CACHE1-é'),
  '#cachelink=' + 'a'.repeat(6200),
];
invalid.forEach((value, index) => test('invalid envelope ' + index + ' is scrubbed and reduced to a bounded invalid-code item', () => {
  const b = browser('http://localhost/' + value);
  assert.equal(b.w.location.hash, '');
  assert.equal(b.w.cacheLinkHandoff.take(), 'cachelink:');
}));

test('warm intent is removed before listeners see it and never reaches routing listeners', () => {
  let routeEvents = 0;
  const b = browser('http://localhost/?view=wide', {
    before(w) { w.addEventListener('popstate', () => routeEvents++); },
  });
  const delivered = [];
  b.w.addEventListener('cache-link-ready', () => {
    assert.equal(b.w.location.hash, '');
    delivered.push(b.w.cacheLinkHandoff.take());
  });
  b.w.addEventListener('popstate', () => routeEvents++);
  b.w.addEventListener('hashchange', () => routeEvents++);
  const queued = b.navigate(fragment(link));
  b.queuedHash(queued);
  assert.deepEqual(delivered, [link]);
  assert.equal(routeEvents, 0);
  assert.equal(b.address, 'http://localhost/?view=wide');
  assert.equal(b.w.history.state, b.originalState);
});

test('hashchange-only delivery is consumed, and unrelated navigation is untouched', () => {
  const b = browser('http://localhost/#/library');
  assert.equal(b.writes.length, 0);
  let routes = 0;
  b.w.addEventListener('hashchange', () => routes++);
  b.navigate(fragment(link), 'hashchange');
  assert.equal(b.w.cacheLinkHandoff.take(), link);
  assert.equal(routes, 0);
  b.navigate('#/settings', 'hashchange');
  assert.equal(routes, 1);
  assert.equal(b.w.location.hash, '#/settings');
  b.navigate('#other#cachelink=not-owned', 'hashchange');
  assert.equal(routes, 2);
  assert.equal(b.w.cacheLinkHandoff.take(), null);
});

test('one pending URI survives a later arrival and bootstrap repetition', () => {
  const b = browser('http://localhost/' + fragment(link));
  b.navigate(fragment('cachelink:CACHE1-SECOND'));
  b.execute();
  assert.equal(b.w.cacheLinkHandoff.take(), link);
  assert.equal(b.w.cacheLinkHandoff.take(), null);
  b.navigate(fragment('cachelink:CACHE1-NEXT'));
  assert.equal(b.w.cacheLinkHandoff.take(), 'cachelink:CACHE1-NEXT');
});

test('a consumed handoff is not replayed by another reload', () => {
  const b = browser('http://localhost/' + fragment(link));
  assert.equal(b.w.cacheLinkHandoff.take(), link);
  assert.equal(b.w.cacheLinkHandoff.restoreForReload(), false);
  const next = browser(b.address);
  assert.equal(next.w.cacheLinkHandoff.take(), null);
});

test('actual sign-in success restores the in-memory item just before reload, then the app consumes once', () => {
  const b = browser('http://localhost/' + fragment(link));
  assert.equal(b.w.location.hash, '', 'auth calls see the already cleaned address');
  const timeouts = [], reloaded = [];
  Object.assign(b.context, {
    clearAll() {}, flag() {}, say() {}, busy: false,
    setTimeout(fn, after) { timeouts.push({ fn, after }); },
    document: { body: { classList: { add() {} } } },
    location: { reload() { reloaded.push(b.address); } },
  });
  const success = signin.slice(signin.indexOf('  function success(){'), signin.indexOf('  function wrong(){'));
  assert.match(success, /window\.cacheLinkHandoff\.restoreForReload\(\);location\.reload\(\)/);
  vm.runInContext(success + '\nsuccess();', b.context);
  assert.equal(b.w.location.hash, '');
  timeouts.sort((a, z) => a.after - z.after).forEach(t => t.fn());
  assert.deepEqual(reloaded, ['http://localhost/' + fragment(link)]);
  const app = browser(reloaded[0]);
  assert.equal(app.w.location.hash, '');
  assert.equal(app.w.cacheLinkHandoff.take(), link);
  assert.equal(app.w.cacheLinkHandoff.take(), null);
});

test('sign-in reload leaves a later unrelated fragment unchanged', () => {
  const b = browser('http://localhost/' + fragment(link));
  b.navigate('#help');
  assert.equal(b.w.cacheLinkHandoff.restoreForReload(), false);
  assert.equal(b.w.location.hash, '#help');
});

test('history failure does not deliver the code and falls back to the clean address', () => {
  const b = browser('http://localhost/?view=wide' + fragment(link), { rejectReplace: true });
  assert.equal(b.w.cacheLinkHandoff.take(), null);
  assert.deepEqual(b.cleanReloads, ['/?view=wide']);
  assert.equal(b.w.location.hash, '');
});

test('the same early bootstrap is loaded by the app and embedded before sign-in requests', () => {
  const index = fs.readFileSync(path.join(root, 'app/web/index.html'), 'utf8');
  const pages = fs.readFileSync(path.join(root, 'server/src/pages.rs'), 'utf8');
  assert(index.indexOf('src="cache_link_handoff.js"') < index.indexOf('src="flutter_bootstrap.js"'));
  assert(signin.indexOf('{{LINK_HANDOFF}}') < signin.indexOf("fetch('/auth/state'"));
  assert(pages.includes('include_str!("../../app/web/cache_link_handoff.js")'));
  assert(!source.includes('</script'));
  const rendered = signin.replace('{{LINK_HANDOFF}}', source).replace('{{LOGO}}', 'data:image/png;base64,fixture');
  for (const unwanted of ['<link', '<script src', 'https://', 'URLSearchParams', '?state', '?mode', 'mock']) {
    assert(!rendered.includes(unwanted), 'self-contained sign-in invariant: ' + unwanted);
  }
});
