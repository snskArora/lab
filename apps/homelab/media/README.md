# Media

Jellyfin 12.4 (official chart 3.7.0) in namespace `media`, deployed by Flux from this folder. It serves videos from USB disks attached to msi.

| Piece | Setup |
|---|---|
| UI | https://jellyfin.lab.sanskararora.in on the home network (shared Envoy, wildcard cert, local DNS from k8s-gateway). Jellyfin's own users. No outside access yet |
| Videos | USB disks mounted on msi at `/srv/media/<disk>` (owned by `msi`, read-write) by [`scripts/15-media-disks.sh`](../../../scripts/15-media-disks.sh). Now: `t7` (Samsung T7 SSD, ext4), checked before mounting and read-only on file system errors. `hdd1` (NTFS, SMR) is retired until repaired. NTFS disks also get `media-mount-fallback@<disk>.service`, which mounts a dirty volume read-only. Only the served folders (`volumes` in `helmrelease.yaml`) reach the pod, each read-only at the same path under `/media/<disk>/` |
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
3. Open https://jellyfin.lab.sanskararora.in and run the wizard: admin user, then libraries on the served folders (the `mountPath`s in `helmrelease.yaml`). Turn on "Real time monitoring" in each library so new files show up without a scan.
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

From any machine with SSH access to msi:

```bash
rsync -rt --progress <files> msi@10.10.1.10:/srv/media/t7/<folder>/
```

- `-rt`, not `-a`: new files get msi's normal owner and permissions, which Jellyfin can read. Permissions copied from elsewhere might not be.
- Jellyfin picks new files up through real-time monitoring; otherwise Dashboard → Libraries → Scan All Libraries.

### Unplug the disk safely

```bash
flux suspend helmrelease jellyfin -n media
kubectl -n media scale deploy/jellyfin --replicas=0
# on msi
sudo umount /srv/media/t7
```

Back: plug in, `sudo systemctl start srv-media-t7.mount` on msi, `kubectl -n media scale deploy/jellyfin --replicas=1`, `flux resume helmrelease jellyfin -n media`.

Mount through `systemctl start srv-media-<disk>.mount`, not plain `mount`: only systemd runs the ext4 check first (and the NTFS read-only fallback).

### Disk missing after a reboot or a loose cable

- The pod stays in `ContainerCreating` with a hostPath "is not a directory" event: by design, so Jellyfin never scans empty folders and drops the library.
- On msi: plug in, `sudo systemctl start srv-media-t7.mount`, then `kubectl -n media delete pod -l app.kubernetes.io/name=jellyfin`.
- If the disk dropped while Jellyfin was running, do the same; the pod keeps the dead mount until it restarts. Do not run a library scan while the disk is missing.

### Disk mounted read-only, or ext4 will not mount

The board's "Mounted read-only" tile is red and `findmnt /srv/media/t7` shows `ro`, or the mount fails its check. First rule out a USB drop or a failing disk: `sudo dmesg -T | tail -40`. With I/O errors, copy off what matters before any repair.

Stop Jellyfin first, because its pod keeps the filesystem alive even after the host unmounts it. A repair must never touch a disk the kernel still has mounted.

```bash
# sunny
flux suspend helmrelease jellyfin -n media
kubectl -n media scale deploy/jellyfin --replicas=0
kubectl -n media get pods            # wait until the Jellyfin pod is gone
# msi
findmnt /srv/media/t7 && sudo umount /srv/media/t7
sudo e2fsck -fn /dev/disk/by-uuid/<uuid>     # check only, changes nothing
sudo e2fsck -f /dev/disk/by-uuid/<uuid>      # repair, asks before each fix
sudo systemctl reset-failed srv-media-t7.mount
sudo systemctl start srv-media-t7.mount
findmnt /srv/media/t7                # rw
# sunny
kubectl -n media scale deploy/jellyfin --replicas=1
flux resume helmrelease jellyfin -n media
```

### NTFS disk is dirty (hdd1, if it comes back)

ntfs3 refuses read-write on a dirty volume (a drop while mounted, or Windows Fast Startup / hibernation), and the fallback mounts it read-only (`journalctl -t media-disks`). Stop Jellyfin and unmount as above. Back up anything irreplaceable, then repair with `chkdsk X: /f` on Windows; it is the only full NTFS check. `ntfsfix -d` (package `ntfs-3g`) is the fallback: it clears the flag, empties the journal, and can overwrite the backup records (`$MFTMirr`). Its `-n` dry run changes nothing, so it ends in `Remount failed` whenever those records differ. Then start the disk's mount unit with `systemctl`.

### Add the second disk

1. Plug it in; on msi `sudo blkid` gives its UUID.
2. In `scripts/15-media-disks.sh`: add `"<disk>=ext4:<UUID>"` (or `ntfs:`) to `DISKS` and its folders to `SERVED`. Run the plan, then `--apply`.
3. In `helmrelease.yaml`: one `hostPath` volume and one read-only mount at `/media/<disk>/<folder>` per folder. Push.
4. Add the folders to libraries in Jellyfin.

### Resize

After a week of use, read the Memory and CPU panels on Homelab / Jellyfin and update `resources` in `helmrelease.yaml`.

### Upgrade

Bump the chart `version` and the image `tag@digest` together. `Recreate` means a short outage. The config volume has no backup; for a major version, a copy first is cheap: `kubectl -n media exec deploy/jellyfin -- tar czf - -C / config > jellyfin-config.tgz`.

## Known gaps

- Home network only; outside access is a later phase.
- No backup of the config volume or the videos; no RAID.
- Jellyfin exports no session or transcode metrics; the board reads playback from the logs.
- House devices reach the cluster over the Pi's Wi-Fi link, which caps total streaming bandwidth.
