from dashlib import Board, RI, bad_if_above

ALIVE = [{"color": "red", "value": None}, {"color": "green", "value": 0.5}]
FREE = [{"color": "red", "value": None}, {"color": "orange", "value": 10}, {"color": "green", "value": 20}]
NS = 'namespace="media"'
POD = 'namespace="media", container="jellyfin"'
DISK = 'node="msi", mountpoint=~"/srv/media/.+"'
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
dashboard.stat("Media disk free (lowest)", f"min(node_filesystem_avail_bytes{{{DISK}}} / node_filesystem_size_bytes{{{DISK}}}) * 100", unit="percent", thresholds=FREE, decimals=0)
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
dashboard.stat("Mounted read-only", f"sum(node_filesystem_readonly{{{DISK}}}) or vector(0)", thresholds=bad_if_above(1), decimals=0, w=4, h=8,
               desc="Disks that turned read-only: ext4 after file system errors, or NTFS through the fallback for a dirty volume. Jellyfin still serves; copying in fails. Fix: media README, 'Disk mounted read-only'.")
dashboard.bars("Space used", f"100 - node_filesystem_avail_bytes{{{DISK}}} / node_filesystem_size_bytes{{{DISK}}} * 100", "{{mountpoint}}", maxv=100, w=6)
dashboard.ts("USB disk throughput", [(f'sum by (device) (rate(node_disk_read_bytes_total{{node="msi", device=~"sd[a-z]"}}[{RI}]))', "{{device}} read"),
                                     (f'sum by (device) (rate(node_disk_written_bytes_total{{node="msi", device=~"sd[a-z]"}}[{RI}]))', "{{device}} write")], unit="Bps", w=14,
             desc="Device names follow plug-in order; after adding a disk, match them to mount points with lsblk on msi.")

dashboard.row("Logs")
dashboard.logs_ts("Log lines by level", 'kubernetes.namespace_name:media | extract "] [<level>] " | stats by (level) count() lines', "{{level}}", w=24, h=6)
dashboard.logs("Playback, transcodes, warnings and errors", "kubernetes.namespace_name:media (Playback or ffmpeg or WRN or ERR or FTL)", h=10,
               desc="Playback start and stop lines name the user, the client and the item; FFmpeg lines show each transcode's command.")
