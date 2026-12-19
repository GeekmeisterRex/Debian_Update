# Debian_Update

Two scripts for Debian-based systems (Debian, Ubuntu, Raspberry Pi OS, Linux
Mint, Pop!_OS, ...):

- `debian_update_system.sh` fully updates the system, cleans up packages that
  are no longer needed, and records each run so its package changes can be
  reverted afterwards. Most of this README is about it.
- `update_cleanup.sh` only removes unused and expired packages, Snap revisions
  and Flatpak runtimes, without updating anything, and lists installed
  packages that are no longer in any repository. See
  [update_cleanup.sh](#update_cleanupsh) at the end.

## Requirements

- A Debian-based system with `apt-get` and `dpkg` (apt 1.9.11 or newer for the
  apt lock wait; Debian 11+ and Ubuntu 20.04+ have it).
- Root for updates, reverts and `--expunge-backups`. `--list` and `--show`
  work without sudo.
- Free disk space for the backups: a few hundred MB per run is typical
  (177 packages took about 250 MB in testing).
- `dpkg-repack`, which the script installs automatically on the first run
  (not needed with `--no-backup`).

## Usage

```sh
sudo ./debian_update_system.sh                      # update, upgrade, clean up
sudo ./debian_update_system.sh --reboot             # also reboot automatically if required
sudo ./debian_update_system.sh --yes                # answer yes to every prompt (for cron)
sudo ./debian_update_system.sh --purge-configs      # also purge leftover config files
sudo ./debian_update_system.sh --no-backup          # update without backups (can't be reverted)
./debian_update_system.sh --list                    # list recorded runs
./debian_update_system.sh --show [ID]               # show what a run changed (default: latest run)
sudo ./debian_update_system.sh --revert [ID]        # undo a run (default: latest not yet reverted)
sudo ./debian_update_system.sh --expunge-backups    # delete the backups of all runs
./debian_update_system.sh --help                    # full documentation
```

Short forms: `-r` (`--reboot`), `-y` (`--yes`), `-l` (`--list`), `-h`
(`--help`); the other options have none. Options can be combined in any order, and a run ID (as shown by
`--list`, e.g. `20261028-203803`) can come before or after them. Anything that
isn't in that form is rejected as a run ID.

`--purge-configs` and `--no-backup` only work with an update, and `--reboot`
with an update or a revert; the script refuses other combinations.

`--yes` answers every confirmation prompt: package repair and backup problems
during an update, the revert's "Proceed?", and the "Delete them?" of
`--expunge-backups`. Without `--yes`, a prompt that gets no answer (e.g. under
cron) counts as "no", so nothing risky happens unattended. Example root
crontab entry for a weekly unattended update, with the script copied to
`/usr/local/sbin`:

```cron
0 4 * * 0  /usr/local/sbin/debian_update_system.sh --yes --reboot
```

`--list` prints one line per run: its ID, status, how many packages it
changed, newly installed and removed, and whether its backups are `kept`,
`deleted` (pruned or expunged) or `none` (made with `--no-backup`). `--show`
lists every package change of one run, labelled upgraded, downgraded,
installed or removed, plus any Snap and Flatpak changes.

## What an update does

1. Installs `dpkg-repack` if it is missing (skipped with `--no-backup`).
2. If an earlier install left packages broken, shows what repairing them would
   change and asks first. Declining stops with nothing changed.
3. Records the installed packages, then repairs (if agreed), refreshes the
   package lists, backs up and upgrades everything (`full-upgrade`), removes
   packages that are no longer needed (`autoremove`), and clears apt's
   download cache.
4. Updates Flatpak and Snap packages if they are installed. A failure there is
   only a warning.
5. Records what changed and reports whether a reboot is needed (rebooting if
   `--reboot` was given).

Removed packages keep their config files and data. `--purge-configs` also
purges config files left behind by removed packages. They are archived first,
but a package's purge script can delete other data (e.g. under `/var/lib`)
that a revert can't bring back.

If a package can't be backed up, or there isn't enough free disk space for the
backups, the script asks before upgrading without them.

### Updating without backups

`--no-backup` skips all backups: no packages are saved, no config files are
archived, there is no free-space check, and `dpkg-repack` isn't installed. The
update is faster (in testing, 185 upgrades took about 50 seconds instead of
about 10 minutes) and needs no extra disk space, but the packages it upgrades
or removes can't be put back with `--revert`. The run is still recorded, so
`--list` and `--show` work for it. Because runs must be reverted newest first,
older runs can't be reverted either once a `--no-backup` run has changed
packages.

## Reverting

Debian repositories only keep the newest version of each package, so before
upgrading or removing anything the script saves a `.deb` of the installed
version (from apt's cache, the archive, or rebuilt with `dpkg-repack`).
`--revert` reinstalls those and removes what the run added.

- A revert is all or nothing: it checks that every backup exists and simulates
  the whole change with apt first, and changes nothing if either fails.
- Runs must be reverted newest first.
- Packages the running kernel needs (see [The running kernel](#the-running-kernel))
  are never removed; the script prints how to remove them after a reboot.
- Manual/automatic install marks are restored.
- If a revert fails partway, the run is marked `partially-reverted` and
  `--revert` can be run again.
- The next update upgrades the reverted packages again. The script prints the
  `apt-mark hold` command to prevent that.
- Snap and Flatpak are rolled back on a best-effort basis: a snap can only go
  back to a revision still on disk, and a Flatpak commit only while its remote
  still offers it.

Backups (saved packages and config archives) are kept for the last 5 runs
that have them. Older runs keep their records, so `--list` and `--show` still
work, but they can no longer be reverted.

## Deleting backups

`sudo ./debian_update_system.sh --expunge-backups` deletes the saved packages
and config archives of every recorded run, to free disk space. It shows how
many runs have backups and how much space they take, and asks before deleting
(`--yes` skips the question). The run records stay, so `--list` and `--show`
still work, but none of those runs can be reverted afterwards.

## The running kernel

Neither script ever removes or purges a package the running kernel needs:

- packages named after its release (`uname -r`), such as
  `linux-image-<release>`, `linux-modules-<release>`,
  `linux-modules-extra-<release>` and `linux-headers-<release>`;
- packages that own its modules (`/lib/modules/<release>`), its files in
  `/boot`, the Raspberry Pi kernel images in `/boot/firmware`, or firmware
  (`/lib/firmware`), which the kernel loads while it runs;
- DKMS packages, since removing one deletes its module from the running
  kernel too.

`autoremove` is told never to choose them (on top of apt's own protection of
the running kernel), `--purge-configs` leaves their config files alone, and
before every step that can remove packages (repair, upgrade, autoremove,
revert, and the removals of `update_cleanup.sh`) apt's plan is simulated; if it
would remove one of them, the script stops that step with nothing changed.
`update_cleanup.sh` lists them as kept.

Upgrading a package of the running kernel in place, as Raspberry Pi OS does
with its kernel packages, is still allowed, as with plain apt; the update then
reports that a reboot is needed.

## Safety

- Only one update, revert, `--expunge-backups` or `update_cleanup.sh` can
  run at a time (they share one lock), and apt waits up to 5 minutes for
  another apt (such as unattended-upgrades) to finish.
- Hang-ups (e.g. a dropped SSH connection) are ignored once an update, revert
  or `--expunge-backups` has started, so apt is never cut off halfway. Output
  keeps going to the run's log.
- An update stopped with Ctrl+C or an error is recorded as `failed` and can be
  reverted. One killed outright (kill -9, power cut) stays `running`;
  `--revert` records what it changed (as `interrupted`) and undoes it.
- Saved packages and config archives can contain your edited config files, so
  only root can read them.

## Run records

Runs are recorded in `/var/lib/debian-update-system/runs/<RUN_ID>/`. The run
ID is the start time (`YYYYmmdd-HHMMSS`, plus `-2`, `-3`, ... if two runs
start in the same second). Each folder holds:

| File | Contents |
| --- | --- |
| `before.tsv`, `after.tsv` | installed packages (`name:arch<TAB>version`) |
| `changes.tsv` | what differs between the two |
| `manual-before.txt` | packages marked as manually installed |
| `snap-*.tsv`, `flatpak-*.tsv` | Snap revisions / Flatpak commits before and after |
| `debs/` | saved `.deb` files, listed in `debs/index.tsv` |
| `no-backup` | present instead of `debs/` if the run used `--no-backup` |
| `config-*.tar.gz` | config files of removed or purged packages |
| `status` | `running`, `completed`, `failed`, `interrupted`, `reverted` or `partially-reverted` |
| `started`, `finished`, `reverted`, `kernel` | timestamps and the kernel at start |
| `update.log`, `revert.log` | full output of the update and of any revert |

`/var/lib/debian-update-system/lock` holds the PID of the update, revert,
`--expunge-backups` or `update_cleanup.sh` that is running, if any. A lock
whose process is gone (e.g. after a crash) is taken over automatically.

Older versions of the script used `/var/lib/update-system`. Those records are
moved to the new folder the next time the script runs as root (update, revert
or `--expunge-backups`), and `--list` and `--show` read them where they are
until then.

To keep the records somewhere else, e.g. for testing, set
`DEBIAN_UPDATE_STATE_DIR` (the older `UPDATE_SYSTEM_STATE_DIR` also works):

```sh
sudo DEBIAN_UPDATE_STATE_DIR=/tmp/update-test ./debian_update_system.sh
```

## update_cleanup.sh

`update_cleanup.sh` cleans up without updating anything:

1. apt packages that were installed as dependencies and are no longer needed
   (the ones `apt-get autoremove` would remove), including old kernels; apt
   never removes the running one, and neither does the script (see
   [The running kernel](#the-running-kernel)). Their config files and data
   are kept.
   Each one is double-checked first: it is only removed if no other installed
   package that stays installed still refers to it, by name or through a
   virtual package it provides, in any Depends, Pre-Depends, Recommends or
   Suggests field (each alternative of `a | b` counts). Packages that are
   still referred to are kept and listed with the package that refers to
   them. Exactly the checked packages are then removed; if apt would remove
   anything else along with them, the script stops before removing anything.
2. Downloaded `.deb` files in apt's cache that can no longer be downloaded
   (`apt-get autoclean`).
3. With `--purge-configs`: config files left behind by packages removed
   earlier. A package's purge script can also delete its data (e.g. under
   `/var/lib`), so this is opt-in.
4. Disabled Snap revisions, i.e. the previous revision Snap keeps after each
   refresh.
5. Flatpak runtimes and extensions no installed app uses any more
   (system-wide installs).

```sh
sudo ./update_cleanup.sh                  # show what will be removed, ask, remove it
sudo ./update_cleanup.sh --yes            # don't ask (for cron)
sudo ./update_cleanup.sh --purge-configs  # also purge leftover config files
./update_cleanup.sh --dry-run             # only show what would be removed, and the list (no sudo needed)
./update_cleanup.sh --help                # full documentation
```

Short forms: `-y` (`--yes`), `-n` (`--dry-run`), `-h` (`--help`); `--purge-configs`
has none.

It lists everything it will remove and asks first; without `--yes`, a prompt
that gets no answer counts as "no". Snap and Flatpak steps are skipped when
they aren't installed, and a failure in them is only a warning. It shares
`debian_update_system.sh`'s lock, so it won't run while that script is
updating, reverting or deleting backups (and that script won't start while
the cleanup is removing). It waits up to 5 minutes for another apt to finish,
and ignores hang-ups once it has started removing. The plan also lists
packages it keeps, and why: because the running kernel needs them, or
because another installed package still refers to them. It ends by showing
roughly how much space it freed on `/`.

At the end (and after `--dry-run`) it lists installed packages that no
configured repository offers any more, in any version: for example packages
dropped from the distribution after a release upgrade, packages from a PPA or
repository that was since removed, or packages installed from a downloaded
`.deb`. These are only listed, never removed; remove any you don't need with
`sudo apt-get remove <package>`. The check uses apt's package lists as of the
last `apt-get update`, which the cleanup doesn't run, so run that first for an
up-to-date result. Without any package lists it says it can't check.

Its removals aren't recorded, so `debian_update_system.sh --revert` can't undo
them. Removing disabled Snap revisions also means `snap revert`, and the Snap
part of `debian_update_system.sh --revert`, have no older revision to go back
to.
