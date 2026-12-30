# Cloudflare (Pulumi)

Python Pulumi program (uv) for the `sanskararora.in` zone: a few DNS records, the homelab tunnel `homelab`, Cloudflare Access for machine-only hostnames, and the zone's cache, redirect and rate limiting rules. Run by hand from sunny with [scripts/14-cloudflare.sh](../../../scripts/14-cloudflare.sh). Flux does not read this folder.

| Managed here | Left as is (by hand in the dashboard) |
|---|---|
| `*.lab.sanskararora.in` A 10.10.10.1 (DNS only, Envoy on the LAN) | `_domainconnect`, `_dmarc` |
| `postgres.sanskararora.in` A 10.10.10.3 (DNS only) | |
| Tunnel `homelab`, remotely managed (protected: Pulumi refuses to delete it) | `_acme-challenge` TXT records (cert-manager creates and removes them) |
| The tunnel's routes (hostname, optional path -> in-cluster service) | Workers |
| A proxied CNAME `<tunnel id>.cfargotunnel.com` for each route's hostname | |
| Access applications that only let a service token through (`serviceTokenApps`), with their tokens and policies | |
| The rate limiting rule (`rateLimits`), cache rule (`cacheHosts`) and redirects (`hostRedirects`) | |
| Private network access for WARP devices (`privateNetworks` + gitignored `users.yaml`): tunnel routes, One-time PIN login, the WARP enrollment app and policy, device profiles, Gateway network policies, the TCP/UDP proxy setting | |

## Files

| File | What it is |
|---|---|
| [Pulumi.lab.yaml](Pulumi.lab.yaml) | The data: zone, tunnel name, records and routes. Most changes are an edit here |
| [\_\_main\_\_.py](__main__.py) | Turns the data into resources, after checking it |
| [Pulumi.yaml](Pulumi.yaml) | Project `lab-cloudflare`, Python runtime with uv |
| [pyproject.toml](pyproject.toml), `uv.lock` | Pulumi and provider versions; uv.lock pins them exactly (commit it) |

## Changing a record or a route

1. Edit `Pulumi.lab.yaml`. Records use full lowercase names. A route looks like:

   ```yaml
   lab-cloudflare:tunnelHostnames:
     - hostname: grafana.sanskararora.in
       service: https://envoy-public.envoy-gateway-system.svc.cluster.local:443
       matchSNItoHost: true
   ```

   Optional per route: `path` (regex), `httpHostHeader` (Host header sent to the origin) and `matchSNItoHost: true` (for an `https://` service: cloudflared asks the origin for the visitor's hostname and checks its certificate against it). Apps behind the public Envoy Gateway use `https://envoy-public.envoy-gateway-system.svc.cluster.local:443` with `matchSNItoHost: true`. Several routes may share a hostname with different paths; the hostname gets one CNAME.
2. `scripts/14-cloudflare.sh preview`, read the diff.
3. `scripts/14-cloudflare.sh up`. Pulumi shows the plan again and asks before changing anything.

## Private network access (WARP)

```yaml
lab-cloudflare:privateNetworks:      # LAN addresses enrolled WARP devices reach through the tunnel
  - cidr: 10.10.10.1/32              # Envoy; *.lab DNS already points here
    comment: Envoy gateway (*.lab apps incl. Jellyfin), for enrolled WARP devices
  - cidr: 10.10.10.3/32              # optional: admins only
    comment: Postgres
    adminOnly: true
```

Envoy serves every `*.lab` app on one IP, so the users' allow rule also matches the TLS hostname (SNI) against `lab-cloudflare:userHosts` (e.g. `[jellyfin.lab.sanskararora.in]`); friends can't open Grafana or other lab apps. Admins are not limited by hostname.

Who may enroll lives in `users.yaml` next to this file, gitignored so emails stay out of this public repo (copy [users.example.yaml](users.example.yaml)). Emails are also stored as secrets in the state. With `privateNetworks` set, a missing or empty `users.yaml` stops the run instead of removing everyone.

| Role | Reaches | Device profile |
|---|---|---|
| `admin` | every `privateNetworks` entry, any port | custom profile "Admins": all entries in the split tunnel, may switch WARP modes |
| `user` | entries without `adminOnly`, port 443 only, and only the hostnames in `userHosts` | default profile: shared entries only |

What `up` creates: a tunnel route per entry; the Gateway TCP/UDP proxy; a One-time PIN login method; the WARP enrollment app with a policy listing every email; the default and "Admins" device profiles (split tunnel in include mode, so only these addresses go through WARP); and three Gateway network policies (admins allow, users allow on 443, block the rest of the routed ranges). The split tunnel only routes; the Gateway policies enforce. The device settings, default profile, WARP app and One-time PIN provider are account-wide: dashboard edits to them are overwritten on the next `up`, and if one already exists from the dashboard, `up` fails until it is imported or deleted.

Adding or removing a person: edit `users.yaml`, `preview`, `up`. To cut off a removed person's existing device too, revoke it under Zero Trust -> My Team -> Devices.

## Access, rate limit, cache and redirects

```yaml
lab-cloudflare:serviceTokenApps:     # Access app per hostname; only its service token gets in (401 otherwise)
  - name: flux-hooks
    hostname: hooks.sanskararora.in
lab-cloudflare:rateLimits:           # Free plan: one rule, 10 s window, per IP and data centre
  - hostname: hooks.sanskararora.in
    requestsPer10s: 5
lab-cloudflare:cacheHosts:           # cached as the origin's Cache-Control / Cloudflare-CDN-Cache-Control say, bypassed otherwise
  - sanskararora.in
  - notes.sanskararora.in
lab-cloudflare:hostRedirects:        # 301 to https://<to><same path>, query string dropped
  - from: www.sanskararora.in
    to: sanskararora.in
```

Service tokens last a year (`expiresAt`). After `up`, `access-tokens` saves each token's client id and secret into `passwords.json` under `.cloudflare.access_tokens`; the `flux-hooks` pair goes into the `my_site` repo secrets `CF_ACCESS_CLIENT_ID` and `CF_ACCESS_CLIENT_SECRET`. To rotate, `pulumi up --replace` the token (through the script's environment) and update the secrets.

