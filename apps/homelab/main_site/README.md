# Main site (sanskararora.in)

The public website: a static Astro build baked into an unprivileged nginx image by the `my_site` repo's CI (`ghcr.io/snskarora/my_site/main_site`). Two replicas in namespace `main-site`, read-only root filesystem, only `/tmp` writable. Full documentation is in the `my_site` repo (`wiki.md`).

| File | What it is |
|---|---|
| [namespace.yaml](namespace.yaml) | Namespace `main-site` |
| [deployment.yaml](deployment.yaml) | Deployment (2 replicas, spread over nodes), Service `main-site:80`, PodDisruptionBudget |
| [image-automation.yaml](image-automation.yaml) | Not listed in kustomization.yaml yet. ImageRepository, ImagePolicy and ImageUpdateAutomation for automatic deploys |
| [receiver.yaml](receiver.yaml) | Not listed in kustomization.yaml yet. Flux Receiver the CI calls after pushing an image |

## Deploying a new build

The image tag in `deployment.yaml` is pinned. Every push to `my_site` `main` and every vault sync makes CI push `ghcr.io/snskarora/my_site/main_site:<yyyymmddHHMMSS>-<sha7>`. To deploy the newest one:

```sh
t=$(curl -s "https://ghcr.io/token?scope=repository:snskarora/my_site/main_site:pull" | jq -r .token)
TAG=$(curl -s -H "Authorization: Bearer $t" https://ghcr.io/v2/snskarora/my_site/main_site/tags/list | jq -r '[.tags[] | select(test("^[0-9]{14}-[0-9a-f]{7}$"))] | max')
sed -i "s|my_site/main_site:.*|my_site/main_site:$TAG|" apps/homelab/main_site/deployment.yaml
```

Commit and push; Flux rolls it out. Then purge the Cloudflare cache (Caching → Configuration → Purge Everything) so edited images and scripts show up.

## Routing (tunnel hostnames in `infrastructure/iac/cloudflare/Pulumi.lab.yaml`)

| Hostname | Service |
|---|---|
| `sanskararora.in` | `http://main-site.main-site.svc.cluster.local:80` |
| `www.sanskararora.in` | same (a Cloudflare redirect rule sends it to the apex first) |

## Automatic deploys (later)

To let Flux deploy new images on its own (option A in the `my_site` repo's `pad.md` P30): install the image controllers (`flux bootstrap ... --components-extra=image-reflector-controller,image-automation-controller`), run `scripts/13-site-secrets.sh` and add the printed public key to this repo as a deploy key with write access, add the marker `# {"$imagepolicy": "flux-system:main-site"}` after the image line in `deployment.yaml`, list `image-automation.yaml` and `receiver.yaml` in `kustomization.yaml`, and route `hooks.sanskararora.in` (path `^/hook/`) to `http://webhook-receiver.flux-system.svc.cluster.local:80` behind a Cloudflare Access service token.
