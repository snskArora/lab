# Media disks: Jellyfin's videos on msi

Everything you do with the video disks, with every command and flag explained where it is used. Background: [apps/homelab/media](../apps/homelab/media/README.md). Scripts: [scripts/media](../scripts/media/README.md).

## What is where

| What | Where |
|---|---|
| Samsung T7 (1 TB SSD, USB) | btrfs, `UUID=902697a2-7d43-410b-beea-86870d4b0fe5`, mounted at `/srv/media/t7`, videos in `/srv/media/t7/data` |
| Samsung 990 EVO (1 TB NVMe in a USB enclosure with a Realtek bridge) | btrfs, `UUID=bf48224e-b79e-48fb-acbf-ff0b13fadb19`, mounted at `/srv/media/990evo`, videos in `/srv/media/990evo/data` |
| WD Blue (1 TB 2.5" HDD in a USB enclosure; the old hdd1, wiped 2026-12-18) | btrfs, `UUID=4e84b0c5-a283-4706-9f6c-80be09a7c17a`, mounted at `/srv/media/wdblue_1t`, videos in `/srv/media/wdblue_1t/data` |
| The pool Jellyfin reads | `/srv/media/pool`: mergerfs shows the three `data` folders as one folder (about 2.7 TiB). It only mounts when the T7 and the 990 EVO are mounted. The HDD is optional: without it the pool mounts and only the HDD's titles are missing |
| Disk markers | `/srv/media/pool/.branch-t7` (lives on the T7), `/srv/media/pool/.branch-990evo` (lives on the 990 EVO) and `/srv/media/pool/.branch-wdblue_1t` (lives on the HDD). If one is missing from the pool, that disk is missing; the scripts refuse to run |
| Checksums of every video | `/srv/media/pool/.manifest.sha256`, one line per file: `<sha256>  ./<path>`. Written by `media-add` |
| Files that failed the weekly check | `/srv/media/pool/.tainted`, one path per line. Written by `media-verify` |
| Mount configuration | `/etc/fstab` on msi. Earlier versions: `/etc/fstab.pre-*` |
| What the Jellyfin pod sees | `/media/t7/<folder>`, read-only, coming from `/srv/media/pool/<folder>` |

There is **one copy** of every video until a backup host exists. The weekly check finds a damaged file, but the only fix is the original (phone, camera, laptop).

## How to read the commands

- `# msi` / `# sunny` above a block: which machine to run it on. msi is the server; sunny is your laptop with `kubectl` and `flux`.
- `sudo` runs the command as root and may ask for your password. Commands without `sudo` run as you (`msi` on msi).
- `# ✅ ...` after a command: what you should see. If you see something else, stop and look it up in this page.
- `<something>` is a value you fill in, for example `<folder>`.
- Text after `#` on a line is a comment; the shell ignores it.

## Is everything healthy?

```bash
# msi
findmnt -t btrfs,fuse.mergerfs | grep /srv/media     # ✅ 4 lines: /srv/media/t7, /srv/media/990evo, /srv/media/wdblue_1t, /srv/media/pool
ls /srv/media/pool/.branch-t7 /srv/media/pool/.branch-990evo /srv/media/pool/.branch-wdblue_1t   # ✅ all three names printed, no "No such file"
df -h /srv/media/pool                                 # ✅ Use% under about 80%
sudo btrfs device stats /srv/media/t7 /srv/media/990evo /srv/media/wdblue_1t | grep -v ' 0$'   # ✅ prints nothing
cat /srv/media/pool/.tainted                          # ✅ prints nothing
systemctl list-timers 'media-*'                       # ✅ media-verify.timer and media-scrub.timer with a NEXT date
journalctl -u media-verify -u media-scrub -n 20 --no-pager
# sunny
kubectl -n media get pods -o wide                     # ✅ one jellyfin pod, Running, NODE msi
```

What each does:

- `findmnt` lists mounted filesystems. `-t btrfs,fuse.mergerfs` shows only those two types (the three disks are btrfs, the pool is `fuse.mergerfs`). `| grep /srv/media` keeps only lines containing `/srv/media`.
- `ls <file> <file>` prints the names if the files exist, or `No such file or directory` for each missing one. A missing marker means that disk is not part of the pool right now.
- `df` shows size, used, available and use% of a filesystem. `-h` prints sizes like `931G` instead of block counts.
- `btrfs device stats <mount>` prints five error counters per disk (`write_io_errs`, `read_io_errs`, `flush_io_errs`, `corruption_errs`, `generation_errs`), counted since the filesystem was created or last reset. `grep -v ' 0$'` hides every line ending in ` 0`, so only non-zero counters are printed.
- `cat <file>` prints a file. An empty `.tainted` prints nothing.
- `systemctl list-timers 'media-*'` shows the scheduled jobs whose names start with `media-`: when they run next (NEXT, LEFT) and last ran (LAST, PASSED).
- `journalctl -u <unit>` shows the log of a systemd unit; `-u` can be given several times. `-n 20` shows the last 20 lines. `--no-pager` prints straight to the terminal instead of opening a scrollable viewer.
- `kubectl get pods` lists pods. `-n media` picks the `media` namespace. `-o wide` adds the NODE and IP columns.

## Scheduled checks (already installed)

| Timer | When | What it does | Output |
|---|---|---|---|
| `media-verify.timer` | Sundays 11:00 | Runs `media-verify`: recomputes the SHA-256 of every file in `.manifest.sha256` and compares. Takes about 40 min | Mismatching or unreadable files appended to `.tainted`; metrics in `/var/lib/node-exporter/textfile/media_verify.prom` |
| `media-scrub.timer` | First Saturday of the month, 11:00 | Runs `media-scrub`: `btrfs scrub` of the three disks, then their error counters | Metrics in `/var/lib/node-exporter/textfile/media_scrub.prom` |

`Persistent=true` in both timers: if msi was off at the scheduled time, the job runs once soon after it boots.

Run one by hand: `sudo systemctl start media-verify` (or `media-scrub`). `systemctl start` waits until the job finishes; add `--no-block` to return at once and follow it with `journalctl -u media-verify -f` (`-f` keeps printing new lines; Ctrl+C stops watching, not the job).

## Add videos

```bash
# sunny
media-add ~/trips/coorg "videos/2026-12 Coorg"
```

- First argument: the local folder or file to add.
- Second argument: where it goes inside the library, relative to the pool. Quote it when it contains spaces. `videos/2026-12 Coorg` ends up as `/srv/media/pool/videos/2026-12 Coorg/coorg/...`.

What `media-add` does, in order, stopping at the first problem:

1. `ssh msi@10.10.1.10 "test -e .../.branch-t7 && test -e .../.branch-990evo && test -e .../.branch-wdblue_1t"`: `test -e` succeeds if the file exists. All three disks must be in the pool.
2. Space: `du -sb <src>` (total size in bytes of what you add) against `df -B1 --output=avail` on msi (free bytes in the pool). It needs that plus 50 GiB.
3. Overwrite check: `rsync -n -rs --existing --out-format='%n'`. `-n` is a dry run (copies nothing), `--existing` considers only files that already exist on msi, `--out-format='%n'` prints their names. Any name printed stops the script: media is write-once.
4. Copy: `rsync -rts --chmod=D755,F644 --partial --info=progress2`.
   - `-r` copies folders recursively. `-t` keeps each file's modification time.
   - `-s` sends file names safely, so spaces and brackets in names work.
   - `--chmod=D755,F644` sets folders to `rwxr-xr-x` and files to `rw-r--r--`: you can write, everyone (including Jellyfin, uid 1000) can read.
   - `--partial` keeps a half-copied file if the copy breaks, so the next run continues instead of starting over.
   - `--info=progress2` shows one overall progress line.
   - Files are owned by `msi` because the copy logs in as `msi`.
5. Hash the originals on sunny: `find ... -print0 | sort -z | xargs -0 sha256sum` (each part explained under "Files added another way").
6. Check the copy: those hashes are sent to msi and checked with `sha256sum -c --quiet`. Any mismatch stops the script, and nothing is recorded.
7. Record: the hash lines are appended to `.manifest.sha256`.
8. Scan: `curl -fsS -X POST -H "X-Emby-Token: $JELLYFIN_API_KEY" .../Library/Refresh` starts a library scan. `-f` fails on an HTTP error, `-sS` hides the progress bar but still shows errors, `-X POST` sends a POST request, `-H` adds the API key header. Without `JELLYFIN_API_KEY` set, it tells you to scan in the UI instead.

When it says **"does not match the originals"**: the copy on msi differs from your file (usually a flaky cable, USB port or RAM). Nothing was recorded in the manifest. Delete what was copied (`rm -r` as in "Delete or replace a video"; there are no manifest lines to remove), look for USB errors with `sudo dmesg -T | grep -iE 'uas|reset|I/O error' | tail` on msi, then run `media-add` again. The message also prints an `rsync ... -c` command (`-c` re-copies files whose content differs); you do not need it if you delete and re-add.

Why not just copy files in: [scripts/media](../scripts/media/README.md#why-media-add-not-a-plain-copy).

## Files added another way

For files that arrived by another route (a phone app, a file manager). This records checksums of the copy as it is now: it cannot catch a bad copy, but the weekly check covers the files from then on.

```bash
# msi
cd /srv/media/pool
sudo chown -R msi:msi "videos/<folder>"
chmod -R u=rwX,go=rX "videos/<folder>"
find "videos/<folder>" -type f -print0 | sort -z | xargs -0 sha256sum | sed 's|  |  ./|' >> .manifest.sha256
```

Then in Jellyfin: Dashboard -> Libraries -> Scan All Libraries.

- `cd /srv/media/pool` moves into the pool, so the paths below are relative to it, like the manifest's.
- `chown -R msi:msi <path>` makes user `msi` and group `msi` the owner. `-R` applies it to everything inside. Needs `sudo` because the files may belong to root.
- `chmod -R u=rwX,go=rX <path>` sets permissions: `u=rwX` the owner can read and write, `go=rX` group and others can read. Capital `X` adds "enter/execute" only to folders (and files already executable), so folders become 755 and video files 644.
- `find <path> -type f -print0` lists every regular file below the path. `-print0` ends each name with a NUL byte instead of a newline, so names with spaces or newlines stay intact.
- `sort -z` sorts that NUL-separated list, so manifest lines come in a stable order.
- `xargs -0 sha256sum` runs `sha256sum` on all those files. `-0` tells xargs the names are NUL-separated. Output: `<hash>  <path>`, two spaces between.
- `sed 's|  |  ./|'` replaces the first two spaces on each line with `  ./`, turning `videos/x.mkv` into `./videos/x.mkv`, the form the manifest uses.
- `>> .manifest.sha256` **appends** to the manifest. A single `>` would replace the whole file and lose every other checksum.

## Delete or replace a video

```bash
# msi
cd /srv/media/pool
rm -r "videos/<folder>"
grep -vF "  ./videos/<folder>/" .manifest.sha256 > .manifest.tmp && mv .manifest.tmp .manifest.sha256
```

Then Scan All Libraries in Jellyfin.

- `rm -r <path>` deletes a folder and everything in it (`-r`). For one file, leave out `-r`. There is no trash and no undo, and no backup yet.
- `grep -vF "<text>" <file>` prints every line of the file that does **not** contain the text. `-v` inverts the match, `-F` treats the text literally (dots and brackets in names are not patterns). The two leading spaces and `./` make it match only paths starting there. For a single file, use `"  ./videos/<folder>/<file>"`.
- `> .manifest.tmp` writes those kept lines to a new file. `&& mv .manifest.tmp .manifest.sha256` replaces the manifest with it, but only if `grep` succeeded (`&&` runs the second command only when the first worked).
- Stale lines are harmless (the check skips missing files), but removing them keeps the manifest true.
- To replace a file: delete it and its line, then `media-add` the new version.

## The weekly check flagged a file

`media-verify` appends a path to `/srv/media/pool/.tainted` when the file's content no longer matches its recorded checksum, or btrfs refuses to read it (it found damaged blocks).

```bash
# msi
cat /srv/media/pool/.tainted                                    # which files
sudo dmesg -T | grep -i btrfs | tail                            # btrfs's own messages about them
```

Fix: delete the file and its manifest line (previous section), then `media-add` it again from the original. Then remove its line from `.tainted` (open it in an editor, or `grep -vF "<path>" .tainted > .t && mv .t .tainted`), and check:

```bash
cd /srv/media/pool && grep -F "./<path>" .manifest.sha256 | sha256sum -c     # ✅ <path>: OK
```

- `dmesg` prints the kernel's message log, where btrfs and USB report problems. `-T` shows real dates and times. `grep -i btrfs` keeps lines mentioning btrfs, ignoring case (`-i`). `tail` shows only the last 10.
- `sha256sum -c` reads `<hash>  <path>` lines and checks each file: `OK` or `FAILED`. The scripts add `--quiet` (print only failures) and `--ignore-missing` (skip lines whose file no longer exists).

## A disk dropped while Jellyfin was running

Symptoms: titles from one disk fail to play, `ls /srv/media/pool/.branch-990evo` (or `.branch-t7`, `.branch-wdblue_1t`) says "No such file", `media-add` refuses.

```bash
# msi, after checking the cable and plugging the disk back in
sudo dmesg -T | grep -iE 'uas|reset|I/O error' | tail          # what happened on the USB side
sudo umount -l /srv/media/990evo                                # drop the dead mount (use t7 or wdblue_1t if that one dropped)
sudo mount /srv/media/990evo                                    # mount it again from /etc/fstab
ls /srv/media/pool/.branch-990evo                               # ✅ printed: back in the pool
sudo btrfs scrub start -B /srv/media/990evo                     # read everything, check every block
sudo btrfs device stats /srv/media/990evo                       # ✅ all 0
```

- `grep -iE 'a|b|c'`: `-E` allows `|` to mean "or", `-i` ignores case. `uas` is the USB storage driver; `reset` and `I/O error` are what a drop looks like.
- `umount -l <path>` is a lazy unmount: it detaches the mount at once and finishes cleaning up when nothing uses it any more. Here the device is gone, so a normal unmount would hang or fail. Never use `-l` on a disk you are about to check or wipe (see "Unplug").
- `mount <path>` mounts whatever `/etc/fstab` lists for that path (by UUID, with its options), so you never type a device name like `/dev/sdb1`, which can change after replugging.
- `btrfs scrub start <path>` reads every block on the disk and verifies its checksum; damaged metadata is repaired from its second copy. `-B` keeps it in the foreground and prints a summary when done (without it the scrub runs in the background; `btrfs scrub status <path>` shows progress).

Jellyfin sees the disk again without a restart: the pool itself stayed mounted. The same steps apply when msi booted without the HDD: the pool is up without it, and `sudo mount /srv/media/wdblue_1t` brings its titles back with no pool remount (checked on msi, 2026-12-18). Do not start a library scan while a disk is missing: Jellyfin would remove that disk's titles from the library.

## Jellyfin stuck in ContainerCreating

```bash
# sunny
kubectl -n media describe pod -l app.kubernetes.io/name=jellyfin | tail -20
```

If the events say `hostPath type check failed: ... is not a directory`, the pool is not mounted (usually a disk was missing at boot). That is on purpose: Jellyfin never starts with half a library.

```bash
# msi
findmnt /srv/media/t7; findmnt /srv/media/990evo                # an empty result = that disk is not mounted
sudo mount /srv/media/t7; sudo mount /srv/media/990evo           # "already mounted" for the good one is fine
sudo mount /srv/media/pool && ls /srv/media/pool                 # ✅ your folders
# sunny
kubectl -n media delete pod -l app.kubernetes.io/name=jellyfin   # the Deployment creates a fresh pod
```

- `kubectl describe pod` prints a pod's details; the Events list at the end says why it is not starting. `-l app.kubernetes.io/name=jellyfin` selects pods by label instead of by their random name. `| tail -20` shows the last 20 lines, where the events are.
- `findmnt <path>` prints the mount at that path, or nothing if nothing is mounted there.
- `;` runs the next command regardless; `&&` only if the previous one worked.
- `kubectl delete pod` removes the pod; its Deployment immediately creates a new one, which retries the mounts.

A pod stuck in `Unknown` (usually after msi rebooted) blocks new pods, because Jellyfin's `Recreate` strategy waits for the old one to disappear:

```bash
# sunny
kubectl -n media get pods                                        # note the name of the Unknown pod
kubectl -n media delete pod <name> --force --grace-period=0
```

- `--grace-period=0` does not wait for the pod to shut down; `--force` removes it from Kubernetes without confirmation from msi. Only for pods that are already dead (`Unknown`), never for a running one.

## Unplug the disks safely, and plug them back

```bash
# sunny
flux suspend helmrelease jellyfin -n media                      # Flux stops managing Jellyfin for now
kubectl -n media scale deploy/jellyfin --replicas=0             # stop Jellyfin
kubectl -n media get pods                                       # ✅ repeat until no jellyfin pod is listed
# msi
cd /                                                            # make sure this shell is not inside a disk
sudo umount /srv/media/pool                                     # the pool first: it uses all the disks
sudo umount /srv/media/t7 /srv/media/990evo /srv/media/wdblue_1t
```

Now unplug. To bring them back, plug in, then:

```bash
# msi
sudo mount /srv/media/t7 && sudo mount /srv/media/990evo && sudo mount /srv/media/wdblue_1t && sudo mount /srv/media/pool
# sunny
kubectl -n media scale deploy/jellyfin --replicas=1
flux resume helmrelease jellyfin -n media
```

- `flux suspend helmrelease <name> -n <ns>` pauses Flux for that release, so it does not undo your manual changes (like scaling to 0). `flux resume` turns it back on and applies the repo's state again.
- `kubectl scale deploy/<name> --replicas=N` sets how many pods the Deployment runs; 0 stops Jellyfin, 1 starts it.
- `umount <path>` cleanly unmounts: all writes are finished first. It refuses ("target is busy") while anything uses the disk.

If you get **"target is busy"**:

```bash
# msi
sudo fuser -vm /srv/media/t7
```

- `fuser -m <path>` lists the processes using the filesystem mounted at that path. `-v` shows them as a table (USER, PID, ACCESS, COMMAND). A line saying `kernel mount` is the mount itself and can be ignored.
- Usually it is a terminal whose current folder is inside the disk: run `cd /` in it, or close it. Then unmount again.

## btrfs errors, or a disk mounted read-only

btrfs switches a disk to read-only when it hits an error it cannot fix: `findmnt /srv/media/t7` shows `ro` in OPTIONS, or the error counters are not 0.

```bash
# msi
sudo dmesg -T | grep -iE 'btrfs|uas|reset|I/O error' | tail -40
sudo btrfs device stats /srv/media/t7 /srv/media/990evo /srv/media/wdblue_1t
```

If you see I/O errors, the disk or its cable may be failing: copy off what matters first. Then stop Jellyfin and unmount (previous section), and:

```bash
# msi (<disk> is t7, 990evo or wdblue_1t; <uuid> is that disk's UUID from the table at the top)
sudo btrfs check --readonly /dev/disk/by-uuid/<uuid>          # inspects the unmounted disk, changes nothing
sudo mount /srv/media/<disk>
sudo btrfs scrub start -B /srv/media/<disk>                    # verify every block, repair metadata from its copy
sudo btrfs device stats -z /srv/media/<disk>                   # print the counters, then reset them to 0
sudo mount /srv/media/pool
```

- `btrfs check <device>` checks the filesystem structure of an **unmounted** disk. `--readonly` guarantees it writes nothing; read its report before anything else.
- `/dev/disk/by-uuid/<uuid>` is a stable name for the disk's filesystem, unlike `/dev/sdX`.
- `btrfs device stats -z` prints the counters and then sets them back to 0, so a new error later stands out. Only after the cause is fixed.
- Never run `btrfs check --repair` without a copy of the data elsewhere: it can make damage worse.

Then bring Jellyfin back as in "plug them back".

## Disk health (SMART)

```bash
# msi
sudo smartctl -a -d sntrealtek /dev/disk/by-uuid/bf48224e-b79e-48fb-acbf-ff0b13fadb19   # 990 EVO
sudo smartctl -a /dev/disk/by-id/usb-Samsung_PSSD_T7_S7MLNS0XC32905Z-0:0                 # T7
sudo smartctl -a -d sat /dev/disk/by-id/usb-cablet_USB_3.0_DD202304104B5-0:0           # WD Blue HDD (WD10SPZX, SMR)
```

- `smartctl -a` prints everything the drive reports about its own health (SMART).
- `-d sntrealtek` tells smartctl the drive is NVMe behind a Realtek USB bridge (the 990 EVO's enclosure); without it, smartctl cannot talk to the drive. Other bridges use `-d sntasmedia`, `-d sntjmicron`, or `-d sat` (SATA drives). If the T7 command reports no SMART data, try those in turn.
- What to look at: `Critical Warning` must be `0x00`; `Media and Data Integrity Errors` must be `0`; `Percentage Used` is wear (100% = rated life used up); `Temperature`: the 990 EVO's controller idles around 60°C in its enclosure and slows itself down past about 85°C (slower, not damaged).
- The HDD reports attributes instead: the raw value (last column) of `Reallocated_Sector_Ct`, `Current_Pending_Sector` and `Offline_Uncorrectable` must be `0`.

## Deploy a change to Jellyfin

Edit `apps/homelab/media/helmrelease.yaml`, commit and push, then:

```bash
# sunny
flux reconcile kustomization apps --with-source
flux get helmreleases -n media                                 # ✅ READY True
kubectl -n media get pods                                       # ✅ new pod Running
```

- `flux reconcile kustomization apps` makes Flux apply the `apps` Kustomization (everything under `apps/homelab`) now instead of at its next interval. `--with-source` first fetches the newest commit from GitHub.
- `flux reconcile helmrelease jellyfin --with-source` is **not** enough: it only refreshes the Helm chart, not this repo.
- `flux get helmreleases -n media` shows whether the release applied (READY) and the last message.

## Space, and growing the pool

- Keep the library under about 1.5 TiB, so a future backup of 2 x 1 TB with snapshots still fits.
- `minfreespace=20G` (in fstab, below): the pool puts no new file on a disk with less than 20 GiB free.
- Every new file goes to the disk with the most free space (`category.create=mfs`), so the disks fill evenly and one title can be spread over several disks; the pool shows it as one folder. While the HDD is the emptiest disk, everything new lands on it, and it is the slow one. If a disk drops, single episodes of many titles can be missing instead of whole titles.
- To grow: add another disk as a branch of the pool ("Add a disk to the pool" below), or replace one disk with a bigger one (add the new disk as a branch, copy the old branch's `data` over and check it against the manifest, then remove the old one).

## Add a disk to the pool

How `wdblue_1t` was added on 2026-12-18. `<name>` is the new disk's name, `$DISK` its `/dev/disk/by-id/usb-...` path (`ls -l /dev/disk/by-id/ | grep -w sdX`), never a bare `/dev/sdX`.

```bash
# msi: format (destroys everything on the disk) and mount
sudo wipefs -a "$DISK-part1"; sudo wipefs -a "$DISK"
echo ',,L' | sudo sfdisk --label gpt --wipe always --wipe-partitions always "$DISK" && sudo udevadm settle
sudo mkfs.btrfs -L <name> -m dup "$DISK-part1"
sudo mkdir -p /srv/media/<name> && sudo chattr +i /srv/media/<name>
UUID=$(sudo blkid -o value -s UUID "$DISK-part1")
sudo cp /etc/fstab /etc/fstab.pre-<name>
echo "UUID=$UUID /srv/media/<name> btrfs noatime,nosuid,nodev,nofail,x-systemd.device-timeout=30s 0 0" | sudo tee -a /etc/fstab
sudo findmnt --verify --tab-file /etc/fstab                     # ✅ 0 errors
sudo systemctl daemon-reload && sudo mount /srv/media/<name>
sudo btrfs subvolume create /srv/media/<name>/data
sudo chown --reference=/srv/media/t7/data /srv/media/<name>/data && sudo chmod --reference=/srv/media/t7/data /srv/media/<name>/data
sudo touch /srv/media/<name>/data/.branch-<name>
```

Then stop Jellyfin ("Unplug" above), add `:/srv/media/<name>/data` to the branches on the pool's fstab line, `sudo systemctl daemon-reload`, `sudo umount /srv/media/pool && sudo mount /srv/media/pool`, check the marker with `ls /srv/media/pool/.branch-<name>`, and start Jellyfin again.

- `wipefs -a` erases the old filesystem and partition-table signatures. `sfdisk --label gpt` with `,,L` makes one Linux partition over the whole disk, like the other two disks. `mkfs.btrfs -L <label> -m dup` makes the filesystem with two copies of the metadata.
- `--reference=<path>` copies owner or permissions from an existing disk's `data`.
- A rotational USB disk also gets `scripts/media/99-smr-timeout.rules` in `/etc/udev/rules.d/` (180 s instead of 30 s before the kernel resets a disk that is busy reorganising itself).
- Required or optional: with `x-systemd.requires-mounts-for=/srv/media/<name>` on the pool line the pool does not mount without the disk; without it (as for `wdblue_1t`) the pool mounts and only that disk's titles are missing.
- Afterwards add the disk to the table at the top, the health checks, the dashboard (`MOUNTS` in `homelab-jellyfin.py`) and the tools that check the markers.

## Add the backup (when a backup host exists)

1. On the backup host: two disks as btrfs at `/srv/backup/hdd1` and `/srv/backup/hdd2`, each with a `data` subvolume and a `snaps` folder, merged by mergerfs into `/srv/backup/pool` (same fstab pattern as below).
2. A key for the backup host that can only read msi's pool:
   ```bash
   # backup host
   sudo ssh-keygen -t ed25519 -N '' -f /root/.ssh/media_pull -C media-pull@<host>
   sudo cat /root/.ssh/media_pull.pub
   ```
   - `ssh-keygen` makes an SSH key pair. `-t ed25519` is the key type. `-N ''` sets an empty passphrase, so the nightly job can use it unattended. `-f <file>` is where to save it (`.pub` is the public half). `-C <text>` is a comment that labels the key.

   On msi, add one line to `/home/msi/.ssh/authorized_keys`:
   ```
   restrict,command="/usr/bin/rrsync -ro /srv/media/pool" <the whole line from media_pull.pub>
   ```
   - `restrict` turns off everything extra for this key (no terminal, no port forwarding).
   - `command="..."` forces this command whatever the other side asks for.
   - `rrsync -ro /srv/media/pool` allows only rsync, only reading (`-ro`), and only below `/srv/media/pool`.
3. Set the backup host's name in the `case` blocks of `scripts/media/media-backup` and `media-verify` (they say `dell`), then install as in [scripts/media](../scripts/media/README.md#install).
4. First run: `sudo systemctl start media-backup` on the backup host, then `media-verify` on both machines.

## Rebuild the mounts after reinstalling msi

```bash
# msi
sudo apt install btrfs-progs smartmontools rsync mergerfs
for d in t7 990evo wdblue_1t pool; do sudo mkdir -p /srv/media/$d && sudo chattr +i /srv/media/$d; done
sudo tee -a /etc/fstab >/dev/null <<'FSTAB'
UUID=bf48224e-b79e-48fb-acbf-ff0b13fadb19 /srv/media/990evo btrfs noatime,nosuid,nodev,nofail,x-systemd.device-timeout=30s 0 0
UUID=902697a2-7d43-410b-beea-86870d4b0fe5 /srv/media/t7 btrfs noatime,nosuid,nodev,nofail,x-systemd.device-timeout=30s 0 0
UUID=4e84b0c5-a283-4706-9f6c-80be09a7c17a /srv/media/wdblue_1t btrfs noatime,nosuid,nodev,nofail,x-systemd.device-timeout=30s 0 0
/srv/media/t7/data:/srv/media/990evo/data:/srv/media/wdblue_1t/data /srv/media/pool fuse.mergerfs allow_other,category.create=mfs,moveonenospc=true,minfreespace=20G,dropcacheonclose=true,fsname=media-pool,nofail,x-systemd.requires-mounts-for=/srv/media/t7,x-systemd.requires-mounts-for=/srv/media/990evo 0 0
FSTAB
sudo findmnt --verify --tab-file /etc/fstab                     # ✅ 0 errors (a /swap.img warning is normal)
sudo systemctl daemon-reload
sudo mount /srv/media/t7 && sudo mount /srv/media/990evo && sudo mount /srv/media/wdblue_1t && sudo mount /srv/media/pool
```

Also set `usbcore.autosuspend=-1` (below) and install the timers from [scripts/media](../scripts/media/README.md#install).

Commands:

- `apt install <packages>`: `btrfs-progs` (the `btrfs` command), `smartmontools` (`smartctl`), `rsync`, `mergerfs`.
- `for d in a b c; do ...; done` runs the commands once for each name.
- `mkdir -p <dir>` creates the folder (and any missing parents); no error if it exists.
- `chattr +i <dir>` makes the empty mountpoint folder immutable: nothing can create files in it while no disk is mounted there, so a copy can never land on msi's own disk by mistake. Mounting over it still works. `chattr -i` removes the flag.
- `sudo tee -a /etc/fstab >/dev/null <<'FSTAB' ... FSTAB` appends (`-a`) the lines between the two `FSTAB` markers to `/etc/fstab` as root. `>/dev/null` hides tee's echo of the lines. The quotes around `'FSTAB'` keep the shell from changing anything inside.
- `findmnt --verify --tab-file /etc/fstab` checks the file for mistakes without mounting anything.
- `systemctl daemon-reload` makes systemd re-read `/etc/fstab` (it turns each line into a mount unit, like `srv-media-t7.mount`).

The fstab lines, field by field: `<what> <where> <type> <options> <dump> <fsck>`.

- `UUID=...`: the disk's filesystem, by UUID, so it does not matter which `/dev/sdX` it gets.
- `/srv/media/...`: where it is mounted.
- `btrfs` / `fuse.mergerfs`: the filesystem type.
- `0 0`: no `dump` backups; no boot-time filesystem check (btrfs checks itself as it reads; mergerfs has nothing to check).

Disk options:

- `noatime`: do not write the "last read" time on every read. Fewer writes; playing a video changes nothing on disk.
- `nosuid`: ignore set-user-ID bits, so a file on the disk can never run with extra privileges.
- `nodev`: ignore device files on the disk.
- `nofail`: if the disk is missing, msi still boots, without it.
- `x-systemd.device-timeout=30s`: at boot, wait at most 30 seconds for the disk (default 90).

Pool options (mergerfs):

- `/srv/media/t7/data:/srv/media/990evo/data:/srv/media/wdblue_1t/data`: the folders to merge (its "branches"), separated by `:`.
- `allow_other`: users other than root can use the pool, including Jellyfin and you.
- `category.create=mfs`: where new files and folders go. "Most free space": always the disk with the most free space, whichever disk the rest of the title is on. The alternative `epmfs` ("existing path, most free space") only considers disks where the parent folder already exists, which keeps a title on one disk but can fail with "no space" while other disks have room.
- `moveonenospc=true`: if a disk fills up during a write, move the file to another disk and continue.
- `minfreespace=20G`: do not put new files on a disk with less than 20 GiB free.
- `dropcacheonclose=true`: when a file is closed, drop it from memory; large videos would otherwise fill RAM with cache.
- `fsname=media-pool`: the name shown in `df` and `findmnt`.
- `nofail`: msi boots even if the pool cannot mount.
- `x-systemd.requires-mounts-for=<path>` (once each for the T7 and the 990 EVO): mount the pool only after both SSDs are mounted, and not at all if either is missing. The HDD has no such option on purpose: it is the disk most likely to be slow or absent at boot, and the pool comes up without it, minus its titles.

`usbcore.autosuspend=-1`: in `/etc/default/grub`, add it inside the quotes of `GRUB_CMDLINE_LINUX_DEFAULT="..."` (space-separated from anything already there), then `sudo update-grub` (writes the boot configuration) and reboot. It stops the kernel from powering down idle USB devices, which can make USB disks drop. Check after the reboot: `cat /sys/module/usbcore/parameters/autosuspend` prints `-1`.
