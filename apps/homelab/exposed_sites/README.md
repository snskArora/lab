# Exposed sites

Every public website, in namespace `exposed-sites`, each installed from the shared chart [`charts/exposed-site`](../../../charts/exposed-site/README.md). Full documentation of the sites is in the `my_site` repo (`wiki.md`).

| Site | HelmRelease | Image | Hostnames |
|---|---|---|---|
| Main site | [main_site.yaml](main_site.yaml) (`main-site`) | `ghcr.io/snskarora/my_site/main_site` | `sanskararora.in`, `www.sanskararora.in` |
| Notes | [notes_site.yaml](notes_site.yaml) (`notes-site`) | `ghcr.io/snskarora/my_site/notes_site` | `notes.sanskararora.in` |

## Deploying a new build

Image tags are pinned. Every push to `my_site` `main` and every vault sync makes CI push both images with the same tag, `<yyyymmddHHMMSS>-<sha7>`. To deploy the newest one:

```sh
t=$(curl -s "https://ghcr.io/token?scope=repository:snskarora/my_site/main_site:pull" | jq -r .token)
TAG=$(curl -s -H "Authorization: Bearer $t" https://ghcr.io/v2/snskarora/my_site/main_site/tags/list | jq -r '[.tags[] | select(test("^[0-9]{14}-[0-9a-f]{7}$"))] | max')
sed -i "s|^      tag: .*|      tag: \"$TAG\"|" apps/homelab/exposed_sites/main_site.yaml apps/homelab/exposed_sites/notes_site.yaml
```

Commit and push; Flux upgrades both releases. Then purge the Cloudflare cache (Caching → Configuration → Purge Everything) so edited images and scripts show up.

## Routing (tunnel hostnames in `infrastructure/iac/cloudflare/Pulumi.lab.yaml`)

| Hostname | Service |
|---|---|
| `sanskararora.in` | `http://main-site.exposed-sites.svc.cluster.local:80` |
| `www.sanskararora.in` | same (a Cloudflare redirect rule sends it to the apex first) |
| `notes.sanskararora.in` | `http://notes-site.exposed-sites.svc.cluster.local:80` |

## Adding a site

Copy a HelmRelease, change `metadata.name` and `values.image`, list it in [kustomization.yaml](kustomization.yaml), add its tunnel hostname, and add a matrix entry in `my_site`'s `sites.yml` if it is built there.

## Automatic deploys (later)

[automation/](automation/) holds the Flux image automation for option A in the `my_site` repo's `pad.md` P30; it is not listed anywhere yet. To turn it on: install the image controllers (`flux bootstrap ... --components-extra=image-reflector-controller,image-automation-controller`), run `scripts/13-site-secrets.sh` and add the printed public key to this repo as a deploy key with write access, add `# {"$imagepolicy": "flux-system:<release>:tag"}` after each `tag:` line, list `automation` in [kustomization.yaml](kustomization.yaml) (with its own kustomization file), and route `hooks.sanskararora.in` (path `^/hook/`) to `http://webhook-receiver.flux-system.svc.cluster.local:80` behind a Cloudflare Access service token.
