import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';
import { runInNewContext } from 'node:vm';

const prefix = 'https://cached.info/join#';
const read = path => readFileSync(new URL(path, import.meta.url), 'utf8');
const html = read('./join.html');
const script = html.match(/<script>([\s\S]+?)<\/script>/)[1];
const style = html.match(/<style>([\s\S]+?)<\/style>/)[1];
const fixtures = JSON.parse(read('../../app/test/fixtures/invite_links_v1.json'));

function loadPage(url) {
  const nodes = Object.fromEntries(['heading', 'code', 'invite', 'missing'].map(id => [id, {}]));
  const changes = [];
  const location = {};
  const events = {};
  function navigate(href) {
    const parsed = new URL(href);
    Object.assign(location, { href, pathname: parsed.pathname, search: parsed.search });
  }
  navigate(url);
  const api = {};
  const blocked = () => assert.fail('The invite page must render without network, clipboard or storage');
  const history = {
    state: null,
    replaceState: (_, __, path) => {
      changes.push(path);
      navigate(new URL(path, location.href).href);
    },
  };
  runInNewContext(script.replace("addEventListener('hashchange', refresh);",
    "testApi.decode = decode; addEventListener('hashchange', refresh);"), {
    addEventListener: (event, handler) => { events[event] = handler; },
    atob, btoa, TextDecoder, document: { getElementById: id => nodes[id] },
    location, history, testApi: api, fetch: blocked, XMLHttpRequest: blocked,
    navigator: { sendBeacon: blocked, clipboard: { readText: blocked, writeText: blocked } },
    localStorage: { setItem: blocked }, sessionStorage: { setItem: blocked },
  });
  return { ...api, nodes, changes, location, setHash: href => { navigate(href); events.hashchange(); } };
}

for (const vector of fixtures.valid) {
  test(vector.label, () => {
    const url = prefix + vector.fragment;
    const page = loadPage(url);
    assert.equal(page.nodes.heading.textContent, vector.name ? 'Join ' + vector.name + ' in Cache' : 'Join a group in Cache');
    assert.equal(page.nodes.code.textContent, vector.code);
    assert.equal(page.nodes.invite.hidden, false);
    assert.equal(page.nodes.missing.hidden, true);
    assert.equal(Buffer.from(page.decode(url).anchor).toString('hex'), vector.anchor);
    assert.deepEqual(page.changes, ['/join']);
    assert.equal(page.location.href, 'https://cached.info/join');
    assert.equal(Object.hasOwn(page.nodes.heading, 'innerHTML'), false);
  });
}

for (const vector of fixtures.invalid) {
  test('reject ' + vector.label, () => {
    const url = vector.url ?? prefix + vector.suffix;
    const page = loadPage(url);
    assert.equal(page.nodes.heading.textContent, 'Join a group in Cache');
    assert.equal(page.nodes.code.textContent, '');
    assert.equal(page.nodes.invite.hidden, true);
    assert.equal(page.nodes.missing.hidden, false);
  });
}

test('missing fragments and hash changes do not retain earlier codes in the document', () => {
  const two = fixtures.valid.slice(0, 2);
  const page = loadPage('https://cached.info/join');
  assert.equal(page.nodes.missing.hidden, false);
  for (const vector of two) {
    page.setHash(prefix + vector.fragment);
    assert.equal(page.nodes.code.textContent, vector.code);
    assert.equal(page.location.href, 'https://cached.info/join');
  }
  page.setHash(prefix + 'broken');
  assert.equal(page.nodes.code.textContent, '');
  assert.equal(page.nodes.missing.hidden, false);
  assert.deepEqual(page.changes, ['/join', '/join', '/join']);
});

test('the fallback checks the browser URL as supplied', () => {
  const url = ' ' + prefix + fixtures.valid[0].fragment;
  assert.equal(loadPage(url).nodes.invite.hidden, true);
});

test('the page permits only hashed inline code and fixed store links with no referrer', () => {
  const policy = html.match(/Content-Security-Policy" content="([^"]+)"/)[1];
  for (const [directive, body] of [['script-src', script], ['style-src', style]]) {
    const hash = createHash('sha256').update(body).digest('base64');
    assert.ok(policy.split('; ').includes(directive + " 'sha256-" + hash + "'"));
  }
  for (const rule of ["default-src 'none'", "connect-src 'none'", "form-action 'none'", "base-uri 'none'", "img-src data:"]) {
    assert.ok(policy.split('; ').includes(rule));
  }
  assert.ok(html.indexOf('name="referrer" content="no-referrer"') < html.indexOf('<script>'));
  assert.equal((html.match(/<script\b/g) ?? []).length, 1);
  assert.doesNotMatch(html, /\b(?:src|srcset|action)=|\bhttp-equiv="refresh"/i);
  assert.match(html, /<link rel="icon" href="data:image\/gif;base64,[A-Za-z0-9+/=]+">/);
  assert.deepEqual([...html.matchAll(/<a rel="noreferrer" href="([^"]+)"/g)].map(match => match[1]), [
    'https://play.google.com/apps/testing/com.happylittlellc.cache',
    'https://play.google.com/store/apps/details?id=com.happylittlellc.cache',
    'https://testflight.apple.com/join/EcC7T8wx',
  ]);
});

test('association files restrict the app identities and the Apple path', () => {
  const [android] = JSON.parse(read('./assetlinks.json'));
  assert.deepEqual(android.relation, ['delegate_permission/common.handle_all_urls']);
  assert.equal(android.target.namespace, 'android_app');
  assert.equal(android.target.package_name, 'com.happylittlellc.cache');
  for (const fingerprint of android.target.sha256_cert_fingerprints) {
    assert.match(fingerprint, /^(?:REPLACE_WITH_PLAY_APP_SIGNING_SHA256_FROM_PLAY_CONSOLE|[A-F0-9]{2}(?::[A-F0-9]{2}){31})$/i);
  }
  assert.deepEqual(JSON.parse(read('./apple-app-site-association')), {
    applinks: { details: [{ appIDs: ['7G87LQAK4J.com.happylittle.cache'], components: [{ '/': '/join' }] }] },
  });
});
