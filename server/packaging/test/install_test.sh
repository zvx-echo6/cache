#!/bin/sh
# Tests for install.sh, with no root and nothing of the real system touched: every path install.sh uses is under a fresh
# temporary root (through its CACHE_INSTALL_* variables), and the commands that would change the system (systemctl, useradd,
# groupadd, runuser, chown, install, mv, getent, id) are stubs placed first on PATH. The stubs log their calls, and they stop the
# test if they are handed a path outside the temporary root.
#
#   sh server/packaging/test/install_test.sh            (or dash, bash)
#   SH=dash sh server/packaging/test/install_test.sh    runs install.sh with dash
#
# Needs util-linux `script` for the first-install case (install.sh asks for the password on a terminal).

set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
INSTALL_SH=$HERE/../install.sh
NEW_UNIT=$HERE/../cache.service
NEW_LAUNCHER=$HERE/../cache-open
NEW_DESKTOP=$HERE/../co.cache.Cache.desktop
SH=${SH:-sh}

[ "$(id -u)" -ne 0 ] || { echo "install_test.sh: run this as a normal user, not root" >&2; exit 2; }
command -v script >/dev/null 2>&1 || { echo "install_test.sh: needs util-linux script" >&2; exit 2; }

BASE=$(mktemp -d "${TMPDIR:-/tmp}/cache-install-test.XXXXXX")
BASE=$(cd "$BASE" && pwd -P)
trap 'rm -rf "$BASE"' EXIT INT TERM
ME_UID=$(id -u)
ME_GID=$(id -g)

PASS=0
FAIL=0
FAILED=
CASE=

ok() { PASS=$((PASS + 1)); }
bad() {
    FAIL=$((FAIL + 1))
    FAILED="$FAILED
  case $CASE: $*"
    echo "  FAIL: $*"
}
check() { # check <description> <command...>
    check_what=$1
    shift
    if "$@"; then ok; else bad "$check_what"; fi
}

# ---- the stubs ----------------------------------------------------------------------------------------------------------------

