#!/bin/sh
# Exercise cache-open with a captured URL opener. No real browser, desktop registration, service or installed Cache is used.
set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
LAUNCHER=$HERE/../cache-open
DESKTOP=$HERE/../co.cache.Cache.desktop
SH=${SH:-sh}
RUN_SHELL=$(command -v "$SH")
ENV_TOOL=$(command -v env)
[ "$(id -u)" -ne 0 ] || { echo 'cache_open_test.sh: run as a normal user, not root' >&2; exit 2; }
BASE=$(mktemp -d "${TMPDIR:-/tmp}/cache-open-test.XXXXXX")
trap 'rm -rf "$BASE"' EXIT INT TERM
PASS=0
FAIL=0
CASE=0

check() {
    what=$1
    shift
    if "$@"; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); printf 'FAIL case %s: %s\n' "$CASE" "$what"; fi
}

new_case() {
    CASE=$((CASE + 1))
    R=$BASE/$CASE
    mkdir -p "$R/bin" "$R/config/cache-app"
    # A closed PATH makes even the missing-opener case incapable of finding the real desktop opener.
    for tool in id awk od head; do ln -s "$(command -v "$tool")" "$R/bin/$tool"; done
    cat >"$R/bin/xdg-open" <<'EOF'
#!/bin/sh
printf '%s\n' "$#" "$@" >"$CACHE_OPEN_TEST_LOG"
if [ "$CACHE_OPEN_TEST_FAIL" = 1 ]; then
    printf 'opener could not open %s\n' "$1" >&2
    exit 4
fi
EOF
    chmod 755 "$R/bin/xdg-open"
    ORIGIN_MODE=unset
    TEST_ORIGIN=
    TEST_DISPLAY=:cache-open-test
    TEST_WAYLAND=
    TEST_FAIL=0
    TEST_CONFIG=$R/config
}

run() {
    set +e
    if [ "$ORIGIN_MODE" = set ]; then
        PATH="$R/bin" DISPLAY="$TEST_DISPLAY" WAYLAND_DISPLAY="$TEST_WAYLAND" XDG_CONFIG_HOME="$TEST_CONFIG" \
            CACHE_BROWSER_ORIGIN="$TEST_ORIGIN" CACHE_OPEN_TEST_LOG="$R/opened" CACHE_OPEN_TEST_FAIL="$TEST_FAIL" \
            "$RUN_SHELL" "$LAUNCHER" "$@" >"$R/output" 2>&1
    else
        PATH="$R/bin" DISPLAY="$TEST_DISPLAY" WAYLAND_DISPLAY="$TEST_WAYLAND" XDG_CONFIG_HOME="$TEST_CONFIG" \
            CACHE_OPEN_TEST_LOG="$R/opened" CACHE_OPEN_TEST_FAIL="$TEST_FAIL" \
            "$ENV_TOOL" -u CACHE_BROWSER_ORIGIN "$RUN_SHELL" "$LAUNCHER" "$@" >"$R/output" 2>&1
    fi
    RC=$?
    set -e
}

ok() { [ "$RC" -eq 0 ]; }
failed() { [ "$RC" -ne 0 ]; }
not_opened() { [ ! -e "$R/opened" ]; }
one_argument() { [ "$(head -n 1 "$R/opened")" = 1 ]; }
opened_url() { sed -n '2p' "$R/opened"; }
quiet() { [ ! -s "$R/output" ]; }
not_printed() { ! grep -Fq -- "$1" "$R/output"; }
round_trip() {
    # Decode the received fragment independently, requiring the launcher to have encoded every byte.
    opened_url | awk '
    {
        marker = index($0, "#cachelink=")
        if (!marker) exit 1
        data = substr($0, marker + 11)
        if (length(data) % 3) exit 1
        for (i = 1; i <= length(data); i += 3) {
            if (substr(data, i, 1) != "%") exit 1
            hi = index("0123456789ABCDEF", substr(data, i + 1, 1)) - 1
            lo = index("0123456789ABCDEF", substr(data, i + 2, 1)) - 1
            if (hi < 0 || lo < 0) exit 1
            printf "%c", hi * 16 + lo
        }
    }'
}

