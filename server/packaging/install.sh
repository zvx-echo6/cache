#!/bin/sh
# Install or update Cache from a release tarball, or go back to the previous release. Run as root, through sudo from your own
# account:
#   sudo sh install.sh <path-to-release-tarball>
#   sudo sh install.sh --user <name> <path-to-release-tarball>    (Cache for another person, or to hand it over)
#   sudo sh install.sh --rollback
#   sudo sh install.sh --repair    (Cache runs as the cache account although it should run as you: put the person back)
#
# The tarball holds `cache` (the program), `helper/cache-core-helper` (the Dart helper that hosts the core),
# `lib/libcache_search.so` (the core library the helper loads), `lib/libzim.so.9` (libzim with Xapian and ICU, which
# the core links and finds next to itself), `lib/libcache_llama.so` (llama.cpp behind cl_embed: the server
# loads it to embed text with the search model, which it downloads into the data folder on first need), `web/` (the browser app)
# and a `VERSION` file.
# Current packages also carry SOURCE, ARCH, BUILD-INFO.txt, web/SOURCE and SHA256SUMS. Their source/architecture and the
# complete file manifest are checked before replacing a release. These receipts detect mismatches and damaged files; they
# are not signatures. Packages from before receipts were added remain installable when all receipt files are absent.
# Running this again with a newer tarball is an update: the data folder and the password stay.
# The version is `<Cargo version>+<short git sha>`, so two builds of the same Cargo version are different releases. An
# install keeps the release that was running as `previous` (and removes anything older); `--rollback` swaps `current` and
# `previous` and restarts the service. Installing the same build again replaces that release's folder in place.
# It installs no operating-system packages.
#
# Where things are (the same names in the service file): the program and its releases in /opt/cache-app, your library and
# settings in /var/lib/cache-app (the libraries you build in app/docs/libraries, ZIM files in app/docs/zims, the password in
# auth.json). The folder names say cache-app on purpose, and nothing is kept in any system cache folder, so clearing caches never
# touches your library.
#
# Cache runs as the person who installed it (their own account, so it can open the folders they can open), as a system service
# that starts at boot. The person is --user, else the account that ran sudo (SUDO_USER, DOAS_USER, PKEXEC_UID), else, on an
# update, the one recorded in /etc/cache-app/person. It is named in the drop-in cache.service.d/person.conf; the release's own
# cache.service keeps User=cache only as a fallback. An update from a release that ran as the cache user stops the service, hands
# the data folder to the person (same place, only the owner changes) and starts it again. One Cache per computer: an update run
# by another account is refused unless --user hands it over.
#
# The paths can be moved with CACHE_INSTALL_OPT, _DATA, _UNIT, _ETC, _LOGIN_DEFS, _APPLICATIONS, _BLUETOOTH_DROPIN and
# _BLUETOOTH_ROOT, for tests only: the service files name the real ones.
#
# TODO: downloading the tarball from GitHub Releases comes later; for now it is a local file.

set -eu

OPT=${CACHE_INSTALL_OPT:-/opt/cache-app}
DATA=${CACHE_INSTALL_DATA:-/var/lib/cache-app}
UNIT=${CACHE_INSTALL_UNIT:-/etc/systemd/system/cache.service}
ETC=${CACHE_INSTALL_ETC:-/etc/cache-app}
LOGIN_DEFS=${CACHE_INSTALL_LOGIN_DEFS:-/etc/login.defs}
APPLICATIONS=${CACHE_INSTALL_APPLICATIONS:-/usr/local/share/applications}
BLUETOOTH_DROPIN=${CACHE_INSTALL_BLUETOOTH_DROPIN:-/etc/systemd/system/bluetooth.service.d/50-cache-no-battery.conf}
BLUETOOTH_ROOT=${CACHE_INSTALL_BLUETOOTH_ROOT:-}
BLUETOOTH_MARKER='# Written by Cache to keep phone connections stable by disabling BlueZ battery reads. To undo, delete this file, run sudo systemctl daemon-reload, then run sudo systemctl restart bluetooth.'
DROPIN=$UNIT.d/person.conf
RECORD=$ETC/person
PORT=8443

die() {
    echo "install.sh: $*" >&2
    exit 1
}

# the value of a symbolic link (empty when it is not one or does not exist)
link_of() {
    readlink "$1" 2>/dev/null || true
}

# point the link $1 at $2; the rename makes the switch atomic, so the link never dangles
point() {
    ln -sfn "$2" "$1.new"
    mv -T "$1.new" "$1"
}

# install the unit file that belongs to the current release
install_unit() {
    if [ -f "$OPT/current/cache.service" ]; then
        install -m 644 "$OPT/current/cache.service" "$UNIT"
    elif [ -n "${SCRIPT_DIR:-}" ] && [ -f "$SCRIPT_DIR/cache.service" ]; then
        install -m 644 "$SCRIPT_DIR/cache.service" "$UNIT"
    elif [ ! -f "$UNIT" ]; then
        die "cache.service not found next to this script or in the tarball"
    fi
}

