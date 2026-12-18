from dashlib import Board, RI, bad_if_above

ALIVE = [{"color": "red", "value": None}, {"color": "green", "value": 0.5}]
FREE = [{"color": "red", "value": None}, {"color": "orange", "value": 10}, {"color": "green", "value": 20}]
NS = 'namespace="media"'
POD = 'namespace="media", container="jellyfin"'
DISK = 'node="msi", mountpoint=~"/srv/media/.+"'
POOL = 'node="msi", mountpoint="/srv/media/pool"'
MOUNTS = 'node="msi", mountpoint=~"/srv/media/(t7|990evo|wdblue_1t|pool)"'
MSI = 'node="msi"'
USB = 'node="msi", device=~"sd[a-z]"'
DAY = 86400


def by_disk(expr):
    """Short disk name (t7, 990evo, wdblue_1t, pool) from the mount point, one series per disk."""
    return f'sum by (disk) (label_replace({expr}, "disk", "$1", "mountpoint", "/srv/media/(.+)"))'


def usb(metric):
    """Per-device rate with the drive model from udev, so a renamed sdX is still recognisable."""
    return f"sum by (device, model) (rate({metric}{{{USB}}}[{RI}]) * on(device) group_left(model) node_disk_info{{{USB}}})"

STREAMS = 'controller!~"Videos|Audio|UniversalAudio|DynamicHls|Image"'

dashboard = Board("homelab-jellyfin", "Homelab / Jellyfin",
                  "Jellyfin on msi: health, requests, streaming bandwidth, pod resources, the media disks and playback logs. "
                  "Request metrics come from Jellyfin's built-in /metrics. Jellyfin exports no session or transcode counts, so playback is read from its log.")

dashboard.row("Health")
dashboard.stat("Jellyfin up", f"max(up{{{NS}}}) or vector(0)", thresholds=ALIVE, decimals=0)
dashboard.stat("Intel GPU offered on msi", 'max(kube_node_status_allocatable{node="msi", resource="gpu_intel_com_i915"}) or vector(0)', thresholds=ALIVE, decimals=0,
               desc="What the Intel device plugin registers. 0 means no hardware transcoding, and Jellyfin cannot be scheduled because it requests the GPU.")
dashboard.stat("Requests/s", f"sum(rate(http_requests_received_total{{{NS}}}[5m])) or vector(0)", unit="reqps", color_mode="value", decimals=1)
dashboard.stat("Server errors (24h)", f'sum(increase(http_requests_received_total{{{NS}, code=~"5.."}}[24h])) or vector(0)', thresholds=bad_if_above(1), decimals=0)
dashboard.stat("Media pool free", f"min(node_filesystem_avail_bytes{{{POOL}}} / node_filesystem_size_bytes{{{POOL}}}) * 100", unit="percent", thresholds=FREE, decimals=0,
               desc="Free space in /srv/media/pool (T7 + 990 EVO + WD Blue HDD). New files go to the emptiest disk, so the disks fill evenly. Per disk: Media disks row.")
dashboard.stat("Container restarts (24h)", f"sum(increase(kube_pod_container_status_restarts_total{{{NS}}}[24h])) or vector(0)", thresholds=bad_if_above(1, "orange"), decimals=0)

dashboard.row("Traffic")
dashboard.ts("Pod network (streaming bandwidth)", [(f'sum(rate(container_network_transmit_bytes_total{{{NS}, interface="eth0"}}[{RI}])) * 8', "sent"),
                                                   (f'sum(rate(container_network_receive_bytes_total{{{NS}, interface="eth0"}}[{RI}])) * 8', "received")], unit="bps",
             desc="Everything the pod sends. While videos play this is close to the sum of the stream bitrates.")
dashboard.ts("Requests by status code", [(f"sum by (code) (rate(http_requests_received_total{{{NS}}}[{RI}]))", "{{code}}")], unit="reqps")
dashboard.table("Requests per endpoint (dashboard range)", f"sum by (controller, action) (increase(http_requests_received_total{{{NS}}}[$__range]))",
                [("controller", "Controller"), ("action", "Action")], value_name="Requests", sort=("Requests", True))
dashboard.ts("API latency p95, streams excluded", [(f"histogram_quantile(0.95, sum by (le, controller) (rate(http_request_duration_seconds_bucket{{{NS}, {STREAMS}}}[{RI}])))", "{{controller}}")],
             unit="s", desc="Video, audio and image requests last as long as the transfer, so they are left out.")

dashboard.row("Pod")
dashboard.ts("Memory", [(f"sum(container_memory_working_set_bytes{{{POD}}})", "working set"),
                        (f'max(kube_pod_container_resource_limits{{{POD}, resource="memory"}})', "limit")], unit="bytes",
             desc="Includes FFmpeg, which runs inside the Jellyfin container.")
