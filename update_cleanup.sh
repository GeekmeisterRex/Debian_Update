#!/usr/bin/env bash
#
# update_cleanup.sh - Remove unused and expired packages from a Debian-based
# system without updating anything: apt packages that are no longer needed,
# obsolete downloaded .deb files, disabled (superseded) Snap revisions and
# unused Flatpak runtimes. Then list installed packages that are no longer
# in any repository (without removing them).
#
# Works on Debian, Ubuntu, Raspberry Pi OS, Linux Mint, Pop!_OS, etc.
#
# Usage:
#   sudo ./update_cleanup.sh                  # show what will be removed, ask, remove it
#   sudo ./update_cleanup.sh --yes            # don't ask (for cron)
#   sudo ./update_cleanup.sh --purge-configs  # also purge leftover config files
#   ./update_cleanup.sh --dry-run             # only show what would be removed (and the list)
#   ./update_cleanup.sh --help                # print this text
#
# Short forms: -y (--yes), -n (--dry-run), -h (--help); --purge-configs has
# none. Options can be combined in any order. The script takes no other
# arguments.
#
# What it removes, in order:
#   1. apt packages that were installed as dependencies and are no longer
#      needed by anything: the ones "apt-get autoremove" would remove. This
#      includes old kernels; apt never removes the running one. Config files
#      and data are kept.
#      Each of them is double-checked first: a package is only removed if no
#      other installed package (that stays installed) still refers to it, by
#      name or through a virtual package it provides, in any Depends,
#      Pre-Depends, Recommends or Suggests field, including as one of several
#      alternatives ("a | b"). Packages that are still referred to are kept and
#      listed with the package that refers to them. Exactly the checked
#      packages are then removed; if apt would remove anything else, the
#      script stops before removing anything.
#      Packages the running kernel needs (see below) are never removed,
#      whatever apt suggests; they are listed as kept.
#   2. Downloaded .deb files in apt's cache that can no longer be downloaded
#      ("apt-get autoclean"), i.e. expired versions.
#   3. With --purge-configs: config files left behind by packages removed
#      earlier (dpkg status "rc"). A package's purge script can also delete
#      its data (e.g. under /var/lib), so this is opt-in.
#   4. Disabled Snap revisions: Snap keeps the previous revision of each snap
#      after a refresh; this removes them. Note that "snap revert" (and the
#      Snap part of "debian_update_system.sh --revert") then has nothing to go
#      back to.
#   5. Flatpak runtimes and extensions that no installed app uses any more
#      ("flatpak uninstall --unused", system-wide installs only).
#
# The running kernel is protected: nothing it needs is removed or purged. The
# packages it needs are: every package named after its release ("uname -r"),
# such as linux-image-<release>, linux-modules-<release>,
# linux-modules-extra-<release> and linux-headers-<release>; every package
# that owns its modules (/lib/modules/<release>), its files in /boot, the
# Raspberry Pi kernel images in /boot/firmware, or firmware (/lib/firmware);
# and every DKMS package (removing one deletes its module from the running
# kernel too). Before every apt removal, apt's plan is simulated, and the
# script stops with nothing removed if it would touch one of them.
#
# At the end (also after a dry run), the script lists installed packages that
# no configured repository offers any more, in any version: for example ones
# dropped from the distribution after a release upgrade, or installed from a
# downloaded .deb. They are only listed, never removed. The check uses apt's
# package lists as of the last "apt-get update", which this script doesn't
# run; the date of the newest list is shown with the result.
#
# Nothing is installed or upgraded, and none of this is recorded for
# debian_update_system.sh --revert: removals made here can't be undone by it.
# Steps for Snap and Flatpak are skipped when they aren't installed, and a
# failure in them is reported as a warning without stopping the cleanup.
#
# Before removing anything the script lists what it will remove and asks
# (--yes answers yes; without it, a prompt that gets no answer, e.g. under
# cron, counts as "no"). --dry-run only lists, and doesn't need sudo.
# It shares debian_update_system.sh's lock: it refuses to run while that
# script is updating, reverting or deleting backups (or another copy of this
# one is removing), and holds the lock itself while it removes. apt waits up
# to 5 minutes for another apt (e.g. unattended-upgrades) to finish.
# Hang-ups (e.g. a dropped SSH connection) are ignored once removal starts.
#
# See also debian_update_system.sh, which updates the system and can revert
# its runs.
#
# --help prints this whole comment block.
#
set -euo pipefail