# Register the current release as an available Cache-link handler. MIME defaults belong to the desktop user, so this never
# runs xdg-mime or writes mimeapps.list. A rollback to a release without the launcher removes only our own desktop entry.
sync_desktop_entry() {
    desktop_source=$OPT/current/co.cache.Cache.desktop
    desktop_target=$APPLICATIONS/co.cache.Cache.desktop
    if [ -e "$desktop_target" ] || [ -L "$desktop_target" ]; then
        if [ -L "$desktop_target" ] || [ ! -f "$desktop_target" ] || ! grep -qx 'X-Cache-Desktop-Entry=1' "$desktop_target"; then
            echo 'Cache desktop shortcut: an existing entry was left unchanged.' >&2
            return 0
        fi
    fi
    desktop_changed=0
    if [ -f "$desktop_source" ] && [ -x "$OPT/current/cache-open" ]; then
        install -d -m 755 "$APPLICATIONS"
        desktop_temp=$(mktemp "$APPLICATIONS/.co.cache.Cache.desktop.XXXXXX")
        if ! install -m 644 "$desktop_source" "$desktop_temp"; then
            rm -f "$desktop_temp"
            die 'the Cache desktop entry could not be installed'
        fi
        mv -f "$desktop_temp" "$desktop_target"
        desktop_changed=1
    elif [ -f "$desktop_target" ]; then
        rm -f "$desktop_target"
        desktop_changed=1
    fi
    # Headless installations need no desktop packages. Refresh the association cache only when its utility is available.
    if [ "$desktop_changed" -eq 1 ] && command -v update-desktop-database >/dev/null 2>&1; then
        update-desktop-database "$APPLICATIONS" >/dev/null 2>&1 || true
    fi
}

# write file $1 with the text $2 so that it is either the old file or the new one, never half of it
write_atomic() {
    printf '%s\n' "$2" >"$1.new"
    chmod 644 "$1.new"
    mv -f "$1.new" "$1"
}

