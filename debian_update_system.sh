#!/usr/bin/env bash
#
# update-system.sh - Fully update a Debian-based system, remove unused packages,
# and record each run so its package changes can be reverted afterwards.
#
# Works on Debian, Ubuntu, Raspberry Pi OS, Linux Mint, Pop!_OS, etc.
#
# Usage:
#   sudo ./update-system.sh                # update, upgrade, clean up
#   sudo ./update-system.sh --reboot       # also reboot automatically if required
#   sudo ./update-system.sh --yes          # don't ask before repairing packages
#   ./update-system.sh --list              # list recorded runs
#   ./update-system.sh --show [ID]         # show what a run changed (default: latest)
#   sudo ./update-system.sh --revert [ID]  # undo a run's changes (default: latest)
#   ./update-system.sh --help              # print this text
#
# Short forms: -r (--reboot), -y (--yes), -l (--list), -h (--help). Options
# can be combined in any order, and the run ID can come before or after them
# (e.g. "--revert --yes 20261028-203803"). Run IDs are shown by --list.
#
# --yes answers yes to every confirmation prompt: the package-repair prompt of
# an update and the "Proceed?" prompt of --revert. Use it for unattended runs
# (e.g. cron); without it, a prompt that gets no answer counts as "no".
# --list and --show only read the run records, so they don't need sudo.
#
# What an update does, in order:
#   1. If an earlier install was interrupted and left packages broken, show
#      what repairing them would change and ask before doing it. Declining
#      stops the script with nothing changed.
#   2. Record the installed packages, then repair (if agreed), refresh the
#      package lists, upgrade everything (full-upgrade), remove packages that
#      are no longer needed, purge config files left by removed packages, and
#      clear apt's download cache.
#   3. Update Flatpak and Snap packages, if those are installed.
#   4. Record what changed, then report whether a reboot is needed (and reboot
#      if --reboot was given).
#
# How reverting works: Debian repositories only carry the newest version of
# each package, so old versions can't be downloaded later. Before each apt
# step that changes packages, the script asks apt (in simulation mode) what it
# is about to change and saves a .deb of the currently installed version of
# each affected package, plus the config files of packages being removed.
# A revert reinstalls those saved .debs and removes what the run added.
#
# Runs are recorded in /var/lib/update-system; package backups are kept for
# the last 5 runs (see KEEP_BACKUPS).
#
# Each run gets its own folder, /var/lib/update-system/runs/<YYYYmmdd-HHMMSS>/
# (the run ID is the start time, plus -2, -3, ... if needed to keep it unique):
#   before.tsv, after.tsv    installed packages ("name:arch<TAB>version")
#   changes.tsv              what differs between the two (see diff_states)
#   manual-before.txt        packages that were marked as manually installed
#   snap-*.tsv, flatpak-*.tsv  Snap revisions / Flatpak commits before and after
#   debs/                    saved .debs, listed in debs/index.tsv (removed
#                            once the run is older than the last 5 runs)
#   config-*.tar.gz          config files of packages that were removed/purged
#   status                   running, completed, failed, reverted or
#                            partially-reverted
#   started, finished, reverted, kernel   timestamps and the kernel at start
#   update.log, revert.log   full output of the update and of any revert
#
# --help prints this whole comment block.
#
set -euo pipefail

# UPDATE_SYSTEM_STATE_DIR can point the run records somewhere else (handy for
# testing). Only the newest KEEP_BACKUPS runs keep their debs/ folder, since
# saved packages can take hundreds of MB; older runs keep their records only.
STATE_DIR=${UPDATE_SYSTEM_STATE_DIR:-/var/lib/update-system}
RUNS_DIR=$STATE_DIR/runs
KEEP_BACKUPS=5

# --- Options -----------------------------------------------------------------

