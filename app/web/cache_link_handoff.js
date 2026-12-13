// A desktop opener carries the original URI only in #cachelink=<encoded URI>.
// Capture before Flutter routing or sign-in requests; keep one item in memory.
// The app's existing LinkInbox and confirmation dialog own validation/pairing.
(function (w) {
  'use strict';
  if (w.cacheLinkHandoff) return;

  var prefix = '#cachelink=';
  // link_url.dart: kLinkMaxPayload (2048) + kLinkPrefix.length (17).
  var maxUri = 2065;
  var invalid = 'cachelink:';
  var pending = null;
  var alertPrefix = '#cachealert=';
  var pendingAlert = null;

  function owns(hash) {
    return hash.slice(0, prefix.length) === prefix;
  }

  function ownsAlert(hash) {
    return hash.slice(0, alertPrefix.length) === alertPrefix;
  }

  function fragmentFromEvent(event) {
    if (!event || typeof event.newURL !== 'string') return '';
    var at = event.newURL.indexOf('#');
    return at < 0 ? '' : event.newURL.slice(at, at + Math.max(prefix.length, alertPrefix.length));
  }

  function cleanAddress() {
    return w.location.pathname + w.location.search;
  }

  function capture(event) {
    var hash = w.location.hash;
    var current = owns(hash);
    var alert = ownsAlert(hash);
    // popstate can already have consumed the URI by the time its queued
    // hashchange arrives. Do not let that old event reach Flutter either.
    var previous = fragmentFromEvent(event);
    if (!current && !alert && !owns(previous) && !ownsAlert(previous)) return;
    if (event) event.stopImmediatePropagation();
    if (!current && !alert) return;

    if (alert) {
      var notice = null;
      try {
        if (hash.length < 32768) {
          var value = JSON.parse(decodeURIComponent(hash.slice(alertPrefix.length)));
          if (value && typeof value.place === 'string' && value.place.length > 0 &&
              typeof value.address === 'string' && value.address.startsWith('live:')) {
            notice = JSON.stringify({place: value.place, address: value.address});
          }
        }
      } catch (_) {}
      try { w.history.replaceState(w.history.state, '', cleanAddress()); } catch (_) { return; }
      if (notice !== null) {
        pendingAlert = notice;
        w.dispatchEvent(new w.Event('cache-alert-ready'));
      }
      return;
    }

    var link = invalid;
    if (hash.length <= prefix.length + maxUri * 3) {
      try {
        var text = decodeURIComponent(hash.slice(prefix.length));
        if (text.length <= maxUri && /^[\x21-\x7e]+$/.test(text) && /^cachelink:/i.test(text)) {
          link = text;
        }
      } catch (_) {
        // A malformed envelope follows Cache's ordinary invalid-code path.
      }
    }

    var clean = cleanAddress();
    try {
      // Preserve the router's state; replacing this entry creates no replay
      // entry when Back/Forward is used. Unrelated fragments are never touched.
      w.history.replaceState(w.history.state, '', clean);
    } catch (_) {
      // Do not deliver a code if its address could not be removed. Reload the
      // clean page as a fallback; no code is put in a request or stored here.
      pending = null;
      try { w.location.replace(clean); } catch (_) {}
      return;
    }

    if (pending === null) pending = link;
    w.dispatchEvent(new w.Event('cache-link-ready'));
  }

  w.cacheLinkHandoff = Object.freeze({
    takeAlert: function () {
      var notice = pendingAlert;
      pendingAlert = null;
      return notice;
    },
    take: function () {
      var link = pending;
      pending = null;
      return link;
    },
    // The sign-in page reloads after successful password/key authentication.
    // Restore only immediately before that reload; Cache consumes it again.
    // A deliberate unrelated navigation wins over an older pending handoff.
    restoreForReload: function () {
      if (pending === null && pendingAlert !== null && !w.location.hash) {
        try {
          w.history.replaceState(w.history.state, '', cleanAddress() + alertPrefix + encodeURIComponent(pendingAlert));
          return true;
        } catch (_) { return false; }
      }
      if (pending === null || (w.location.hash && !owns(w.location.hash))) return false;
      try {
        w.history.replaceState(w.history.state, '', cleanAddress() + prefix + encodeURIComponent(pending));
        return true;
      } catch (_) {
        return false;
      }
    },
  });
  // Capture listeners run before Flutter's ordinary navigation listeners.
  w.addEventListener('popstate', capture, true);
  w.addEventListener('hashchange', capture, true);
  capture();
})(window);