# --- Options -----------------------------------------------------------------

ORIG_ARGS=("$@")
ASSUME_YES=false
DRY_RUN=false
PURGE_CONFIGS=false
while (( $# > 0 )); do
    case "$1" in
        -y|--yes) ASSUME_YES=true ;;
        -n|--dry-run) DRY_RUN=true ;;
        --purge-configs) PURGE_CONFIGS=true ;;
        -h|--help)
            awk 'NR > 1 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "$0"
            exit 0
            ;;
        *)
            echo "Unknown option: $1 (see --help)" >&2
            exit 1
            ;;
    esac
    shift
done

# --- Helpers -----------------------------------------------------------------

step() {
    printf '\n\033[1;34m==> %s\033[0m\n' "$*"
}

warn() {
    printf '\033[1;33mwarning:\033[0m %s\n' "$*" >&2
}

die() {
    printf '\033[1;31merror:\033[0m %s\n' "$*" >&2
    exit 1
}

# Ask a yes/no question; --yes answers yes. Anything but y/yes, including no
# answer at all, counts as no.
confirm() {
    local ans
    if $ASSUME_YES; then
        return 0
    fi
    read -r -p "$1 [y/N] " ans || ans=
    [[ $ans == [yY]* ]]
}

# --- Pre-flight checks -------------------------------------------------------

if ! $DRY_RUN && [[ $EUID -ne 0 ]]; then
    echo "This must be run as root. Try: sudo $0 ${ORIG_ARGS[*]}" >&2
    exit 1
fi

if ! command -v apt-get >/dev/null 2>&1; then
    echo "apt-get not found: this does not look like a Debian-based system." >&2
    exit 1
fi

# Share debian_update_system.sh's lock, so the two never change packages at
# the same time (removals made here would otherwise land in the middle of an
# update's record). The lock file holds the PID of the process that owns it;
# a PID that no longer belongs to either script is a stale lock left by a
# killed run and is taken over. A dry run changes nothing, so it only checks.
LOCK_FILE=${DEBIAN_UPDATE_STATE_DIR:-${UPDATE_SYSTEM_STATE_DIR:-/var/lib/debian-update-system}}/lock

lock_held() {
    local pid args
    pid=$(cat "$LOCK_FILE" 2>/dev/null) || return 1
    [[ $pid =~ ^[0-9]+$ && $pid != "$$" ]] || return 1
    args=$(ps -o args= -p "$pid" 2>/dev/null) || return 1
    [[ $args == *debian_update_system.sh* || $args == *update_cleanup.sh* || $args == *"$(basename -- "$0")"* ]]
}

if lock_held; then
    die "debian_update_system.sh or another update_cleanup.sh is running (PID $(cat "$LOCK_FILE")). Wait for it to finish."
fi

# apt and dpkg must never stop to ask questions; wait for another apt instead
# of failing; keep existing config files if a removal triggers a conffile
# question.
export DEBIAN_FRONTEND=noninteractive
APT_LOCK=(-o DPkg::Lock::Timeout=300)
APT_OPTS=(
    -y
    "${APT_LOCK[@]}"
    -o Dpkg::Options::=--force-confdef
    -o Dpkg::Options::=--force-confold
)

HAVE_SNAP=false
HAVE_FLATPAK=false
command -v snap >/dev/null 2>&1 && HAVE_SNAP=true
command -v flatpak >/dev/null 2>&1 && HAVE_FLATPAK=true

# --- Running kernel ----------------------------------------------------------

