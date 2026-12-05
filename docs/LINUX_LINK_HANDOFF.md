# Opening Cache links on Linux

## Purpose and current scope

A received `cachelink:` URL should open Cache and show its existing device-link confirmation. This follow-up adds the Linux desktop handler and browser handoff on top of PR #61's ordinary-library icon repair, `2046f041a39dcac02b48d0e8f93c45096eece665` (tree `5f57b7401e469b5c1e5aa12e5f96872107bd9278`). It does not change the link-code format, the pairing protocol or the Android/iOS handlers.

The supported target is a **Linux desktop opening its configured Cache browser address**. The default is `https://localhost:8443/`, matching the packaged service. A headless server cannot open a desktop browser, and a browser on another operating system still needs that system's own URL handler. Pasting codes remains a separate path. QR/camera acceptance is excluded from Linux scope by the owner; existing shared scanner code remains preserved.

This is source work, not installation or package acceptance. Installed `0.1.0+652e6c2`, the separately recorded PR #61 results, the Bluetooth/PDF/recording investigations and all existing deployment, release and phone holds remain unchanged.

## What happens when a link is opened

1. The desktop associates `cachelink:` with the packaged **Cache** entry and passes one URL to `cache-open`. Opening Cache from the applications menu without a URL opens its home page.
2. The launcher opens the configured browser origin with the original URI encoded in `#cachelink=...`. The incoming URI cannot select a different server. The launcher neither starts the service nor reads its password or device identity.
3. A small browser bootstrap removes the reserved fragment before Flutter routing starts. It holds one item in memory and gives it to the existing `LinkInbox`. Ordinary application fragments and browser history state are preserved.
4. If sign-in is needed, the self-contained sign-in page uses the same bootstrap. Successful authentication restores the pending fragment immediately before reloading; the app bootstrap then consumes and removes it again. Failed authentication does not hand it to the app.
5. Cache shows the existing confirmation. **Pairing begins only after the person presses Link.** When sharing setup is needed, the inbox waits for it.

The bootstrap does not write link codes into Web Storage. Deliberately refreshing or closing the sign-in page before completion can discard its in-memory item; reopen the original link to retry. Address cleanup does not promise removal from browser-managed history outside the application, operating-system launch records or other software.

The optional app PIN lock is currently disabled in the product. Keeping delivery through the existing inbox preserves its placement behind the shell's lock gate; it is not evidence of an active PIN gate.

## Desktop registration and custom addresses

The tarball carries `cache-open` and `co.cache.Cache.desktop`. The installer synchronizes the Cache-owned desktop entry in `/usr/local/share/applications` with the selected release during installation, repair and rollback. Returning to an older release without the launcher removes the owned entry. Other desktop entries and user-selected MIME defaults are preserved. Retain the new installer outside the selected release and use it for **both rollback and return** across this change; an older release's own installer does not know about the desktop entry.

The entry advertises support for `x-scheme-handler/cachelink`; the desktop may ask the person to choose Cache. It does not overwrite an existing default handler. Actual dispatch through the target desktop remains an acceptance check.

For a different Cache address, the desktop user can put one origin in `$XDG_CONFIG_HOME/cache-app/browser-origin` (normally `~/.config/cache-app/browser-origin`). `CACHE_BROWSER_ORIGIN` overrides that file for an explicitly configured launcher environment. Use an HTTPS origin, optionally with a port, or plain HTTP on exact loopback `localhost`, `127.0.0.1` or `[::1]`. Credentials, application paths, query strings and fragments are not accepted in the configured origin. The normal sign-in and certificate requirements still apply.

This configuration is read as data, never executed. The launcher passes a single quoted HTTP(S) URL to `xdg-open`; received URI text is never treated as a shell command. Opener failure messages do not echo the pairing URI.

## Verification and acceptance

The [verification record](verification/linux-cachelink-handoff.json) records the executed checks, exact source inputs, commands and evidence hashes. These checks have separate meanings:

| Check | What it can establish |
| --- | --- |
| Launcher with a stub opener | Argument boundaries, URI encoding, origin selection/rejection and error behavior; no desktop is opened. |
| Guarded installer fixtures | Registration follows install/repair/rollback, old-release removal is limited to the owned entry, and unrelated entries/defaults survive. No system service is installed. |
| JavaScript bootstrap execution | Cold/warm handoff, bounded input, sign-in reload, one pending item, address cleanup and isolation from route listeners. |
| Chrome tests with the exact production script and Dart adapter | Actual browser API and inbox integration, listener cleanup and invalid-input delivery. |
| Existing link-code and sharing tests | Native channel behavior, confirmation, setup and existing code-error handling remain covered. |
| Complete web compilation and CI | Source builds and required automated regressions pass for their recorded source. They do not prove an installed desktop handler or a peer link. |

Flutter's browser-test server exposes the test tree rather than `app/web`. Before the focused Chrome tests, copy the production bootstrap exactly to the ignored test-support path:

```sh
cd app
cp web/cache_link_handoff.js test/support/cache_link_handoff.generated.js
node --test test_web/cache_link_handoff_test.cjs
flutter test --no-pub --platform chrome test/link_handoff_web_test.dart
flutter test --no-pub test/link_qr_test.dart test/settings_link_web_test.dart
```

The generated copy is test support, not a second implementation. The checked-in workflow stages it from the production file; the verification record retains their matching hashes. A missing staged script must fail the browser check rather than skip it.

After the existing installation hold is lifted for a selected signed source, Codex still needs to verify:

- Both complete Linux packages include the launcher, desktop entry and matching browser bootstrap in their receipts.
- The target desktop opens a received Cache link through its real MIME dispatch, with Cache already signed in and with each enabled sign-in mode.
- The ordinary certificate/sign-in experience works for the configured origin, and the link reaches the confirmation screen without pairing automatically.
- A permitted disposable peer can authenticate after explicit confirmation; cancellation changes no pairing state.
- Actual installation, rollback to a release without the handler, and return preserve the installed service, data and desktop associations.

Do not use held phones or duplicate the existing recovery investigation for those checks. Keep unavailable equipment or peer access explicitly blocked. Passing this feature does not complete closed-browser alert delivery, technical-recording coverage or the rest of the Linux parity checklist.

## Platform references

- [Freedesktop desktop-entry command arguments](https://specifications.freedesktop.org/desktop-entry/latest/exec-variables.html): `%u` is one URL argument and is not placed inside a quoted argument.
- [Freedesktop default application selection](https://specifications.freedesktop.org/mime-apps/latest/default.html): MIME support and a person's default selection are separate.
- [xdg-open](https://portland.freedesktop.org/doc/xdg-open.html): opens the preferred application from a desktop session.
- [HTML custom protocol handlers](https://html.spec.whatwg.org/multipage/system-state.html#custom-handlers): browser registration permits a defined scheme list or `web+` schemes; it cannot register the existing arbitrary `cachelink:` scheme on its own.
