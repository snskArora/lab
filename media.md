# Media (Jellyfin)

Every Jellyfin decision and implementation decision lives here, not in `decision.md` or `pad.md` (user: "dont add jeyyfin things in regualr lab md files, create a new media.md ... just one consolidated jellyfin file"). Gitignored. The committed docs are `apps/homelab/media/README.md` (what it is + runbook).

## Requirements (user, 2026-11-29)

- Disk: one USB enclosure on msi now, maybe direct SATA later. NTFS, 931.5 GB, ~75% used, ~650 GB of videos in about 3 folders to serve. Keep the data; reformatting is possible but costly.
- Second disk: has data to sort and 3 partitions, so suspended. Added in the coming months through another enclosure; Jellyfin will then serve from both.
- No RAID now (maybe later), no backup.
- Viewers: the user and friends, at home first; outside access is phase 2 (user: "outside as a second phase is acceptable, and we wil do exactly that").
- Clients: PC, Android phone, iPhone (lower), Android TV (lowest). Kodi out for now.
- Content: mostly 1080p, a few 4K, mixed codecs and containers. Usually 1–2 streams, peak 5–6.
- Read only; write access only if a use case appears.
- Jellyfin's own users now, Ory later. Helm. Metrics plus a Grafana dashboard.
- msi facts: i5-12450H (Intel UHD, Alder Lake-P GT1, i915 driver), RTX 2050 on nouveau with no NVIDIA driver, 14 GiB RAM, `/media/hdd1` mounted by hand (`ro`, ntfs3, not in fstab), 195 GiB free on `/var/lib/local-path`, ~70 GiB free on `/`.

## Decisions

### 2026-11-29 — Mounting the disk on msi (user: "rec")

Context: the disk was mounted by hand, so it would not come back after a reboot.

Chosen: **fstab entry by UUID, ntfs3, at `/srv/media/<disk>`**, with `nofail` so a missing disk cannot block boot, and the empty mountpoint made immutable (the Episode 13 local-path trick). Applied by `scripts/15-media-disks.sh` (plan by default, `--apply` to change).

Alternatives:
- fstab at boot (chosen)
  - Pros: plain and predictable; same pattern as `/var/lib/local-path`.
  - Cons: a disk plugged in after boot needs a manual `mount`.
- fstab plus `x-systemd.automount`
  - Pros: a disk plugged in after boot appears on first access.
  - Cons: spin-up pause on first access; one more systemd behaviour to reason about.

Reasoning: the disk stays plugged in; predictability wins over hot-plug convenience.

### 2026-11-29 — How Jellyfin sees the videos (user: "rec")

Chosen: **one read-only hostPath volume per served folder, type `Directory`**.

Alternatives:
- Per-folder hostPath (chosen)
  - Pros: when the disk is not mounted the folders do not exist, so the pod refuses to start instead of scanning empty folders and dropping the library. Jellyfin never sees the other ~50 GB on the disk.
  - Cons: one volume and one mount per folder in the HelmRelease.
- Static local PV + PVC per folder, pinned to msi
  - Pros: more Kubernetes-native.
  - Cons: two objects per folder, same behaviour.
- Whole disk in one mount
  - Pros: simplest.
  - Cons: Jellyfin (and its admin) can browse the whole disk; the mountpoint always exists, so an unmounted disk does not stop the pod.

### 2026-11-29 — Transcoding (user: "3 A rec", after asking "RTX can be faster and more reliable for encoding than igpu ... explain the risks")

Chosen: **Intel iGPU through Intel's GPU device plugin; RTX only later, if a 4K HDR test shows the iGPU cannot keep up.**

Alternatives:
- iGPU via device plugin (chosen)
  - Pros: driver is in the kernel (nothing to rebuild); no host changes; pod gets the GPU without being privileged; no session cap; H.264/HEVC incl. 10-bit encode, AV1 decode.
  - Cons: one more component (small DaemonSet); 48-EU GT1 is weakest at 4K HDR tone mapping.
- iGPU via privileged pod mounting `/dev/dri`
  - Pros: no extra component.
  - Cons: privileged pod is effectively root on msi; poor fit for something friends reach from outside in phase 2.
