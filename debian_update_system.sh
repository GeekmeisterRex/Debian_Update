#!/usr/bin/env bash
#
# debian_update_system.sh - Fully update a Debian-based system, remove unused
# packages, and record each run so its package changes can be reverted
# afterwards.
#
# Works on Debian, Ubuntu, Raspberry Pi OS, Linux Mint, Pop!_OS, etc.
#
# Usage:
#   sudo ./debian_update_system.sh                     # update, upgrade, clean up
#   sudo ./debian_update_system.sh --reboot            # also reboot automatically if required
#   sudo ./debian_update_system.sh --yes               # answer yes to every prompt (for cron)
#   sudo ./debian_update_system.sh --purge-configs     # also purge leftover config files
#   sudo ./debian_update_system.sh --no-backup         # update without backups (can't be reverted)
#   ./debian_update_system.sh --list                   # list recorded runs
#   ./debian_update_system.sh --show [ID]              # show what a run changed (default: latest run)
#   sudo ./debian_update_system.sh --revert [ID]       # undo a run (default: latest not yet reverted)
#   sudo ./debian_update_system.sh --expunge-backups   # delete the backups of all runs
#   ./debian_update_system.sh --help                   # print this text
#
# Short forms: -r (--reboot), -y (--yes), -l (--list), -h (--help); the other
# options have none. Options can be combined in any order, and the run ID can
# come before or after them (e.g. "--revert --yes 20261028-203803"). Run IDs
# are shown by --list; anything not in that form is rejected.
# --purge-configs and --no-backup only apply to an update, and --reboot to an
# update or a revert.
#
# --yes answers yes to every confirmation prompt: the package-repair prompt and
# the backup-problem prompt of an update, the "Proceed?" prompt of --revert,
# and the "Delete them?" prompt of --expunge-backups. Use it for unattended
# runs (e.g. cron); without it, a prompt that gets no answer counts as "no".
# --list and --show only read the run records, so they don't need sudo.
# --list shows each run's status, how many packages it changed, installed and
# removed, and whether its backups are kept, deleted (pruned or expunged) or
# none (made with --no-backup). --show lists one run's package changes.
#
# --no-backup skips all backups during an update: no packages are saved, no
# config files are archived, there is no free-space check, and dpkg-repack is
# not installed. The update is faster and uses no extra disk space, but the
# packages it upgrades or removes can't be put back with --revert. The run is
# still recorded, so --list and --show work for it (--list shows its backups
# as "none"). Because runs must be reverted newest first, older runs can't be
# reverted either once a --no-backup run has changed packages.
#
# --expunge-backups deletes the saved packages (debs/) and config archives of
# every recorded run, to free disk space, after showing how much it will free
# and asking (--yes skips the question). The run records stay, so --list and
# --show still work, but none of those runs can be reverted afterwards. It
# can't run while an update, a revert or update_cleanup.sh is running.
#
# What an update does, in order:
#   1. Install dpkg-repack if it is missing (it is used for the backups; not
#      with --no-backup).
#   2. If an earlier install was interrupted and left packages broken, show
#      what repairing them would change and ask before doing it. Declining
#      stops the script with nothing changed.
#   3. Record the installed packages, then repair (if agreed), refresh the
#      package lists, upgrade everything (full-upgrade), remove packages that
#      are no longer needed, and clear apt's download cache. Removed packages
#      keep their config files and data. With --purge-configs, config files
#      left behind by removed packages are also purged (after being archived).
#      Purging runs each package's purge script, which can also delete data
#      (e.g. under /var/lib) that a revert can't bring back.
#   4. Update Flatpak and Snap packages, if those are installed. A failure
#      here is reported as a warning and doesn't stop the run.
#   5. Record what changed, then report whether a reboot is needed (and reboot
#      if --reboot was given).
#
# If a package can't be backed up, or there isn't enough free disk space for
# the backups, the script asks before upgrading without them.
#
# The running kernel is protected. The packages it needs are: every package
# named after its release ("uname -r"), such as linux-image-<release>,
# linux-modules-<release>, linux-modules-extra-<release> and
# linux-headers-<release>; every package that owns its modules
# (/lib/modules/<release>), its files in /boot, the Raspberry Pi kernel
# images in /boot/firmware, or firmware (/lib/firmware); and every DKMS
# package (removing one deletes its module from the running kernel too).
# None of them is ever removed: autoremove is told never to choose them (on
# top of apt's own protection of the running kernel), --purge-configs leaves
# their config files alone, and before the repair, the upgrade, the
# autoremove and a revert, apt's plan is simulated and the step is stopped,
# with nothing changed, if it would remove one. Upgrading a package of the
# running kernel in place (as Raspberry Pi OS does with its kernel packages)
# is allowed, like apt does; the reboot check then asks for a reboot.
#
# Only one update, revert or --expunge-backups can run at a time, and none
# while update_cleanup.sh is removing packages (they share one lock; a lock
# left by a killed run is taken over). apt commands wait up to 5 minutes for another apt (e.g.
# unattended-upgrades) to finish. Hang-ups (e.g. a dropped SSH connection)
# are ignored once an update, revert or --expunge-backups has started, so apt
# is never cut off halfway; the output still goes to the run's log. An update
# stopped with Ctrl+C or an error is still recorded (as "failed") and can be
# reverted. One that was killed outright (kill -9, a power cut) stays
# "running"; --revert then records what it changed (status "interrupted") and
# undoes it.
#
# How reverting works: Debian repositories only carry the newest version of
# each package, so old versions can't be downloaded later. Before each apt
# step that changes packages, the script asks apt (in simulation mode) what it
# is about to change and saves a .deb of the currently installed version of
# each affected package, plus the config files of packages being removed.
# A revert reinstalls those saved .debs and removes what the run added.
#
# A revert is all or nothing: it first checks that every package has a backup
# and simulates the whole change with apt, and changes nothing if either
# fails. Runs must be reverted newest first. Packages the running kernel
# needs (see above) are never removed (the script prints how to remove them
# after a reboot), and manual/automatic install marks are put back as they
# were. If a revert fails partway, the run is marked partially-reverted and
# --revert can be run again. Snap and Flatpak are rolled back on a best-effort basis: a snap can
# only go back to a revision still on disk, and a Flatpak commit only while
# its remote still offers it. After a revert, the next update upgrades the
# packages again; the script prints the "apt-mark hold" command to stop that.
#
# Runs are recorded in /var/lib/debian-update-system; backups (saved packages
# and config archives) are kept for the last 5 runs that have them
# (KEEP_BACKUPS in the script). Records made by older versions
# of this script in /var/lib/update-system are moved there the next time the
# script runs as root (update, revert or --expunge-backups); until then,
# --list and --show read them where they are.
# DEBIAN_UPDATE_STATE_DIR (or the older UPDATE_SYSTEM_STATE_DIR) can point
# the records somewhere else, e.g. for testing.
#
# Each run gets its own folder, /var/lib/debian-update-system/runs/<RUN_ID>/,
# where the run ID is the start time as YYYYmmdd-HHMMSS
# (plus -2, -3, ... if needed to keep it unique):
#   before.tsv, after.tsv    installed packages ("name:arch<TAB>version")
#   changes.tsv              what differs: changed, installed or removed
#   manual-before.txt        packages that were marked as manually installed
#   snap-*.tsv, flatpak-*.tsv  Snap revisions / Flatpak commits before and after
#   debs/                    saved .debs, listed in debs/index.tsv
#   no-backup                present (instead of debs/) if run with --no-backup
#   config-*.tar.gz          config files of packages that were removed/purged
#                            (debs/ and these are deleted once the run is
#                            older than the last 5 runs with backups)
#   status                   running, completed, failed, interrupted,
#                            reverted or partially-reverted
#   started, finished, reverted, kernel   timestamps and the kernel at start
#   update.log, revert.log   full output of the update and of any revert
#
# debs/ and config-*.tar.gz can hold your edited config files (which may
# contain passwords or keys), so only root can read them.
#
# The top folder also holds "lock", the PID of the update, revert,
# --expunge-backups or update_cleanup.sh that is running now (if any).
#
# See also update_cleanup.sh, which only removes unused packages, Snap
# revisions and Flatpak runtimes, without updating anything.
#
# --help prints this whole comment block.
#
set -euo pipefail

