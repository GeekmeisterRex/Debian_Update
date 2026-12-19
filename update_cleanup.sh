#!/usr/bin/env bash
#
# update_cleanup.sh - Remove unused and expired packages from a Debian-based
# system without updating anything: apt packages that are no longer needed,
# obsolete downloaded .deb files, disabled (superseded) Snap revisions and
# unused Flatpak runtimes.
#
# Works on Debian, Ubuntu, Raspberry Pi OS, Linux Mint, Pop!_OS, etc.
#
# Usage:
#   sudo ./update_cleanup.sh                  # show what will be removed, ask, remove it
#   sudo ./update_cleanup.sh --yes            # don't ask (for cron)
#   sudo ./update_cleanup.sh --purge-configs  # also purge leftover config files
#   ./update_cleanup.sh --dry-run             # only show what would be removed
#   ./update_cleanup.sh --help                # print this text
#
# Short forms: -y (--yes), -n (--dry-run), -h (--help). Options can be
# combined in any order.
#
# What it removes, in order:
#   1. apt packages that were installed as dependencies and are no longer
#      needed by anything ("apt-get autoremove"). This includes old kernels;
#      apt never removes the running one. Config files and data are kept.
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
# Nothing is installed or upgraded, and none of this is recorded for
# debian_update_system.sh --revert: removals made here can't be undone by it.
# Steps for Snap and Flatpak are skipped when they aren't installed, and a
# failure in them is reported as a warning without stopping the cleanup.
#
# Before removing anything the script lists what it will remove and asks
# (--yes answers yes; without it, a prompt that gets no answer, e.g. under
# cron, counts as "no"). --dry-run only lists, and doesn't need sudo.
# It refuses to run while debian_update_system.sh is updating, reverting or
# deleting backups, and apt waits up to 5 minutes for another apt (e.g.
# unattended-upgrades) to finish.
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

# Don't remove packages while debian_update_system.sh is changing them. Its
# lock file holds the PID of the run that owns it; check that the PID still
# belongs to that script, in case the file is stale.
UPDATE_LOCK=${DEBIAN_UPDATE_STATE_DIR:-${UPDATE_SYSTEM_STATE_DIR:-/var/lib/debian-update-system}}/lock
if pid=$(cat "$UPDATE_LOCK" 2>/dev/null) && [[ $pid =~ ^[0-9]+$ ]] &&
    [[ $(ps -o args= -p "$pid" 2>/dev/null) == *debian_update_system.sh* ]]; then
    die "debian_update_system.sh is running (PID $pid). Wait for it to finish."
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

# --- What would be removed ---------------------------------------------------

# Packages "apt-get autoremove" would remove, one name per line.
autoremove_list() {
    { apt-get -s "${APT_OPTS[@]}" autoremove 2>/dev/null || true; } |
        awk '/^Remv / { print $2 }'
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
        { snap list --all 2>/dev/null || true; } | awk 'NR > 1 && /disabled/ { print $1, $3 }'
    fi
}

mapfile -t AUTOREMOVE < <(autoremove_list)
RC=()
if $PURGE_CONFIGS; then
    mapfile -t RC < <(rc_list)
fi
mapfile -t SNAPS < <(snap_disabled_list)

step "Cleanup plan"
if (( ${#AUTOREMOVE[@]} > 0 )); then
    echo "apt packages no longer needed (${#AUTOREMOVE[@]}):"
    printf '  %s\n' "${AUTOREMOVE[@]}"
else
    echo "apt packages no longer needed: none"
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
    echo
    echo "Dry run: nothing was removed."
    exit 0
fi

confirm "Remove these?" || die "Cancelled; nothing was removed."

# Free space on / before and after, in KiB, for the summary.
free_kib() {
    df -Pk / | awk 'NR == 2 { print $4 }'
}
FREE_BEFORE=$(free_kib)

# A hang-up (e.g. a dropped SSH connection) must not stop apt or dpkg halfway.
trap '' HUP

# --- Cleanup -----------------------------------------------------------------

step "Removing apt packages that are no longer needed"
apt-get "${APT_OPTS[@]}" autoremove

step "Removing obsolete .deb files from apt's cache"
apt-get "${APT_LOCK[@]}" autoclean

if $PURGE_CONFIGS && (( ${#RC[@]} > 0 )); then
    step "Purging leftover config files of removed packages"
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

step "Done"
FREE_AFTER=$(free_kib)
freed=$(( (FREE_AFTER - FREE_BEFORE) / 1024 ))
echo "Freed about $(( freed > 0 ? freed : 0 )) MB on /."