- RTX 2050 (NVENC)
  - Pros: tone mapping on its own cores with 4 GB VRAM.
  - Cons: out-of-tree driver on the control-plane node, rebuilt on every kernel update (a failed rebuild leaves Jellyfin Pending); nouveau blocklist and reboots of msi (control plane down while it restarts, again on driver upgrades); Secure Boot key enrolment at the keyboard if Secure Boot is on; MicroK8s NVIDIA add-on = GPU operator (~6–8 pods, a few hundred MiB, a DaemonSet on dell, rewrites containerd config); dGPU kept awake (power, heat on the control-plane laptop); 8 concurrent encode sessions cap; 4 GB VRAM shared by all sessions.
- CPU only
  - Pros: no setup.
  - Cons: about 1–2 1080p transcodes, competing with the control plane; below the 5–6 peak.

Reasoning: same encoder class for this workload; the RTX's reliability is limited by its driver stack, which is the riskier part on a Linux server. The iGPU path is reversible and cheap; measure before taking on the driver.

### 2026-11-29 — Home access (user: "4 A rec", after "I am concerend about envoy bottlenecking on it, what about metlablb stablaone service ... delve into this more")

Measured before deciding:
- House devices reach the cluster through the Pi's Wi-Fi link (Archer → Pi over Wi-Fi → switch → msi; sunny's route `10.10.1.10 via 192.168.0.1 dev wlp3s0`). A MetalLB IP sits behind the same Pi, so it does not change the path. 1080p is ~8–20 Mbit/s, 4K direct play 40–80+ Mbit/s; 5–6 streams with some 4K may exceed that link.
- Envoy: one pod, requests 100m/512Mi, no CPU limit, Service `externalTrafficPolicy: Local` (no extra hop), streams without buffering.
- Envoy routes had no timeout set: the default 15s per response would cut direct play (one long response per file).

Chosen: **shared Envoy at `https://jellyfin.lab.sanskararora.in`, with `timeouts.request: 0s` on Jellyfin's route only.**

Alternatives:
- Shared Envoy + timeout off (chosen)
  - Pros: nothing new to run; wildcard cert reused; Envoy reloads renewed certs itself.
  - Cons: an Envoy restart blips every stream along with the other home tools.
- Dedicated Gateway (own Envoy pods, MetalLB 10.10.10.4, cert-manager cert)
  - Pros: isolated from the other tools; phase 2 could attach to it alone.
  - Cons: one more Envoy pod (~170 MiB measured earlier); a Pulumi DNS record `jellyfin.lab` → 10.10.10.4 overriding the wildcard.
- MetalLB IP straight to Jellyfin, Jellyfin serving HTTPS on 8920
  - Pros: no proxy.
  - Cons: certificate as PKCS#12, read only at startup: every renewal (~60 days) needs a restart that cuts streams, or HTTPS breaks at expiry; cert settings live in Jellyfin's config, not git.
- MetalLB IP, plain HTTP
  - Pros: simplest.
  - Cons: logins cross the shared house Wi-Fi unencrypted; apps warn.

Reasoning: Envoy is not the bottleneck; the Pi's Wi-Fi link is, and every option shares it. Fixes for that are a cable Archer → Pi (USB Ethernet, as for the Dell) or per-user bitrate limits in Jellyfin, decided after the throughput measurement.

### 2026-11-29 — Adding new videos (user: "rec"; their question: "if nothing we can figure out then over network using scp or something")

Chosen: **rsync over SSH to msi.** The disk is writable on msi; Jellyfin's view stays read-only.

Alternatives:
- rsync over SSH (chosen)
  - Pros: nothing new runs or is exposed; resumable; Jellyfin notices new files itself.
  - Cons: terminal only; the disk is writable from msi.
- Read-only on msi too, remount rw only while copying
  - Pros: read-only almost all the time.
  - Cons: two extra commands per copy; forgetting the second leaves it writable.
- Web upload app in the cluster (e.g. File Browser), home only, own login
  - Pros: drag and drop from any PC or phone.
  - Cons: another app with write access to the videos.
- Samba share
  - Pros: native in file managers.
  - Cons: awkward from phones; also needs write access.

### 2026-11-29 — Jellyfin data and housekeeping (user: "rec, ok")

Chosen, as proposed:
- Namespace `media` (room for related apps; alternative `jellyfin`).
- Config and database: 10 GiB PVC on local-path, no backup (chart default 5 GiB is tight once artwork for ~650 GB is fetched).
- Transcode scratch: 20 GiB PVC on local-path (alternative: emptyDir on the ~70 GiB root disk).
- Upgrades: `Recreate`, so two pods never open the SQLite database at once (chart default is RollingUpdate).
- A CPU limit (msi runs the control plane); memory sized from the first week of real use, as for Airflow.
- Image pinned by tag and digest. Chart 3.7.0, Jellyfin 12.4.

