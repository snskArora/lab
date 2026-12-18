# Media storage scripts

Jellyfin's videos live on a primary pool of three 1 TB disks; the backup pool (two 1 TB disks) is not set up yet. Setup and recovery steps: [apps/homelab/media/README.md](../../apps/homelab/media/README.md).

| Pool | Node | Disks | Path |
|---|---|---|---|
| Primary (Jellyfin reads it) | msi | T7 (`/srv/media/t7`) + Samsung 990 EVO in a USB enclosure (`/srv/media/990evo`) + WD Blue 2.5" HDD (`/srv/media/wdblue_1t`, optional at boot), btrfs each (fstab by UUID), merged by mergerfs | `/srv/media/pool` |
| Backup (nightly pull + snapshots) | not set up yet | two 2.5" HDDs, btrfs each, merged by mergerfs | `/srv/backup/pool` |

Until the backup exists there is one copy of everything: `media-verify` detects a damaged file but nothing can repair it. Adding the backup later changes nothing on msi or in Jellyfin: a host with `/srv/backup/{hdd1,hdd2,pool}`, the read-only key in msi's `authorized_keys`, and `media-backup` (which still names dell in its `case`; set the new host there). Keep the library under about 1.5 TiB so a 2 x 1 TB backup with snapshots fits.

| Script | Where | What |
|---|---|---|
| `media-add` | sunny | Copy new videos in, check them against the originals, record checksums in `.manifest.sha256`, start a Jellyfin scan |
| `media-backup` | dell, nightly 03:30 | Pull msi's pool read-only, snapshot each backup disk (7 daily + 4 Sundays) |
| `media-verify` | msi and dell, Sundays 11:00 | Check every file against the manifest; failures go on the taint list |
| `media-scrub` | msi and dell, first Saturday 11:00 | btrfs scrub of each disk and its error counters |

Metrics go to `/var/lib/node-exporter/textfile/*.prom` for node-exporter's textfile collector.

## Why `media-add`, not a plain copy

A plain copy into the pool works: mergerfs places the file and Jellyfin can play it after a scan. What it skips:

| | Plain copy | `media-add` |
|---|---|---|
| Shows up in Jellyfin | only after Scan All Libraries (real-time monitoring and the scheduled scan are off) | scan started through the API |
| Readable by Jellyfin (uid 1000) | not when copied as root (`sudo cp`, a root file manager) | owned by `msi`, dirs 755, files 644 |
| Copy proven identical to the original | no: btrfs checksums whatever bytes arrive, so a file damaged on the way in (cable, USB bridge, RAM) looks healthy | checked against hashes of the originals before anything is recorded |
| Checked weekly by `media-verify` | no: not in `.manifest.sha256`, so a later change goes unnoticed; btrfs only catches it once unreadable | yes |
| Future backup verifiable against the original | no | yes, same manifest |
| All disks present, enough space, no overwrite | not checked; with a disk missing the copy lands on another one | refuses to copy |

Media is write-once here: `media-add` never overwrites. Replacing a file is a deliberate manual step, and its manifest line must change with it.

## Files added another way

For files that arrive by another route (phone app, file manager), register them afterwards on msi. The hashes come from the copy as it is now, so this cannot catch a bad copy, but `media-verify` covers the files from then on:

```bash
cd /srv/media/pool
sudo chown -R msi:msi "videos/<folder>" && chmod -R u=rwX,go=rX "videos/<folder>"
find "videos/<folder>" -type f -print0 | sort -z | xargs -0 sha256sum | sed 's|  |  ./|' >> .manifest.sha256
```

Then Dashboard -> Libraries -> Scan All Libraries in Jellyfin.

## Install

```bash
# msi
sudo install -m 755 scripts/media/media-verify scripts/media/media-scrub /usr/local/sbin/
sudo cp scripts/media/systemd/media-{verify,scrub}.{service,timer} /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable --now media-verify.timer media-scrub.timer

# backup host (later; dell is retired)
sudo install -m 755 scripts/media/media-backup scripts/media/media-verify scripts/media/media-scrub /usr/local/sbin/
sudo cp scripts/media/systemd/media-*.{service,timer} /etc/systemd/system/
sudo cp scripts/media/99-smr-timeout.rules /etc/udev/rules.d/ && sudo udevadm control --reload && sudo udevadm trigger
sudo systemctl daemon-reload && sudo systemctl enable --now media-backup.timer media-verify.timer media-scrub.timer

# sunny
install -m 755 scripts/media/media-add ~/.local/bin/
```

## Taint lists

A file listed here is frozen: `media-backup` neither copies nor deletes it, so the good copy stays intact.

| List | Meaning | Fix |
|---|---|---|
| msi `/srv/media/pool/.tainted` | msi's copy is bad | on dell: `rsync -rt /srv/backup/pool/<path> msi@10.10.1.10:/srv/media/pool/<path>` |
| dell `/var/lib/media-backup/tainted` | dell's copy is bad | on dell: `rsync -aI -e "ssh -i /root/.ssh/media_pull" "msi@10.10.1.10:<path>" "/srv/backup/pool/<path>"` |
| both | both copies are bad | copy it again from the original with `media-add` (delete the old file and its manifest line first) |

Then check the file on that node, `cd <pool> && grep -F "./<path>" .manifest.sha256 | sha256sum -c`, and delete its line from the list.
