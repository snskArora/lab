# lab

GitOps++ repo for the MicroK8s homelab, applied by Flux.

- [Monitoring](apps/homelab/monitoring/README.md): VictoriaMetrics, exporters, VictoriaLogs + Fluent Bit, Grafana, dashboards from git
- [Single sign-on](apps/homelab/ory/README.md): Ory Kratos, Hydra and Keto on `auth.sanskararora.in`; guides: [connect an app](runbooks/sso-connect-an-app.md), [people and roles](runbooks/sso-users-and-roles.md), [secrets](runbooks/sso-secrets.md), [narrow metrics and logs views](runbooks/sso-vmauth-rules.md), [rollback, rebuild, housekeeping](runbooks/sso-operations.md)
- [Airflow](apps/homelab/airflow/README.md): Airflow 3 on LocalExecutor, CNPG metadata DB, DAGs from git
- [koshpal](apps/homelab/koshpal/README.md): our own git forge on `koshpal.sanskararora.in`
- [Media](apps/homelab/media/README.md): Jellyfin on msi, videos from USB disks, Intel iGPU transcoding
- [Cloudflare](infrastructure/iac/cloudflare/README.md): DNS records and the tunnel as code (Pulumi, Python)
- [Local DNS for devices](runbooks/local-dns-devices.md)
- [Media disks: add videos, checks, disk drops, recovery](runbooks/media-disks.md)