### 2026-11-29 — Metrics and dashboard (user: "rec")

Chosen: **Jellyfin's built-in metrics, scraped through the lab's `prometheus.io/scrape` annotations, and a "Homelab / Jellyfin" board** (requests and errors, CPU and memory, network throughput ≈ streaming bandwidth, media disk free space and I/O, a playback log panel from VictoriaLogs).

Alternative: the same plus a community exporter reading sessions and transcodes from Jellyfin's API with an API key. More insight, but third-party code and another secret; add later if the board feels blind.

### 2026-11-29 — Where the Jellyfin docs live (user: "dont add jeyyfin things in regualr lab md files ..." then "lets add a README as well so two md files REDME has its stuff and runbook section which get commited")

Chosen: **two files.** `media.md` at the lab root, gitignored, for decisions and implementation decisions. `apps/homelab/media/README.md`, committed, for what it is plus the runbook. The root README only links to the media README, as it does for every module.

Alternatives:
- `media.md` gitignored only: private, but nothing about the app in git.
- `apps/homelab/media/media.md` committed, replacing the README: one file, but the decision history becomes public.

### 2026-11-29 — Served folders (user: "i only want to expose: 1. mvs, 2. wbs, 3. videos, 4. prog/PageMaker 7.0/Locker/")

Chosen: **`mvs`, `wbs`, `videos` and `prog/PageMaker 7.0/Locker` on hdd1.** The rest of the disk (`pics`, `pics_yr1`, `usrs`, the rest of `prog`, `System Volume Information`, a stray text file) never reaches the pod.

Notes: the user was told beforehand that the folder names appear in the public lab repo (hostPath paths in `helmrelease.yaml` and `SERVED` in the script). Each folder is mounted at the same path relative to the disk (`/media/hdd1/prog/PageMaker 7.0/Locker`), so a path on msi and its path in Jellyfin always match.

### 2026-11-29 — File ownership on msi (user: "2 rec")

Context: decision 1 said the mount would be owned by root, while decision 5 copies new videos in with rsync as `msi`. The two contradicted each other.

Chosen: **owned by `msi` (uid/gid 1000), readable by everyone** (files 644, directories 755 through the mount options).

Alternatives:
- Owned by `msi` (chosen)
  - Pros: rsync as `msi` works with no extra setup.
  - Cons: anything running as `msi` can change or delete the videos; `msi` already has sudo, so the other options do not really protect against it.
- Owned by root
  - Pros: no ordinary process can write.
  - Cons: copies need `rsync --rsync-path="sudo rsync"` plus a passwordless sudo rule for rsync, which is effectively root anyway.
- Dedicated `media` group with write, `msi` added
  - Pros: other accounts can be given write later.
  - Cons: same as the chosen option today, with more setup.

Notes: Jellyfin also runs as uid 1000, but cannot write: every served folder is a read-only mount in the pod.

### 2026-11-29 — Clearing the dirty flag on hdd1 (user: "B")

Context: the first `--apply` failed at the mount; `dmesg`: `ntfs3(sda1): volume is dirty and "force" flag is not set!`. ntfs3 refuses a read-write mount of a dirty volume. This corrects Claude's earlier claim (in the README and script) that it mounts read-only with a warning. It also explains the read-only hand mount. The user needs write access for copying in over the network.

Chosen: **`ntfsfix -d` on msi** (package `ntfs-3g`, not installed before), run by the user.

Alternatives:
- `ntfsfix -d` (chosen)
  - Pros: no Windows machine needed; done on msi in a minute.
  - Cons: clears the flag and fixes only basic problems; not a full check.
- `chkdsk /f` on a Windows machine
  - Pros: the only real NTFS repair tool.
  - Cons: needs a Windows machine and moving the disk.
- `force` mount option
  - Pros: no tool at all.
  - Cons: mounts read-write every time without any check; real damage would grow silently. Rejected outright.

### 2026-11-29 — When the disk is dirty again (user: "2")

Context: with the disk mounted read-write, an unplug or enclosure power loss sets the flag again, and the next mount is refused, so the disk is simply not mounted and Jellyfin waits.

Chosen: **automatic read-only fallback.** Jellyfin keeps serving; only copying in fails until the flag is cleared.