# Names (without ":arch") of the packages the running kernel needs, sorted,
# one per line. Nothing this script does may remove any of them:
#   - packages named after the running kernel's release ("uname -r"), such as
#     linux-image-<release>, linux-modules-<release>,
#     linux-modules-extra-<release> and linux-headers-<release>;
#   - packages that own the running kernel's modules (/lib/modules/<release>),
#     its files in /boot, the Raspberry Pi kernel images in /boot/firmware, or
#     firmware (/lib/firmware), which the kernel loads while it runs;
#   - DKMS packages (they own /usr/src/*/dkms.conf): removing one deletes the
#     module it built from every kernel, the running one included.
kernel_protected_packages() {
    local k p paths=()
    k=$(uname -r)
    {
        dpkg-query -W -f='${db:Status-Abbrev}\t${Package}\n' |
            awk -F'\t' -v suffix="-$k" 'substr($1, 2, 1) != "n" && length($2) > length(suffix) &&
                substr($2, length($2) - length(suffix) + 1) == suffix { print $2 }'
        for p in /lib/modules/"$k" /usr/lib/modules/"$k" /boot/*-"$k" /boot/firmware \
            /lib/firmware /usr/lib/firmware /usr/src/*/dkms.conf; do
            if [[ -e $p ]]; then
                paths+=("$p")
            fi
        done
        if (( ${#paths[@]} > 0 )); then
            # "pkg1, pkg2:arch: /path"; "diversion by ..." lines are skipped.
            # LC_ALL=C: the "diversion by" lines are translated otherwise.
            { LC_ALL=C dpkg -S -- "${paths[@]}" 2>/dev/null || true; } |
                awk '!/^diversion / {
                    sub(/: \/.*/, ""); n = split($0, a, ", ")
                    for (i = 1; i <= n; i++) { sub(/:.*/, "", a[i]); print a[i] }
                }'
        fi
    } | LC_ALL=C sort -u
}

# Of the package names on stdin ("name" or "name:arch"), print the ones the
# running kernel needs (see kernel_protected_packages; KERNEL_PKGS must be set).
only_kernel_packages() {
    awk '{ sub(/:.*/, ""); print }' | LC_ALL=C sort -u |
        LC_ALL=C comm -12 - <(printf '%s\n' "${KERNEL_PKGS[@]}")
}

# Stop if "apt-get <args>" would remove or purge a package the running kernel
# needs. Checked with a simulation before the real command runs.
guard_kernel() {
    local hits
    hits=$( { apt-get -s "${APT_OPTS[@]}" "$@" 2>/dev/null || true; } |
        awk '/^(Remv|Purg) / { print $2 }' | only_kernel_packages | paste -sd ' ')
    if [[ -n $hits ]]; then
        die "apt-get $* would remove packages the running kernel ($(uname -r)) needs: $hits. Nothing was changed at this step."
    fi
}

# --- No longer in any repository ---------------------------------------------

# "name version" for each installed package that no configured repository
# offers in any version ("apt-cache policy" shows only /var/lib/dpkg/status as
# its origin). Names are written the way apt writes them: "name" for native
# and "all" packages, "name:arch" for foreign ones.
removed_from_repos() {
    local native
    native=$(dpkg --print-architecture)
    dpkg-query -W -f='${db:Status-Status}\t${Package}\t${Architecture}\n' |
        awk -F'\t' -v native="$native" '$1 == "installed" {
            print (($3 == native || $3 == "all") ? $2 : $2 ":" $3) }' |
        { LC_ALL=C xargs -r apt-cache policy 2>/dev/null || true; } |
        awk '
            # "name:" starts each package; "  Installed: <version>" follows
            # (LC_ALL=C above keeps these words untranslated). In the
            # version table, version lines are indented by 5 characters
            # (" *** 1.2-3 500" or "     1.2-3 500") and origin lines by 6
            # or more, followed by a priority that is right-aligned and can
            # be negative or have 4 digits ("        500 http://...",
            # "       1001 http://...", "         -1 http://...").
            function flush() { if (name != "" && !repo) print name, inst }
            /^[^ ]/ { flush(); name = $0; sub(/:$/, "", name); repo = 0; inst = ""; next }
            /^  Installed: / { inst = $2; next }
            /^      +-?[0-9]+ / && !/ \/var\/lib\/dpkg\/status$/ { repo = 1 }
            END { flush() }'
}

# List removed_from_repos, never removing anything. Without any package lists
# (e.g. after "apt-get clean" in a container image, or before the first
# "apt-get update") every package would look removed, so say so instead.
report_removed_from_repos() {
    local lists newest found=()
    step "Installed packages no longer available from any repository"
    shopt -s nullglob
    lists=(/var/lib/apt/lists/*_Packages*)
    shopt -u nullglob
    if (( ${#lists[@]} == 0 )); then
        echo "Can't check: apt has no package lists. Run 'sudo apt-get update' first."
        return 0
    fi
    newest=$(stat -c '%Y' -- "${lists[@]}" | sort -n | tail -n 1)
    mapfile -t found < <(removed_from_repos)
    if (( ${#found[@]} == 0 )); then
        echo "None: every installed package is still offered by a configured repository."
    else
        echo "${#found[@]} package(s); these were not removed:"
        printf '  %s\n' "${found[@]}"
        echo "Remove any you no longer need with: sudo apt-get remove <package>"
    fi
    echo "(Checked against apt's package lists, newest dated $(date -d "@$newest" '+%Y-%m-%d %H:%M'). Run 'sudo apt-get update' first for an up-to-date check.)"
}

# --- What would be removed ---------------------------------------------------

# Packages "apt-get autoremove" would remove, one name per line.
autoremove_list() {
    { apt-get -s "${APT_OPTS[@]}" autoremove 2>/dev/null || true; } |
        awk '/^Remv / { print $2 }'
}

# Check that the candidate packages given as arguments (as apt names them:
# "name" for native and "all" packages, "name:arch" for foreign ones) are no
# longer referred to by any installed package that is staying. Prints one
# line per candidate:
#   remove<TAB>name
#   keep<TAB>name<TAB>package that still refers to it
# A reference is any Depends, Pre-Depends, Recommends or Suggests entry naming
# the package, or a virtual package it provides; each alternative of "a | b"
# counts. Relations name packages without an architecture, so a reference to
# "libfoo" keeps every candidate called libfoo, whatever its architecture,
# which errs on the side of keeping. Keeping one candidate can make it refer
# to another, so the check is repeated until nothing changes.
check_references() {
    dpkg-query -W -f='${db:Status-Status}\t${Package}\t${Architecture}\t${Depends}, ${Pre-Depends}, ${Recommends}, ${Suggests}\t${Provides}\n' |
        awk -F'\t' -v list="$(printf '%s\n' "$@")" -v native="$(dpkg --print-architecture)" '
        # A relation entry such as " libfoo:any (>= 1.2) " -> "libfoo".
        function clean(s) {
            gsub(/\([^)]*\)|\[[^]]*\]|<[^>]*>/, "", s)
            gsub(/^[ \t]+|[ \t]+$/, "", s)
            sub(/:.*/, "", s)
            return s
        }
        # Every package name in a relation field, space-separated.
        function names(s,   a, n, i, b, m, j, t, out) {
            out = ""
            n = split(s, a, ",")
            for (i = 1; i <= n; i++) {
                m = split(a[i], b, "|")
                for (j = 1; j <= m; j++) {
                    t = clean(b[j])
                    if (t != "") out = out " " t
                }
            }
            return out
        }
        # Keep every candidate in the space-separated list l, citing who.
        function keep(l, who,   a, n, i) {
            n = split(l, a, " ")
            for (i = 1; i <= n; i++) {
                if (going[a[i]]) { going[a[i]] = 0; why[a[i]] = who; changed = 1 }
            }
        }
        BEGIN {
            n = split(list, c, "\n")
            for (i = 1; i <= n; i++) {
                if (c[i] == "") continue
                base = c[i]; sub(/:.*/, "", base)
                going[c[i]] = 1
                bybase[base] = bybase[base] " " c[i]
            }
        }
        # Every package dpkg knows that is (at least partly) installed, named
        # the way apt names it.
        $1 != "not-installed" && $1 != "config-files" {
            full = ($3 == native || $3 == "all") ? $2 : $2 ":" $3
            pkg[++np] = full
            refs[np] = names($4)
            m = split($5, pv, ",")
            for (j = 1; j <= m; j++) {
                t = clean(pv[j])
                if (t != "" && (full in going)) providers[t] = providers[t] " " full
            }
        }
        END {
            do {
                changed = 0
                for (i = 1; i <= np; i++) {
                    x = pkg[i]
                    # ("in" first: looking up a missing key would add it.)
                    if ((x in going) && going[x]) continue
                    k = split(refs[i], r, " ")
                    for (j = 1; j <= k; j++) {
                        if (r[j] in bybase) keep(bybase[r[j]], x)
                        if (r[j] in providers) keep(providers[r[j]], x " (through " r[j] ")")
                    }
                }
            } while (changed)
            for (c1 in going) {
                if (going[c1]) print "remove\t" c1
                else print "keep\t" c1 "\t" why[c1]
            }
        }' | LC_ALL=C sort -t $'\t' -k2,2
}

