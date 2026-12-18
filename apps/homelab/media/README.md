# Media

Jellyfin 12.4 (official chart 3.7.0) in namespace `media`, deployed by Flux from this folder. It serves videos from USB disks attached to msi.

| Piece | Setup |
|---|---|
| UI | https://jellyfin.lab.sanskararora.in on the home network (shared Envoy, wildcard cert, local DNS from k8s-gateway). Jellyfin's own users. No outside access yet |
| Videos | Three 1 TB USB disks on msi, btrfs each, mounted from `/etc/fstab` by UUID: Samsung T7 at `/srv/media/t7`, a Samsung 990 EVO in a USB enclosure at `/srv/media/990evo` and a WD Blue 2.5" HDD at `/srv/media/wdblue_1t`. mergerfs merges their `data` subvolumes into `/srv/media/pool` (about 2.7 TiB), which only mounts when both SSDs are there; the HDD is optional, and without it only its titles are missing. Every new file lands on the emptiest disk (`mfs`), so a title can be spread over several disks. Only the served folders (`volumes` in `helmrelease.yaml`) reach the pod, read-only, at the old `/media/t7/<folder>` paths so libraries and watch history carried over. Checksums, weekly checks and the add-files script: [`scripts/media`](../../../scripts/media/README.md). `scripts/15-media-disks.sh` predates the pool: do not `--apply` it until it is updated |
| Transcoding | msi's Intel iGPU (Quick Sync), handed to the pod by the Intel GPU device plugin ([`infrastructure/controllers/intel-gpu-plugin.yaml`](../../../infrastructure/controllers/intel-gpu-plugin.yaml)) as `gpu.intel.com/i915: 1` |
| Data | `jellyfin-config` (10Gi: settings, users, SQLite database, artwork) and `jellyfin-cache` (20Gi: transcode scratch, image cache) on local-path on msi. Not backed up |
| Pod | Pinned to msi, runs as uid 1000, `Recreate` on upgrade (never two pods on one database). CPU limit 4, memory limit 4Gi |
| Route | `httproute.yaml` with `timeouts.request: 0s`: a direct-play stream is one long response, which Envoy's default 15s would cut |
| Metrics | Jellyfin's built-in `/metrics`, scraped through the pod annotations. Grafana board Homelab / Jellyfin |

## Runbook

### First install

1. On msi: `scripts/15-media-disks.sh` prints the plan; `scripts/15-media-disks.sh --apply` mounts the disk at `/srv/media/t7` and adds it to `/etc/fstab`.
2. Push; Flux installs the GPU plugin (controllers layer), then Jellyfin. Check:
   ```bash
   kubectl get node msi -o jsonpath='{.status.allocatable.gpu\.intel\.com/i915}{"\n"}'   # 1
   kubectl -n media get pods
   kubectl -n media exec deploy/jellyfin -- ls -l /dev/dri                                # which renderD* the pod got
   ```
3. Open https://jellyfin.lab.sanskararora.in and run the wizard: admin user, then libraries on the served folders (the `mountPath`s in `helmrelease.yaml`). Leave "Real time monitoring" off and remove the triggers of Scheduled Tasks -> Scan Media Library: a scan while a disk is missing would drop its titles. `media-add` starts a scan after each add.
4. Dashboard → Playback → Transcoding:
   - Hardware acceleration: Intel QuickSync (QSV); device: the `renderD*` from step 2.
   - Hardware decoding: H264, HEVC, HEVC 10bit, VP9, AV1.
   - Tone mapping on. Leave the Intel low-power encoders on; if transcodes fail, check `sudo dmesg | grep -i -E 'guc|huc'` on msi.
   - Test: play a video at a lower quality; Dashboard → Activity shows the transcode and the FFmpeg log line has `qsv` in it.
5. Delete the pod once so the metrics switch takes effect (Jellyfin reads it at startup): `kubectl -n media delete pod -l app.kubernetes.io/name=jellyfin`.
6. Check the route timeout reached Envoy:
   ```bash
   P=$(kubectl -n envoy-gateway-system get pods -l gateway.envoyproxy.io/owning-gateway-name -o name | head -1)
   kubectl -n envoy-gateway-system port-forward "$P" 19000 &
   curl -s localhost:19000/config_dump?resource=dynamic_route_configs | jq '.. | objects | select(.name? | strings | test("jellyfin")) | .route.timeout'   # "0s"
   ```
7. Check the board's queries: `python3 -I scripts/11-dashboards.py --live homelab-jellyfin`.

### Add videos

From sunny, with [`media-add`](../../../scripts/media/media-add) installed (see [`scripts/media`](../../../scripts/media/README.md)):

```bash
media-add ~/trips/coorg "videos/2026-12 Coorg"
```