Alternatives:
- Read-only fallback (chosen)
  - Pros: Jellyfin stays up through a dirty volume.
  - Cons: one more host component (a systemd service and a drop-in, installed by the script).
- Runbook only
  - Pros: nothing new on the host; a disconnect already needs a manual remount.
  - Cons: Jellyfin is down until someone notices; no alerting yet.

### 2026-12-01 — The T7 replaces hdd1 (user: "lets just replace the hdd1 with T7, we will repair hdd1 later", then "all rec")

Context: on 2026-11-30 at 21:35 UTC, hdd1's USB enclosure (JMicron `152d:0578`) dropped and came back as `sdb` while `Anime` was being copied. The cause is unknown: no `uas` errors beforehand, SMART clean. NTFS is dirty again, and `$MFTMirr` records 0 and 3 do not match `$MFT`. hdd1 mounts read-only with every top-level folder visible. It is also an SMR drive (WD10SPZX), which may explain the slow copies. The T7 was empty apart from 27 MB, which the user agreed to erase, and its exFAT had not been cleanly unmounted.

Chosen: **ext4; a permanent disk named `t7`; everything copied except `System Volume Information` and the Recycle Bin; the same four served folders.** `Anime` is copied but not served yet (user: "will add later").

Alternatives:
- File system
  - ext4 (chosen): journaled, usually recovers after a drop, full repair tool on Linux / erases the T7, not readable on Windows or macOS without extra software.
  - exFAT: nothing erased, readable everywhere / no journal, and Linux mounts it read-write after an unclean unmount, so damage can go unnoticed.
- Role
  - Permanent `t7` at `/srv/media/t7` (chosen): accurate names, hdd1 can return alongside it / libraries need new paths, and some watch history may be lost.
  - Stand-in at `/srv/media/hdd1`: paths and watch history should carry over / misleading name, new files must be copied back later.
- What to copy
  - Everything (chosen): a second copy of all files before hdd1 is repaired / takes hours.
  - Served folders only: smaller / photos and `usrs` would exist only on hdd1.

Notes: hdd1 stays read-only as the second copy until it is repaired (backup first; `chkdsk` preferred, as it was being written to during the drop). After that, the T7 may hold the only good copy, so irreplaceable files need a third. The user will fix any damaged `Anime` files later.

### 2026-12-01 — Copy only `prog` for now (user: "just copy over prog fodler entirely rest just create the same folder ... i want prog up and running asap"; changes the copy scope and rollout above)

Chosen: **copy all of `prog` (53 GB); create `mvs`, `wbs` and `videos` as empty folders so the pod can start. Start Jellyfin once the copy exits 0 with no disk errors, and run the checksum comparison afterwards.**

Alternatives:
- Copy and verify everything first (the earlier plan): a full second copy before going live / hours of downtime.
- Serve only `prog/PageMaker 7.0/Locker` for now: no empty folders for a scan to find / needs a second Helm and script change later.

Notes: everything else, including the photos, `usrs` and `Anime`, still exists only on hdd1 as far as we know, so hdd1 must not be repaired, written to or erased. A scan could remove library entries for the empty folders: back up Jellyfin's config first, turn off the scheduled scan, leave those library paths alone, and scan only the Locker library until the rest is copied.

### 2026-11-29 — Out of scope for now

- Second disk: one more line in the script and one more volume per folder (runbook in the README).
- Phase 2, outside access: compare Tailscale and port forwarding (needs the Archer WAN IP vs `ifconfig.me` CGNAT check). Cloudflare stays ruled out: its CDN/Tunnel terms forbid serving video on Free/Pro/Business without Stream.
- Ory single sign-on.
- RAID and backup.

## Implementation decisions