new_case
run
check 'a normal launch succeeds' ok
check 'the opener receives one argument' one_argument
check 'the packaged default opens Cache home' [ "$(opened_url)" = 'https://localhost:8443/' ]
check 'success prints no URL' quiet

new_case
run 'cachelink:CACHE-ABCD'
check 'a received Cache link opens' ok
check 'the link is a single browser argument' one_argument
check 'the exact envelope keeps the code in the fragment' [ "$(opened_url)" = 'https://localhost:8443/#cachelink=%63%61%63%68%65%6C%69%6E%6B%3A%43%41%43%48%45%2D%41%42%43%44' ]
check 'the URI is not printed' quiet

for uri in 'cachelink://link/CACHE-ABCD' 'CACHELINK://LINK/CACHE1-aBcD' 'cachelink://link/CACHE-ABCD%32/?q=value#old'; do
    new_case
    run "$uri"
    check 'accepted URI spelling opens' ok
    check 'the complete original URI is preserved' [ "$(round_trip)" = "$uri" ]
done

new_case
payload='cachelink://link/CACHE-ABCD?x=$(touch${IFS}'"$BASE/should-not-exist"')&y=$(id);$HOME#extra'
run "$payload"
check 'shell metacharacters are data' ok
check 'the opener still receives one argument' one_argument
check 'all metacharacters round-trip unchanged' [ "$(round_trip)" = "$payload" ]
check 'no shell command in the URI ran' [ ! -e "$BASE/should-not-exist" ]

new_case
uri=cachelink://link/$(awk 'BEGIN { for (i = 0; i < 2048; i++) printf "A" }')
run "$uri"
check 'the 2065-byte input boundary opens' ok
check 'the entire boundary URI round-trips' [ "$(round_trip)" = "$uri" ]
new_case
run "${uri}A"
check 'one byte beyond the limit is rejected' failed
check 'an oversized URI never reaches the opener' not_opened

for bad in '' 'cachelink:' 'https://example.test/' '--help' 'cachelink:CACHE A' \
    "$(printf 'cachelink:CACHE-A\nB')" "$(printf 'cachelink:CACHE-A\tB')" "$(printf 'cachelink:CACHE-A\177B')" "$(printf 'cachelink:CACHE-\303\251')"; do
    new_case
    run "$bad"
    check 'invalid input is rejected' failed
    check 'invalid input never reaches the opener' not_opened
done
new_case
run cachelink:CACHE-A cachelink:CACHE-B
check 'multiple links are rejected' failed
check 'multiple links do not open a browser' not_opened

for origin in 'https://cache.example.test' 'https://cache.example.test:9443/' 'https://192.168.1.10:8443' \
    'https://[2001:db8::1]:8443' 'https://[1::]' 'https://[::ffff:192.0.2.1]:443' \
    'http://localhost:8080' 'http://127.0.0.1:8080/' 'http://[::1]:8080' 'HTTPS://CACHE.EXAMPLE.TEST'; do
    new_case
    ORIGIN_MODE=set
    TEST_ORIGIN=$origin
    run cachelink:CACHE-ABCD
    check 'a permitted configured origin opens' ok
    check 'configured origin receives the encoded handoff' [ "$(opened_url | sed 's/#cachelink=.*//')" = "${origin%/}/" ]
    check 'origin selection preserves the original URI' [ "$(round_trip)" = cachelink:CACHE-ABCD ]
done

for bad_origin in '' 'http://cache.example.test' 'http://localhost.example.test' 'http://127.1' 'http://2130706433' \
    'http://[::ffff:127.0.0.1]' 'https://user:pass@cache.example.test' 'https://cache.example.test/path' \
    'https://cache.example.test//' 'https://cache.example.test?x=1' 'https://cache.example.test#other' \
    'file:///tmp/a' 'javascript:alert(1)' 'https://cache.example.test:0' 'https://cache.example.test:65536' \
    'https://cache.example.test:443evil' 'https://cache.example.test:' 'https://-cache.example.test' \
    'https://cache..example.test' 'https://[2001:::1]' 'https://[:1::2]:8443' 'https://[1::2:]:8443' \
    'https://[1:2:3:4:5:6:7:8::]' 'https://[1:2:3:4:5:6:7]' 'https://[1:2:3:4:5:6:7:8:9]' \
    'https://[::1]@cache.example.test' "$(printf 'https://cache.example.test\nhttps://other.test')"; do
    new_case
    ORIGIN_MODE=set
    TEST_ORIGIN=$bad_origin
    run cachelink:CACHE-PRIVATE
    check 'an invalid configured origin is rejected' failed
    check 'an invalid origin never reaches the opener' not_opened
    check 'configuration errors omit the link code' not_printed CACHE-PRIVATE