# DEBIAN_UPDATE_STATE_DIR can point the run records somewhere else (handy for
# testing); UPDATE_SYSTEM_STATE_DIR, its name in older versions, still works.
# Only the newest KEEP_BACKUPS runs keep their backups (debs/ and config
# archives), since saved packages can take hundreds of MB; older runs keep
# their records only.
DEFAULT_STATE_DIR=/var/lib/debian-update-system
OLD_STATE_DIR=/var/lib/update-system
STATE_DIR=${DEBIAN_UPDATE_STATE_DIR:-${UPDATE_SYSTEM_STATE_DIR:-$DEFAULT_STATE_DIR}}
KEEP_BACKUPS=5

# --- Options -----------------------------------------------------------------

# Kept so the "run as root" message can repeat the exact command line.
ORIG_ARGS=("$@")
MODE=update
AUTO_REBOOT=false
ASSUME_YES=false
PURGE_CONFIGS=false
NO_BACKUP=false
RUN_ID=
while (( $# > 0 )); do
    case "$1" in
        -r|--reboot) AUTO_REBOOT=true ;;
        -y|--yes) ASSUME_YES=true ;;
        --purge-configs) PURGE_CONFIGS=true ;;
        --no-backup) NO_BACKUP=true ;;
        -l|--list) MODE=list ;;
        --expunge-backups) MODE=expunge ;;
        --show|--revert) MODE=${1#--} ;;
        -h|--help)
            # Print the comment block at the top of this file (up to the first
            # non-comment line), without the leading "# ".
            awk 'NR > 1 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "$0"
            exit 0
            ;;
        -*)
            echo "Unknown option: $1" >&2
            exit 1
            ;;
        *)
            # A run ID for --show or --revert; it may come before or after
            # other options (e.g. "--revert --yes 20260101-120000").
            if [[ -n $RUN_ID ]]; then
                echo "Only one run ID can be given (got $RUN_ID and $1)." >&2
                exit 1
            fi
            RUN_ID=$1
            ;;
    esac
    shift
done

# A run ID only means something to --show and --revert.
if [[ -n $RUN_ID && $MODE != show && $MODE != revert ]]; then
    echo "Unexpected argument: $RUN_ID (a run ID needs --show or --revert)" >&2
    exit 1
fi
if $PURGE_CONFIGS && [[ $MODE != update ]]; then
    echo "--purge-configs only applies to an update." >&2
    exit 1
fi
if $NO_BACKUP && [[ $MODE != update ]]; then
    echo "--no-backup only applies to an update." >&2
    exit 1
fi
if $AUTO_REBOOT && [[ $MODE != update && $MODE != revert ]]; then
    echo "--reboot only applies to an update or a revert." >&2
    exit 1
fi

# --- Pre-flight checks -------------------------------------------------------

# --list and --show only read the run records, so they don't need root.
if [[ $MODE == update || $MODE == revert || $MODE == expunge ]] && [[ $EUID -ne 0 ]]; then
    echo "This must be run as root. Try: sudo $0 ${ORIG_ARGS[*]}" >&2
    exit 1
fi

if ! command -v apt-get >/dev/null 2>&1; then
    echo "apt-get not found: this does not look like a Debian-based system." >&2
    exit 1
fi

# Run records made by older versions of this script, which kept them in
# /var/lib/update-system. An update, revert or --expunge-backups (as root)
# moves them to the current place; until then, --list and --show read them
# where they are.
if [[ $STATE_DIR == "$DEFAULT_STATE_DIR" && -d $OLD_STATE_DIR && ! -e $STATE_DIR ]]; then
    if [[ $MODE == update || $MODE == revert || $MODE == expunge ]]; then
        mv -- "$OLD_STATE_DIR" "$STATE_DIR"
        echo "Moved the run records from $OLD_STATE_DIR to $STATE_DIR."
    else
        STATE_DIR=$OLD_STATE_DIR
    fi
fi
RUNS_DIR=$STATE_DIR/runs

# Run IDs are also folder names, so accept only the form the script creates
# (this keeps an ID like "../.." from pointing outside the run records).
if [[ -n $RUN_ID && ! $RUN_ID =~ ^[0-9]{8}-[0-9]{6}(-[0-9]+)?$ ]]; then
    echo "Not a run ID: $RUN_ID (run IDs look like 20261028-203803; see --list)" >&2
    exit 1
fi

# Options for every apt-get call. apt and dpkg must never stop to ask
# questions (the script asks its own, through confirm), so answer yes and keep
# existing config files on conflicts: --force-confdef takes the package's
# default answer where there is one, and --force-confold otherwise keeps the
# file already on disk (your edited copy) instead of replacing it with the
# package's new version. DPkg::Lock::Timeout makes apt wait up to 5 minutes
# for another apt (e.g. unattended-upgrades) instead of failing at once; it is
# in APT_LOCK on its own for the commands that don't take APT_OPTS.
export DEBIAN_FRONTEND=noninteractive
APT_LOCK=(-o DPkg::Lock::Timeout=300)
APT_OPTS=(
    -y
    "${APT_LOCK[@]}"
    -o Dpkg::Options::=--force-confdef
    -o Dpkg::Options::=--force-confold
)

# Output helpers: a blue "==>" heading for each stage, a yellow warning that
# lets the script continue, and a red error that stops it.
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

# Ask a yes/no question; --yes answers yes without asking. Anything other than
# y/yes counts as no, including no answer at all (e.g. when run from cron or a
# pipe without --yes), so nothing changes unless someone agreed to it.
# Used before package repair and when backups fail or won't fit (run_update),
# before a revert (revert_run) and before deleting backups (expunge_backups).
# bash only shows the prompt text when input comes from a terminal.
confirm() {
    local ans
    if $ASSUME_YES; then
        return 0
    fi
    read -r -p "$1 [y/N] " ans || ans=
    [[ $ans == [yY]* ]]
}

# --- Package state -----------------------------------------------------------

# One line per installed package, "name:arch<TAB>version", sorted.
# The architecture is part of the key because the same package can be installed
# for several architectures at once (e.g. libc6:arm64 and libc6:armhf).
# Packages that were removed but left config files behind ("rc") are skipped.
# Sorting with LC_ALL=C gives the byte order that join (in diff_states) needs.
installed_packages() {
    dpkg-query -W -f='${db:Status-Status}\t${Package}:${Architecture}\t${Version}\n' |
        awk -F'\t' '$1 == "installed" { print $2 "\t" $3 }' | LC_ALL=C sort
}

# "kind<TAB>key<TAB>old<TAB>new" for every key whose value differs between two
# sorted "key<TAB>value" files; kind is installed, removed or changed.
# A missing side is written as "-". For example:
#   changed    libfoo:arm64  1.0  1.1
#   installed  newdep:arm64  -    2.0
#   removed    olddep:arm64  0.9  -
diff_states() {
    LC_ALL=C join -t $'\t' -a 1 -a 2 -e '-' -o 0,1.2,2.2 "$1" "$2" |
        awk -F'\t' '$2 != $3 {
            kind = ($2 == "-") ? "installed" : ($3 == "-") ? "removed" : "changed"
            print kind "\t" $1 "\t" $2 "\t" $3
        }'
}

