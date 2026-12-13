'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { test } = require('node:test');

// Run the exact article script over a small DOM fixture. The browser's TreeWalker handles
// traversal and FILTER_REJECT. The production script chooses the nodes, ranges and replies.
const source = fs.readFileSync(path.join(__dirname, '../../server/src/zim_frame_find.js'), 'utf8');
function article() {
  function element(tagName, display, ...children) {
    const node = {tagName, display, nodeType: 1, matches: s => s.split(',').includes(tagName.toLowerCase()),
      scrollIntoView() {}, children: []};
    for (const child of children) {
      const item = typeof child === 'string' ? {nodeType: 3, data: child, length: child.length} : child;
      item.parentElement = node;
      node.children.push(item);
    }
    return node;
  }
  const body = element('BODY', 'block',
    element('P', 'block', 'River ', element('EM', 'inline', 'bed'), '.'),
    element('P', 'block', 'river bed.'), element('ASIDE', 'none', 'river bed.'),
    element('SCRIPT', 'none', 'river bed.'));
  const reports = [], selection = {removeAllRanges() { this.range = null; }, addRange(range) { this.range = range; }};
  const parent = {};
  let listener;
  const document = {
    body,
    createTreeWalker(root, mask, accept) {
      function* descendants(node) {
        for (const child of node.children || []) {
          if (accept(child) !== 1) continue;
          yield child;
          yield* descendants(child);
        }
      }
      const nodes = descendants(root);
      return {nextNode: () => nodes.next().value};
    },
    createRange() {
      return {setStart(node, offset) { this.startContainer = node; this.startOffset = offset; },
        setEnd(node, offset) { this.endContainer = node; this.endOffset = offset; },
        getBoundingClientRect: () => ({top: 0, bottom: 10})};
    },
  };
  vm.runInNewContext(source, {document, parent, Node: {TEXT_NODE: 3},
    NodeFilter: {SHOW_ELEMENT: 1, SHOW_TEXT: 4, FILTER_ACCEPT: 1, FILTER_REJECT: 2},
    getComputedStyle: e => ({display: e.display, visibility: 'visible'}), getSelection: () => selection,
    innerHeight: 600, post: m => reports.push([m.request, m.active, m.total]),
    addEventListener: (type, fn) => { assert.equal(type, 'message'); listener = fn; }});
  return {send: (data, from = parent) => listener({source: from, data}), reports, selection};
}

test('article matches across inline markup, excludes hidden text, and wraps a literal search', () => {
  const {send, reports, selection} = article();
  send({cacheZim: 'find', request: 1, text: 'river bed.'});
  assert.deepEqual(reports.at(-1), [1, 1, 2]);
  assert.equal(selection.range.startContainer.data, 'River ');
  assert.equal(selection.range.endContainer.data, '.');
  send({cacheZim: 'findStep', request: 1, forward: false});
  assert.deepEqual(reports.at(-1), [1, 2, 2]);
  send({cacheZim: 'findStep', request: 1, forward: true});
  assert.deepEqual(reports.at(-1), [1, 1, 2]);
  send({cacheZim: 'find', request: 2, text: 'river bedX'});
  assert.deepEqual(reports.at(-1), [2, 0, 0]);
  send({cacheZim: 'find', request: 3, text: '.'});
  assert.deepEqual(reports.at(-1), [3, 1, 2]);
  send({cacheZim: 'find', request: 4, text: ''});
  assert.deepEqual(reports.at(-1), [4, 0, 0]);
  assert.equal(selection.range, null);
});

test('another window and previous-query navigation cannot change the active match', () => {
  const {send, reports} = article();
  send({cacheZim: 'find', request: 1, text: 'river'}, {});
  assert.deepEqual(reports, []);
  send({cacheZim: 'find', request: 2, text: 'river'});
  send({cacheZim: 'findStep', request: 1, forward: false});
  send({cacheZim: 'find', request: 2, text: {bad: true}});
  assert.deepEqual(reports, [[2, 1, 2]]);
});
