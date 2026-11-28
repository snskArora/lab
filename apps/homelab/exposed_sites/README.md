# Exposed sites

Every public website, in namespace `exposed-sites`, each installed from the shared chart [`charts/exposed-site`](../../../charts/exposed-site/README.md). Full documentation of the sites is in the `my_site` repo (`wiki.md`).

| Site | HelmRelease | Image | Hostnames |
|---|---|---|---|
| Main site | [main_site.yaml](main_site.yaml) (`main-site`) | `ghcr.io/snskarora/my_site/main_site` | `sanskararora.in`, `www.sanskararora.in` |
| Notes | [notes_site.yaml](notes_site.yaml) (`notes-site`) | `ghcr.io/snskarora/my_site/notes_site` | `notes.sanskararora.in` |

## Deploying a new build

Automatic (my_site decision D70). Every push to `my_site` `main` and every vault sync makes CI push both images with the same tag, `<yyyymmddHHMMSS>-<sha7>`, then call the Receiver. Flux scans GHCR, the ImagePolicies pick the newest tag, the ImageUpdateAutomation commits it to the two HelmReleases here (`exposed-sites: deploy <tag>`, by fluxcdbot), and the releases roll out. CI waits until both sites serve the new `/version.txt`, then purges the Cloudflare cache. Without a call, Flux still checks every 12 hours.

Because Flux commits to `main`, pull before pushing your own changes to this repo.

By hand (to roll back, or if automation is off): set `tag:` in both files (keep the `$imagepolicy` comment), commit and push, then purge the cache (Caching → Configuration → Purge Everything). With automation on, a newer image replaces a hand-set older tag on the next scan; to pin a version, suspend the automation first (`flux suspend image update exposed-sites`).

## Routing (tunnel hostnames in `infrastructure/iac/cloudflare/Pulumi.lab.yaml`)

| Hostname | Service |
|---|---|
| `sanskararora.in` | `http://main-site.exposed-sites.svc.cluster.local:80` |
| `www.sanskararora.in` | same (a Cloudflare redirect rule sends it to the apex first) |
| `notes.sanskararora.in` | `http://notes-site.exposed-sites.svc.cluster.local:80` |
| `hooks.sanskararora.in`, path `^/hook/` | `http://webhook-receiver.flux-system.svc.cluster.local:80`, behind Cloudflare Access (service token `flux-hooks`) and a rate limit |

## Adding a site

Copy a HelmRelease, change `metadata.name` and `values.image`, list it in [kustomization.yaml](kustomization.yaml), add its tunnel hostname, and add a matrix entry in `my_site`'s `sites.yml` if it is built there.

## Automation pieces

[automation/](automation/): one ImageRepository and ImagePolicy per site (newest `yyyymmddHHMMSS-sha` tag), the GitRepository `lab-image-updates` with its own write deploy key (`flux-system` keeps the read-only one), the ImageUpdateAutomation `exposed-sites` (Setters strategy over this folder; each `tag:` line carries a `$imagepolicy` marker) and the Receiver `exposed-sites` (generic HMAC). Secrets come from `scripts/13-site-secrets.sh`. The image controllers are part of `clusters/homelab/flux-system/gotk-components.yaml`.

Useful commands: `flux get images all -A`, `flux get helmreleases -n exposed-sites`, `kubectl -n flux-system get receiver exposed-sites -o jsonpath='{.status.webhookPath}'`.