dashboard.ts("CPU (cores)", [(f"sum(rate(container_cpu_usage_seconds_total{{{POD}}}[{RI}]))", "used"),
                             (f'max(kube_pod_container_resource_limits{{{POD}, resource="cpu"}})', "limit")],
             desc="Hardware transcodes barely use the CPU; a jump here usually means a software transcode (for example burned-in subtitles).")

dashboard.row("Media disks (msi)")
dashboard.stat("Media mounts OK (of 4)", f"count(node_filesystem_device_error{{{MOUNTS}}} == 0) or vector(0)", decimals=0,
               thresholds=[{"color": "red", "value": None}, {"color": "green", "value": 4}],
               desc="T7, 990 EVO, the WD Blue HDD (wdblue_1t) and the mergerfs pool, each mounted and readable. Below 4: a disk dropped or the pool did not mount. The HDD is optional at boot: without it the pool mounts and only its titles are missing. Without the T7 or the 990 EVO the pool does not mount and Jellyfin waits in ContainerCreating. Fix: runbooks/media-disks.md.")
dashboard.stat("Mounted read-only", f"sum(node_filesystem_readonly{{{DISK}}}) or vector(0)", thresholds=bad_if_above(1), decimals=0,
               desc="btrfs turns a disk read-only after an error it cannot fix. Jellyfin still serves; adding files fails. Fix: runbooks/media-disks.md, 'btrfs errors or a disk mounted read-only'.")
dashboard.stat("Tainted files", f"max(media_tainted_files{{{MSI}}})", thresholds=bad_if_above(1), decimals=0,
               desc="Files whose content no longer matches the checksum recorded when they were added, or that btrfs refuses to read (media-verify, Sundays). List: /srv/media/pool/.tainted. No data until node-exporter's textfile collector runs and media-verify has run once.")
dashboard.stat("btrfs errors (last scrub)", f"sum(abs(media_btrfs_errors{{{MSI}}}))", thresholds=bad_if_above(1), decimals=0,
               desc="Error counters of the three disks after the monthly scrub (media-scrub, first Saturday). Not 0: sudo btrfs device stats /srv/media/t7 /srv/media/990evo /srv/media/wdblue_1t.")
dashboard.stat("Last checksum check", f"time() - max(media_verify_last_run_timestamp_seconds{{{MSI}}})", unit="dtdurations",
               thresholds=[{"color": "green", "value": None}, {"color": "red", "value": 8 * DAY}],
               desc="Age of the last media-verify run. It runs weekly; red after 8 days means the timer stopped.")
dashboard.stat("Last scrub", f"time() - max(media_scrub_last_run_timestamp_seconds{{{MSI}}})", unit="dtdurations",
               thresholds=[{"color": "green", "value": None}, {"color": "red", "value": 32 * DAY}],
               desc="Age of the last media-scrub run. It runs monthly; red after 32 days means the timer stopped.")
dashboard.values_table("Space by disk", ("disk", "Disk"),
                       [(by_disk(f"node_filesystem_size_bytes{{{DISK}}} - node_filesystem_avail_bytes{{{DISK}}}"), "Used", "bytes"),
                        (by_disk(f"node_filesystem_avail_bytes{{{DISK}}}"), "Free", "bytes"),
                        (by_disk(f"node_filesystem_size_bytes{{{DISK}}}"), "Size", "bytes"),
                        (by_disk(f"100 - node_filesystem_avail_bytes{{{DISK}}} / node_filesystem_size_bytes{{{DISK}}} * 100"), "Used %", "percent")],
                       gauge="Used %", w=10,
                       desc="pool = the three disks together; that is what Jellyfin and media-add see. Keep the pool under about 80% so a future backup with snapshots fits. "
                            "New files go to the emptiest disk (mergerfs mfs), so a title can be spread over several disks.")
dashboard.ts("USB disk throughput", [(usb("node_disk_read_bytes_total"), "{{device}} {{model}} read"),
                                     (usb("node_disk_written_bytes_total"), "{{device}} {{model}} write")], unit="Bps", w=14,
             desc="sdX names follow plug-in order; the model (from udev) tells the T7, the 990 EVO's enclosure and the WD Blue HDD's enclosure apart.")

dashboard.row("Logs")
dashboard.logs_ts("Log lines by level", 'kubernetes.namespace_name:media | extract "] [<level>] " | stats by (level) count() lines', "{{level}}", w=24, h=6)
dashboard.logs("Playback, transcodes, warnings and errors", "kubernetes.namespace_name:media (Playback or ffmpeg or WRN or ERR or FTL)", h=10,
               desc="Playback start and stop lines name the user, the client and the item; FFmpeg lines show each transcode's command.")