| Item | Chosen | Alternatives | Reasoning / notes |
|---|---|---|---|
| Intel plugin install | **Upstream kustomize `deployments/gpu_plugin` from a Flux GitRepository at tag v0.37.2**, patched by the Flux Kustomization (`infrastructure/controllers/intel-gpu-plugin.yaml`) | Intel device plugins operator (Helm; operator + CRDs + webhook, wants NFD); vendoring the YAML into lab | One DaemonSet, no operator. Same pattern as local-path-provisioner. In the controllers layer, so the GPU resource exists before the apps layer. |
| Plugin version | **0.37.2** (released 2026-11-26) | 0.37.1 (2026-10-02) | Patch release fixing GPU plugin bugs, incl. devices stuck after unbind/bind. Only 3 days old when pinned; image pinned by digest. |
| Plugin placement | **msi only** (`nodeSelector kubernetes.io/hostname: msi`) | every amd64 node (upstream default) | Jellyfin is pinned to msi; dell's GPU is unknown and unused; saves ~45 MiB there. |
| Kubelet socket path | **`/var/snap/microk8s/common/var/lib/kubelet/device-plugins`** (patched) | upstream `/var/lib/kubelet/device-plugins` | MicroK8s runs kubelet with `--root-dir` under the snap; with the upstream path the plugin never registers. Verify after deploy: msi allocatable shows `gpu.intel.com/i915: 1`. |
| GPU hand-over | plugin as shipped (classic device mapping + CDI) | — | containerd 2.1.6 has CDI on; the plugin also returns the classic DeviceSpecs, so either path works. |
| Jellyfin user | **uid/gid 1000, non-root, all capabilities dropped, no privilege escalation, seccomp RuntimeDefault, msi's `render` gid as a supplemental group** | chart default (root, no restrictions) | Phase 2 exposes it to friends outside; the render group is all it needs for the GPU. local-path dirs are 0777, so PVCs are writable. |
| Read-only root filesystem | **not set** | read-only root + emptyDirs for every path Jellyfin/FFmpeg/fontconfig writes | Unknown write paths; revisit if wanted. |
| Media layout in the pod | **chart's `media` volume disabled (emptyDir at `/media`, writable so the runtime can create mountpoints), each folder read-only at the same path under `/media/<disk>/`** | chart `media` as hostPath (whole disk, rejected in the decision above); short names for nested folders (e.g. `/media/hdd1/locker`) | A read-only parent mount would stop the runtime creating the nested mountpoints. `<disk>` in the path keeps the second disk's folders apart. Same relative path, so msi paths and Jellyfin paths match. Volume names `hdd1-<last folder>` (lowercase). |
| Route | **separate `httproute.yaml`** (as Airflow) | chart `httpRoute` values | The chart's template cannot express `timeouts`. No `sectionName`, like Airflow: it binds to the `https` listener by hostname. Local DNS comes from k8s-gateway reading the route. |
| Resources | **requests 500m / 1Gi; limits 4 CPU (of 12 threads), 4Gi memory, `gpu.intel.com/i915: 1`** | — | Starting point; resize around 2026-12-06 from the board's Memory and CPU panels. FFmpeg runs inside the container, so its memory counts. |
| Published URL | **`JELLYFIN_PublishedServerUrl=https://jellyfin.lab.sanskararora.in`** | unset | What Jellyfin advertises to clients that discover it. |
| Metrics switch | **chart `metrics.enabled`** (postStart hook flips `EnableMetrics` in `system.xml`); scraped by annotations, no ServiceMonitor | ServiceMonitor (no Prometheus operator here) | Jellyfin reads `system.xml` at startup, so metrics appear after the first pod restart (runbook step). |
| Mount options | **type `ntfs3`, `rw,noatime,uid=1000,gid=1000,fmask=133,dmask=022,windows_names,nofail,x-systemd.device-timeout=30s`, pass 0** | `ntfs-3g` (FUSE, slower); `umask=022` (every file executable); `acl` | ntfs3 is in the kernel and already in use. The type must say `ntfs3`: since kernel 6.9, ntfs3 also answers to the legacy `ntfs` type and mounts it read-only, which is likely why the hand mount showed `ntfs` and `ro`. `fmask`/`dmask` give files 644 and directories 755. `windows_names` refuses file names Windows cannot open, since the disk may go back to a Windows machine. `noatime`: reads cause no writes. No fsck for NTFS. |
| Script checks | **plan mode checks the served folders on the current (hand) mount** | check only after `--apply` | A typo in a folder name shows before anything changes, not as a pod stuck in ContainerCreating. Tested with stub commands (plan, apply, missing folder, bad args). |
| Copy command | **`rsync -rt`** in the README | `rsync -a` | The mount fixes owner and permissions for every file, so `-a`'s chown/chmod only produce errors. |
| Read-only fallback | **`OnFailure=media-mount-fallback@<disk>.service` drop-in on the fstab-generated `srv-media-<disk>.mount`; the template service runs `mount -o ro /srv/media/%i` and logs a warning (`journalctl -t media-disks`)** | `noauto` in fstab plus a custom service trying rw then ro; a udev rule | Reuses systemd's wait for the USB device and the fstab options (`-o ro` overrides `rw`). A missing device fails the mount as a dependency, which does not trigger OnFailure, so the fallback only runs when the disk is there. Both files written by the script, compared before writing, so re-runs are no-ops. |
| How to mount | **`systemctl start srv-media-<disk>.mount`** in the script and the runbook | plain `mount` | Plain `mount` bypasses systemd, so a refusal would not trigger the fallback. The script waits up to 10 s for the fallback after a failed start. |
| ntfsfix with Jellyfin running | **runbook stops Jellyfin first** (suspend the HelmRelease, scale to 0) | unmount only | The pod's read-only bind mounts keep the filesystem alive after the host unmount, while `ntfsfix` only looks at the host's mount table, so it would write to a disk the kernel still has mounted. |
| Board | **"Mounted read-only" tile** (`node_filesystem_readonly` on `/srv/media/*`) in the Media disks row | log panel only | Shows the fallback at a glance; the row's other two panels narrowed to fit. |
| Hand mount | **script unmounts the old `/media/hdd1` mount** before mounting at `/srv/media/hdd1` | leave both | One mount per device; `/media/hdd1` stays as an empty directory. |
| Dashboard | **`homelab-jellyfin.py`** (dashlib), Homelab folder | vendor a community Jellyfin board | Community boards target exporters we do not run. Label names `controller`/`action` on `http_requests_received_total` assumed from prometheus-net; check with `11-dashboards.py --live homelab-jellyfin` after deploy. |
| T7 setup (2026-12-01) | **`DISKS` entries are now `<name>=<type>:<UUID>`; the ext4 UUID `29cb6230-3f75-42dd-9e3b-20f6bfa2e04a` is set at format time with `mkfs.ext4 -U`; root owned by 1000:1000; no reserved blocks; partition type 83** | let `mkfs` choose the UUID and edit the script afterwards | Script and commit can be ready before formatting. Type 83 stops Windows treating the partition as exFAT. Reserved blocks (5%, ~46 GB) are no use on a data disk. |
| ext4 mount | **`rw,noatime,nosuid,nodev,errors=remount-ro,nofail,x-systemd.device-timeout=30s`, fsck pass 2** | pass 0 (no check); the read-only fallback for ext4 too | Checked before mounting. If that fails, the disk stays unmounted and Jellyfin waits. The fallback is NTFS-only, as it would mount an ext4 disk that just failed its check. |
| hdd1 in the script | **removed from `DISKS`; NTFS support kept; its fstab line is removed by hand** | keep the entry; delete NTFS support | The script would otherwise unmount the read-only copy source and mount hdd1 read-write. NTFS support is needed if hdd1 returns. |
| Rollout | **script copied to msi with `scp`; commit pushed only after the copy is verified** | push first and `git pull` on msi | An early push could start Jellyfin on a half-copied disk. |