# Read a live ExecStart record or a command from the vendor unit. Merge plugin exclusions at the first such option.
# An empty result means the system already excludes battery. A failed parse leaves the service alone.
bluetooth_exec_start() {
    LC_ALL=C awk -v source="$1" -v owned="$2" '
        function add_plugins(list,   names, count, i, name) {
            if (list ~ /^"[^"]*"$/ || list ~ /^\047[^\047]*\047$/)
                list = substr(list, 2, length(list) - 2)
            count = split(list, names, ",")
            for (i = 1; i <= count; i++) {
                name = names[i]
                if (name != "" && !seen[name]++)
                    plugins = plugins (plugins == "" ? "" : ",") name
            }
        }
        END {
            if (NR != 1) exit 1
            if (source == "live") {
                if (!sub(/^[[:blank:]]*\{ path=/, "")) exit 1
                field = " ; argv[]="
                separator = index($0, field)
                if (!separator) exit 1
                path = substr($0, 1, separator - 1)
                argv = substr($0, separator + length(field))
                if (path !~ /^\/[^[:space:]]+$/ || index(argv, field) || !sub(/ ; ignore_errors=.*/, "", argv)) exit 1
                if (substr(argv, 1, length(path)) != path) exit 1
            } else {
                argv = $0
                if (!match(argv, /^\/[^[:blank:]]+/)) exit 1
                path = substr(argv, 1, RLENGTH)
            }
            args = substr(argv, length(path) + 1)
            if (args ~ /^[^[:blank:]]/) exit 1

            # Keep quoted or escaped words together when they are present in the displayed argv.
            while (sub(/^[[:blank:]]+/, "", args) && args != "") {
                if (!match(args, /^([^[:blank:]"\047\\]|\\.|"([^"\\]|\\.)*"|\047[^\047]*\047)+/)) exit 1
                words[++count] = substr(args, 1, RLENGTH)
                args = substr(args, RLENGTH + 1)
            }
            if (args != "") exit 1

            insert = count + 1
            for (i = 1; i <= count; i++) {
                arg = words[i]
                if (arg == "--") {
                    if (!found) insert = i
                    break
                }
                if (arg ~ /^--noplugin=/) {
                    add_plugins(substr(arg, length("--noplugin=") + 1))
                } else if (arg == "-P" || arg == "--noplugin") {
                    if (i == count || words[i + 1] ~ /^-/) exit 1
                    add_plugins(words[i + 1])
                    words[i + 1] = ""
                } else {
                    continue
                }
                if (!found++) insert = i
                words[i] = ""
            }
            if (seen["battery"] && (source != "live" || !owned)) exit 0
            add_plugins("battery")
            command = path
            for (i = 1; i <= count + 1; i++) {
                if (i == insert) command = command " --noplugin=" plugins
                if (words[i] != "") command = command " " words[i]
            }
            print command
        }
    '
}

# Read ExecStart in [Service], honoring a final empty assignment and joining continued lines.
bluetooth_unit_exec_start() {
    LC_ALL=C awk '
        { sub(/\r$/, "") }
        /^[[:blank:]]*[#;]/ { next }
        sub(/\\$/, " ") { continued = continued $0; next }
        { $0 = continued $0; continued = "" }
        /^[[:blank:]]*\[/ { service = /^[[:blank:]]*\[Service\][[:blank:]]*$/ }
        service && sub(/^[[:blank:]]*ExecStart[[:blank:]]*=[[:blank:]]*/, "") { command = $0 }
        END { print command }
    ' "$1"
}

bluetooth_vendor_exec_start() {
    bluetooth_fragment=$(systemctl show -p FragmentPath --value bluetooth.service 2>/dev/null) || return 1
    case "$bluetooth_fragment" in /*) ;; *) return 1 ;; esac
    [ -f "$bluetooth_fragment" ] && bluetooth_unit_exec_start "$bluetooth_fragment" 2>/dev/null
}

bluetooth_daemon_is_executable() {
    # Trim the arguments, then prefix the absolute daemon path with the test root when set.
    bluetooth_path=${1%%[[:blank:]]*}
    case "$bluetooth_path" in /*) ;; *) return 1 ;; esac
    [ -f "$BLUETOOTH_ROOT$bluetooth_path" ] && [ -x "$BLUETOOTH_ROOT$bluetooth_path" ]
}

cache_bluetooth_dropin() {
    [ ! -L "$BLUETOOTH_DROPIN" ] && [ -f "$BLUETOOTH_DROPIN" ] &&
        grep -Fqx "$BLUETOOTH_MARKER" "$BLUETOOTH_DROPIN"
}

restart_bluetooth() {
    if ! systemctl daemon-reload >/dev/null 2>&1; then
        echo 'Cache Bluetooth: warning: could not reload systemd for the Bluetooth change.' >&2
        return 0
    fi
    printf '%s\n' 'Restarting Bluetooth; connected Bluetooth devices will reconnect.'
    if ! systemctl restart bluetooth.service >/dev/null 2>&1; then
        echo 'Cache Bluetooth: warning: could not restart bluetooth.service.' >&2
    fi
}

bluetooth_dropin_is_stale() {
    # Check the stored daemon only when no vendor replacement is available.
    bluetooth_installed=$(bluetooth_unit_exec_start "$BLUETOOTH_DROPIN" 2>/dev/null) || return 1
    [ -n "$bluetooth_installed" ] && ! bluetooth_daemon_is_executable "$bluetooth_installed"
}

remove_stale_bluetooth_dropin() {
    if ! rm -f "$BLUETOOTH_DROPIN" 2>/dev/null; then
        echo 'Cache Bluetooth: warning: could not remove the stale Cache drop-in.' >&2
        return 0
    fi
    echo 'Cache Bluetooth: warning: removed the stale Cache drop-in because its daemon is unavailable.' >&2
    restart_bluetooth
}

sync_bluetooth_dropin() {
    bluetooth_load_state=$(systemctl show -p LoadState --value bluetooth.service 2>/dev/null) || bluetooth_load_state=
    [ "$bluetooth_load_state" = not-found ] && return 0

    bluetooth_owned=0
    bluetooth_source=live
    if cache_bluetooth_dropin; then
        bluetooth_owned=1
        if bluetooth_input=$(bluetooth_vendor_exec_start); then
            bluetooth_source=vendor
        elif bluetooth_dropin_is_stale; then
            remove_stale_bluetooth_dropin
            return 0
        fi
    elif [ -e "$BLUETOOTH_DROPIN" ] || [ -L "$BLUETOOTH_DROPIN" ]; then
        echo 'Cache Bluetooth: an existing drop-in was left unchanged.'
        return 0
    fi
    if [ "$bluetooth_source" = live ]; then
        bluetooth_input=$(systemctl show -p ExecStart --value bluetooth.service 2>/dev/null) || bluetooth_input=
    fi
    bluetooth_problem=
    if ! bluetooth_command=$(printf '%s\n' "$bluetooth_input" | bluetooth_exec_start "$bluetooth_source" "$bluetooth_owned"); then
        bluetooth_problem='bluetooth.service has no readable ExecStart. Skipping the battery setting.'
    elif [ -n "$bluetooth_command" ] && ! bluetooth_daemon_is_executable "$bluetooth_command"; then
        bluetooth_problem="warning: $bluetooth_path is missing or not executable. Skipping the battery setting."
    fi
    if [ -z "$bluetooth_command" ] || [ -n "$bluetooth_problem" ]; then
        if [ "$bluetooth_owned" -eq 1 ] && bluetooth_dropin_is_stale; then
            remove_stale_bluetooth_dropin
        elif [ -n "$bluetooth_problem" ]; then
            printf 'Cache Bluetooth: %s\n' "$bluetooth_problem" >&2
        fi
        return 0
    fi

    bluetooth_config=$(printf '%s\n' "$BLUETOOTH_MARKER" '[Service]' 'ExecStart=' "ExecStart=$bluetooth_command")
    if [ "$bluetooth_owned" -eq 1 ] && printf '%s\n' "$bluetooth_config" | cmp -s - "$BLUETOOTH_DROPIN"; then
        return 0
    fi
    bluetooth_dir=${BLUETOOTH_DROPIN%/*}
    bluetooth_temp=
    if ! {
        { [ -d "$bluetooth_dir" ] || install -d -m 755 "$bluetooth_dir"; } &&
        bluetooth_temp=$(mktemp "$bluetooth_dir/.cache-no-battery.XXXXXX") &&
        printf '%s\n' "$bluetooth_config" >"$bluetooth_temp" &&
        chmod 644 "$bluetooth_temp" &&
        mv -fT "$bluetooth_temp" "$BLUETOOTH_DROPIN"
    } 2>/dev/null; then
        if [ -n "$bluetooth_temp" ]; then
            rm -f "$bluetooth_temp" 2>/dev/null || true
        fi
        echo 'Cache Bluetooth: warning: the Cache Bluetooth drop-in could not be installed.' >&2
        return 0
    fi
    restart_bluetooth
}

# the drop-in that makes the service run as $PERSON
dropin_text() {
    printf '%s\n%s\n%s\n%s' "# Written by install.sh: Cache runs as the person who installed it. install.sh writes this file again on every install." \
        "[Service]" "User=$PERSON" "Group=$PGROUP"
}

# the person recorded by an earlier install (empty when there is none)
recorded_person() {
    [ -f "$RECORD" ] || return 0
    r=$(head -n 1 "$RECORD" | tr -d ' \t\r\n')
    case "$r" in
        "" | *[!A-Za-z0-9._-]*) die "$RECORD does not hold an account name; pass --user <name>" ;;
    esac
    echo "$r"
}

# check that $PERSON is an account Cache may run as, and set PUID, PGROUP and PHOME
check_person() {
    ENT=$(getent passwd "$PERSON") || die "there is no account called $PERSON"
    PERSON=$(echo "$ENT" | cut -d: -f1)
    PUID=$(echo "$ENT" | cut -d: -f3)
    PGID=$(echo "$ENT" | cut -d: -f4)
    PHOME=$(echo "$ENT" | cut -d: -f6)
    if [ "$PERSON" = root ] || [ "$PUID" -eq 0 ]; then
        die "Cache does not run as root. Run this with sudo from your own account, or pass --user <name>."
    fi
    [ "$PERSON" != cache ] || die "Cache runs as a person's own account, not as the cache account. Pass --user <name>."
    UID_MIN=$(awk '$1 == "UID_MIN" { print $2 }' "$LOGIN_DEFS" 2>/dev/null | tail -n 1)
    case "$UID_MIN" in "" | *[!0-9]*) UID_MIN=1000 ;; esac
    UID_MAX=$(awk '$1 == "UID_MAX" { print $2 }' "$LOGIN_DEFS" 2>/dev/null | tail -n 1)
    case "$UID_MAX" in "" | *[!0-9]*) UID_MAX=60000 ;; esac
    [ "$PUID" -ge "$UID_MIN" ] && [ "$PUID" -le "$UID_MAX" ] || die "$PERSON is a system account, not a person's. Pass --user <name> with your own account."
    [ -n "$PHOME" ] && [ -d "$PHOME" ] || die "$PERSON has no home folder ($PHOME). Cache starts the folder picker there."
    PGROUP=$(getent group "$PGID" | cut -d: -f1) || true
    [ -n "$PGROUP" ] || PGROUP=$PGID
}

# whether the data folder holds anything not owned by uid $1
data_not_owned_by() {
    [ -d "$DATA" ] || return 1
    [ -n "$(find "$DATA" ! -user "$1" -print 2>/dev/null | head -n 1)" ]
}

# wait up to 30 s for the service to be active
wait_active() {
    i=0
    while ! systemctl is-active --quiet cache; do
        i=$((i + 1))
        [ "$i" -lt 30 ] || die "Cache did not start. See: journalctl -u cache"
        sleep 1
    done
}

# a check after the start failed: stop Cache and say which check
check_failed() {
    systemctl stop cache || true
    die "check failed: $*. Cache is stopped. To go back to the previous release, run: install.sh --rollback"
}

# the cache system user and group, made exactly as releases from before Cache ran as the person made them; only a rollback to
# such a release needs them
ensure_cache_user() {
    if ! getent group cache >/dev/null 2>&1; then
        groupadd --system cache
    fi
    if ! getent passwd cache >/dev/null 2>&1; then
        NOLOGIN=$(command -v nologin || echo /usr/sbin/nologin)
        useradd --system --gid cache --no-create-home --home-dir /nonexistent --shell "$NOLOGIN" cache
    fi
}

# whether the release folder $1 runs as the person (its cache.service carries the marker)
runs_as_person() {
    grep -q '^X-Cache-RunsAs=person$' "$1/cache.service" 2>/dev/null
}

# The identity guard. This computer's device key (sync/identity.key: what every linked phone knows it by), the password file and
# the certificate must come through a hand-over between accounts unchanged. Their SHA-256 is kept before (in variables, never
# printed) and compared after the start; a missing key would be replaced by a new one, and every link lost.
sum_of() {
    if [ -f "$1" ]; then sha256sum "$1" | cut -d ' ' -f 1; else echo absent; fi
}
guard_before() {
    G_KEY=$(sum_of "$DATA/sync/identity.key")
    G_AUTH=$(sum_of "$DATA/auth.json")
    G_CERT=$(sum_of "$DATA/tls/cert.pem")
    G_SYNC=absent
    [ ! -f "$DATA/sync/sync.json" ] || G_SYNC=present
}
guard_after() {
    if [ "$G_KEY" != absent ] && [ "$(sum_of "$DATA/sync/identity.key")" != "$G_KEY" ]; then
        check_failed "sync/identity.key (this computer's identity for its linked devices) changed while Cache started"
    fi
    if [ "$G_AUTH" != absent ] && [ "$(sum_of "$DATA/auth.json")" != "$G_AUTH" ]; then
        check_failed "auth.json (the password) changed while Cache started"
    fi
    if [ "$G_CERT" != absent ] && [ "$(sum_of "$DATA/tls/cert.pem")" != "$G_CERT" ]; then
        check_failed "tls/cert.pem (the certificate) changed while Cache started"
    fi
    if [ "$G_SYNC" = present ] && [ ! -f "$DATA/sync/sync.json" ]; then
        check_failed "sync/sync.json (the links and shares) is gone"
    fi
}

# Check the receipt in the unpacked candidate before touching an installed release, its service or the person's data.
# Either every receipt file is present, or this is an older package with none of them. A partial receipt is not a legacy
# package. Compare the complete canonical manifest used by server-release.yml, rather than only checking listed hashes:
# an omitted/unlisted payload file must fail too. Current packages contain only regular files and directories.
check_package_receipt() {
    PACKAGE_RECEIPT=0
    for receipt_file in SOURCE ARCH BUILD-INFO.txt web/SOURCE SHA256SUMS; do
        if [ -e "$STAGE/$receipt_file" ] || [ -L "$STAGE/$receipt_file" ]; then
            PACKAGE_RECEIPT=1
        fi
    done
    [ "$PACKAGE_RECEIPT" -eq 1 ] || return 0
    for receipt_file in SOURCE ARCH BUILD-INFO.txt web/SOURCE SHA256SUMS; do
        [ -f "$STAGE/$receipt_file" ] && [ ! -L "$STAGE/$receipt_file" ] && [ -s "$STAGE/$receipt_file" ] ||
            die "the package receipt is incomplete: $receipt_file is missing or not a regular, nonempty file"
    done
    PACKAGE_SOURCE=$(cat "$STAGE/SOURCE")
    case "$PACKAGE_SOURCE" in
        *[!0-9a-f]*) die "the package SOURCE is not a full commit id" ;;
    esac
    [ "${#PACKAGE_SOURCE}" -eq 40 ] || die "the package SOURCE is not a full commit id"
    [ "$(cat "$STAGE/web/SOURCE")" = "$PACKAGE_SOURCE" ] || die "the package web and native sources differ"
    PACKAGE_ARCH=$(cat "$STAGE/ARCH")
    [ "$PACKAGE_ARCH" = "$(uname -m)" ] || die "the package architecture $PACKAGE_ARCH does not match this machine ($(uname -m))"
    [ -z "$(find "$STAGE" ! -type f ! -type d -print -quit)" ] ||
        die "the package receipt cannot cover symbolic links or special files"
    PACKAGE_SUMS=$(
        cd "$STAGE" || exit 1
        find . -type f ! -path './SHA256SUMS' -print0 | LC_ALL=C sort -z | xargs -0 sha256sum
    ) || die "the package files could not be checked"
    [ "$PACKAGE_SUMS" = "$(cat "$STAGE/SHA256SUMS")" ] ||
        die "the package checksums do not match its complete file contents"
}

USAGE="usage: install.sh [--user <name>] <path-to-release-tarball> | install.sh --rollback | install.sh --repair"
ROLLBACK=0
REPAIR=0
WANT_USER=
TARBALL=
while [ "$#" -gt 0 ]; do
    case "$1" in
        --rollback) ROLLBACK=1 ;;
        --repair) REPAIR=1 ;;
        --user)
            [ "$#" -ge 2 ] && [ -n "$2" ] || die "$USAGE"
            WANT_USER=$2
            shift
            ;;
        --user=*) WANT_USER=${1#--user=} ;;
        -*) die "$USAGE" ;;
        *)
            [ -z "$TARBALL" ] || die "$USAGE"
            TARBALL=$1
            ;;
    esac
    shift
done
if [ "$ROLLBACK" -eq 1 ] || [ "$REPAIR" -eq 1 ]; then
    [ "$ROLLBACK" -eq 0 ] || [ "$REPAIR" -eq 0 ] || die "$USAGE"
    [ -z "$TARBALL" ] && [ -z "$WANT_USER" ] || die "$USAGE"
else
    [ -n "$TARBALL" ] || die "$USAGE"
    [ -f "$TARBALL" ] || die "$TARBALL is not a file"
fi
[ "$(id -u)" -eq 0 ] || die "run this as root (with sudo from your own account)"

case "$(uname -m)" in
    x86_64 | aarch64) ;;
    *) die "unsupported machine type $(uname -m) (x86_64 and aarch64 only)" ;;
esac

command -v systemctl >/dev/null 2>&1 || die "systemd is required"

if [ "$ROLLBACK" -eq 1 ]; then
    CUR=$(link_of "$OPT/current")
    PREV=$(link_of "$OPT/previous")
    [ -n "$PREV" ] && [ -d "$PREV" ] || die "there is no previous release to go back to"
    [ -n "$CUR" ] && [ -d "$CUR" ] || die "there is no current release"
    guard_before
    if runs_as_person "$PREV"; then
        # a release that runs as the person: the drop-in comes back from the record
        PERSON=$(recorded_person)
        [ -n "$PERSON" ] || die "$RECORD names no one, so there is no one to run $(basename "$PREV") as; install its tarball with --user <name> instead"
        check_person
        MIGRATE=0
        if [ "$(cat "$DROPIN" 2>/dev/null || true)" != "$(dropin_text)" ] || data_not_owned_by "$PUID"; then
            MIGRATE=1
        fi
        [ "$MIGRATE" -eq 0 ] || systemctl stop cache || true
        # current takes the previous release first, so it always points at a real folder; then previous takes the old current
        point "$OPT/current" "$PREV"
        point "$OPT/previous" "$CUR"
        mkdir -p "$UNIT.d"
        write_atomic "$DROPIN" "$(dropin_text)"
        install_unit
        [ "$MIGRATE" -eq 0 ] || chown -R "$PERSON:$PGROUP" "$DATA"
        RUNS_AS=$PERSON
        OWNER_UID=$PUID
    else
        # a release from before Cache ran as the person: back to the cache user exactly as it was (the record stays, for the next
        # update or a rollback forward)
        systemctl stop cache || true
        point "$OPT/current" "$PREV"
        point "$OPT/previous" "$CUR"
        rm -f "$DROPIN"
        rmdir "$UNIT.d" 2>/dev/null || true
        install_unit
        ensure_cache_user
        chown -R cache:cache "$DATA"
        MIGRATE=1
        RUNS_AS=cache
        OWNER_UID=$(getent passwd cache | cut -d: -f3)
    fi
    systemctl daemon-reload
    if [ "$MIGRATE" -eq 1 ]; then
        systemctl start cache
    else
        systemctl restart cache
    fi
    wait_active
    if data_not_owned_by "$OWNER_UID"; then
        check_failed "some files in $DATA do not belong to $RUNS_AS"
    fi
    guard_after
    sync_desktop_entry
    if [ "$RUNS_AS" = cache ]; then
        echo "Rolled back: Cache $(basename "$PREV") is running, as the cache account (as that release did)."
    else
        echo "Rolled back: Cache $(basename "$PREV") is running as $RUNS_AS."
    fi
    echo "$(basename "$CUR") is now the previous release. (run install.sh --rollback again to go forward)"
    exit 0
fi

# Repair: the release in use runs as the person, but Cache runs as the fallback cache account (the drop-in is gone, for example
# after an update with an older install.sh). Put the person back from the record, with no tarball and no release switched: the
# same steps as an update from the cache user (stop, drop-in, hand the data over, start, then the ownership and identity checks).
if [ "$REPAIR" -eq 1 ]; then
    CUR=$(link_of "$OPT/current")
    [ -n "$CUR" ] && [ -d "$CUR" ] || die "Cache is not installed here (there is no current release in $OPT)."
    PERSON=$(recorded_person)
    [ -n "$PERSON" ] || die "there is no record of whose Cache this is ($RECORD). Install it again from the newest download instead: sudo sh install.sh <path-to-release-tarball>"
    runs_as_person "$CUR" || die "this release ($(basename "$CUR")) runs as the cache account, so there is nothing to repair. To have Cache run as you, install a newer release: sudo sh install.sh <path-to-release-tarball>"
    check_person
    MIGRATE=0
    if [ "$(cat "$DROPIN" 2>/dev/null || true)" != "$(dropin_text)" ] || data_not_owned_by "$PUID"; then
        MIGRATE=1
    fi
    guard_before
    [ "$MIGRATE" -eq 0 ] || systemctl stop cache || true
    mkdir -p "$ETC" "$UNIT.d"
    write_atomic "$RECORD" "$PERSON"
    write_atomic "$DROPIN" "$(dropin_text)"
    [ "$MIGRATE" -eq 0 ] || chown -R "$PERSON:$PGROUP" "$DATA"
    systemctl daemon-reload
    if [ "$MIGRATE" -eq 1 ]; then
        systemctl start cache
    else
        systemctl restart cache
    fi
    wait_active
    if data_not_owned_by "$PUID"; then
        check_failed "some files in $DATA do not belong to $PERSON"
    fi
    guard_after
    sync_desktop_entry
    sync_bluetooth_dropin
    echo "Cache $(basename "$CUR") is running again. Cache runs as $PERSON. It can open the folders you can open."
    echo "Reload Cache in the browser."
    exit 0
fi

# the unit file sits next to this script (or inside the tarball, see below)
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)

# who Cache runs as: --user, else the account that ran sudo (doas, pkexec), else the one an earlier install recorded
RECORDED=$(recorded_person)
if [ -n "$WANT_USER" ]; then
    PERSON=$WANT_USER
elif [ -n "${SUDO_USER:-}" ]; then
    PERSON=$SUDO_USER
elif [ -n "${DOAS_USER:-}" ]; then
    PERSON=$DOAS_USER
elif [ -n "${PKEXEC_UID:-}" ]; then
    PERSON=$(getent passwd "$PKEXEC_UID" | cut -d: -f1) || true
    [ -n "$PERSON" ] || die "there is no account with the id $PKEXEC_UID"
elif [ -n "$RECORDED" ]; then
    PERSON=$RECORDED
else
    die "Run this with sudo from your own account, or pass --user <name>."
fi
check_person
# one Cache per computer: another account does not take it over without saying so
if [ -n "$RECORDED" ] && [ "$RECORDED" != "$PERSON" ] && [ -z "$WANT_USER" ]; then
    die "This Cache belongs to $RECORDED. To hand it over to $PERSON, run this again with --user $PERSON."
fi

# unpack beside the final place, read the version, then move it in
mkdir -p "$OPT/releases"
STAGE=$(mktemp -d "$OPT/releases/.unpack.XXXXXX")
trap 'rm -rf "$STAGE"' EXIT
tar -xzf "$TARBALL" -C "$STAGE"
check_package_receipt
[ -f "$STAGE/VERSION" ] || die "the tarball has no VERSION file"
VERSION=$(tr -d ' \r\n' <"$STAGE/VERSION")
case "$VERSION" in
    "" | . | .. | *[!A-Za-z0-9._+-]*) die "the VERSION file holds something that is not a version" ;;
esac
[ -x "$STAGE/cache" ] || chmod 755 "$STAGE/cache" 2>/dev/null || die "the tarball has no cache program"
[ -f "$STAGE/helper/cache-core-helper" ] || die "the tarball has no helper/cache-core-helper"
[ -f "$STAGE/lib/libcache_search.so" ] || die "the tarball has no lib/libcache_search.so"
[ -f "$STAGE/lib/libcache_llama.so" ] || die "the tarball has no lib/libcache_llama.so"
# libzim (with Xapian and ICU) sits next to the core, which finds it through its run path $ORIGIN
[ -f "$STAGE/lib/libzim.so.9" ] || die "the tarball has no lib/libzim.so.9"
# the road router (Valhalla and its C shim); the server hands the core its full path
[ -f "$STAGE/lib/libvalhalla_shim.so" ] || die "the tarball has no lib/libvalhalla_shim.so"
# Both desktop files are optional for older releases, but a partially present launcher is a damaged package.
if [ -e "$STAGE/cache-open" ] || [ -L "$STAGE/cache-open" ] || [ -e "$STAGE/co.cache.Cache.desktop" ] || [ -L "$STAGE/co.cache.Cache.desktop" ]; then
    for desktop_file in cache-open co.cache.Cache.desktop; do
        [ -f "$STAGE/$desktop_file" ] && [ ! -L "$STAGE/$desktop_file" ] && [ -s "$STAGE/$desktop_file" ] ||
            die 'the package desktop launcher files are incomplete'
    done
    grep -qx 'X-Cache-Desktop-Entry=1' "$STAGE/co.cache.Cache.desktop" || die 'the package desktop entry is not a Cache entry'
    chmod 755 "$STAGE/cache-open"
    chmod 644 "$STAGE/co.cache.Cache.desktop"
fi
chown -R root:root "$STAGE"
# the service runs as the person (or, for an older release, the cache user): it must execute the program and the helper and read
# the library and the web files
chmod 755 "$STAGE/cache" "$STAGE/helper/cache-core-helper"
chmod 644 "$STAGE/lib/libcache_search.so" "$STAGE/lib/libcache_llama.so" "$STAGE/lib/libzim.so.9" "$STAGE/lib/libvalhalla_shim.so"
chmod -R u=rwX,go=rX "$STAGE/web" "$STAGE/helper" "$STAGE/lib"
chmod 755 "$STAGE"

REL=$OPT/releases/$VERSION
OLD_CUR=$(link_of "$OPT/current")
OLD_PREV=$(link_of "$OPT/previous")

# The same build installed twice: keep a hard-linked copy of the old folder, aim any link at the copy, replace the folder,
# then remove the copy at the end. Whatever the links point at exists at every step.
ASIDE=$OPT/releases/.replaced.$$
if [ -e "$REL" ]; then
    cp -al "$REL" "$ASIDE"
    [ "$OLD_CUR" != "$REL" ] || point "$OPT/current" "$ASIDE"
    [ "$OLD_PREV" != "$REL" ] || point "$OPT/previous" "$ASIDE"
    rm -rf "$REL"
fi
mv "$STAGE" "$REL"

# point current at it, and keep the release that was running as previous
point "$OPT/current" "$REL"
if [ "$OLD_CUR" = "$REL" ]; then
    # a reinstall of the running build: previous stays what it was (and is not the same build)
    if [ "$OLD_PREV" = "$REL" ]; then
        rm -f "$OPT/previous"
    fi
elif [ -n "$OLD_CUR" ] && [ -d "$OLD_CUR" ]; then
    point "$OPT/previous" "$OLD_CUR"
elif [ "$OLD_PREV" = "$REL" ]; then
    rm -f "$OPT/previous"
fi
rm -rf "$ASIDE"

# remove every release that is neither current nor previous (and leftovers of an interrupted run)
KEEP_CUR=$(link_of "$OPT/current")
KEEP_PREV=$(link_of "$OPT/previous")
for d in "$OPT"/releases/* "$OPT"/releases/.[!.]*; do
    [ -e "$d" ] || continue
    [ "$d" != "$KEEP_CUR" ] && [ "$d" != "$KEEP_PREV" ] || continue
    rm -rf "$d"
done

# Run as the person. When the drop-in changes (an update from a release that ran as the cache user, a hand-over) or any file in
# the data folder belongs to someone else (an interrupted run), the service is stopped first and started again after the whole
# folder is the person's: started as the person on files the cache user still owns, Cache could not read its own device key.
MIGRATE=0
if [ "$(cat "$DROPIN" 2>/dev/null || true)" != "$(dropin_text)" ] || data_not_owned_by "$PUID"; then
    MIGRATE=1
fi
guard_before
if [ "$MIGRATE" -eq 1 ] && [ -f "$UNIT" ]; then
    systemctl stop cache || true
fi
mkdir -p "$ETC" "$UNIT.d"
write_atomic "$RECORD" "$PERSON"
write_atomic "$DROPIN" "$(dropin_text)"
install_unit

# the data folder (the same place as before, now the person's), and the password on a first install
if [ -d "$DATA" ]; then
    # systemd re-owns it too, but only when the top folder's owner differs; this also covers a run cut short half way
    [ "$MIGRATE" -eq 0 ] || chown -R "$PERSON:$PGROUP" "$DATA"
else
    install -d -o "$PERSON" -g "$PGROUP" -m 0750 "$DATA"
fi
if [ ! -f "$DATA/auth.json" ]; then
    [ -t 0 ] || die "no password is set yet and there is no terminal to ask on; run this from a terminal"
    restore() { stty echo 2>/dev/null || true; }
    trap 'restore; rm -rf "$STAGE"' EXIT
    while :; do
        printf 'Choose a password: ' >&2
        stty -echo
        read -r PW1
        restore
        echo >&2
        printf 'Password again: ' >&2
        stty -echo
        read -r PW2
        restore
        echo >&2
        if [ -z "$PW1" ]; then
            echo "The password cannot be empty." >&2
        elif [ "$PW1" != "$PW2" ]; then
            echo "The two passwords differ." >&2
        else
            break
        fi
    done
    if command -v runuser >/dev/null 2>&1; then
        printf '%s\n' "$PW1" | runuser -u "$PERSON" -- "$OPT/current/cache" set-password --data "$DATA"
    else
        printf '%s\n' "$PW1" | su -s /bin/sh "$PERSON" -c "$OPT/current/cache set-password --data $DATA"
    fi
    PW1= PW2=
fi

systemctl daemon-reload
systemctl enable cache
if [ "$MIGRATE" -eq 1 ]; then
    systemctl start cache
else
    systemctl restart cache
fi
wait_active
if data_not_owned_by "$PUID"; then
    check_failed "some files in $DATA do not belong to $PERSON"
fi
guard_after
sync_desktop_entry
sync_bluetooth_dropin

HOST=$(hostname -f 2>/dev/null || hostname)
echo "Cache $VERSION is running. Open https://$HOST:$PORT/"
echo "Cache runs as $PERSON. It can open the folders you can open."
if [ -L "$OPT/previous" ]; then
    echo "The previous release is $(basename "$(link_of "$OPT/previous")"); to go back, run: install.sh --rollback"
fi
echo "Your library and settings are in $DATA (books you build: $DATA/app/docs/libraries, ZIM files: $DATA/app/docs/zims)."
echo "The program is in $OPT. Clearing caches never touches your library."
echo "(the certificate is self-signed, so the browser asks you to accept it once)"
echo "Sign-in is the password you chose. Security keys and key files are set up after you sign in, at https://$HOST:$PORT/settings/keys"
echo "(security keys also need a host name and a trusted certificate: see the README, --public-origin)"
echo "If you ever lose a key, reset the password by running this as yourself: $OPT/current/cache set-password --data $DATA"
