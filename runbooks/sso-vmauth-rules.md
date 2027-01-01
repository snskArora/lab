# Narrow views of metrics and logs: vmauth rules

Who may read what on `metrics.sanskararora.in` and `logs.sanskararora.in` is decided by vmauth (`apps/homelab/monitoring/vmauth.yaml`), the last of three locks behind the SSO: the consent gate (may this person use the app at all), the Gateway policy in `apps/homelab/monitoring/public-sso.yaml` (login, token, role), then vmauth. vmauth checks the token again and picks one `users` entry by the token's claims. The entry decides the backend, the allowed paths, and any filter forced onto every query. No matching entry means 401. Today there are two entries: `metrics-all` (role `metrics.read`) and `logs-all` (role `logs.read`); both roles reach the app as `read`.

## Giving somebody a narrower view

Example: role `metrics.media` sees metrics of namespace `media` only. Commands run on the workstation (sunny).

1. Add the role to `apps/homelab/monitoring/sso-roles-metrics.jsonc`, **above** `metrics.read`, so that someone with both gets the full view: `{ "name": "metrics.media", "title": "Query metrics of media", "app_role": "media" },`
2. Let it through the Gateway: add `media` to the `values` of the `allowed-roles` rule in `apps/homelab/monitoring/public-sso.yaml`.
3. Add an entry in `vmauth.yaml` with the claims `aud` and `role`, its own shorter path list, and the filter forced in `url_prefix`:
   ```yaml
   - name: metrics-media
     jwt:
       default_vm_access_claim:
         metrics_account_id: 0
         metrics_project_id: 0
       oidc:
         issuer: https://auth.sanskararora.in
       match_claims:
         aud: "^vmui-metrics$"
         role: "^media$"
     url_map:
       - src_hosts: ["metrics\\.sanskararora\\.in"]
         headers:
           - "Authorization:"
           - "Cookie:"
         src_paths:
           - "(/prometheus)?/vmui(/.*)?"
           - "(/prometheus)?/api/v1/(query|query_range|series|labels)"
           - "(/prometheus)?/api/v1/label/[^/]+/values"
           - "(/prometheus)?/api/v1/status/tsdb"
           - "(/prometheus)?/api/v1/export(/csv)?"
           - "(/prometheus)?/(prettify-query|expand-with-exprs)"
         url_prefix: http://victoria-metrics.monitoring.svc.cluster.local:8428/?extra_label=namespace=media
   ```
   For logs (role `logs.media` in `sso-roles-logs.jsonc`, client `vmui-logs`) the entry looks like this. The filter is `{kubernetes.namespace_name="media"}`, percent-encoded because it sits in a URL:
   ```yaml
   - name: logs-media
     jwt:
       default_vm_access_claim:
         metrics_account_id: 0
         metrics_project_id: 0
       oidc:
         issuer: https://auth.sanskararora.in
       match_claims:
         aud: "^vmui-logs$"
         role: "^media$"
     url_map:
       - src_hosts: ["logs\\.sanskararora\\.in"]
         headers:
           - "Authorization:"
           - "Cookie:"
         src_paths:
           - "/select/vmui(/.*)?"
           - "/select/logsql/.*"
           - "/select/buildinfo"
         url_prefix: http://victoria-logs.monitoring.svc.cluster.local:9428/?extra_stream_filters=%7Bkubernetes.namespace_name%3D%22media%22%7D
   ```
4. Check the config (next section), commit and push. vmauth re-reads its config within 30 s of the ConfigMap updating; then give it to people: `scripts/17-sso-users.sh roles <username> --add metrics.media`. Their token carries it within 5 minutes.

## Rules to keep

- A token carries exactly one role, the last one in the role file that the person holds, so only one entry can match. Two narrow views do not add up: someone who needs both needs a role of its own.
- A narrow entry never lists `/api/v1/status/top_queries`, `/api/v1/status/active_queries`, `/api/v1/status/metric_names_stats` or `/flags`: VictoriaMetrics does not apply the forced filter to them, so they would show everyone's queries and every metric name. The paths in the example do honour it (read in the v1.157.0 source).
- A narrow logs entry forces `extra_stream_filters` on a stream field (`kubernetes.namespace_name`, `kubernetes.pod_name`, `kubernetes.container_name`, `kubernetes.host`), not `extra_filters` on some other field: the `stream_context` pipe fetches the lines around a match by stream only, so it would step around a filter on an ordinary field (read in the VictoriaLogs v1.54.0 source). It also leaves out `/select/tenant_ids`, which ignores the filter.
- For metrics, `extra_label` is the simple choice. If a rule needs `extra_filters` (several namespaces, a pattern), force **both** spellings with the same value, `?extra_filters=<selector>&extra_filters[]=<selector>` (percent-encoded): VictoriaMetrics joins the two with OR, so a caller could add the spelling you left out and widen the view.
- With that done the caller cannot widen a forced filter: vmauth replaces the same argument in the URL, VictoriaMetrics prefers the URL over a POST body, and VictoriaLogs applies all filters together, also inside subqueries.
- The `headers` list that strips `Authorization` and `Cookie` sits **inside the `url_map` entry**. Written one level up, next to `url_map`, vmauth ignores it for these requests and the person's tokens travel on to the store (tried with the pinned image on 2026-12-28).
- Claim values are regular expressions; anchor them with `^` and `$`.
- Every entry needs `default_vm_access_claim`: our tokens have no `vm_access` claim and vmauth refuses them without the default.
- To see why vmauth refuses someone, add `-logInvalidAuthTokens` to its args for a short while. It prints the refused token in full, so remove it again afterwards.

## Checking a changed config before pushing

On the workstation (needs podman), with `auth.yml` holding the `auth.yml` block of the ConfigMap:

```
podman run --rm --memory 256m -v "$PWD/auth.yml:/config/auth.yml:ro,Z" docker.io/victoriametrics/vmauth:v1.157.0 -auth.config=/config/auth.yml -dryRun
```

Expect `loaded information about N users` and no error. The dry run checks syntax only: it does not catch a missing `default_vm_access_claim` or a misplaced `headers` list. Both example entries above were tried on 2026-12-29 with the pinned vmauth image, test tokens and a stand-in backend, then still with a `groups` claim; the `role` claim was tried the same way on 2027-01-01 with the two live entries.