# "name<TAB>revision" for each installed snap; prints nothing if Snap isn't
# installed. Recorded so a revert can switch each snap back with "snap revert".
snap_revisions() {
    if command -v snap >/dev/null 2>&1; then
        # snapd may be installed but not running (e.g. in a container);
        # then there is simply nothing to record.
        { snap list 2>/dev/null || true; } | awk 'NR > 1 { print $1 "\t" $3 }' | LC_ALL=C sort
    fi
}

# "ref<TAB>commit" for each system-wide Flatpak app and runtime; prints nothing
# if Flatpak isn't installed. Per-user installs belong to their users and are
# left alone. A revert asks Flatpak to go back to the recorded commit.
flatpak_commits() {
    if command -v flatpak >/dev/null 2>&1; then
        { flatpak list --system --columns=ref,active 2>/dev/null || true; } |
            awk 'NF >= 2 { print $1 "\t" $2 }' | LC_ALL=C sort
    fi
}

# The name apt expects: drop the ":arch" suffix for native and "all" packages.
# On an arm64 system: libfoo:arm64 -> libfoo, baz:all -> baz,
# but libc6:armhf stays libc6:armhf.
apt_name() {
    case "${1##*:}" in
        all|"$NATIVE_ARCH") echo "${1%:*}" ;;
        *) echo "$1" ;;
    esac
}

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

# apt options that stop "autoremove" from ever choosing the packages the
# running kernel needs, on top of apt's own protection of the running kernel.
# APT::NeverAutoRemove takes regular expressions, so "." and "+" in package
# names are escaped.
keep_kernel_opts() {
    local p
    KEEP_KERNEL_OPTS=()
    for p in "${KERNEL_PKGS[@]}"; do
        KEEP_KERNEL_OPTS+=(-o "APT::NeverAutoRemove::=^$(sed 's/[.+]/\\&/g' <<<"$p")\$")
    done
}

# --- Backups -----------------------------------------------------------------

# Save the currently installed version of a package as a .deb in $DEB_DIR:
# from apt's cache if it is there, else from the archive, else rebuilt from
# the installed files with dpkg-repack.
#
# The archive rarely still has the installed version (it is usually replaced
# as soon as a newer one is published), which is why dpkg-repack is the usual
# fallback. A repacked .deb also captures the config files as you edited them.
#
# Each saved file is recorded in $DEB_DIR/index.tsv as
# "name:arch<TAB>version<TAB>filename", which is how --revert finds it.
save_deb() {
    local pkg=$1 ver=$2 arch=$3 file
    # Several apt steps can touch the same package; save it only once.
    if awk -F'\t' -v k="$pkg:$arch" -v v="$ver" '$1 == k && $2 == v { f = 1 } END { exit !f }' \
        "$DEB_DIR/index.tsv"; then
        return 0
    fi
    # apt names downloaded files name_version_arch.deb, with the ":" of a
    # version epoch (as in 2:1.0-1) written as "%3a".
    file="${pkg}_${ver//:/%3a}_${arch}.deb"
    if [[ -f /var/cache/apt/archives/$file ]]; then
        cp -- "/var/cache/apt/archives/$file" "$DEB_DIR/"
    elif (cd "$DEB_DIR" && apt-get download -q "$(apt_name "$pkg:$arch")=$ver") >/dev/null 2>&1 &&
        [[ -f $DEB_DIR/$file ]]; then
        :
    elif command -v dpkg-repack >/dev/null 2>&1 &&
        # Name the architecture ("libc6:armhf") so dpkg-repack picks the right
        # copy when a package is installed for more than one; "all" packages
        # only ever have one copy.
        (cd "$DEB_DIR" && dpkg-repack --arch="$arch" "$([[ $arch == all ]] && echo "$pkg" || echo "$pkg:$arch")") \
            >/dev/null 2>&1; then
        # dpkg-repack leaves the epoch out of the file name, so look up the
        # file it just wrote instead of predicting its name.
        file=$(cd "$DEB_DIR" && ls -t -- "${pkg}"_*_"${arch}".deb 2>/dev/null | head -n 1)
    else
        file=
    fi
    if [[ -z $file ]]; then
        warn "could not back up $pkg $ver; --revert will not be able to restore it"
        BACKUP_FAILED+=("$pkg:$arch $ver")
        return 0
    fi
    printf '%s\t%s\t%s\n' "$pkg:$arch" "$ver" "$file" >> "$DEB_DIR/index.tsv"
    echo "  saved $pkg $ver"
}

