# lab

GitOps repo for the MicroK8s homelab, applied by Flux.

- [Monitoring](apps/homelab/monitoring/README.md): VictoriaMetrics, exporters, VictoriaLogs + Fluent Bit, Grafana, dashboards from git
- [Airflow](apps/homelab/airflow/README.md): Airflow 3 on LocalExecutor, CNPG metadata DB, DAGs from git
- [Media](apps/homelab/media/README.md): Jellyfin on msi, videos from USB disks, Intel iGPU transcoding
- [Cloudflare](infrastructure/iac/cloudflare/README.md): DNS records and the tunnel as code (Pulumi, Python)
- [Local DNS for devices](runbooks/local-dns-devices.md)
- [Media disks: add videos, checks, disk drops, recovery](runbooks/media-disks.md)