# Kept so the "run as root" message can repeat the exact command line.
ORIG_ARGS=("$@")
MODE=update
AUTO_REBOOT=false
ASSUME_YES=false
RUN_ID=
while (( $# > 0 )); do
    case "$1" in
        -r|--reboot) AUTO_REBOOT=true ;;
        -y|--yes) ASSUME_YES=true ;;
        -l|--list) MODE=list ;;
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

# --- Pre-flight checks -------------------------------------------------------

# --list and --show only read the run records, so they don't need root.
if [[ $MODE == update || $MODE == revert ]] && [[ $EUID -ne 0 ]]; then
    echo "This must be run as root. Try: sudo $0 ${ORIG_ARGS[*]}" >&2
    exit 1
fi

if ! command -v apt-get >/dev/null 2>&1; then
    echo "apt-get not found: this does not look like a Debian-based system." >&2
    exit 1
fi

# Options for every apt-get call. apt and dpkg must never stop to ask
# questions (the script asks its own, through confirm), so answer yes and keep
# existing config files on conflicts: --force-confdef takes the package's
# default answer where there is one, and --force-confold otherwise keeps the
# file already on disk (your edited copy) instead of replacing it with the
# package's new version.
export DEBIAN_FRONTEND=noninteractive
APT_OPTS=(
    -y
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
# Used before package repair (run_update) and before a revert (revert_run).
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
        snap list 2>/dev/null | awk 'NR > 1 { print $1 "\t" $3 }' | LC_ALL=C sort
    fi
}

