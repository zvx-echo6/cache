// Runs inside the article's sandbox, with the frame bridge's post() function.
let findRequest = 0;
let matches = [];
let activeMatch = -1;
let highlightStyle;

function findRanges(query) {
  if (!query || !document.body) return [];
  // Escape literal punctuation. RegExp match offsets stay in the original UTF-16 text,
  // including when Unicode case folding changes how many code units a letter takes.
  const pattern = new RegExp(query.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'), 'giu');
  const ranges = [];
  let parts = [], length = 0, block = null;
  function finishBlock() {
    if (!parts.length) return;
    const text = parts.map(part => part.node.data).join('');
    let first = 0;
    for (const match of text.matchAll(pattern)) {
      const start = match.index, end = start + match[0].length;
      while (parts[first].end <= start) first++;
      let last = first;
      while (parts[last].end < end) last++;
      const range = document.createRange();
      range.setStart(parts[first].node, start - parts[first].start);
      range.setEnd(parts[last].node, end - parts[last].start);
      ranges.push(range);
    }
    parts = [];
    length = 0;
  }
  // Consecutive text can span inline tags, as in "fire <em>station</em>".
  // Treat a line break or a different block as a boundary between passages.
  const blocks = new WeakMap();
  const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT, node => {
    if (node.nodeType === Node.TEXT_NODE) return NodeFilter.FILTER_ACCEPT;
    if (node.matches('script,style,noscript,template,textarea,select')) return NodeFilter.FILTER_REJECT;
    const css = getComputedStyle(node);
    if (css.display === 'none' || css.contentVisibility === 'hidden') return NodeFilter.FILTER_REJECT;
    const inline = css.display === 'inline' || css.display === 'contents';
    blocks.set(node, inline ? (blocks.get(node.parentElement) || document.body) : node);
    return NodeFilter.FILTER_ACCEPT;
  });
  for (let node = walker.nextNode(); node; node = walker.nextNode()) {
    if (node.nodeType !== Node.TEXT_NODE) {
      if (node.tagName === 'BR' || blocks.get(node) === node) finishBlock();
      continue;
    }
    if (!node.length || getComputedStyle(node.parentElement).visibility !== 'visible') continue;
    const parentBlock = blocks.get(node.parentElement) || document.body;
    if (block !== parentBlock) finishBlock();
    block = parentBlock;
    parts.push({node, start: length, end: length + node.length});
    length += node.length;
  }
  finishBlock();
  return ranges;
}

function showMatch() {
  const range = matches[activeMatch];
  if (globalThis.CSS?.highlights && typeof Highlight === 'function') {
    if (range) {
      if (!highlightStyle) {
        highlightStyle = document.createElement('style');
        highlightStyle.textContent = '::highlight(cache-article-find){background:#ffdb62;color:#181818}';
        document.head.append(highlightStyle);
      }
      CSS.highlights.set('cache-article-find', new Highlight(range));
    } else {
      CSS.highlights.delete('cache-article-find');
    }
  } else {
    const selection = getSelection();
    selection?.removeAllRanges();
    if (range) selection?.addRange(range);
  }
  if (range) {
    range.startContainer.parentElement?.scrollIntoView({block: 'nearest', inline: 'nearest'});
    const rect = range.getBoundingClientRect();
    if (rect.top < 0 || rect.bottom > innerHeight) scrollBy(0, rect.top - innerHeight / 2);
  }
  post({cacheZim: 'findResult', request: findRequest, active: activeMatch + 1, total: matches.length});
}

addEventListener('message', event => {
  if (event.source !== parent) return;
  const m = event.data;
  if (!m || !Number.isSafeInteger(m.request) || m.request <= 0) return;
  if (m.cacheZim === 'find' && typeof m.text === 'string') {
    findRequest = m.request;
    matches = findRanges(m.text);
    activeMatch = matches.length ? 0 : -1;
  } else if (m.cacheZim === 'findStep' && m.request === findRequest && typeof m.forward === 'boolean') {
    if (matches.length) activeMatch = (activeMatch + (m.forward ? 1 : -1) + matches.length) % matches.length;
  } else {
    return;
  }
  showMatch();
});