## Open items

- From the user (2026-11-29): disk UUID `CAFC773BFC7720BD`, msi `render` gid 991, `msi` uid/gid 1000.
- T7 (2026-12-01): hdd1 fstab line retired, T7 formatted and mounted (user ran steps 1 to 4). Next: copy `prog`, push, switch only the Locker library to `/media/t7/...`, verify `prog`. Later: copy and verify the rest, switch the other libraries, turn the scheduled scan back on; add `Anime`, repair hdd1, find the cause of the USB drop. Unconfirmed: whether 7.1 MB is right for `pics`.
- History, msi after the failed first `--apply` (2026-11-29): hand mount at `/media/hdd1` removed, `/srv/media/hdd1` created and immutable, fstab line added (backup `/etc/fstab.pre-media`), disk not mounted. Next: `ntfsfix -d`, then the new script's `--apply` (installs the fallback, mounts through systemd).
- After deploy: msi allocatable shows the GPU; `/dev/dri` inside the pod (which `renderD*` is Intel); Envoy config_dump shows `timeout: 0s` on the Jellyfin route; metrics after the first restart; `--live` board check; throughput test: `curl -o /dev/null -w "%{speed_download}"` on a large video through https://jellyfin.lab.sanskararora.in from a house device (measures the real path Wi-Fi → Pi → Envoy → Jellyfin → USB disk; replaces the iperf3 pod: no iperf3 on sunny, and this needs no temporary pods); 4K HDR transcode test.
- Around 2026-12-06: resize memory and CPU.