Each rule kind is one zone ruleset that Pulumi owns completely; rules added in the dashboard for these phases are removed on the next `up`. If the zone already has such a ruleset (for example a cache or redirect rule made by hand), `up` fails with "already exists": run `adopt-rules` once, then `preview` and `up`.

Before anything reaches Cloudflare, the program refuses unknown keys (e.g. `proxy` for `proxied`), names outside the zone or with uppercase, a bad IP in an A or AAAA record, duplicate records, a CNAME next to another record on the same name, a route hostname that is also listed as a record, a service without a scheme, and an empty route list (which would delete every route).

Routes changed in the Cloudflare dashboard are overwritten on the next `up`. `preview` and `refresh` show the difference first.

## Running it

- **Install:** `install` runs `uv sync` (creates `.venv`, updates `uv.lock`); run it after changing `pyproject.toml`. The other commands refuse to run if the lock or `.venv` is out of date. The first `preview` also downloads the Cloudflare provider plugin.
- **Cap:** `install` and every Pulumi command run in a capped scope (5 GiB memory, no swap, 6 CPUs, lowest priority); over the cap the job is killed, not the desktop.
- **Token:** an account API token at `.pulumi.cloudflare.token`, with `.pulumi.cloudflare.account_id`, in `passwords.json`. Permissions on sanskararora.in: Zone / DNS / Edit, Zone / Zone / Read, Zone / Zone Settings / Edit, Zone / Zone WAF / Edit, Zone / Cache Rules / Edit, Zone / Dynamic URL Redirects / Edit (shown as Single Redirect in some lists). Account: Cloudflare Tunnel / Edit, Access: Apps and Policies / Edit, Access: Service Tokens / Edit, Access: Organizations, Identity Providers, and Groups / Edit, Zero Trust / Edit. The script checks all but the last two before running Pulumi and names the one that is missing.
- **Tunnel run token:** `tunnel-secret` fetches it from Cloudflare into `.cloudflare.tunnel` and the Secret `cloudflared/tunnel-token`. cloudflared pods pick it up when they restart.
- **State:** `~/.local/state/pulumi` on sunny, outside the repo. If it is lost, `import` adopts the records again; the tunnel would need importing by hand.
- **Passphrase:** `.pulumi.passphrase` in `passwords.json`, generated on first use, handed to Pulumi through a temp file.
- Needs `uv`, `pulumi`, `jq`, `curl`, `openssl`, `systemd-run` (and `kubectl` for `tunnel-secret`) on sunny.
- **Why Python, not Go:** the Go SDK of the Cloudflare provider is one package too large to compile within 5 GiB.

`cnameTunnelId` in `Pulumi.lab.yaml` points the CNAMEs at another tunnel while moving between tunnels. Unset, they point at `homelab`.

## Known gaps

- State only on sunny; moving runs to GitHub Actions (remote state) is in the backlog.
- Cloudflare Access only guards `hooks.sanskararora.in`; Airflow and Grafana rely on their own logins.