# "ref<TAB>commit" for each system-wide Flatpak app and runtime; prints nothing
# if Flatpak isn't installed. Per-user installs belong to their users and are
# left alone. A revert asks Flatpak to go back to the recorded commit.
flatpak_commits() {
    if command -v flatpak >/dev/null 2>&1; then
        flatpak list --system --columns=ref,active 2>/dev/null |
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
    while read -r path; do
        if [[ -e /$path ]]; then
            paths+=("$path")
        fi
    done < <(dpkg-query -W -f='${Conffiles}\n' "$@" 2>/dev/null | awk '$1 ~ /^\// { print substr($1, 2) }')
    if (( ${#paths[@]} > 0 )); then
        tar -C / -czf "$RUN_DIR/config-$(date +%s%N).tar.gz" -- "${paths[@]}"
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
    local sim name line pkg ver arch changed=() removed=()
    # If the simulation fails, the real command will fail the same way and
    # report the error itself, so there is nothing to back up here.
    sim=$(apt-get -s "${APT_OPTS[@]}" "$@" 2>/dev/null) || return 0
    mapfile -t changed < <(awk '/^(Inst|Remv|Purg) / && $3 ~ /^\[/ { print $2 }' <<<"$sim")
    mapfile -t removed < <(awk '/^(Remv|Purg) / { print $2 }' <<<"$sim")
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
}

# Keep package backups only for the newest KEEP_BACKUPS runs (called at the
# end of every update). Run IDs are timestamps, so sorting the folder names
# puts the oldest first. Only debs/ is deleted; the rest of each run's record
# is kept, so --list and --show still work for pruned runs.
prune_backups() {
    local dirs i
    mapfile -t dirs < <(find "$RUNS_DIR" -mindepth 2 -maxdepth 2 -name debs -type d | LC_ALL=C sort)
    for (( i = 0; i < ${#dirs[@]} - KEEP_BACKUPS; i++ )); do
        rm -rf -- "${dirs[i]}"
    done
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
    newest=$(find /lib/modules -mindepth 1 -maxdepth 1 -name "*-${running##*-}" -printf '%f\n' | sort -V | tail -n 1)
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
    installed_packages > "$RUN_DIR/after.tsv"
    snap_revisions > "$RUN_DIR/snap-after.tsv"
    flatpak_commits > "$RUN_DIR/flatpak-after.tsv"
    diff_states "$RUN_DIR/before.tsv" "$RUN_DIR/after.tsv" > "$RUN_DIR/changes.tsv"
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

# The default mode: check for broken packages (asking before any repair),
# record the current state, then repair, upgrade and clean up, backing up
# everything that changes so the run can be reverted.
run_update() {
    local rc_pkgs name rev audit fixes repair_needed=false
    NATIVE_ARCH=$(dpkg --print-architecture)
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
    if ! command -v dpkg-repack >/dev/null 2>&1; then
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
    mkdir "$RUN_DIR" "$DEB_DIR"
    : > "$DEB_DIR/index.tsv"
    # From here on, everything printed also goes to the run's log file.
    exec > >(tee -a "$RUN_DIR/update.log") 2>&1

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
    trap 'finish_run $?' EXIT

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
    if $repair_needed; then
        step "Repairing interrupted package installs"
        dpkg --configure -a
        backup_packages_for --fix-broken install
        apt-get "${APT_OPTS[@]}" --fix-broken install

        # On a broken system the earlier dpkg-repack install usually fails, so
        # try again now that apt works. This one is recorded as part of the
        # run, so reverting the run removes it again.
        if ! command -v dpkg-repack >/dev/null 2>&1; then
            apt-get "${APT_OPTS[@]}" install dpkg-repack ||
                warn "dpkg-repack could not be installed; some packages may not be backed up"
        fi
    fi

    step "Refreshing package lists"
    apt-get update

    step "Backing up the packages that will be upgraded"
    backup_packages_for full-upgrade

    step "Upgrading installed packages (including dependency changes)"
    apt-get "${APT_OPTS[@]}" full-upgrade

    step "Removing packages that are no longer needed"
    backup_packages_for autoremove --purge
    apt-get "${APT_OPTS[@]}" autoremove --purge

    # Packages removed in the past without --purge stay listed as "rc" (removed,
    # config files remain). Their config files are archived before the purge.
    step "Purging leftover config files from removed packages"
    mapfile -t rc_pkgs < <(dpkg -l | awk '/^rc/ { print $2 }')
    if (( ${#rc_pkgs[@]} > 0 )); then
        backup_conffiles "${rc_pkgs[@]}"
        apt-get "${APT_OPTS[@]}" purge "${rc_pkgs[@]}"
    else
        echo "None found."
    fi

    # Safe to clear: anything a revert needs was already copied into $DEB_DIR.
    step "Clearing the downloaded package cache"
    apt-get clean

    # Flatpak and Snap keep their own versions outside apt, so they aren't
    # backed up as .debs; their before/after state is recorded instead (see
    # snap_revisions and flatpak_commits), and revert_run tries to roll them
    # back. That is best effort: see the notes in revert_run.
    if command -v flatpak >/dev/null 2>&1; then
        step "Updating Flatpak apps and removing unused runtimes"
        flatpak update -y --noninteractive
        flatpak uninstall -y --unused --noninteractive
    fi

    if command -v snap >/dev/null 2>&1; then
        step "Refreshing Snap packages"
        snap refresh
        # Remove superseded revisions, but keep the ones that were active before
        # this run so --revert can switch back to them.
        snap list --all | awk '/disabled/ { print $1, $3 }' |
            while read -r name rev; do
                if ! grep -qxF "$name"$'\t'"$rev" "$RUN_DIR/snap-before.tsv"; then
                    snap remove "$name" --revision="$rev"
                fi
            done
    fi

    # Record the run before the reboot check, which may reboot the machine.
    trap - EXIT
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
    local runs id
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
        if [[ -d $RUNS_DIR/$id/debs ]]; then backups=kept; else backups=pruned; fi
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
    if [[ ! -s $dir/changes.tsv ]]; then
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

# --- Revert ------------------------------------------------------------------

# Undo one run. In order: check that it is safe to revert, build a plan,
# test the plan with an apt simulation, ask for confirmation, then restore
# config files, reinstall the saved packages and remove the added ones,
# restore manual/auto marks, roll back Snap and Flatpak, and finally check
# that every package is back to its version from before the run.
revert_run() {
    local dir id kind key old new cur file name rev commit running_pkg
    local debs=() removes=() restored=() missing=() plan=() kept=() manual=() auto=() wrong=() downgraded=()
    local -A current
    resolve_run revertable
    dir=$RUNS_DIR/$RUN_ID
    NATIVE_ARCH=$(dpkg --print-architecture)
    KERNEL_SUMS_BEFORE=$(kernel_image_sums)

    # A "running" run has no after-state to compare against: either it is
    # still going, or it was killed before finish_run could record it.
    case "$(run_status "$RUN_ID")" in
        reverted) die "Run $RUN_ID has already been reverted." ;;
        running) die "Run $RUN_ID has not finished (or was interrupted before it could be recorded)." ;;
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
    # Debian and Raspberry Pi OS name each kernel's package after its release
    # string, e.g. linux-image-6.18.50+rpt-rpi-v8 for "uname -r" 6.18.50+rpt-rpi-v8.
    running_pkg="linux-image-$(uname -r):$NATIVE_ARCH"

    while IFS=$'\t' read -r kind key old new; do
        cur=${current[$key]:-}
        if [[ $old == - ]]; then
            # Not installed before the run: remove it, unless it is already
            # gone or is the kernel the system is running right now (removing
            # that could leave the system with no kernel to boot). A kept
            # kernel is reported with the command to remove it after a reboot.
            if [[ -z $cur ]]; then
                continue
            elif [[ $key == "$running_pkg" ]]; then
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
    # A backup can be missing for two reasons, told apart by whether the run
    # still has its debs/ folder: the run is older than the last KEEP_BACKUPS
    # runs and its backups were pruned, or save_deb couldn't save that package
    # during the update (it printed a warning, which is in update.log).
    if (( ${#missing[@]} > 0 )); then
        echo "No backup is available for these packages, so run $RUN_ID can't be reverted:" >&2
        printf '  %s\n' "${missing[@]}" >&2
        if [[ ! -d $dir/debs ]]; then
            die "This run's backups were deleted: only the last $KEEP_BACKUPS runs keep them."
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
    for key in "${kept[@]}"; do
        warn "keeping ${key%:*}: it is the kernel you are running. After rebooting, remove it with: sudo apt-get purge ${key%:*}"
    done

    # Dry-run the whole revert first, so a dependency problem is caught before
    # anything is touched. On failure, show the end of apt's explanation.
    if (( ${#debs[@]} + ${#removes[@]} > 0 )); then
        if ! apt-get -s "${APT_OPTS[@]}" install --allow-downgrades "${debs[@]}" "${removes[@]}" >/dev/null 2>&1; then
            apt-get -s "${APT_OPTS[@]}" install --allow-downgrades "${debs[@]}" "${removes[@]}" 2>&1 | tail -n 20 >&2
            die "apt cannot apply this revert cleanly; nothing was changed."
        fi
    fi

    # Nothing has been changed up to this point.
    confirm "Proceed?" || die "Cancelled; nothing was changed."
    # Start logging only after confirmation, so a cancelled revert leaves no log.
    exec > >(tee -a "$dir/revert.log") 2>&1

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
            if [[ $kind == changed ]]; then
                step "Reverting snap $name to revision $rev"
                snap revert "$name" --revision="$rev" || warn "could not revert snap $name"
            fi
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

    if (( ${#wrong[@]} > 0 )); then
        echo partially-reverted > "$dir/status"
        warn "these packages are not back to their earlier state:"
        printf '  %s\n' "${wrong[@]}" >&2
    else
        echo reverted > "$dir/status"
        if (( ${#kept[@]} > 0 )); then
            echo "All package changes from run $RUN_ID are undone, except the running kernel (see above)."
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

# --- Main --------------------------------------------------------------------

# MODE was set by the options at the top; with no mode option it is "update".
case "$MODE" in
    update) run_update ;;
    list) list_runs ;;
    show) show_run ;;
    revert) revert_run ;;
esac