done

new_case
printf '%s\n' 'https://saved.example.test:9443/' >"$TEST_CONFIG/cache-app/browser-origin"
run
check 'a plain-data saved origin is read' ok
check 'the saved address is used' [ "$(opened_url)" = 'https://saved.example.test:9443/' ]
new_case
printf '%s\n' 'not an address' >"$TEST_CONFIG/cache-app/browser-origin"
ORIGIN_MODE=set
TEST_ORIGIN=https://override.example.test
run
check 'the explicit environment choice takes precedence over the saved file' ok
check 'the override is used' [ "$(opened_url)" = 'https://override.example.test/' ]
new_case
printf '%s\n\n' 'https://saved.example.test' >"$TEST_CONFIG/cache-app/browser-origin"
run
check 'multiple lines in the saved origin are rejected' failed
check 'a multiple-line file does not open a browser' not_opened
new_case
printf 'https://saved\000.example.test\n' >"$TEST_CONFIG/cache-app/browser-origin"
run
check 'a NUL in the saved origin is rejected before shell substitution can remove it' failed
check 'a NUL-bearing configuration never opens' not_opened
new_case
awk 'BEGIN { for (i = 0; i < 2051; i++) printf "A" }' >"$TEST_CONFIG/cache-app/browser-origin"
run
check 'an oversized origin file is rejected' failed
check 'an oversized origin never opens' not_opened
new_case
printf '%s\n' '$(touch '"$BASE/origin-command"')' >"$TEST_CONFIG/cache-app/browser-origin"
run
check 'saved shell text is rejected as data' failed
check 'the configuration is never sourced' [ ! -e "$BASE/origin-command" ]
check 'saved shell text never opens a browser' not_opened
new_case
TEST_CONFIG=relative/config
run
check 'a relative XDG configuration folder is rejected' failed
check 'relative configuration never opens' not_opened

new_case
TEST_DISPLAY=
TEST_WAYLAND=wayland-cache-open-test
run
check 'a Wayland session is supported' ok
new_case
TEST_DISPLAY=
run
check 'a headless session is refused' failed
check 'headless invocation never calls the opener' not_opened
new_case
rm "$R/bin/xdg-open"
run cachelink:CACHE-PRIVATE
check 'a missing desktop opener is reported' failed
check 'missing-opener errors omit the link code' not_printed CACHE-PRIVATE
new_case
TEST_FAIL=1
run cachelink:CACHE-PRIVATE
check 'an opener failure is returned' failed
check 'the opener was actually exercised' one_argument
check 'URI-bearing opener diagnostics are suppressed' not_printed CACHE-PRIVATE
check 'the generic failure remains useful' grep -q 'desktop could not open Cache' "$R/output"

check 'the desktop entry takes exactly one URL field' grep -Fqx 'Exec=/opt/cache-app/current/cache-open %u' "$DESKTOP"
check 'the desktop entry advertises the existing Cache URI scheme' grep -Fqx 'MimeType=x-scheme-handler/cachelink;' "$DESKTOP"
check 'the desktop entry uses the packaged Cache icon' grep -Fqx 'Icon=/opt/cache-app/current/web/icons/Icon-192.png' "$DESKTOP"
check 'the desktop entry is marked for owned rollback cleanup' grep -Fqx 'X-Cache-Desktop-Entry=1' "$DESKTOP"

printf 'cache_open_test.sh: %s passed, %s failed (launcher run with %s)\n' "$PASS" "$FAIL" "$SH"
[ "$FAIL" -eq 0 ]