# Packages removed earlier whose config files are still there ("rc").
rc_list() {
    dpkg-query -W -f='${db:Status-Abbrev}\t${binary:Package}\n' |
        awk -F'\t' '$1 ~ /^rc/ { print $2 }'
}

# "name revision" for each disabled Snap revision. snapd may be installed but
# not running (e.g. in a container); then there is nothing to list.
snap_disabled_list() {
    if $HAVE_SNAP; then
        # The Notes column (the last one) reads e.g. "disabled" or "base,disabled".
        { snap list --all 2>/dev/null || true; } |
            awk 'NR > 1 && $NF ~ /(^|,)disabled(,|$)/ { print $1, $3 }'
    fi
}

mapfile -t KERNEL_PKGS < <(kernel_protected_packages)
mapfile -t ALL_CANDIDATES < <(autoremove_list)
# Whatever the running kernel needs is never a candidate, whatever apt says.
CANDIDATES=()
KERNEL_KEPT=()
for name in "${ALL_CANDIDATES[@]}"; do
    if [[ -n $(printf '%s\n' "$name" | only_kernel_packages) ]]; then
        KERNEL_KEPT+=("$name")
    else
        CANDIDATES+=("$name")
    fi
done
AUTOREMOVE=()
KEPT=()
if (( ${#CANDIDATES[@]} > 0 )); then
    while IFS=$'\t' read -r verdict name why; do
        if [[ $verdict == remove ]]; then
            AUTOREMOVE+=("$name")
        else
            KEPT+=("$name (still referred to by $why)")
        fi
    done < <(check_references "${CANDIDATES[@]}")
fi
RC=()
if $PURGE_CONFIGS; then
    # Leftovers of the running kernel's packages stay: purging them could
    # delete files under its /lib/modules/<release> or /boot.
    mapfile -t RC < <(rc_list | grep -vxF -f <(printf '%s\n' "${KERNEL_PKGS[@]}" "") || true)
fi
mapfile -t SNAPS < <(snap_disabled_list)

step "Cleanup plan"
if (( ${#AUTOREMOVE[@]} > 0 )); then
    echo "apt packages no longer needed (${#AUTOREMOVE[@]}):"
    printf '  %s\n' "${AUTOREMOVE[@]}"
else
    echo "apt packages no longer needed: none"
fi
if (( ${#KERNEL_KEPT[@]} > 0 )); then
    echo "Kept because the running kernel ($(uname -r)) needs them (${#KERNEL_KEPT[@]}):"
    printf '  %s\n' "${KERNEL_KEPT[@]}"
fi
if (( ${#KEPT[@]} > 0 )); then
    echo "Kept because another installed package still refers to them (${#KEPT[@]}):"
    printf '  %s\n' "${KEPT[@]}"
fi
echo "Obsolete .deb files in apt's cache: removed if there are any"
if $PURGE_CONFIGS; then
    if (( ${#RC[@]} > 0 )); then
        echo "Leftover config files of removed packages (${#RC[@]}):"
        printf '  %s\n' "${RC[@]}"
    else
        echo "Leftover config files of removed packages: none"
    fi
fi
if $HAVE_SNAP; then
    if (( ${#SNAPS[@]} > 0 )); then
        echo "Disabled Snap revisions (${#SNAPS[@]}):"
        printf '  %s\n' "${SNAPS[@]/ / revision }"
    else
        echo "Disabled Snap revisions: none"
    fi
fi
if $HAVE_FLATPAK; then
    echo "Unused Flatpak runtimes: Flatpak lists them as it removes them"
fi

if $DRY_RUN; then
    report_removed_from_repos
    echo
    echo "Dry run: nothing was removed."
    exit 0
fi

confirm "Remove these?" || die "Cancelled; nothing was removed."

# Take the shared lock (see lock_held). noclobber makes creating the file
# atomic, so of two scripts starting at the same moment only one gets it.
mkdir -p -- "$(dirname -- "$LOCK_FILE")"
if lock_held; then
    die "debian_update_system.sh or another update_cleanup.sh started meanwhile (PID $(cat "$LOCK_FILE")). Nothing was removed."
fi
rm -f -- "$LOCK_FILE"
( set -C; echo $$ > "$LOCK_FILE" ) 2>/dev/null ||
    die "debian_update_system.sh or another update_cleanup.sh started meanwhile. Nothing was removed."
trap 'if [[ $(cat "$LOCK_FILE" 2>/dev/null) == "$$" ]]; then rm -f -- "$LOCK_FILE"; fi' EXIT

# Free space on / before and after, in KiB, for the summary.
free_kib() {
    df -Pk / | awk 'NR == 2 { print $4 }'
}
FREE_BEFORE=$(free_kib)

# A hang-up (e.g. a dropped SSH connection) must not stop apt or dpkg halfway.
trap '' HUP

# --- Cleanup -----------------------------------------------------------------

if (( ${#AUTOREMOVE[@]} > 0 )); then
    # Remove exactly the checked packages. If apt would remove anything else
    # with them (it shouldn't: nothing refers to them), stop and leave the
    # system as it is.
    step "Removing apt packages that are no longer needed"
    mapfile -t EXTRA < <(
        { apt-get -s "${APT_OPTS[@]}" remove "${AUTOREMOVE[@]}" 2>/dev/null || echo "Remv (simulation failed)"; } |
            awk '/^Remv / { print $2 }' | LC_ALL=C sort |
            LC_ALL=C comm -23 - <(printf '%s\n' "${AUTOREMOVE[@]}" | LC_ALL=C sort))
    if (( ${#EXTRA[@]} > 0 )); then
        echo "apt would also remove:" >&2
        printf '  %s\n' "${EXTRA[@]}" >&2
        die "Stopped: removing these packages would take others with them. Nothing was removed."
    fi
    guard_kernel remove "${AUTOREMOVE[@]}"
    apt-get "${APT_OPTS[@]}" remove "${AUTOREMOVE[@]}"
fi

step "Removing obsolete .deb files from apt's cache"
apt-get "${APT_LOCK[@]}" autoclean

if $PURGE_CONFIGS && (( ${#RC[@]} > 0 )); then
    step "Purging leftover config files of removed packages"
    guard_kernel purge "${RC[@]}"
    apt-get "${APT_OPTS[@]}" purge "${RC[@]}"
fi

if (( ${#SNAPS[@]} > 0 )); then
    step "Removing disabled Snap revisions"
    for entry in "${SNAPS[@]}"; do
        read -r name rev <<<"$entry"
        snap remove "$name" --revision="$rev" || warn "could not remove revision $rev of snap $name"
    done
fi

if $HAVE_FLATPAK; then
    step "Removing unused Flatpak runtimes"
    flatpak uninstall --system -y --unused --noninteractive || warn "removing unused Flatpak runtimes failed"
fi

FREE_AFTER=$(free_kib)
freed=$(( (FREE_AFTER - FREE_BEFORE) / 1024 ))

# Listed last, after the removals, so it only shows packages that are still
# installed. Informational only: nothing here is removed.
report_removed_from_repos

step "Done"
echo "Freed about $(( freed > 0 ? freed : 0 )) MB on /."
