# Debian_Update

Update and upgrade Debian-based distributions (Debian, Ubuntu, Raspberry Pi OS,
Linux Mint, Pop!_OS, ...), clean up packages that are no longer needed, and
record each run so its package changes can be reverted afterwards.

## Usage

```sh
sudo ./debian_update_system.sh                  # update, upgrade, clean up
sudo ./debian_update_system.sh --reboot         # also reboot automatically if required
sudo ./debian_update_system.sh --yes            # answer yes to every prompt (for cron)
sudo ./debian_update_system.sh --purge-configs  # also purge leftover config files
./debian_update_system.sh --list                # list recorded runs
./debian_update_system.sh --show [ID]           # show what a run changed
sudo ./debian_update_system.sh --revert [ID]    # undo a run's changes
./debian_update_system.sh --help                # full documentation
```

## How reverting works

Debian repositories only keep the newest version of each package, so before
upgrading or removing anything the script saves a `.deb` of the installed
version (from apt's cache, the archive, or rebuilt with `dpkg-repack`).
`--revert` reinstalls those and removes what the run added. Runs are recorded
in `/var/lib/debian-update-system` (older versions used
`/var/lib/update-system`; those records are moved over automatically).
Backups are kept for the last 5 runs and can take a few hundred MB each.
Saved packages and config files are readable by root only.

Snap and Flatpak changes are rolled back on a best-effort basis.

See `./debian_update_system.sh --help` for the details.
