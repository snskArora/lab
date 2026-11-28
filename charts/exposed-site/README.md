# exposed-site chart

One chart for every public website in namespace `exposed-sites`: a hardened nginx Deployment (non-root, read-only root filesystem, no capabilities, only `/tmp` writable), a Service on port 80 and a PodDisruptionBudget. Each site is a HelmRelease in `apps/homelab/exposed_sites/` that sets at least `image.repository` and `image.tag`.

Flux reads the chart straight from this repo (`reconcileStrategy: Revision`), so chart changes apply on push without a version bump.

## Values

| Value | Default | Notes |
|---|---|---|
| `image.repository`, `image.tag` | none | required |
| `image.pullPolicy` | `IfNotPresent` | |
| `replicas` | `2` | spread over nodes |
| `containerPort` | `8080` | nginx-unprivileged |
| `service.port` | `80` | |
| `probes.path` | `/healthz` | readiness and liveness |
| `resources` | 10m CPU / 16Mi requested, 64Mi limit | |
| `tmp.sizeLimit` | `32Mi` | the only writable path |
| `podDisruptionBudget.enabled`, `.minAvailable` | `true`, `1` | only created with more than one replica, so a single replica never blocks a node drain |
| `podSecurityContext` | UID/GID 101, non-root, RuntimeDefault seccomp | |

`values.schema.json` rejects unknown keys, so a typo in a HelmRelease fails loudly instead of being ignored.

## Adding an optional component

1. Add its values to `values.yaml` with a safe default, normally `enabled: false`.
2. Describe them in `values.schema.json`.
3. Add `templates/<component>.yaml` wrapped in `{{- if .Values.<component>.enabled }}`.
4. Check: `helm lint . --set image.repository=x,image.tag=y` and `helm template t . --set image.repository=x,image.tag=y,<component>.enabled=true`.

Sites that don't set it keep rendering exactly as before.