# Archive the config files of packages that are about to be removed or purged.
# "Conffiles" lists them as " /etc/foo.conf <md5sum>"; only files that still
# exist are saved. Paths are stored relative to / so the archive can be
# unpacked straight back into place with "tar -C /".
backup_conffiles() {
    local paths=() path
    if $NO_BACKUP; then
        return 0
    fi
    while read -r path; do
        if [[ -e /$path ]]; then
            paths+=("$path")
        fi
    done < <(dpkg-query -W -f='${Conffiles}\n' "$@" 2>/dev/null | awk '$1 ~ /^\// { print substr($1, 2) }')
    if (( ${#paths[@]} > 0 )); then
        # Only root may read the archive: config files can hold secrets.
        ( umask 077 && tar -C / -czf "$RUN_DIR/config-$(date +%s%N).tar.gz" -- "${paths[@]}" )
        echo "  saved ${#paths[@]} config file(s) of packages being removed"
    fi
}

# Before an apt-get command runs, back up every package it would upgrade,
# downgrade or remove, so --revert can put the current versions back.
#
# "apt-get -s" prints what it would do without doing it, one line per package:
#   Inst libfoo [1.0] (1.1 Debian:13/stable [arm64])   upgrade from 1.0
#   Inst libc6:armhf [2.41] (2.42 Debian:13/stable [armhf])  foreign-arch upgrade
#   Inst newdep (2.0 Debian:13/stable [arm64])          new install
#   Remv olddep [0.9]   /   Purg olddep [0.9]           removal
# A "[version]" in the third field means the package is installed now, so
# there is something to save. New installs need no backup: a revert simply
# removes them. A package can be listed more than once (e.g. reinstalled and
# then removed); save_deb skips versions it has already saved.
backup_packages_for() {
    local sim name line pkg ver arch need avail changed=() removed=()
    BACKUP_FAILED=()
    if $NO_BACKUP; then
        return 0
    fi
    # If the simulation fails, the real command will fail the same way and
    # report the error itself, so there is nothing to back up here.
    sim=$(apt-get -s "${APT_OPTS[@]}" "$@" 2>/dev/null) || return 0
    mapfile -t changed < <(awk '/^(Inst|Remv|Purg) / && $3 ~ /^\[/ { print $2 }' <<<"$sim")
    mapfile -t removed < <(awk '/^(Remv|Purg) / { print $2 }' <<<"$sim")

    # Make sure the backups fit. A .deb is usually well under half the
    # installed size of its package; on top of that, keep 256 MB free for apt
    # itself. Running out of space halfway would leave the backups incomplete
    # (and could make the upgrade itself fail).
    if (( ${#changed[@]} > 0 )); then
        need=$( { dpkg-query -W -f='${Installed-Size}\n' "${changed[@]%%:*}" 2>/dev/null || true; } |
            awk '{ s += $1 } END { print int(s / 2) + 262144 }')
        avail=$(df -Pk -- "$DEB_DIR" | awk 'NR == 2 { print $4 }')
        if (( avail < need )); then
            warn "backing up ${#changed[@]} package(s) needs about $(( need / 1024 )) MB free in $STATE_DIR, but only $(( avail / 1024 )) MB is free"
            confirm "Continue anyway? Some packages may not be backed up, and the upgrade may run out of space." ||
                die "Stopped before upgrading: free up disk space (e.g. delete old runs' debs/ folders in $RUNS_DIR) and try again."
        fi
    fi

    for name in "${changed[@]}"; do
        # Ask dpkg for the exact installed version and architecture rather
        # than parsing them out of apt's output. apt writes native and "all"
        # packages without an ":arch" suffix (libc6) and foreign ones with it
        # (libc6:armhf); when the same package is installed for several
        # architectures, pick the line for the one apt meant.
        line=$(dpkg-query -W -f='${Package}\t${Version}\t${Architecture}\n' "${name%%:*}" 2>/dev/null |
            awk -F'\t' -v want="${name#*:}" -v plain="$([[ $name == *:* ]] || echo 1)" -v native="$NATIVE_ARCH" '
                (plain && ($3 == native || $3 == "all")) || (!plain && $3 == want) { print; exit }') || true
        if [[ -z $line ]]; then
            continue
        fi
        IFS=$'\t' read -r pkg ver arch <<<"$line"
        save_deb "$pkg" "$ver" "$arch"
    done
    if (( ${#removed[@]} > 0 )); then
        backup_conffiles "${removed[@]}"
    fi

    # A revert is all or nothing, so one missing backup means the whole run
    # can't be reverted. Ask before going ahead without it.
    if (( ${#BACKUP_FAILED[@]} > 0 )); then
        echo "These packages could not be backed up:"
        printf '  %s\n' "${BACKUP_FAILED[@]}"
        confirm "Continue anyway? This run will not be revertable with --revert." ||
            die "Stopped before changing these packages. Fix the problem above (often disk space) and try again."
    fi
}

# Keep backups only for the newest KEEP_BACKUPS runs that have them (called
# at the end of every update). Run IDs are timestamps, so sorting the folder
# names puts the oldest first. Every run older than the oldest kept one loses
# its debs/ folder and its config archives (which, like debs/, can hold
# secrets and are useless for a revert without the packages). The rest of
# each run's record is kept, so --list and --show still work for those runs.
prune_backups() {
    local dirs i oldest_kept id
    mapfile -t dirs < <(find "$RUNS_DIR" -mindepth 2 -maxdepth 2 -name debs -type d | LC_ALL=C sort)
    (( ${#dirs[@]} > KEEP_BACKUPS )) || return 0
    oldest_kept=$(basename -- "$(dirname -- "${dirs[${#dirs[@]} - KEEP_BACKUPS]}")")
    while read -r id; do
        if [[ $id < $oldest_kept ]]; then
            rm -rf -- "$RUNS_DIR/$id/debs"
            rm -f -- "$RUNS_DIR/$id"/config-*.tar.gz
        fi
    done < <(all_runs)
}

# --- Logging -----------------------------------------------------------------

# Send everything printed from here on to the terminal and to the log file $1.
# tee ignores hang-ups and interrupts, so it keeps writing the log while the
# script records a run that was stopped with Ctrl+C or lost its terminal; -p
# keeps it going (into the log) if the terminal goes away.
start_log() {
    exec > >(trap '' HUP INT TERM; exec tee -p -a "$1") 2>&1
}

# --- Reboot check ------------------------------------------------------------

# Checksums of the kernel images the Raspberry Pi boots from. raspi-firmware
# copies a new kernel here on upgrade, sometimes under the same version string,
# so comparing these before and after catches updates a version check misses.
kernel_image_sums() {
    local imgs
    shopt -s nullglob
    imgs=(/boot/firmware/kernel*.img /boot/kernel*.img)
    shopt -u nullglob
    if (( ${#imgs[@]} > 0 )); then
        md5sum "${imgs[@]}"
    fi
}

# Work out whether a reboot is needed, list the reasons, and reboot if
# --reboot was given. Runs at the end of both an update and a revert, and
# expects KERNEL_SUMS_BEFORE to have been set from kernel_image_sums before
# any packages changed.
report_reboot() {
    local reasons=() running newest
    step "Checking whether a reboot is needed"

    # Ubuntu-style flag file. Debian and Raspberry Pi OS usually don't create it.
    if [[ -f /var/run/reboot-required ]]; then
        if [[ -f /var/run/reboot-required.pkgs ]]; then
            reasons+=("packages requested it: $(sort -u /var/run/reboot-required.pkgs | paste -sd ' ')")
        else
            reasons+=("a package requested it")
        fi
    fi

    # Compare the running kernel with the newest installed kernel of the same
    # flavour (e.g. -v8 or -2712 on a Pi, -amd64 on a PC).
    running=$(uname -r)
    newest=$(find /lib/modules -mindepth 1 -maxdepth 1 -name "*-${running##*-}" -printf '%f\n' 2>/dev/null |
        sort -V | tail -n 1) || newest=
    if [[ ! -d /lib/modules/$running ]]; then
        reasons+=("the running kernel ($running) is no longer installed")
    elif [[ -n $newest && $newest != "$running" ]]; then
        reasons+=("kernel $newest is installed but $running is running")
    fi

    if [[ $(kernel_image_sums) != "$KERNEL_SUMS_BEFORE" ]]; then
        reasons+=("the Raspberry Pi kernel image in the boot partition was updated")
    fi

    step "Done"
    if (( ${#reasons[@]} > 0 )); then
        echo "A reboot is required to finish applying the changes:"
        printf '  - %s\n' "${reasons[@]}"
        if $AUTO_REBOOT; then
            echo "Rebooting in 10 seconds (Ctrl+C to cancel)..."
            sleep 10
            reboot
        fi
    else
        echo "No reboot required."
    fi
}

# --- Update ------------------------------------------------------------------

# Write the run's final state (after.tsv, changes.tsv, status), prune old
# backups and print a summary. Also runs if the update fails, so a failed run
# can still be reverted. $1 is the exit status of the update.
finish_run() {
    local rc=$1 changed installed removed
    # Record as much as possible even if a step here fails.
    set +e
    record_after "$RUN_DIR"
    if (( rc == 0 )); then
        echo completed > "$RUN_DIR/status"
    else
        echo failed > "$RUN_DIR/status"
    fi
    date -Is > "$RUN_DIR/finished"
    prune_backups

    read -r changed installed removed < <(awk -F'\t' '{ n[$1]++ }
        END { print n["changed"] + 0, n["installed"] + 0, n["removed"] + 0 }' "$RUN_DIR/changes.tsv")
    step "Recorded run $RUN_ID ($(cat "$RUN_DIR/status"))"
    echo "$changed changed, $installed newly installed, $removed removed."
    echo "Details: $0 --show $RUN_ID    Undo: sudo $0 --revert $RUN_ID"
    set -e
}

# Record the state after a run in its folder $1: after.tsv, the Snap and
# Flatpak "after" files, and changes.tsv. Used by finish_run, and by
# revert_run for a run that was killed before it could record this itself.
record_after() {
    installed_packages > "$1/after.tsv"
    snap_revisions > "$1/snap-after.tsv"
    flatpak_commits > "$1/flatpak-after.tsv"
    diff_states "$1/before.tsv" "$1/after.tsv" > "$1/changes.tsv"
}

# The default mode: check for broken packages (asking before any repair),
# record the current state, then repair, upgrade and clean up, backing up
# everything that changes so the run can be reverted.
run_update() {
    local rc_pkgs name rev audit fixes kernel_rc repair_needed=false
    NATIVE_ARCH=$(dpkg --print-architecture)
    mapfile -t KERNEL_PKGS < <(kernel_protected_packages)
    keep_kernel_opts
    KERNEL_SUMS_BEFORE=$(kernel_image_sums)

    # Package repair can install or remove packages before any upgrade
    # happens, so find out whether it is needed and what it would do, and ask
    # first. "dpkg --audit" lists packages left half-installed or unconfigured
    # by an interrupted install; the simulated --fix-broken shows what apt
    # would change to fix broken dependencies. Declining stops here, before
    # anything is recorded or changed: apt won't upgrade while packages are
    # broken, so there is no point continuing. The repair itself runs later,
    # after the "before" state has been recorded, so a revert covers it too.
    audit=$(dpkg --audit 2>/dev/null || true)
    fixes=$(apt-get -s "${APT_OPTS[@]}" --fix-broken install 2>/dev/null |
        grep -E '^(Inst|Remv|Purg) ' || true)
    if [[ -n $audit || -n $fixes ]]; then
        repair_needed=true
        step "Some packages need to be repaired before the system can be updated"
        if [[ -n $audit ]]; then
            echo "Interrupted or half-installed packages (from dpkg --audit):"
            sed 's/^/  /' <<<"$audit"
        fi
        if [[ -n $fixes ]]; then
            echo "Changes apt would make to fix broken dependencies:"
            sed 's/^/  /' <<<"$fixes"
        fi
        confirm "Repair these packages now?" ||
            die "Repair declined; nothing was changed. The update can't continue while packages are broken."
    fi

    # dpkg-repack is how most packages get backed up (see save_deb). It is
    # installed before the "before" snapshot is taken, so it counts as part of
    # the system rather than a change a revert would remove again. If packages
    # are broken this usually fails; the repair step below tries again.
    # Not needed with --no-backup.
    if ! $NO_BACKUP && ! command -v dpkg-repack >/dev/null 2>&1; then
        step "Installing dpkg-repack (used to back up packages for --revert)"
        apt-get "${APT_OPTS[@]}" install dpkg-repack ||
            warn "dpkg-repack could not be installed; some packages may not be backed up"
    fi

    # Run IDs are the start time. If a run already started in the same second,
    # add -2, -3, ... so each run keeps its own folder; the suffix sorts after
    # the plain ID, so runs stay in order.
    mkdir -p "$RUNS_DIR"
    RUN_ID=$(date +%Y%m%d-%H%M%S)
    if [[ -e $RUNS_DIR/$RUN_ID ]]; then
        local n=2
        while [[ -e $RUNS_DIR/$RUN_ID-$n ]]; do
            n=$((n + 1))
        done
        RUN_ID=$RUN_ID-$n
    fi
    RUN_DIR=$RUNS_DIR/$RUN_ID
    DEB_DIR=$RUN_DIR/debs
    # debs/ holds repacked packages, which include your edited config files
    # (which can hold passwords or keys), so only root may open it. Runs made
    # by older versions of this script are locked down the same way.
    # A --no-backup run gets no debs/ folder, just a "no-backup" marker file,
    # which --list and --revert use to explain why it has no backups.
    mkdir "$RUN_DIR"
    if $NO_BACKUP; then
        : > "$RUN_DIR/no-backup"
    else
        mkdir -m 700 "$DEB_DIR"
        : > "$DEB_DIR/index.tsv"
    fi
    find "$RUNS_DIR" -mindepth 2 -maxdepth 2 \( -name debs -type d -exec chmod 700 {} + \) -o \
        \( -name 'config-*.tar.gz' -exec chmod 600 {} + \)
    # From here on, everything printed also goes to the run's log file.
    start_log "$RUN_DIR/update.log"

    step "Recording the current state as run $RUN_ID"
    echo running > "$RUN_DIR/status"
    date -Is > "$RUN_DIR/started"
    uname -r > "$RUN_DIR/kernel"
    installed_packages > "$RUN_DIR/before.tsv"
    apt-mark showmanual | LC_ALL=C sort > "$RUN_DIR/manual-before.txt"
    snap_revisions > "$RUN_DIR/snap-before.tsv"
    flatpak_commits > "$RUN_DIR/flatpak-before.tsv"
    echo "$(wc -l < "$RUN_DIR/before.tsv") packages recorded in $RUN_DIR"
    # If any step below fails, set -e exits the script; this makes sure the
    # run is still recorded (as "failed") so it can be inspected and reverted.
    trap 'finish_run $?; release_lock' EXIT

    # Every step below that can upgrade or remove packages is preceded by a
    # backup: backup_packages_for with the same apt-get arguments, or, for the
    # purge of leftover config files, backup_conffiles. "apt-get update" and
    # "apt-get clean" don't change installed packages, and installing a new
    # package (dpkg-repack in the repair step) only needs removing on revert,
    # so none of those need a backup.

    # Only runs if the check at the top found something and the user agreed.
    # "dpkg --configure -a" first finishes interrupted installs (it doesn't
    # change any versions); --fix-broken then fixes dependencies, which can
    # install or remove packages, so that part is backed up first.
    if $NO_BACKUP; then
        warn "--no-backup: nothing will be backed up, so this run can't be reverted"
    fi

    if $repair_needed; then
        step "Repairing interrupted package installs"
        dpkg --configure -a
        guard_kernel --fix-broken install
        backup_packages_for --fix-broken install
        apt-get "${APT_OPTS[@]}" --fix-broken install

        # On a broken system the earlier dpkg-repack install usually fails, so
        # try again now that apt works. This one is recorded as part of the
        # run, so reverting the run removes it again.
        if ! $NO_BACKUP && ! command -v dpkg-repack >/dev/null 2>&1; then
            apt-get "${APT_OPTS[@]}" install dpkg-repack ||
                warn "dpkg-repack could not be installed; some packages may not be backed up"
        fi
    fi

    step "Refreshing package lists"
    apt-get "${APT_LOCK[@]}" update

    if ! $NO_BACKUP; then
        step "Backing up the packages that will be upgraded"
        backup_packages_for full-upgrade
    fi

    step "Upgrading installed packages (including dependency changes)"
    guard_kernel full-upgrade
    apt-get "${APT_OPTS[@]}" full-upgrade

    # A plain remove (not --purge) keeps each package's config files and data,
    # so a revert that reinstalls the package finds them where they were.
    # KEEP_KERNEL_OPTS keeps everything the running kernel needs out of it.
    step "Removing packages that are no longer needed"
    guard_kernel "${KEEP_KERNEL_OPTS[@]}" autoremove
    backup_packages_for "${KEEP_KERNEL_OPTS[@]}" autoremove
    apt-get "${APT_OPTS[@]}" "${KEEP_KERNEL_OPTS[@]}" autoremove

    # Removed packages stay listed as "rc" (removed, config files remain).
    # Purging them is opt-in: a package's purge script can delete more than
    # its config files (data under /var/lib, for example), and only the
    # config files are archived first, so a revert can't restore the rest.
    if $PURGE_CONFIGS; then
        step "Purging leftover config files from removed packages"
        mapfile -t rc_pkgs < <(dpkg-query -W -f='${db:Status-Abbrev}\t${binary:Package}\n' |
            awk -F'\t' '$1 ~ /^rc/ { print $2 }')
        # Leftovers of the running kernel's packages stay: purging them could
        # delete files under its /lib/modules/<release> or /boot.
        kernel_rc=$(printf '%s\n' "${rc_pkgs[@]}" | only_kernel_packages | paste -sd ' ')
        if [[ -n $kernel_rc ]]; then
            echo "Keeping the config files of $kernel_rc (the running kernel needs them)."
            mapfile -t rc_pkgs < <(printf '%s\n' "${rc_pkgs[@]}" | grep -vxF -f <(printf '%s\n' "${KERNEL_PKGS[@]}") || true)
        fi
        if (( ${#rc_pkgs[@]} > 0 )); then
            backup_conffiles "${rc_pkgs[@]}"
            apt-get "${APT_OPTS[@]}" purge "${rc_pkgs[@]}"
        else
            echo "None found."
        fi
    fi

    # Safe to clear: anything a revert needs was already copied into $DEB_DIR.
    step "Clearing the downloaded package cache"
    apt-get "${APT_LOCK[@]}" clean

    # Flatpak and Snap keep their own versions outside apt, so they aren't
    # backed up as .debs; their before/after state is recorded instead (see
    # snap_revisions and flatpak_commits), and revert_run tries to roll them
    # back. That is best effort: see the notes in revert_run.
    # The apt upgrade is already done at this point, so a failure here (no
    # network, snapd busy with another change, ...) is only a warning: the run
    # still gets recorded as completed and the reboot check still runs.
    if command -v flatpak >/dev/null 2>&1; then
        step "Updating Flatpak apps and removing unused runtimes"
        flatpak update -y --noninteractive || warn "flatpak update failed; see the messages above"
        flatpak uninstall -y --unused --noninteractive || warn "removing unused Flatpak runtimes failed"
    fi

    if command -v snap >/dev/null 2>&1; then
        step "Refreshing Snap packages"
        snap refresh || warn "snap refresh failed; see the messages above"
        # Remove superseded revisions, but keep the ones that were active before
        # this run so --revert can switch back to them.
        while read -r name rev; do
            if ! grep -qxF "$name"$'\t'"$rev" "$RUN_DIR/snap-before.tsv"; then
                snap remove "$name" --revision="$rev" || warn "could not remove old revision $rev of snap $name"
            fi
        done < <({ snap list --all 2>/dev/null || true; } |
            awk 'NR > 1 && $NF ~ /(^|,)disabled(,|$)/ { print $1, $3 }')
    fi

    # Record the run before the reboot check, which may reboot the machine.
    trap release_lock EXIT
    finish_run 0
    report_reboot
}

# --- List / show -------------------------------------------------------------

# Contents of a run's status file, or "unknown" if it has none.
run_status() {
    cat "$RUNS_DIR/$1/status" 2>/dev/null || echo unknown
}

# All run IDs, oldest first. IDs are timestamps, so they sort by date, and a
# same-second ID with a -2, -3, ... suffix sorts after the plain one.
all_runs() {
    find "$RUNS_DIR" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null | LC_ALL=C sort
}

# Set RUN_ID to the requested run, or default to the latest one ("any", for
# --show) or the latest one that has not been fully reverted yet
# ("revertable", for --revert; failed and partially-reverted runs count).
resolve_run() {
    local runs id i
    mapfile -t runs < <(all_runs)
    (( ${#runs[@]} > 0 )) || die "No runs recorded yet."
    if [[ -n $RUN_ID ]]; then
        [[ -d $RUNS_DIR/$RUN_ID ]] || die "No run named $RUN_ID (see --list)."
        return 0
    fi
    if [[ $1 == any ]]; then
        RUN_ID=${runs[-1]}
        return 0
    fi
    for (( i = ${#runs[@]} - 1; i >= 0; i-- )); do
        id=${runs[i]}
        if [[ $(run_status "$id") != reverted ]]; then
            RUN_ID=$id
            return 0
        fi
    done
    die "Every recorded run has already been reverted."
}

# --list: one line per run with its status, how many packages it changed,
# installed and removed, and whether its package backups are still kept.
list_runs() {
    local id changed installed removed backups
    if [[ -z $(all_runs) ]]; then
        echo "No runs recorded yet."
        return 0
    fi
    printf '%-17s  %-18s  %7s  %9s  %7s  %s\n' RUN STATUS CHANGED INSTALLED REMOVED BACKUPS
    while read -r id; do
        changed=- installed=- removed=-
        if [[ -f $RUNS_DIR/$id/changes.tsv ]]; then
            read -r changed installed removed < <(awk -F'\t' '{ n[$1]++ }
                END { print n["changed"] + 0, n["installed"] + 0, n["removed"] + 0 }' "$RUNS_DIR/$id/changes.tsv")
        fi
        if [[ -d $RUNS_DIR/$id/debs ]]; then
            backups=kept
        elif [[ -e $RUNS_DIR/$id/no-backup ]]; then
            backups=none
        else
            backups=deleted
        fi
        printf '%-17s  %-18s  %7s  %9s  %7s  %s\n' "$id" "$(run_status "$id")" "$changed" "$installed" "$removed" "$backups"
    done < <(all_runs)
}

# --show: a run's details and every package change it made. Changed versions
# are labelled upgraded or downgraded using dpkg's own version comparison.
show_run() {
    local dir kind key old new label
    resolve_run any
    dir=$RUNS_DIR/$RUN_ID
    echo "Run:      $RUN_ID"
    echo "Status:   $(run_status "$RUN_ID")"
    echo "Started:  $(cat "$dir/started" 2>/dev/null)"
    echo "Finished: $(cat "$dir/finished" 2>/dev/null || echo -)"
    echo "Kernel:   $(cat "$dir/kernel" 2>/dev/null) (when the run started)"
    echo
    if [[ ! -f $dir/changes.tsv ]]; then
        echo "Package changes not recorded yet: the run is still going, or was"
        echo "interrupted (--revert records an interrupted run, then undoes it)."
    elif [[ ! -s $dir/changes.tsv ]]; then
        echo "No package changes."
    else
        while IFS=$'\t' read -r kind key old new; do
            case "$kind" in
                installed) label="installed  $key $new" ;;
                removed) label="removed    $key $old" ;;
                *)
                    if dpkg --compare-versions "$new" gt "$old"; then
                        label="upgraded   $key $old -> $new"
                    else
                        label="downgraded $key $old -> $new"
                    fi
                    ;;
            esac
            echo "  $label"
        done < "$dir/changes.tsv"
    fi
    if [[ -f $dir/snap-after.tsv ]]; then
        diff_states "$dir/snap-before.tsv" "$dir/snap-after.tsv" |
            awk -F'\t' '{ print "  snap       " $2 " revision " $3 " -> " $4 }'
        diff_states "$dir/flatpak-before.tsv" "$dir/flatpak-after.tsv" |
            awk -F'\t' '{ print "  flatpak    " $2 " " substr($3, 1, 12) " -> " substr($4, 1, 12) }'
    fi
}

# --- Expunge backups ---------------------------------------------------------

# --expunge-backups: delete the saved packages (debs/) and config archives of
# every recorded run. The rest of each run's record is kept, so --list and
# --show still work, but no run can be reverted afterwards.
expunge_backups() {
    local targets=() runs size
    mapfile -t targets < <(find "$RUNS_DIR" -mindepth 2 -maxdepth 2 \
        \( -name debs -type d -o -name 'config-*.tar.gz' -type f \) 2>/dev/null | LC_ALL=C sort)
    if (( ${#targets[@]} == 0 )); then
        echo "No backups to delete."
        return 0
    fi
    runs=$(printf '%s\n' "${targets[@]}" | xargs -d '\n' -n 1 dirname | sort -u | wc -l)
    size=$(du -sch -- "${targets[@]}" | tail -n 1 | cut -f 1)
    step "Deleting the backups of all recorded runs"
    echo "$runs run(s) have backups, $size in total."
    echo "Afterwards none of these runs can be reverted; --list and --show still work."
    confirm "Delete them?" || die "Cancelled; nothing was deleted."
    rm -rf -- "${targets[@]}"
    echo "Deleted $size of backups from $runs run(s)."
}

# --- Revert ------------------------------------------------------------------

# Undo one run. In order: check that it is safe to revert, build a plan,
# test the plan with an apt simulation, ask for confirmation, then restore
# config files, reinstall the saved packages and remove the added ones,
# restore manual/auto marks, roll back Snap and Flatpak, and finally check
# that every package is back to its version from before the run.
revert_run() {
    local dir id kind key old new cur file name rev commit running_kernel
    local debs=() removes=() restored=() missing=() plan=() kept=() manual=() auto=() wrong=() downgraded=()
    local -A current
    resolve_run revertable
    dir=$RUNS_DIR/$RUN_ID
    NATIVE_ARCH=$(dpkg --print-architecture)
    KERNEL_SUMS_BEFORE=$(kernel_image_sums)

    # A "running" run has no after-state yet (nor one with no status, killed
    # right as it started). This script holds the lock, so the run is not
    # still going: it was killed (e.g. with kill -9, or by a power cut) before
    # finish_run could record it. Record it now, from what is installed at
    # this moment, so it can be reverted like any other run.
    case "$(run_status "$RUN_ID")" in
        reverted) die "Run $RUN_ID has already been reverted." ;;
        running|unknown)
            [[ -f $dir/before.tsv ]] || die "Run $RUN_ID was interrupted before it recorded anything; there is nothing to revert."
            warn "run $RUN_ID was interrupted before it finished; recording what it changed now"
            if [[ -n $(dpkg --audit 2>/dev/null) ]]; then
                warn "some packages were left half-installed; if the revert fails, run 'sudo dpkg --configure -a' first"
            fi
            record_after "$dir"
            echo interrupted > "$dir/status"
            date -Is > "$dir/finished"
            ;;
    esac
    # Runs must be undone newest first: a later run may have upgraded the same
    # packages again, and its backups hold the versions this run installed.
    # Run IDs sort by start time, so a plain string comparison finds newer runs.
    while read -r id; do
        if [[ $id > $RUN_ID && $(run_status "$id") != reverted ]]; then
            die "Run $id is newer and has not been reverted. Revert it first: sudo $0 --revert $id"
        fi
    done < <(all_runs)

    # Work out, for every package the run touched, what it takes to get back to
    # the version from before the run, starting from what is installed now.
    # Comparing against the current state (not the run's after.tsv) means
    # packages already put back by hand are simply skipped.
    while IFS=$'\t' read -r key cur; do
        current[$key]=$cur
    done < <(installed_packages)
    # Debian, Ubuntu and Raspberry Pi OS name each kernel's packages after its
    # release string, e.g. linux-image-6.18.50+rpt-rpi-v8 for "uname -r"
    # 6.18.50+rpt-rpi-v8. Ubuntu splits a kernel into several such packages
    # (linux-image-, linux-modules-, linux-modules-extra-...), and removing
    # any of them would take the running kernel's modules (or the kernel
    # itself, through dependencies) away, so all of them are kept.
    running_kernel=$(uname -r)
    mapfile -t KERNEL_PKGS < <(kernel_protected_packages)
    local -A kernel_set=()
    for name in "${KERNEL_PKGS[@]}"; do
        kernel_set[$name]=1
    done

    while IFS=$'\t' read -r kind key old new; do
        cur=${current[$key]:-}
        if [[ $old == - ]]; then
            # Not installed before the run: remove it, unless it is already
            # gone or is the kernel the system is running right now (removing
            # that could leave the system with no kernel to boot). A kept
            # kernel is reported with the command to remove it after a reboot.
            if [[ -z $cur ]]; then
                continue
            elif [[ ${key%:*} == linux-*-"$running_kernel" || -n ${kernel_set[${key%:*}]:-} ]]; then
                kept+=("$key")
            else
                removes+=("$(apt_name "$key")-")
                plan+=("remove   $key $cur")
            fi
        elif [[ $cur != "$old" ]]; then
            # Upgraded or removed by the run: reinstall the saved .deb.
            file=$(awk -F'\t' -v k="$key" -v v="$old" '$1 == k && $2 == v { print $3; exit }' \
                "$dir/debs/index.tsv" 2>/dev/null || true)
            if [[ -n $file && -f $dir/debs/$file ]]; then
                debs+=("$dir/debs/$file")
                restored+=("$key")
                plan+=("restore  $key ${cur:-(not installed)} -> $old")
            else
                missing+=("$key $old")
            fi
        fi
    done < "$dir/changes.tsv"

    # All or nothing: a half-reverted system, with some packages at old
    # versions and others at new ones, could have broken dependencies.
    # A backup can be missing for three reasons: the run was made with
    # --no-backup (it has a "no-backup" marker and no debs/ folder), its
    # backups were deleted (pruned, or by --expunge-backups; no debs/ folder),
    # or save_deb couldn't save that package during the update (it printed a
    # warning, which is in update.log).
    if (( ${#missing[@]} > 0 )); then
        echo "No backup is available for these packages, so run $RUN_ID can't be reverted:" >&2
        printf '  %s\n' "${missing[@]}" >&2
        if [[ -e $dir/no-backup ]]; then
            die "This run was made with --no-backup, so nothing was saved to restore."
        elif [[ ! -d $dir/debs ]]; then
            die "This run's backups were deleted: only the last $KEEP_BACKUPS runs keep them, and --expunge-backups deletes them all."
        else
            die "They couldn't be saved during the update; see the warnings in $dir/update.log"
        fi
    fi

    step "Reverting run $RUN_ID"
    if (( ${#plan[@]} > 0 )); then
        printf '  %s\n' "${plan[@]}"
    else
        echo "  All packages are already at their versions from before the run."
    fi
    if (( ${#kept[@]} > 0 )); then
        warn "keeping $(printf '%s ' "${kept[@]%:*}")because they belong to the kernel you are running. After rebooting, remove them with: sudo apt-get purge ${kept[*]%:*}"
    fi

    # Dry-run the whole revert first, so a dependency problem is caught before
    # anything is touched. On failure, show the end of apt's explanation.
    if (( ${#debs[@]} + ${#removes[@]} > 0 )); then
        if ! apt-get -s "${APT_OPTS[@]}" install --allow-downgrades "${debs[@]}" "${removes[@]}" >/dev/null 2>&1; then
            apt-get -s "${APT_OPTS[@]}" install --allow-downgrades "${debs[@]}" "${removes[@]}" 2>&1 | tail -n 20 >&2
            die "apt cannot apply this revert cleanly; nothing was changed."
        fi
        guard_kernel install --allow-downgrades "${debs[@]}" "${removes[@]}"
    fi

    # Nothing has been changed up to this point.
    confirm "Proceed?" || die "Cancelled; nothing was changed."
    # Start logging only after confirmation, so a cancelled revert leaves no log.
    start_log "$dir/revert.log"
    # If a step below fails, set -e stops the script with some packages
    # possibly already changed; mark the run so --revert can be run again.
    trap 'echo partially-reverted > "$dir/status"; release_lock' EXIT

    # Config files go back first. When the packages are then reinstalled,
    # --force-confold keeps these restored (possibly edited) files instead of
    # the packages' defaults. --skip-old-files never overwrites a file that
    # exists now, in case it was recreated or changed after the run.
    shopt -s nullglob
    for file in "$dir"/config-*.tar.gz; do
        step "Restoring saved config files from $(basename "$file")"
        tar -C / --skip-old-files -xzf "$file"
    done
    shopt -u nullglob

    if (( ${#debs[@]} + ${#removes[@]} > 0 )); then
        step "Reinstalling previous versions and removing packages the run added"
        # One apt transaction, so apt resolves the downgrades and removals
        # together. A trailing "-" on a package name tells apt to remove it.
        apt-get "${APT_OPTS[@]}" install --allow-downgrades "${debs[@]}" "${removes[@]}"
    fi

    # Reinstalled packages would otherwise all be marked as manually installed.
    # That matters because "autoremove" only removes packages marked as
    # automatic, so wrong marks would change what future cleanups remove.
    for key in "${restored[@]}"; do
        name=${key%:*}
        if grep -qxF -e "$name" -e "$key" "$dir/manual-before.txt"; then
            manual+=("$(apt_name "$key")")
        else
            auto+=("$(apt_name "$key")")
        fi
    done
    if (( ${#manual[@]} > 0 )); then apt-mark manual "${manual[@]}" >/dev/null; fi
    if (( ${#auto[@]} > 0 )); then apt-mark auto "${auto[@]}" >/dev/null; fi

    # Compare recorded Snap revisions with the current ones; "snap revert" only
    # works if the old revision is still on disk, which the update keeps for
    # exactly this reason.
    if command -v snap >/dev/null 2>&1 && [[ -s $dir/snap-before.tsv ]]; then
        while IFS=$'\t' read -r kind name rev new; do
            case "$kind" in
                changed)
                    step "Reverting snap $name to revision $rev"
                    snap revert "$name" --revision="$rev" || warn "could not revert snap $name"
                    ;;
                installed)
                    # Only if the run installed it (e.g. a new base snap that
                    # a refresh pulled in), not one installed by hand since.
                    if grep -q "^$name"$'\t' "$dir/snap-after.tsv" 2>/dev/null; then
                        step "Removing snap $name, which the run installed"
                        snap remove "$name" || warn "could not remove snap $name"
                    fi
                    ;;
                removed)
                    # A removed snap's revision is gone from disk; the store
                    # only offers its current one.
                    warn "snap $name (revision $rev) was removed by the run; reinstall it with: sudo snap install $name"
                    ;;
            esac
        done < <(diff_states "$dir/snap-before.tsv" <(snap_revisions))
    fi

    # Flatpak can install an older commit only while its remote still offers
    # it, so this is best effort. Runtimes removed as unused are not restored.
    if command -v flatpak >/dev/null 2>&1 && [[ -s $dir/flatpak-before.tsv ]]; then
        while IFS=$'\t' read -r kind name commit new; do
            if [[ $kind == changed ]]; then
                step "Reverting flatpak $name to commit ${commit:0:12}"
                flatpak update -y --noninteractive --system --commit="$commit" "$name" ||
                    warn "could not revert flatpak $name"
            fi
        done < <(diff_states "$dir/flatpak-before.tsv" <(flatpak_commits))
    fi

    # Re-read what is installed and compare it with the "before" version of
    # every package the run touched. A kept running kernel isn't counted as a
    # failure. If anything is off, the run is marked partially-reverted, and
    # --revert can be run again once the problem is fixed.
    step "Checking the result"
    current=()
    while IFS=$'\t' read -r key cur; do
        current[$key]=$cur
    done < <(installed_packages)
    while IFS=$'\t' read -r kind key old new; do
        cur=${current[$key]:--}
        if [[ $cur != "$old" ]] && ! [[ $old == - && " ${kept[*]} " == *" $key "* ]]; then
            wrong+=("$key is $cur, expected $old")
        fi
    done < "$dir/changes.tsv"

    trap release_lock EXIT
    if (( ${#wrong[@]} > 0 )); then
        echo partially-reverted > "$dir/status"
        warn "these packages are not back to their earlier state:"
        printf '  %s\n' "${wrong[@]}" >&2
    else
        echo reverted > "$dir/status"
        if (( ${#kept[@]} > 0 )); then
            echo "All package changes from run $RUN_ID are undone, except the running kernel's packages (see above)."
        else
            echo "All $(wc -l < "$dir/changes.tsv") package change(s) from run $RUN_ID are undone."
        fi
        # Only packages the run upgraded are worth holding; ones it installed
        # or removed won't be touched by a normal upgrade.
        mapfile -t downgraded < <(awk -F'\t' '$1 == "changed" { print $2 }' "$dir/changes.tsv")
        if (( ${#downgraded[@]} > 0 )); then
            echo "The next update will upgrade them again. To prevent that, hold them:"
            echo "  sudo apt-mark hold $(for key in "${downgraded[@]}"; do apt_name "$key"; done | paste -sd ' ')"
        fi
    fi
    date -Is > "$dir/reverted"
    report_reboot
}

# --- Locking -----------------------------------------------------------------

# Only one update, revert or --expunge-backups may run at a time: two at once
# would mix up (or delete) each other's records and backups. update_cleanup.sh
# takes the same lock while it removes packages, since its removals would
# otherwise end up in the middle of a run's record. The lock is a file
# holding the PID of the process that owns it. A PID file is used rather than flock on an open file descriptor because
# dpkg restarts services during an upgrade, and a daemon started that way
# could inherit the descriptor and hold the lock long after this script ends.
LOCK_FILE=$STATE_DIR/lock

# True if the lock belongs to a copy of this script, or to update_cleanup.sh,
# that is still running.
lock_held() {
    local pid args
    pid=$(cat "$LOCK_FILE" 2>/dev/null) || return 1
    [[ $pid =~ ^[0-9]+$ && $pid != "$$" ]] || return 1
    # Check the command line too, in case the PID was reused after a reboot.
    args=$(ps -o args= -p "$pid" 2>/dev/null) || return 1
    [[ $args == *"$(basename -- "$0")"* || $args == *debian_update_system.sh* || $args == *update_cleanup.sh* ]]
}

take_lock() {
    mkdir -p "$RUNS_DIR"
    if lock_held; then
        die "Another update, revert, backup deletion or update_cleanup.sh is already running (PID $(cat "$LOCK_FILE")). Wait for it to finish."
    fi
    # Left behind by a run that was killed: take it over.
    rm -f -- "$LOCK_FILE"
    # noclobber makes creating the file atomic, so of two copies started at
    # the same moment only one gets the lock.
    ( set -C; echo $$ > "$LOCK_FILE" ) 2>/dev/null ||
        die "Another update, revert, backup deletion or update_cleanup.sh is already running. Wait for it to finish."
}

release_lock() {
    if [[ $(cat "$LOCK_FILE" 2>/dev/null) == "$$" ]]; then
        rm -f -- "$LOCK_FILE"
    fi
}

# --- Main --------------------------------------------------------------------

if [[ $MODE == update || $MODE == revert || $MODE == expunge ]]; then
    take_lock
    trap release_lock EXIT
    # A hang-up (e.g. a dropped SSH connection) must not stop apt, dpkg or rm
    # halfway through. Ignored signals are inherited, so apt and dpkg ignore it
    # too; the output keeps going to the run's log (see start_log).
    trap '' HUP
fi

# MODE was set by the options at the top; with no mode option it is "update".
case "$MODE" in
    update) run_update ;;
    list) list_runs ;;
    expunge) expunge_backups ;;
    show) show_run ;;
    revert) revert_run ;;
esac