make_stubs() { # make_stubs <root>
    R=$1
    mkdir -p "$R/bin" "$R/fake"
    # every stub: log the call, and refuse any absolute path outside the root
    cat >"$R/bin/_guard" <<EOF
R='$R'
log() { printf '%s\n' "\$*" >>"\$R/calls.log"; }
inside() {
    for a in "\$@"; do
        case "\$a" in
            /dev/null) ;;
            /*)
                p=\$(realpath -m -- "\$a")
                case "\$p" in "\$R" | "\$R"/*) ;; *) echo "STUB GUARD: \$p is outside the test root" >&2; echo "GUARD \$p" >>"\$R/calls.log"; exit 99 ;; esac
                ;;
        esac
    done
}
EOF
    stub() { # stub <name> <body>
        {
            echo '#!/bin/sh'
            echo ". '$R/bin/_guard'"
            printf '%s\n' "$2"
        } >"$R/bin/$1"
        chmod 755 "$R/bin/$1"
    }
    stub id 'if [ "$1" = -u ]; then echo 0; else exec /usr/bin/id "$@"; fi'
    stub systemctl '
inside "$CACHE_INSTALL_UNIT" "$CACHE_INSTALL_DATA" "$CACHE_INSTALL_BLUETOOTH_DROPIN" "$CACHE_INSTALL_BLUETOOTH_ROOT"
d=absent; [ -f "$CACHE_INSTALL_UNIT.d/person.conf" ] && d=$(grep "^User=" "$CACHE_INSTALL_UNIT.d/person.conf")
log "systemctl $* [dropin $d]"
case "$1" in
    show)
        case "$*" in
            "show -p LoadState --value bluetooth.service")
                if [ -f "$R/fake/bluetooth-load-state" ]; then
                    cat "$R/fake/bluetooth-load-state"
                else
                    printf '%s\n' loaded
                fi ;;
            "show -p ExecStart --value bluetooth.service")
                [ -f "$R/fake/bluetooth-exec-start" ] || exit 1
                cat "$R/fake/bluetooth-exec-start" ;;
            "show -p FragmentPath --value bluetooth.service")
                fragment=$(cat "$R/fake/bluetooth-fragment-path" 2>/dev/null) || exit 1
                inside "$fragment"
                printf "%s\n" "$fragment" ;;
            *) exit 2 ;;
        esac ;;
    start | restart)
        if [ "$2" = cache ] && [ -n "${STUB_FLIP_IDENTITY:-}" ] && [ -f "$CACHE_INSTALL_DATA/sync/identity.key" ]; then
            printf "a new key" >"$CACHE_INSTALL_DATA/sync/identity.key"
        fi ;;
    is-active) [ -z "${STUB_INACTIVE:-}" ] || exit 3 ;;
esac
exit 0'
    stub chown 'inside "$@"; log "chown $*"'
    stub mv '
inside "$@"
if [ "${3:-}" = "$CACHE_INSTALL_BLUETOOTH_DROPIN" ]; then
    log "mv Bluetooth drop-in"
    [ -z "${STUB_BLUETOOTH_WRITE_FAIL:-}" ] || exit 1
fi
exec /usr/bin/mv "$@"'
    stub update-desktop-database 'inside "$@"; log "update-desktop-database $*"'
    stub runuser 'inside "$@"; log "runuser $*"; while [ "$1" != -- ]; do shift; done; shift; exec "$@"'
    stub groupadd 'log "groupadd $*"; for n; do :; done; echo "$n:x:'"$ME_GID"':" >>"$R/fake/group"'
    stub useradd 'log "useradd $*"; for n; do :; done; echo "$n:x:'"$ME_UID"':'"$ME_GID"'::/nonexistent:/usr/sbin/nologin" >>"$R/fake/passwd"'
    # install: the real one, without -o/-g (which need root)
    stub install '
inside "$@"; log "install $*"
set -- "$@" --end; skip=
for a; do
    if [ "$a" = --end ]; then break; fi
    if [ -n "$skip" ]; then skip=; continue; fi
    case "$a" in -o | -g) skip=1; continue ;; esac
    set -- "$@" "$a"
done
while [ "$1" != --end ]; do shift; done; shift
exec /usr/bin/install "$@"'
    # getent passwd|group <name or id>, from the fake files
    stub getent '
f=$R/fake/$1; [ -f "$f" ] || exit 2
awk -F: -v k="$2" "\$1 == k || \$3 == k { print; found = 1; exit } END { exit found ? 0 : 2 }" "$f"'
}

# ---- a test root --------------------------------------------------------------------------------------------------------------

# new_root <name>: a fresh root with the stubs, a fake passwd (alice and bob are people, root, and the system account cache) and
# a login.defs; sets R and the CACHE_INSTALL_* paths
new_root() {
    R=$BASE/$1
    mkdir -p "$R"
    make_stubs "$R"
    mkdir -p "$R/home/alice" "$R/home/bob"
    cat >"$R/fake/passwd" <<EOF
root:x:0:0:root:/root:/bin/sh
cache:x:$ME_UID:$ME_GID::/nonexistent:/usr/sbin/nologin
alice:x:$ME_UID:$ME_GID::$R/home/alice:/bin/sh
bob:x:$ME_UID:$ME_GID::$R/home/bob:/bin/sh
nobody:x:65534:65534::/nonexistent:/usr/sbin/nologin
EOF
    cat >"$R/fake/group" <<EOF
root:x:0:
alice:x:$ME_GID:
EOF
    mindef=1000
    [ "$ME_UID" -ge 1000 ] || mindef=$ME_UID
    printf 'UID_MIN\t\t\t%s\n' "$mindef" >"$R/fake/login.defs"
    CACHE_INSTALL_OPT=$R/opt/cache-app
    CACHE_INSTALL_DATA=$R/var/lib/cache-app
    CACHE_INSTALL_UNIT=$R/etc/systemd/system/cache.service
    CACHE_INSTALL_ETC=$R/etc/cache-app
    CACHE_INSTALL_LOGIN_DEFS=$R/fake/login.defs
    CACHE_INSTALL_APPLICATIONS=$R/usr/local/share/applications
    CACHE_INSTALL_BLUETOOTH_DROPIN=$R/etc/systemd/system/bluetooth.service.d/50-cache-no-battery.conf
    CACHE_INSTALL_BLUETOOTH_ROOT=$R/fake
    export CACHE_INSTALL_OPT CACHE_INSTALL_DATA CACHE_INSTALL_UNIT CACHE_INSTALL_ETC CACHE_INSTALL_LOGIN_DEFS CACHE_INSTALL_APPLICATIONS
    export CACHE_INSTALL_BLUETOOTH_DROPIN CACHE_INSTALL_BLUETOOTH_ROOT
    for p in "$CACHE_INSTALL_OPT" "$CACHE_INSTALL_DATA" "$CACHE_INSTALL_UNIT" "$CACHE_INSTALL_ETC" \
             "$CACHE_INSTALL_LOGIN_DEFS" "$CACHE_INSTALL_APPLICATIONS" "$CACHE_INSTALL_BLUETOOTH_DROPIN" \
             "$CACHE_INSTALL_BLUETOOTH_ROOT"; do
        case $(realpath -m -- "$p") in "$R"/*) ;; *) echo "install_test.sh: $p is outside the test root" >&2; exit 2 ;; esac
    done
    mkdir -p "$(dirname "$CACHE_INSTALL_UNIT")" "$R/usr"
    : >"$R/calls.log"
}

# a release tarball <file> of version <version> whose cache.service is <unit file>
make_tarball() {
    t=$R/build/$2
    mkdir -p "$t/helper" "$t/lib" "$t/web"
    cat >"$t/cache" <<'EOF'
#!/bin/sh
# a stand-in for the program: set-password writes auth.json
[ "$1" = set-password ] || exit 0
read -r pw
printf '{"hash":"%s"}\n' "$(printf %s "$pw" | sha256sum | cut -c1-16)" >"$3/auth.json"
EOF
    chmod 755 "$t/cache"
    : >"$t/helper/cache-core-helper"
    for l in libcache_search.so libcache_llama.so libzim.so.9 libvalhalla_shim.so; do : >"$t/lib/$l"; done
    echo '<html></html>' >"$t/web/index.html"
    echo "$2" >"$t/VERSION"
    cp "$3" "$t/cache.service"
    cp "$INSTALL_SH" "$t/install.sh"
    tar -czf "$1" -C "$t" .
}

# A current package uses the same receipt format as server-release.yml. Keep make_tarball receipt-free so the original
# install/upgrade/rollback cases also prove that releases from before receipts remain usable.
seal_receipt() { # seal_receipt <unpacked folder>
    (
        cd "$1"
        find . -type f ! -path './SHA256SUMS' -print0 | LC_ALL=C sort -z | xargs -0 sha256sum >SHA256SUMS
    )
}
make_receipt_tarball() { # make_receipt_tarball <file> <version>
    make_tarball "$1" "$2" "$NEW_UNIT"
    receipt_root=$R/build/$2
    printf '%s\n' '1234567890abcdef1234567890abcdef12345678' >"$receipt_root/SOURCE"
    cp "$receipt_root/SOURCE" "$receipt_root/web/SOURCE"
    uname -m >"$receipt_root/ARCH"
    printf 'source: %s\narchitecture: %s\n' "$(cat "$receipt_root/SOURCE")" "$(uname -m)" >"$receipt_root/BUILD-INFO.txt"
    # Manifest handling must preserve paths containing spaces, as packaged web assets can.
    printf 'font asset\n' >"$receipt_root/web/font fallback.js"
    seal_receipt "$receipt_root"
    tar -czf "$1" -C "$receipt_root" .
}

# A package with the new desktop integration, otherwise the same tiny test programs. Legacy fixtures above deliberately
# keep both desktop files absent to prove old releases remain installable and rollback-compatible.
make_desktop_tarball() { # make_desktop_tarball <file> <version>
    make_tarball "$1" "$2" "$NEW_UNIT"
    desktop_root=$R/build/$2
    cp "$NEW_LAUNCHER" "$desktop_root/cache-open"
    cp "$NEW_DESKTOP" "$desktop_root/co.cache.Cache.desktop"
    # The installer must make these executable/readable even if an archive did not keep the normal modes.
    chmod 600 "$desktop_root/cache-open" "$desktop_root/co.cache.Cache.desktop"
    tar -czf "$1" -C "$desktop_root" .
}

# the unit of a release from before this change: runs as the cache user, no marker
old_unit() {
    cat >"$1" <<'EOF'
[Unit]
Description=Cache for Linux

[Service]
User=cache
Group=cache
ExecStart=/opt/cache-app/current/cache serve --data /var/lib/cache-app
StateDirectory=cache-app
StateDirectoryMode=0750
ProtectSystem=strict
ProtectHome=yes

[Install]
WantedBy=multi-user.target
EOF
}

# an install from before this change: release 0.1.0+old current, its unit installed, data owned by cache, a linked device
old_layout() {
    old_unit "$R/old.service"
    rel=$CACHE_INSTALL_OPT/releases/0.1.0+old
    mkdir -p "$rel"
    cp "$R/old.service" "$rel/cache.service"
    cp "$INSTALL_SH" "$rel/install.sh"
    ln -s "$rel" "$CACHE_INSTALL_OPT/current"
    cp "$R/old.service" "$CACHE_INSTALL_UNIT"
    mkdir -p "$CACHE_INSTALL_DATA/sync" "$CACHE_INSTALL_DATA/tls"
    echo '{"hash":"old"}' >"$CACHE_INSTALL_DATA/auth.json"
    printf 'the device key' >"$CACHE_INSTALL_DATA/sync/identity.key"
    echo '{"peers":[],"shares":[]}' >"$CACHE_INSTALL_DATA/sync/sync.json"
    echo 'cert' >"$CACHE_INSTALL_DATA/tls/cert.pem"
}

with_sudo() { # with_sudo <account> <command...>: as if run through sudo by <account>
    SUDO_USER=$1
    export SUDO_USER
    shift
    "$@"
    unset SUDO_USER
}
# An install.sh that does not take its paths from CACHE_INSTALL_* would work on the real /opt, /var/lib and /etc: never run it.
takes_test_paths() {
    for v in OPT DATA UNIT ETC LOGIN_DEFS APPLICATIONS BLUETOOTH_DROPIN BLUETOOTH_ROOT; do
        grep -q "\${CACHE_INSTALL_$v:-" "$INSTALL_SH" || return 1
    done
}
refuse_unsafe() {
    takes_test_paths && return 1
    RC=97
    OUT="(not run: install.sh does not take its paths from CACHE_INSTALL_*, so it would change the real system)"
}
# run install.sh; OUT holds stdout and stderr, RC the exit status
run() {
    refuse_unsafe && return 0
    : >"$R/out"
    set +e
    PATH="$R/bin:$PATH" "$SH" "$INSTALL_SH" "$@" >"$R/out" 2>&1
    RC=$?
    set -e
    OUT=$(cat "$R/out")
}
# the same on a terminal, typing the password twice (a first install asks for it)
run_tty() {
    refuse_unsafe && return 0
    : >"$R/out"
    q=
    for a; do q="$q '$a'"; done
    set +e
    printf 'pw1\npw1\n' | PATH="$R/bin:$PATH" script -qec "$SH '$INSTALL_SH' $q" /dev/null >"$R/out" 2>&1
    RC=$?
    set -e
    OUT=$(cat "$R/out")
}

has() { printf '%s\n' "$OUT" | grep -q -- "$1"; }
logged() { grep -q -- "$1" "$R/calls.log"; }
not_logged() { ! grep -q -- "$1" "$R/calls.log"; }
# line number of the first log line matching <pattern> (0 when none)
at() { n=$(grep -n -- "$1" "$R/calls.log" | head -n 1 | cut -d: -f1); echo "${n:-0}"; }
before() { a=$(at "$1"); b=$(at "$2"); [ "$a" -gt 0 ] && [ "$b" -gt 0 ] && [ "$a" -lt "$b" ]; }
dropin() { cat "$CACHE_INSTALL_UNIT.d/person.conf" 2>/dev/null || true; }
dropin_names() { d=$(dropin); printf '%s\n' "$d" | grep -qx "User=$1" && printf '%s\n' "$d" | grep -qx "Group=$2"; }
unit_has_selinux_context() {
    awk '
        /^[[:space:]]*\[/ { in_service = ($0 ~ /^[[:space:]]*\[Service\][[:space:]]*$/) }
        /^[[:space:]]*SELinuxContext[[:space:]]*=/ {
            count++
            if (in_service && $0 == "SELinuxContext=-system_u:system_r:unconfined_t:s0") found = 1
        }
        END { exit !(count == 1 && found) }
    ' "$CACHE_INSTALL_UNIT"
}
record() { cat "$CACHE_INSTALL_ETC/person" 2>/dev/null || true; }
rc_ok() { [ "$RC" -eq 0 ]; }
rc_fail() { [ "$RC" -ne 0 ]; }
no_server_word() { ! printf '%s\n' "$OUT" | grep -qi server; }
no_guard_hit() { not_logged '^GUARD'; }
nothing_changed() { [ ! -e "$CACHE_INSTALL_OPT" ] && [ ! -e "$CACHE_INSTALL_DATA" ] && not_logged '^systemctl'; }
show() { printf '%s\n' "$OUT" | sed 's/^/    | /'; }

# Capture the existing programs (including the rollback copy), settings, identities, unit and account records. The package
# build folder is outside this snapshot. A rejected candidate may use a temporary unpack folder, but must clean it up.
installed_state() {
    (
        cd "$R"
        find opt var etc usr -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum
        find opt var etc usr -type l -printf '%p -> %l\n' | LC_ALL=C sort
    )
}
prepare_receipt_update() {
    old_layout
    make_tarball "$R/installed.tgz" 0.1.0+installed "$NEW_UNIT"
    with_sudo alice run "$R/installed.tgz"
    check "the existing install is ready" rc_ok
    INSTALLED_BEFORE=$(installed_state)
    : >"$R/calls.log"
    make_receipt_tarball "$R/receipt.tgz" 0.1.0+1234567
}
receipt_update_refused() { # receipt_update_refused <expected diagnostic>
    with_sudo alice run "$R/receipt.tgz"
    check "the invalid package is refused (exit $RC)" rc_fail
    check "the package error is identified" has "$1"
    check "current, previous, data, auth, identity and service files are unchanged" [ "$(installed_state)" = "$INSTALLED_BEFORE" ]
    check "no service command runs" not_logged '^systemctl'
    check "ownership is not changed" not_logged '^chown'
    check "the unpacked candidate is cleaned up" [ -z "$(find "$CACHE_INSTALL_OPT/releases" -name '.unpack.*' -print)" ]
}

start_case() {
    CASE=$1
    echo "case $1: $2"
    new_root "case$1"
    unset SUDO_USER DOAS_USER PKEXEC_UID STUB_FLIP_IDENTITY STUB_INACTIVE STUB_BLUETOOTH_WRITE_FAIL 2>/dev/null || true
}
end_case() {
    check "no stub was handed a path outside the test root" no_guard_hit
    check "the person never reads the word server" no_server_word
    [ "$FAIL" -eq "$1" ] || show
}

# ---- the cases ----------------------------------------------------------------------------------------------------------------

f0=$FAIL
start_case 1 "a first install run with sudo by alice"
make_tarball "$R/new.tgz" 0.1.0+new "$NEW_UNIT"
with_sudo alice run_tty "$R/new.tgz"
check "it succeeds (exit $RC)" rc_ok
check "the drop-in names alice" dropin_names alice alice
check "/etc/cache-app/person names alice" [ "$(record)" = alice ]
check "no system user is made" not_logged '^useradd'
check "no system group is made" not_logged '^groupadd'
check "the data folder is made for alice" logged "^install -d -o alice -g alice -m 0750 $CACHE_INSTALL_DATA"
check "the password is set as alice" logged "^runuser -u alice -- $CACHE_INSTALL_OPT/current/cache set-password --data $CACHE_INSTALL_DATA"
check "the password was written" [ -f "$CACHE_INSTALL_DATA/auth.json" ]
check "the unit is installed from the release" cmp -s "$NEW_UNIT" "$CACHE_INSTALL_UNIT"
check "the installed unit has exactly one SELinuxContext in [Service]" unit_has_selinux_context
check "the service is enabled and started with the drop-in in place" logged '^systemctl \(start\|restart\) cache \[dropin User=alice\]'
check "it says whose account Cache runs as" has 'Cache runs as alice'
end_case "$f0"

f0=$FAIL
start_case 2 "no sudo account and no --user"
make_tarball "$R/new.tgz" 0.1.0+new "$NEW_UNIT"
run "$R/new.tgz"
check "it is refused" rc_fail
check "it says how to run it" has 'Run this with sudo from your own account, or pass --user <name>.'
check "nothing is installed and no service command runs" nothing_changed
end_case "$f0"

f0=$FAIL
start_case 3 "--user root"
make_tarball "$R/new.tgz" 0.1.0+new "$NEW_UNIT"
with_sudo alice run --user root "$R/new.tgz"
check "it is refused" rc_fail
check "it says Cache does not run as root" has 'root'
check "nothing is installed and no service command runs" nothing_changed
# and the other accounts it refuses: the system account cache, a system uid, one with no home folder, one that does not exist
for who in cache nobody nosuch; do
    run --user "$who" "$R/new.tgz"
    check "--user $who is refused" rc_fail
    check "--user $who installs nothing" nothing_changed
done
rmdir "$R/home/bob"
run --user bob "$R/new.tgz"
check "an account with no home folder is refused" rc_fail
check "it says the home folder is missing" has 'home folder'
end_case "$f0"

f0=$FAIL
start_case 4 "an upgrade from an install that runs as the cache user"
old_layout
make_tarball "$R/new.tgz" 0.1.0+new "$NEW_UNIT"
with_sudo alice run "$R/new.tgz"
check "it succeeds (exit $RC)" rc_ok
check "the drop-in names alice" dropin_names alice alice
check "/etc/cache-app/person names alice" [ "$(record)" = alice ]
check "the service is stopped before the drop-in is written" logged '^systemctl stop cache \[dropin absent\]'
check "then the data is given to alice" before '^systemctl stop cache' "^chown -R alice:alice $CACHE_INSTALL_DATA\$"
check "then the service starts, with the drop-in" before "^chown -R alice:alice $CACHE_INSTALL_DATA\$" '^systemctl start cache \[dropin User=alice\]'
check "no system user is made" not_logged '^useradd'
check "no password is asked" not_logged '^runuser'
check "the old release is kept as previous" [ "$(readlink "$CACHE_INSTALL_OPT/previous")" = "$CACHE_INSTALL_OPT/releases/0.1.0+old" ]
check "the new unit is installed" cmp -s "$NEW_UNIT" "$CACHE_INSTALL_UNIT"
check "the linked device's key is untouched" [ "$(cat "$CACHE_INSTALL_DATA/sync/identity.key")" = 'the device key' ]
check "it says whose account Cache runs as" has 'Cache runs as alice'
end_case "$f0"

f0=$FAIL
start_case 5 "the same install run again"
old_layout
make_tarball "$R/new.tgz" 0.1.0+new "$NEW_UNIT"
with_sudo alice run "$R/new.tgz"
cp "$CACHE_INSTALL_UNIT.d/person.conf" "$R/dropin.before" 2>/dev/null || : >"$R/dropin.before"
: >"$R/calls.log"
with_sudo alice run "$R/new.tgz"
check "it succeeds (exit $RC)" rc_ok
check "the service is restarted" logged '^systemctl restart cache \[dropin User=alice\]'
check "it is not stopped" not_logged '^systemctl stop'
check "the data is not handed over again" not_logged "^chown -R alice:alice $CACHE_INSTALL_DATA"
check "the drop-in is the same" cmp -s "$R/dropin.before" "$CACHE_INSTALL_UNIT.d/person.conf"
# an upgrade run as root with no sudo (su -) finds the person in the record
: >"$R/calls.log"
run "$R/new.tgz"
check "with no sudo account the record names the person" rc_ok
check "and the drop-in still names alice" dropin_names alice alice
end_case "$f0"

f0=$FAIL
start_case 8 "an upgrade run by a second account"
old_layout
make_tarball "$R/new.tgz" 0.1.0+new "$NEW_UNIT"
with_sudo alice run "$R/new.tgz"
cp "$CACHE_INSTALL_UNIT.d/person.conf" "$R/dropin.before" 2>/dev/null || : >"$R/dropin.before"
: >"$R/calls.log"
with_sudo bob run "$R/new.tgz"
check "it is refused" rc_fail
check "it names the owner" has 'alice'
check "it offers --user to hand it over" has '--user bob'
check "the record still names alice" [ "$(record)" = alice ]
check "the drop-in is unchanged" cmp -s "$R/dropin.before" "$CACHE_INSTALL_UNIT.d/person.conf"
check "no service command runs" not_logged '^systemctl'
# handing it over with --user is allowed
with_sudo bob run --user bob "$R/new.tgz"
check "--user bob hands it over" rc_ok
check "the record then names bob" [ "$(record)" = bob ]
check "the drop-in then names bob" dropin_names bob alice
end_case "$f0"

f0=$FAIL
start_case 6 "--rollback to a release that runs as the cache user"
old_layout
make_tarball "$R/new.tgz" 0.1.0+new "$NEW_UNIT"
with_sudo alice run "$R/new.tgz"
# a computer that never had the cache account (or lost it): the rollback makes it again
grep -v '^cache:' "$R/fake/passwd" >"$R/fake/p" && mv "$R/fake/p" "$R/fake/passwd"
: >"$R/calls.log"
run --rollback
check "it succeeds (exit $RC)" rc_ok
check "the old release is current" [ "$(readlink "$CACHE_INSTALL_OPT/current")" = "$CACHE_INSTALL_OPT/releases/0.1.0+old" ]
check "the drop-in is removed" [ ! -e "$CACHE_INSTALL_UNIT.d/person.conf" ]
check "the record is kept" [ "$(record)" = alice ]
check "the old unit is installed" cmp -s "$R/old.service" "$CACHE_INSTALL_UNIT"
check "the cache group is made" logged '^groupadd --system cache'
check "the cache user is made, as before" logged '^useradd --system --gid cache --no-create-home --home-dir /nonexistent --shell .* cache$'
check "the service is stopped first" before '^systemctl stop cache' "^chown -R cache:cache $CACHE_INSTALL_DATA\$"
check "the data goes back to cache, then the service starts without the drop-in" \
    before "^chown -R cache:cache $CACHE_INSTALL_DATA\$" '^systemctl \(start\|restart\) cache \[dropin absent\]'
check "the user is made before the data is given to it" before '^useradd' "^chown -R cache:cache $CACHE_INSTALL_DATA\$"
check "the linked device's key is untouched" [ "$(cat "$CACHE_INSTALL_DATA/sync/identity.key")" = 'the device key' ]
end_case "$f0"

f0=$FAIL
start_case 7 "--rollback again, forward to the release that runs as the person"
old_layout
make_tarball "$R/new.tgz" 0.1.0+new "$NEW_UNIT"
with_sudo alice run "$R/new.tgz"
run --rollback
: >"$R/calls.log"
run --rollback
check "it succeeds (exit $RC)" rc_ok
check "the new release is current" [ "$(readlink "$CACHE_INSTALL_OPT/current")" = "$CACHE_INSTALL_OPT/releases/0.1.0+new" ]
check "the drop-in is back, from /etc/cache-app/person" dropin_names alice alice
check "the new unit is installed" cmp -s "$NEW_UNIT" "$CACHE_INSTALL_UNIT"
check "the service is stopped before the drop-in comes back" logged '^systemctl stop cache \[dropin absent\]'
check "the data goes to alice, then the service starts with the drop-in" \
    before "^chown -R alice:alice $CACHE_INSTALL_DATA\$" '^systemctl \(start\|restart\) cache \[dropin User=alice\]'
check "no account is made" not_logged '^useradd'
# with no record, a rollback to a release that runs as the person has no one to run as: refused, nothing switched
rm -f "$CACHE_INSTALL_ETC/person"
run --rollback
run --rollback
check "with no record it is refused" rc_fail
check "and nothing is switched" [ "$(readlink "$CACHE_INSTALL_OPT/current")" = "$CACHE_INSTALL_OPT/releases/0.1.0+old" ]
end_case "$f0"

f0=$FAIL
start_case 9 "the identity guard: the device key changes while Cache starts"
old_layout
make_tarball "$R/new.tgz" 0.1.0+new "$NEW_UNIT"
STUB_FLIP_IDENTITY=1
export STUB_FLIP_IDENTITY
with_sudo alice run "$R/new.tgz"
check "the update fails" rc_fail
check "it names the check that failed" has 'check failed: sync/identity.key'
check "it says how to go back" has 'install.sh --rollback'
check "Cache is stopped after the start" before '^systemctl start cache' '^systemctl stop cache \[dropin User=alice\]'
check "the key itself is never printed" eval '! has "a new key" && ! has "the device key"'
# the same guard on a rollback
printf 'the device key' >"$CACHE_INSTALL_DATA/sync/identity.key"
: >"$R/calls.log"
run --rollback
check "a rollback fails the same way" rc_fail
check "and names the check" has 'check failed: sync/identity.key'
check "and stops Cache" before '^systemctl start cache' '^systemctl stop cache \[dropin absent\]'
# with the key left alone the guard is quiet
unset STUB_FLIP_IDENTITY
printf 'the device key' >"$CACHE_INSTALL_DATA/sync/identity.key"
run --rollback
check "with the key unchanged a rollback succeeds (exit $RC)" rc_ok
end_case "$f0"

f0=$FAIL
start_case 10 "--repair from the fallback: the drop-in is gone, so Cache runs as the cache user"
old_layout
make_tarball "$R/new.tgz" 0.1.0+new "$NEW_UNIT"
with_sudo alice run "$R/new.tgz"
# the drop-in lost (an update with an older install.sh, a hand edit): the unit falls back to the cache user
rm -f "$CACHE_INSTALL_UNIT.d/person.conf"
: >"$R/calls.log"
with_sudo alice run --repair
check "it succeeds (exit $RC)" rc_ok
check "the repaired unit has exactly one SELinuxContext in [Service]" unit_has_selinux_context
check "the drop-in names alice again, from the record" dropin_names alice alice
check "the record still names alice" [ "$(record)" = alice ]
check "the service is stopped before the drop-in is written" logged '^systemctl stop cache \[dropin absent\]'
check "then the data is given to alice" before '^systemctl stop cache' "^chown -R alice:alice $CACHE_INSTALL_DATA\$"
check "systemd reads the drop-in before the start" before '^systemctl daemon-reload' '^systemctl start cache'
check "then the service starts, with the drop-in" before "^chown -R alice:alice $CACHE_INSTALL_DATA\$" '^systemctl start cache \[dropin User=alice\]'
check "the release is not changed" [ "$(readlink "$CACHE_INSTALL_OPT/current")" = "$CACHE_INSTALL_OPT/releases/0.1.0+new" ]
check "no account is made" not_logged '^useradd'
check "no password is asked" not_logged '^runuser'
check "the linked device's key is untouched" [ "$(cat "$CACHE_INSTALL_DATA/sync/identity.key")" = 'the device key' ]
check "it says whose account Cache runs as" has 'Cache runs as alice'
# the identity guard holds on a repair too
rm -f "$CACHE_INSTALL_UNIT.d/person.conf"
STUB_FLIP_IDENTITY=1
export STUB_FLIP_IDENTITY
run --repair
check "a repair that changes the device key fails" rc_fail
check "and names the check" has 'check failed: sync/identity.key'
unset STUB_FLIP_IDENTITY
end_case "$f0"

f0=$FAIL
start_case 11 "--repair with no record"
old_layout
make_tarball "$R/new.tgz" 0.1.0+new "$NEW_UNIT"
with_sudo alice run "$R/new.tgz"
rm -f "$CACHE_INSTALL_UNIT.d/person.conf" "$CACHE_INSTALL_ETC/person"
: >"$R/calls.log"
with_sudo alice run --repair
check "it is refused" rc_fail
check "it says there is no record of whose Cache this is" has 'no record'
check "no service command runs" not_logged '^systemctl'
check "no drop-in is written" [ ! -e "$CACHE_INSTALL_UNIT.d/person.conf" ]
check "nothing is handed over" not_logged '^chown'
end_case "$f0"

f0=$FAIL
start_case 12 "--repair on a release from before Cache ran as the person (no marker)"
old_layout
mkdir -p "$CACHE_INSTALL_ETC"
echo alice >"$CACHE_INSTALL_ETC/person"
: >"$R/calls.log"
with_sudo alice run --repair
check "it is refused" rc_fail
check "it says this release runs as the cache account" has 'runs as the cache account'
check "no service command runs" not_logged '^systemctl'
check "no drop-in is written" [ ! -e "$CACHE_INSTALL_UNIT.d/person.conf" ]
check "nothing is handed over" not_logged '^chown'
end_case "$f0"

f0=$FAIL
start_case 13 "--repair when everything is already right"
old_layout
make_tarball "$R/new.tgz" 0.1.0+new "$NEW_UNIT"
with_sudo alice run "$R/new.tgz"
cp "$CACHE_INSTALL_UNIT.d/person.conf" "$R/dropin.before"
: >"$R/calls.log"
run --repair
check "it succeeds (exit $RC)" rc_ok
check "the data is not handed over again" not_logged '^chown'
check "it is not stopped" not_logged '^systemctl stop'
check "it is only restarted" logged '^systemctl restart cache \[dropin User=alice\]'
check "the drop-in is the same" cmp -s "$R/dropin.before" "$CACHE_INSTALL_UNIT.d/person.conf"
check "it says whose account Cache runs as" has 'Cache runs as alice'
# --repair takes nothing else
run --repair "$R/new.tgz"
check "--repair with a tarball is refused" rc_fail
run --repair --user alice
check "--repair with --user is refused" rc_fail
end_case "$f0"

f0=$FAIL
start_case 14 "a complete current package receipt installs and preserves the rollback release"
prepare_receipt_update
with_sudo alice run "$R/receipt.tgz"
check "it succeeds (exit $RC)" rc_ok
check "the new release is current" [ "$(readlink "$CACHE_INSTALL_OPT/current")" = "$CACHE_INSTALL_OPT/releases/0.1.0+1234567" ]
check "the existing release is previous" [ "$(readlink "$CACHE_INSTALL_OPT/previous")" = "$CACHE_INSTALL_OPT/releases/0.1.0+installed" ]
check "the package receipt is retained" cmp -s "$receipt_root/SHA256SUMS" "$CACHE_INSTALL_OPT/current/SHA256SUMS"
check "the linked identity is unchanged" [ "$(cat "$CACHE_INSTALL_DATA/sync/identity.key")" = 'the device key' ]
end_case "$f0"

f0=$FAIL
start_case 15 "a package for the other supported architecture is rejected before replacing an install"
prepare_receipt_update
case "$(uname -m)" in x86_64) echo aarch64 ;; *) echo x86_64 ;; esac >"$receipt_root/ARCH"
seal_receipt "$receipt_root"
tar -czf "$R/receipt.tgz" -C "$receipt_root" .
receipt_update_refused 'package architecture'
end_case "$f0"

f0=$FAIL
start_case 16 "changed web bytes are rejected even though the tarball extracts normally"
prepare_receipt_update
printf 'changed payload\n' >>"$receipt_root/web/index.html"
tar -czf "$R/receipt.tgz" -C "$receipt_root" .
receipt_update_refused 'package checksums'
end_case "$f0"

f0=$FAIL
start_case 17 "a manifest that omits a file is rejected"
prepare_receipt_update
sed '\|  ./web/index.html$|d' "$receipt_root/SHA256SUMS" >"$R/partial-sums"
mv "$R/partial-sums" "$receipt_root/SHA256SUMS"
# All of the listed files still match: checking only the manifest's entries is insufficient.
check "the partial manifest's listed hashes are valid" sh -c 'cd "$1" && sha256sum --strict --check SHA256SUMS >/dev/null' sh "$receipt_root"
tar -czf "$R/receipt.tgz" -C "$receipt_root" .
receipt_update_refused 'package checksums'
end_case "$f0"

f0=$FAIL
start_case 18 "an extra file not covered by the manifest is rejected"
prepare_receipt_update
printf 'unlisted payload\n' >"$receipt_root/web/extra.js"
tar -czf "$R/receipt.tgz" -C "$receipt_root" .
receipt_update_refused 'package checksums'
end_case "$f0"

f0=$FAIL
start_case 19 "web and native sources must agree even when every checksum matches"
prepare_receipt_update
printf '%s\n' 'abcdef1234567890abcdef1234567890abcdef12' >"$receipt_root/web/SOURCE"
seal_receipt "$receipt_root"
tar -czf "$R/receipt.tgz" -C "$receipt_root" .
receipt_update_refused 'web and native sources differ'
end_case "$f0"

f0=$FAIL
start_case 20 "a source receipt must contain a full commit id"
prepare_receipt_update
printf '%s\n' '1234567' >"$receipt_root/SOURCE"
cp "$receipt_root/SOURCE" "$receipt_root/web/SOURCE"
seal_receipt "$receipt_root"
tar -czf "$R/receipt.tgz" -C "$receipt_root" .
receipt_update_refused 'SOURCE is not a full commit id'
end_case "$f0"

for missing_receipt in SOURCE ARCH BUILD-INFO.txt web/SOURCE SHA256SUMS; do
    f0=$FAIL
    start_case "21-$(printf %s "$missing_receipt" | tr / -)" "a receipt missing $missing_receipt is not treated as a legacy package"
    prepare_receipt_update
    rm "$receipt_root/$missing_receipt"
    tar -czf "$R/receipt.tgz" -C "$receipt_root" .
    receipt_update_refused "receipt is incomplete: $missing_receipt"
    end_case "$f0"
done

f0=$FAIL
start_case 22 "symbolic links are not silently omitted from a current package's receipt"
prepare_receipt_update
ln -s SOURCE "$receipt_root/web/unlisted-link"
seal_receipt "$receipt_root"
tar -czf "$R/receipt.tgz" -C "$receipt_root" .
receipt_update_refused 'cannot cover symbolic links or special files'
end_case "$f0"

f0=$FAIL
start_case 23 "desktop integration installs without changing unrelated entries or MIME defaults"
old_layout
mkdir -p "$CACHE_INSTALL_APPLICATIONS" "$R/home/alice/.config"
printf '[Desktop Entry]\nName=Unrelated app\n' >"$CACHE_INSTALL_APPLICATIONS/unrelated.desktop"
printf '[Default Applications]\nx-scheme-handler/cachelink=unrelated.desktop;\n' >"$R/home/alice/.config/mimeapps.list"
cp "$CACHE_INSTALL_APPLICATIONS/unrelated.desktop" "$R/unrelated.before"
cp "$R/home/alice/.config/mimeapps.list" "$R/defaults.before"
make_desktop_tarball "$R/desktop.tgz" 0.1.0+desktop
with_sudo alice run "$R/desktop.tgz"
check "the desktop-enabled package installs" rc_ok
check "the exact packaged desktop entry is installed" cmp -s "$NEW_DESKTOP" "$CACHE_INSTALL_APPLICATIONS/co.cache.Cache.desktop"
check "the packaged launcher is made executable" [ "$(stat -c %a "$CACHE_INSTALL_OPT/current/cache-open")" = 755 ]
check "the release desktop entry is made readable" [ "$(stat -c %a "$CACHE_INSTALL_OPT/current/co.cache.Cache.desktop")" = 644 ]
check "the installed desktop entry is readable" [ "$(stat -c %a "$CACHE_INSTALL_APPLICATIONS/co.cache.Cache.desktop")" = 644 ]
check "the association database refresh stays inside the test root" logged "^update-desktop-database $CACHE_INSTALL_APPLICATIONS\$"
check "the unrelated application is unchanged" cmp -s "$R/unrelated.before" "$CACHE_INSTALL_APPLICATIONS/unrelated.desktop"
check "the user's selected MIME default is unchanged" cmp -s "$R/defaults.before" "$R/home/alice/.config/mimeapps.list"
check "no desktop URL is opened" not_logged 'xdg-open'
end_case "$f0"

f0=$FAIL
start_case 24 "an update uses the new release's desktop entry"
old_layout
make_desktop_tarball "$R/desktop.tgz" 0.1.0+desktop
with_sudo alice run "$R/desktop.tgz"
make_desktop_tarball "$R/next.tgz" 0.1.0+next
printf 'X-Cache-Test-Release=next\n' >>"$desktop_root/co.cache.Cache.desktop"
tar -czf "$R/next.tgz" -C "$desktop_root" .
with_sudo alice run "$R/next.tgz"
check "the update succeeds" rc_ok
check "the new release supplies the desktop entry" cmp -s "$desktop_root/co.cache.Cache.desktop" "$CACHE_INSTALL_APPLICATIONS/co.cache.Cache.desktop"
run --rollback
check "rollback to the earlier desktop-enabled release succeeds" rc_ok
check "the earlier release's entry is restored" cmp -s "$NEW_DESKTOP" "$CACHE_INSTALL_APPLICATIONS/co.cache.Cache.desktop"
end_case "$f0"

f0=$FAIL
start_case 25 "rollback to a pre-launcher release removes only Cache's entry and forward rollback restores it"
old_layout
make_desktop_tarball "$R/desktop.tgz" 0.1.0+desktop
with_sudo alice run "$R/desktop.tgz"
printf '[Desktop Entry]\nName=Unrelated app\n' >"$CACHE_INSTALL_APPLICATIONS/unrelated.desktop"
printf '[Default Applications]\nx-scheme-handler/cachelink=unrelated.desktop;\n' >"$CACHE_INSTALL_APPLICATIONS/mimeapps.list"
cp "$CACHE_INSTALL_APPLICATIONS/mimeapps.list" "$R/defaults.before"
: >"$R/calls.log"
run --rollback
check "rollback to the old release succeeds" rc_ok
check "only Cache's desktop entry is removed" [ ! -e "$CACHE_INSTALL_APPLICATIONS/co.cache.Cache.desktop" ]
check "the unrelated application remains" [ -f "$CACHE_INSTALL_APPLICATIONS/unrelated.desktop" ]
check "MIME defaults are untouched" cmp -s "$R/defaults.before" "$CACHE_INSTALL_APPLICATIONS/mimeapps.list"
check "the association database is refreshed after removal" logged "^update-desktop-database $CACHE_INSTALL_APPLICATIONS\$"
run --rollback
check "returning to the desktop-enabled release succeeds" rc_ok
check "the appropriate entry returns" cmp -s "$NEW_DESKTOP" "$CACHE_INSTALL_APPLICATIONS/co.cache.Cache.desktop"
check "defaults still remain untouched" cmp -s "$R/defaults.before" "$CACHE_INSTALL_APPLICATIONS/mimeapps.list"
end_case "$f0"

f0=$FAIL
start_case 26 "repair restores a missing desktop entry from the current release"
old_layout
make_desktop_tarball "$R/desktop.tgz" 0.1.0+desktop
with_sudo alice run "$R/desktop.tgz"
rm "$CACHE_INSTALL_APPLICATIONS/co.cache.Cache.desktop"
run --repair
check "repair succeeds" rc_ok
check "the desktop entry is restored without selecting another release" cmp -s "$NEW_DESKTOP" "$CACHE_INSTALL_APPLICATIONS/co.cache.Cache.desktop"
check "current still names the same release" [ "$(readlink "$CACHE_INSTALL_OPT/current")" = "$CACHE_INSTALL_OPT/releases/0.1.0+desktop" ]
end_case "$f0"

f0=$FAIL
start_case 27 "an unmarked same-name entry is preserved during install and rollback"
old_layout
mkdir -p "$CACHE_INSTALL_APPLICATIONS"
printf '[Desktop Entry]\nName=Person-selected handler\n' >"$CACHE_INSTALL_APPLICATIONS/co.cache.Cache.desktop"
cp "$CACHE_INSTALL_APPLICATIONS/co.cache.Cache.desktop" "$R/custom.before"
make_desktop_tarball "$R/desktop.tgz" 0.1.0+desktop
with_sudo alice run "$R/desktop.tgz"
check "the service installation succeeds" rc_ok
check "the existing custom entry is retained" cmp -s "$R/custom.before" "$CACHE_INSTALL_APPLICATIONS/co.cache.Cache.desktop"
check "the skipped entry is reported" has 'existing entry was left unchanged'
run --rollback
check "rollback succeeds" rc_ok
check "rollback does not delete the custom entry" cmp -s "$R/custom.before" "$CACHE_INSTALL_APPLICATIONS/co.cache.Cache.desktop"
end_case "$f0"

f0=$FAIL
start_case 28 "a same-name symbolic link is not followed or removed"
old_layout
mkdir -p "$CACHE_INSTALL_APPLICATIONS"
cp "$NEW_DESKTOP" "$R/person-entry.desktop"
ln -s "$R/person-entry.desktop" "$CACHE_INSTALL_APPLICATIONS/co.cache.Cache.desktop"
make_desktop_tarball "$R/desktop.tgz" 0.1.0+desktop
with_sudo alice run "$R/desktop.tgz"
check "the installation succeeds" rc_ok
check "the symbolic link remains" [ -L "$CACHE_INSTALL_APPLICATIONS/co.cache.Cache.desktop" ]
check "its target is untouched" cmp -s "$NEW_DESKTOP" "$R/person-entry.desktop"
run --rollback
check "rollback leaves the symbolic link in place" [ -L "$CACHE_INSTALL_APPLICATIONS/co.cache.Cache.desktop" ]
end_case "$f0"

for missing_desktop in cache-open co.cache.Cache.desktop; do
    f0=$FAIL
    start_case "29-$missing_desktop" "a partially present desktop bundle is rejected before replacing the installation"
    old_layout
    make_desktop_tarball "$R/installed.tgz" 0.1.0+installed
    with_sudo alice run "$R/installed.tgz"
    check "the existing desktop installation is ready" rc_ok
    INSTALLED_BEFORE=$(installed_state)
    : >"$R/calls.log"
    make_desktop_tarball "$R/partial.tgz" 0.1.0+partial
    rm "$desktop_root/$missing_desktop"
    tar -czf "$R/partial.tgz" -C "$desktop_root" .
    with_sudo alice run "$R/partial.tgz"
    check "the partial desktop package is refused" rc_fail
    check "the missing desktop bundle is identified" has 'desktop launcher files are incomplete'
    check "current, previous, data, identities and desktop entry are unchanged" [ "$(installed_state)" = "$INSTALLED_BEFORE" ]
    check "no service command runs" not_logged '^systemctl'
    check "no ownership change runs" not_logged '^chown'
    check "the temporary extraction is removed" [ -z "$(find "$CACHE_INSTALL_OPT/releases" -name '.unpack.*' -print)" ]
    end_case "$f0"
done

f0=$FAIL
start_case 30 "an unmarked packaged desktop entry is rejected before switching current"
old_layout
make_desktop_tarball "$R/installed.tgz" 0.1.0+installed
with_sudo alice run "$R/installed.tgz"
INSTALLED_BEFORE=$(installed_state)
: >"$R/calls.log"
make_desktop_tarball "$R/unmarked.tgz" 0.1.0+unmarked
sed '/^X-Cache-Desktop-Entry=/d' "$desktop_root/co.cache.Cache.desktop" >"$R/unmarked.desktop"
mv "$R/unmarked.desktop" "$desktop_root/co.cache.Cache.desktop"
tar -czf "$R/unmarked.tgz" -C "$desktop_root" .
with_sudo alice run "$R/unmarked.tgz"
check "the unmarked packaged entry is refused" rc_fail
check "the entry problem is identified" has 'desktop entry is not a Cache entry'
check "the installation is unchanged" [ "$(installed_state)" = "$INSTALLED_BEFORE" ]
check "no service command runs" not_logged '^systemctl'
end_case "$f0"

bluetooth_live() { # bluetooth_live <path> [arguments as displayed by systemctl]
    printf '{ path=%s ; argv[]=%s ; ignore_errors=no ; start_time=[n/a] ; pid=0 ; code=(null) ; status=0/0 }\n' \
        "$1" "$*" >"$R/fake/bluetooth-exec-start"
}
make_bluetooth_daemon() {
    daemon_file=$CACHE_INSTALL_BLUETOOTH_ROOT$1
    mkdir -p "$(dirname "$daemon_file")"
    : >"$daemon_file"
    chmod 755 "$daemon_file"
}
make_bluetooth_fragment_path() {
    bluetooth_fragment=$R/usr/lib/systemd/system/bluetooth.service
    mkdir -p "$(dirname "$bluetooth_fragment")"
    printf '%s\n' "$bluetooth_fragment" >"$R/fake/bluetooth-fragment-path"
}
bluetooth_exec_is() {
    grep -Fqx "ExecStart=$*" "$CACHE_INSTALL_BLUETOOTH_DROPIN"
}
bluetooth_restart='^systemctl restart bluetooth\.service \['
bluetooth_show_exec='^systemctl show -p ExecStart --value bluetooth\.service \['
bluetooth_show_fragment='^systemctl show -p FragmentPath --value bluetooth\.service \['
bluetooth_notice='Restarting Bluetooth; connected Bluetooth devices will reconnect.'
reload_count() {
    [ "$(grep -c '^systemctl daemon-reload \[' "$R/calls.log")" -eq "$1" ]
}
bluetooth_notice_count() {
    [ "$(tr -d '\r' <"$R/out" | grep -Fxc "$bluetooth_notice")" -eq "$1" ]
}
check_bluetooth_restart() {
    check "Bluetooth is restarted once" [ "$(grep -c "$bluetooth_restart" "$R/calls.log")" -eq 1 ]
    check "systemd is reloaded immediately before the Bluetooth restart" \
        [ "$(tail -n 2 "$R/calls.log" | head -n 1 | cut -d ' ' -f 1-2)" = 'systemctl daemon-reload' ]
    check "the reconnect notice is printed once" bluetooth_notice_count 1
}
check_bluetooth_unchanged() {
    check "only the expected systemd reloads occur" reload_count "$1"
    check "Bluetooth is not restarted" not_logged "$bluetooth_restart"
    check "there is no reconnect notice" bluetooth_notice_count 0
}
check_bluetooth_warning() {
    check "one warning describes the Bluetooth problem" [ "$(grep -Fc "Cache Bluetooth: warning: $1" "$R/out")" -eq 1 ]
    check "there are no other Bluetooth warnings" [ "$(grep -c '^Cache Bluetooth: warning:' "$R/out")" -eq 1 ]
}
no_bluetooth_output() {
    ! grep -Eiq 'Cache Bluetooth|Restarting Bluetooth' "$R/out"
}

f0=$FAIL
start_case 31 "a first install uses Fedora's live Bluetooth command and keeps its arguments"
fedora_bluetooth=/usr/libexec/bluetooth/bluetoothd
make_bluetooth_daemon "$fedora_bluetooth"
bluetooth_live "$fedora_bluetooth" --experimental '--configfile="/etc/bluetooth/desktop config.conf"'
make_tarball "$R/new.tgz" 0.1.0+new "$NEW_UNIT"
with_sudo alice run_tty "$R/new.tgz"
check "the install succeeds" rc_ok
check "the live command was queried" logged "$bluetooth_show_exec"
check "the Fedora path and arguments are kept" bluetooth_exec_is "$fedora_bluetooth" --experimental \
    '--configfile="/etc/bluetooth/desktop config.conf"' --noplugin=battery
check "the drop-in clears ExecStart first" [ "$(grep '^ExecStart=' "$CACHE_INSTALL_BLUETOOTH_DROPIN" | head -n 1)" = 'ExecStart=' ]
check "the drop-in targets the service section" grep -Fqx '[Service]' "$CACHE_INSTALL_BLUETOOTH_DROPIN"
check "the Cache comment lists the manual undo steps" grep -q \
    '^# Written by Cache .*delete this file, run sudo systemctl daemon-reload, then run sudo systemctl restart bluetooth\.$' \
    "$CACHE_INSTALL_BLUETOOTH_DROPIN"
check "one extra systemd reload applies the drop-in" reload_count 2
check_bluetooth_restart
end_case "$f0"

f0=$FAIL
start_case 32 "an unchanged active drop-in survives reinstall without an extra reload or restart"
debian_bluetooth=/usr/lib/bluetooth/bluetoothd
make_bluetooth_daemon "$debian_bluetooth"
old_layout
make_tarball "$R/new.tgz" 0.1.0+new "$NEW_UNIT"
bluetooth_live "$debian_bluetooth" --debug
with_sudo alice run "$R/new.tgz"
check "the Debian install succeeds" rc_ok
check "the Debian path and argument are kept" bluetooth_exec_is "$debian_bluetooth" --debug --noplugin=battery
check_bluetooth_restart
cp "$CACHE_INSTALL_BLUETOOTH_DROPIN" "$R/bluetooth.before"
bluetooth_inode=$(stat -c %i "$CACHE_INSTALL_BLUETOOTH_DROPIN")
: >"$R/calls.log"
bluetooth_live "$debian_bluetooth" --debug --noplugin=battery
run "$R/new.tgz"
check "reinstall succeeds" rc_ok
check "the drop-in is unchanged" cmp -s "$R/bluetooth.before" "$CACHE_INSTALL_BLUETOOTH_DROPIN"
check "the drop-in was not replaced" [ "$(stat -c %i "$CACHE_INSTALL_BLUETOOTH_DROPIN")" = "$bluetooth_inode" ]
check_bluetooth_unchanged 1

: >"$R/calls.log"
bluetooth_live "$debian_bluetooth" --experimental --noplugin=battery
run --repair
check "repair succeeds with changed live arguments" rc_ok
check "repair rewrites the command once without duplicating battery" bluetooth_exec_is "$debian_bluetooth" --experimental --noplugin=battery
check "one extra systemd reload applies the change" reload_count 2
check_bluetooth_restart
end_case "$f0"

for bluetooth_option in --noplugin=a2dp '-P a2dp'; do
    f0=$FAIL
    start_case "33-${bluetooth_option%%[ =]*}" "an existing $bluetooth_option exclusion is merged in place"
    old_layout
    make_tarball "$R/new.tgz" 0.1.0+new "$NEW_UNIT"
    make_bluetooth_daemon "$debian_bluetooth"
    bluetooth_live "$debian_bluetooth" --debug "$bluetooth_option" --experimental
    with_sudo alice run "$R/new.tgz"
    check "the install succeeds" rc_ok
    check "the command has one merged exclusion option" bluetooth_exec_is "$debian_bluetooth" --debug --noplugin=a2dp,battery --experimental
    check_bluetooth_restart
    end_case "$f0"
done

f0=$FAIL
start_case 34 "the system already excludes the battery plugin"
old_layout
make_tarball "$R/new.tgz" 0.1.0+new "$NEW_UNIT"
make_bluetooth_daemon "$debian_bluetooth"
bluetooth_live "$debian_bluetooth" --noplugin=a2dp,battery,input
with_sudo alice run "$R/new.tgz"
check "the install succeeds" rc_ok
check "no override is created" [ ! -e "$CACHE_INSTALL_BLUETOOTH_DROPIN" ]
check_bluetooth_unchanged 1
end_case "$f0"

for bluetooth_unavailable in missing failed; do
    f0=$FAIL
    start_case "35-$bluetooth_unavailable" "the Bluetooth unit's ExecStart is $bluetooth_unavailable"
    old_layout
    make_tarball "$R/new.tgz" 0.1.0+new "$NEW_UNIT"
    [ "$bluetooth_unavailable" != missing ] || : >"$R/fake/bluetooth-exec-start"
    with_sudo alice run "$R/new.tgz"
    check "the install succeeds" rc_ok
    check "no override is created" [ ! -e "$CACHE_INSTALL_BLUETOOTH_DROPIN" ]
    check "the skipped setting is reported once" [ "$(grep -c '^Cache Bluetooth: .*Skipping the battery setting\.$' "$R/out")" -eq 1 ]
    check_bluetooth_unchanged 1
    end_case "$f0"
done

f0=$FAIL
start_case 41 "a missing Bluetooth unit is silently skipped during install and repair"
old_layout
make_tarball "$R/new.tgz" 0.1.0+new "$NEW_UNIT"
printf '%s\n' not-found >"$R/fake/bluetooth-load-state"
with_sudo alice run "$R/new.tgz"
check "the install succeeds" rc_ok
check "the LoadState query is made" logged '^systemctl show -p LoadState --value bluetooth.service \['
check "install prints no Bluetooth message" no_bluetooth_output
check "install writes no Bluetooth drop-in" [ ! -e "$CACHE_INSTALL_BLUETOOTH_DROPIN" ]
check "install performs only Cache's systemd reload" reload_count 1
check "install does not restart Bluetooth" not_logged "$bluetooth_restart"

: >"$R/calls.log"
run --repair
check "repair succeeds" rc_ok
check "repair prints no Bluetooth message" no_bluetooth_output
check "repair writes no Bluetooth drop-in" [ ! -e "$CACHE_INSTALL_BLUETOOTH_DROPIN" ]
check "repair performs only Cache's systemd reload" reload_count 1
check "repair does not restart Bluetooth" not_logged "$bluetooth_restart"
end_case "$f0"

f0=$FAIL
start_case 36 "a failed Bluetooth drop-in write leaves Cache installed"
old_layout
make_tarball "$R/new.tgz" 0.1.0+new "$NEW_UNIT"
make_bluetooth_daemon "$debian_bluetooth"
bluetooth_live "$debian_bluetooth"
export STUB_BLUETOOTH_WRITE_FAIL=1
with_sudo alice run "$R/new.tgz"
check "the install succeeds" rc_ok
check "the drop-in rename was attempted" logged '^mv Bluetooth drop-in$'
check "the drop-in was not written" [ ! -e "$CACHE_INSTALL_BLUETOOTH_DROPIN" ]
check "the temporary file was removed" \
    [ -z "$(find "$(dirname "$CACHE_INSTALL_BLUETOOTH_DROPIN")" -name '.cache-no-battery.*' -print)" ]
check_bluetooth_warning 'the Cache Bluetooth drop-in could not be installed.'
check_bluetooth_unchanged 1
end_case "$f0"

for daemon_status in missing non-executable; do
    f0=$FAIL
    start_case "37-$daemon_status" "the configured daemon is $daemon_status"
    old_layout
    make_tarball "$R/new.tgz" 0.1.0+new "$NEW_UNIT"
    bluetooth_live "$debian_bluetooth"
    if [ "$daemon_status" = non-executable ]; then
        make_bluetooth_daemon "$debian_bluetooth"
        chmod 644 "$CACHE_INSTALL_BLUETOOTH_ROOT$debian_bluetooth"
    fi
    with_sudo alice run "$R/new.tgz"
    check "the install succeeds" rc_ok
    check "the drop-in was not written" [ ! -e "$CACHE_INSTALL_BLUETOOTH_DROPIN" ]
    check_bluetooth_warning "$debian_bluetooth is missing or not executable."
    check_bluetooth_unchanged 1
    end_case "$f0"
done

install_with_bluetooth_dropin() {
    old_layout
    make_tarball "$R/new.tgz" 0.1.0+new "$NEW_UNIT"
    make_bluetooth_daemon "$debian_bluetooth"
    bluetooth_live "$debian_bluetooth" --debug
    with_sudo alice run "$R/new.tgz"
    check "the install succeeds" rc_ok
    check "Cache owns a drop-in for the old path" bluetooth_exec_is "$debian_bluetooth" --debug --noplugin=battery
    : >"$R/calls.log"
    bluetooth_live "$debian_bluetooth" --debug --noplugin=battery
    make_bluetooth_fragment_path
}

f0=$FAIL
start_case 38 "the vendor fragment changes the daemon path under an owned drop-in"
install_with_bluetooth_dropin
make_bluetooth_daemon "$fedora_bluetooth"
cat >"$bluetooth_fragment" <<EOF
[Service]
ExecStart=$debian_bluetooth --debug
ExecStart=
ExecStart=$debian_bluetooth --compat
ExecStart=$fedora_bluetooth -P a2dp \\
    --experimental
[Install]
ExecStart=$debian_bluetooth
EOF
run --repair
check "repair succeeds" rc_ok
check "the fragment path is queried" logged "$bluetooth_show_fragment"
check "the active override is not queried for ExecStart" not_logged "$bluetooth_show_exec"
check "the last vendor service command and its merged flags are used" \
    bluetooth_exec_is "$fedora_bluetooth" --noplugin=a2dp,battery --experimental
check "one extra systemd reload applies the new path" reload_count 2
check_bluetooth_restart

: >"$R/calls.log"
rm "$CACHE_INSTALL_BLUETOOTH_ROOT$fedora_bluetooth"
bluetooth_live "$fedora_bluetooth" --noplugin=a2dp,battery --experimental
printf '[Service]\nExecStart=%s --compat\n' "$debian_bluetooth" >"$bluetooth_fragment"
run --repair
check "repair succeeds when the previous daemon no longer exists" rc_ok
check "the valid vendor path replaces the stale one" bluetooth_exec_is "$debian_bluetooth" --compat --noplugin=battery
check "one extra systemd reload applies the replacement" reload_count 2
check_bluetooth_restart
end_case "$f0"

f0=$FAIL
start_case 39 "an unreadable vendor fragment leaves a valid owned drop-in unchanged"
install_with_bluetooth_dropin
printf '[Service]\nExecStart=%s --compat\n' "$debian_bluetooth" >"$bluetooth_fragment"
chmod 000 "$bluetooth_fragment"
bluetooth_inode=$(stat -c %i "$CACHE_INSTALL_BLUETOOTH_DROPIN")
run --repair
check "repair succeeds" rc_ok
check "the fragment path is queried" logged "$bluetooth_show_fragment"
check "repair falls back to the live command" logged "$bluetooth_show_exec"
check "the drop-in command is unchanged" bluetooth_exec_is "$debian_bluetooth" --debug --noplugin=battery
check "the drop-in was not replaced" [ "$(stat -c %i "$CACHE_INSTALL_BLUETOOTH_DROPIN")" = "$bluetooth_inode" ]
check_bluetooth_unchanged 1
end_case "$f0"

for vendor_status in reset missing-daemon unreadable; do
    f0=$FAIL
    start_case "40-$vendor_status" "a stale owned drop-in is removed when the vendor command is $vendor_status"
    install_with_bluetooth_dropin
    rm "$CACHE_INSTALL_BLUETOOTH_ROOT$debian_bluetooth"
    case "$vendor_status" in
        reset) printf '[Service]\nExecStart=%s\nExecStart=\n' "$debian_bluetooth" >"$bluetooth_fragment" ;;
        missing-daemon) printf '[Service]\nExecStart=%s\n' "$fedora_bluetooth" >"$bluetooth_fragment" ;;
    esac
    printf '[Service]\n' >"$(dirname "$CACHE_INSTALL_BLUETOOTH_DROPIN")/60-local.conf"
    run --repair
    check "repair succeeds" rc_ok
    check "the stale drop-in was removed" [ ! -e "$CACHE_INSTALL_BLUETOOTH_DROPIN" ]
    check "the neighboring drop-in remains" [ -f "$(dirname "$CACHE_INSTALL_BLUETOOTH_DROPIN")/60-local.conf" ]
    check "one extra systemd reload applies the removal" reload_count 2
    check_bluetooth_warning 'removed the stale Cache drop-in because its daemon is unavailable.'
    check_bluetooth_restart
    end_case "$f0"
done

echo
echo "install_test.sh: $PASS passed, $FAIL failed (install.sh run with $SH)"
if [ "$FAIL" -ne 0 ]; then
    echo "failed:$FAILED"
    exit 1
fi