It checks all three disks and the free space, copies, verifies the copy against the originals, records the checksums and starts a Jellyfin scan. Why not a plain copy, and how to register files that arrived another way: [`scripts/media/README.md`](../../../scripts/media/README.md#why-media-add-not-a-plain-copy).

### Unplug the disks safely

```bash
flux suspend helmrelease jellyfin -n media
kubectl -n media scale deploy/jellyfin --replicas=0
# on msi: the pool first, it holds all the disks
sudo umount /srv/media/pool && sudo umount /srv/media/t7 /srv/media/990evo /srv/media/wdblue_1t
```

Back: plug in; on msi `sudo mount /srv/media/t7 && sudo mount /srv/media/990evo && sudo mount /srv/media/wdblue_1t && sudo mount /srv/media/pool`; then `kubectl -n media scale deploy/jellyfin --replicas=1` and `flux resume helmrelease jellyfin -n media`.

### A disk missing after a reboot or a loose cable

- After a reboot with a disk missing, the pool does not mount and the pod stays in `ContainerCreating` with a hostPath "is not a directory" event: by design, so Jellyfin never scans a half library and drops titles.
- A disk that drops while running leaves the pool mounted without that disk's titles; `media-add` refuses to copy. On msi, after plugging it back in: `sudo umount -l /srv/media/<disk> && sudo mount /srv/media/<disk>`, then `ls /srv/media/pool/.branch-t7 /srv/media/pool/.branch-990evo /srv/media/pool/.branch-wdblue_1t`. The pod sees the disk again without a restart. Do not run a library scan while a disk is missing.
- If the pool itself had to be remounted, restart the pod: `kubectl -n media delete pod -l app.kubernetes.io/name=jellyfin`.

### A disk mounted read-only, or btrfs reports errors

btrfs switches a filesystem to read-only when it hits an error it cannot fix: `findmnt /srv/media/t7` (or `990evo`, `wdblue_1t`) shows `ro`, or `media-scrub` / `btrfs device stats` count errors. First rule out a USB drop or a failing disk: `sudo dmesg -T | grep -iE 'btrfs|uas|reset|I/O error' | tail -40`. With I/O errors, copy off what matters before anything else.

Stop Jellyfin first, because its pod keeps the filesystem alive even after the host unmounts it. A check must never run on a disk the kernel still has mounted.

```bash
# sunny
flux suspend helmrelease jellyfin -n media
kubectl -n media scale deploy/jellyfin --replicas=0
kubectl -n media get pods            # wait until the Jellyfin pod is gone
# msi (<disk> is t7, 990evo or wdblue_1t; the UUIDs are in /etc/fstab)
sudo umount /srv/media/pool; sudo umount /srv/media/<disk>
sudo btrfs check --readonly /dev/disk/by-uuid/<uuid>     # changes nothing; read its report before any repair
sudo mount /srv/media/<disk> && sudo btrfs scrub start -B /srv/media/<disk>
sudo btrfs device stats /srv/media/<disk>                # all 0 once healthy; reset with -z after a fix
sudo mount /srv/media/pool
# sunny
kubectl -n media scale deploy/jellyfin --replicas=1
flux resume helmrelease jellyfin -n media
```

Never run `btrfs check --repair` without a copy of the data elsewhere: it can make things worse. A file that `media-verify` lists as tainted is restored from a copy, not repaired in place.

### Grow the pool

Keep the library under about 1.5 TiB so a future 2 x 1 TB backup with snapshots still fits. Past that: replace one disk with a bigger one (add the new disk as a branch, copy the old branch's `data` over, remove the old one) or add another branch ([runbook](../../../runbooks/media-disks.md#add-a-disk-to-the-pool)), and grow the backup the same way.

### Resize

After a week of use, read the Memory and CPU panels on Homelab / Jellyfin and update `resources` in `helmrelease.yaml`.

### Upgrade

Bump the chart `version` and the image `tag@digest` together. `Recreate` means a short outage. The config volume has no backup; for a major version, a copy first is cheap: `kubectl -n media exec deploy/jellyfin -- tar czf - -C / config > jellyfin-config.tgz`.

## Known gaps

- Outside access only for enrolled Cloudflare WARP devices ([`infrastructure/iac/cloudflare`](../../../infrastructure/iac/cloudflare/README.md)).
- No backup of the config volume or the videos yet: one copy of everything. `media-verify` detects a damaged file but nothing can repair it. The backup design (nightly pull, snapshots, taint lists) is in [`scripts/media`](../../../scripts/media/README.md) and needs a backup host.
- Jellyfin exports no session or transcode metrics; the board reads playback from the logs.
- House devices reach the cluster over the Pi's Wi-Fi link, which caps total streaming bandwidth.
