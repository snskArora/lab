"""Cloudflare DNS records and the homelab tunnel. Data in Pulumi.lab.yaml; run with scripts/14-cloudflare.sh."""
import ipaddress
import json
import os

import pulumi
import pulumi_cloudflare as cloudflare

RECORD_KEYS = {"name", "type", "content", "proxied"}
ROUTE_KEYS = {"hostname", "service", "path", "httpHostHeader"}
SERVICE_APP_KEYS = {"name", "hostname"}
RATE_KEYS = {"hostname", "requestsPer10s"}
REDIRECT_KEYS = {"from", "to"}


def fail(msg):
    raise pulumi.RunError(msg)


def check_keys(item, allowed, what):
    if not isinstance(item, dict):
        fail(f"{what}: each entry must be a mapping, got {item!r}")
    unknown = set(item) - allowed
    if unknown:
        fail(f"{what} {item}: unknown keys {sorted(unknown)} (allowed: {sorted(allowed)})")
    for key, value in item.items():
        if key != "proxied" and not isinstance(value, str):
            fail(f"{what} {item}: {key} must be a string")
    if not isinstance(item.get("proxied", False), bool):
        fail(f"{what} {item}: proxied must be true or false")


def validate(zone, records, routes):
    """Catches typos before anything reaches Cloudflare."""
    def in_zone(name):
        return name == zone or name.endswith("." + zone)

    if not routes:
        fail("tunnelHostnames is empty; refusing to remove every tunnel route")
    by_name = {}
    for r in records:
        check_keys(r, RECORD_KEYS, "record")
        name, rtype, content = r.get("name", ""), r.get("type", ""), r.get("content", "")
        if not in_zone(name) or name != name.lower() or " " in name or "\t" in name:
            fail(f"record {name!r} must be a lowercase full name inside {zone}")
        if rtype in ("A", "AAAA"):
            want = ipaddress.IPv4Address if rtype == "A" else ipaddress.IPv6Address
            try:
                want(content)
            except ValueError:
                fail(f"record {name}: {content!r} is not an IPv{4 if rtype == 'A' else 6} address")
        elif rtype in ("CNAME", "TXT"):
            if not content:
                fail(f"record {name}: empty content")
        else:
            fail(f"record {name}: type {rtype!r} not supported here (A, AAAA, CNAME, TXT)")
        for t in by_name.get(name, []):
            if (t == rtype and rtype != "TXT") or t == "CNAME" or rtype == "CNAME":
                fail(f"record {name}: {rtype} clashes with an existing {t} (duplicate, or a CNAME next to another record)")
        by_name.setdefault(name, []).append(rtype)
    seen = set()
    for h in routes:
        check_keys(h, ROUTE_KEYS, "tunnel hostname")
        host, service, path = h.get("hostname", ""), h.get("service", ""), h.get("path", "")
        if not in_zone(host) or host != host.lower():
            fail(f"tunnel hostname {host!r} must be lowercase and inside {zone}")
        if "://" not in service and not service.startswith("http_status:"):
            fail(f"tunnel hostname {host}: service {service!r} needs a scheme, e.g. http://name.namespace.svc.cluster.local:80")
        if host in by_name:
            fail(f"tunnel hostname {host} is also in records; the tunnel creates its own CNAME")
        if (host, path) in seen:
            fail(f"tunnel hostname {host} path {path!r} is listed twice")
        seen.add((host, path))



def validate_rules(zone, service_apps, rate_limits, cache_hosts, redirects):
    """Same idea as validate(), for Access apps and the zone's rules."""
    def host_ok(name):
        return isinstance(name, str) and name == name.lower() and (name == zone or name.endswith("." + zone))

    def mapping(item, allowed, what):
        if not isinstance(item, dict):
            fail(f"{what}: each entry must be a mapping, got {item!r}")
        unknown = set(item) - allowed
        if unknown or set(item) != allowed:
            fail(f"{what} {item}: needs exactly the keys {sorted(allowed)}")

    for lst, what in ((service_apps, "serviceTokenApps"), (rate_limits, "rateLimits"), (cache_hosts, "cacheHosts"), (redirects, "hostRedirects")):
        if not isinstance(lst, list):
            fail(f"{what} must be a list")
    names = set()
    for a in service_apps:
        mapping(a, SERVICE_APP_KEYS, "serviceTokenApps")
        if not isinstance(a["name"], str) or not a["name"].replace("-", "").isalnum() or a["name"] in names:
            fail(f"serviceTokenApps {a}: name must be unique, letters, digits and dashes")
        if not host_ok(a["hostname"]):
            fail(f"serviceTokenApps {a}: hostname must be lowercase and inside {zone}")
        names.add(a["name"])
    for r in rate_limits:
        mapping(r, RATE_KEYS, "rateLimits")
        if not host_ok(r["hostname"]):
            fail(f"rateLimits {r}: hostname must be lowercase and inside {zone}")
        if not isinstance(r["requestsPer10s"], int) or isinstance(r["requestsPer10s"], bool) or r["requestsPer10s"] < 1:
            fail(f"rateLimits {r}: requestsPer10s must be a positive whole number")
    if len(rate_limits) > 1:
        fail("rateLimits: the Free plan allows one rate limiting rule")
    for h in cache_hosts:
        if not host_ok(h):
            fail(f"cacheHosts: {h!r} must be lowercase and inside {zone}")
    for r in redirects:
        mapping(r, REDIRECT_KEYS, "hostRedirects")
        if not host_ok(r["from"]) or not host_ok(r["to"]) or r["from"] == r["to"]:
            fail(f"hostRedirects {r}: from and to must be different lowercase hostnames inside {zone}")


cfg = pulumi.Config()
zone_name = cfg.require("zone")
tunnel_name = cfg.require("tunnelName")
# While moving between tunnels: the tunnel the hostname CNAMEs keep pointing at. Unset = the tunnel below.
cname_tunnel_id = cfg.get("cnameTunnelId")
records = cfg.require_object("records")
routes = cfg.require_object("tunnelHostnames")
if not isinstance(records, list) or not isinstance(routes, list):
    fail("records and tunnelHostnames must be lists")
validate(zone_name, records, routes)
service_apps = cfg.get_object("serviceTokenApps") or []
rate_limits = cfg.get_object("rateLimits") or []
cache_hosts = cfg.get_object("cacheHosts") or []
redirects = cfg.get_object("hostRedirects") or []
validate_rules(zone_name, service_apps, rate_limits, cache_hosts, redirects)

# Import mode (scripts/14-cloudflare.sh import): DNS records that already exist are adopted, unchanged.
try:
    import_ids = json.loads(os.environ.get("LAB_CF_IMPORT_IDS") or "{}")
except json.JSONDecodeError as e:
    fail(f"LAB_CF_IMPORT_IDS: {e}")

zone = cloudflare.get_zone(filter={"name": zone_name, "match": "all"})
account_id = zone.account.id

# Remotely managed tunnel; Cloudflare generates its secret, the run token is fetched by the script.
tunnel = cloudflare.ZeroTrustTunnelCloudflared(
    "tunnel",
    account_id=account_id,
    name=tunnel_name,
    config_src="cloudflare",
    opts=pulumi.ResourceOptions(protect=True),
)

ingresses = []
for h in routes:
    origin = None
    if h.get("httpHostHeader"):
        origin = cloudflare.ZeroTrustTunnelCloudflaredConfigConfigIngressOriginRequestArgs(http_host_header=h["httpHostHeader"])
    ingresses.append(cloudflare.ZeroTrustTunnelCloudflaredConfigConfigIngressArgs(
        hostname=h["hostname"], service=h["service"], path=h.get("path") or None, origin_request=origin,
    ))
ingresses.append(cloudflare.ZeroTrustTunnelCloudflaredConfigConfigIngressArgs(service="http_status:404"))

cloudflare.ZeroTrustTunnelCloudflaredConfig(
    "tunnel-config",
    account_id=account_id,
    tunnel_id=tunnel.id,
    source="cloudflare",
    config=cloudflare.ZeroTrustTunnelCloudflaredConfigConfigArgs(ingresses=ingresses),
)


def register(name, rtype, content, proxied):
    record_id = import_ids.get(f"{rtype} {name}")
    cloudflare.DnsRecord(
        f"{rtype.lower()}-{name.replace('*', 'wildcard')}",
        zone_id=zone.id,
        name=name,
        type=rtype,
        content=content,
        proxied=proxied,
        ttl=1,
        opts=pulumi.ResourceOptions(import_=f"{zone.id}/{record_id}" if record_id else None),
    )


for r in records:
    register(r["name"], r["type"], r["content"], r.get("proxied", False))

# One proxied CNAME per tunnel hostname.
target = f"{cname_tunnel_id}.cfargotunnel.com" if cname_tunnel_id else tunnel.id.apply(lambda i: f"{i}.cfargotunnel.com")
for host in dict.fromkeys(h["hostname"] for h in routes):
    register(host, "CNAME", target, True)

# Access in front of machine-only hostnames: only requests carrying the app's service token get through.
service_tokens = {}
for app in service_apps:
    name = app["name"]
    token = cloudflare.ZeroTrustAccessServiceToken(f"service-token-{name}", account_id=account_id, name=f"{name} (CI)", duration="8760h")
    policy = cloudflare.ZeroTrustAccessPolicy(
        f"access-policy-{name}",
        account_id=account_id,
        name=f"{name}: service token only",
        decision="non_identity",
        includes=[{"service_token": {"token_id": token.id}}],
    )
    cloudflare.ZeroTrustAccessApplication(
        f"access-app-{name}",
        account_id=account_id,
        name=name,
        type="self_hosted",
        domain=app["hostname"],
        policies=[{"id": policy.id, "precedence": 1}],
        service_auth401_redirect=True,
        app_launcher_visible=False,
    )
    service_tokens[name] = {"clientId": token.client_id, "clientSecret": token.client_secret, "expiresAt": token.expires_at}

if rate_limits:
    cloudflare.Ruleset(
        "ruleset-ratelimit",
        zone_id=zone.id,
        kind="zone",
        phase="http_ratelimit",
        name="default",
        rules=[{
            "description": f"Rate limit {r['hostname']}",
            "expression": f'(http.host eq "{r["hostname"]}")',
            "action": "block",
            "ratelimit": {"characteristics": ["cf.colo.id", "ip.src"], "period": 10, "requests_per_period": r["requestsPer10s"], "mitigation_timeout": 10},
            "enabled": True,
        } for r in rate_limits],
    )

if cache_hosts:
    hosts = " ".join(f'"{h}"' for h in cache_hosts)
    cloudflare.Ruleset(
        "ruleset-cache",
        zone_id=zone.id,
        kind="zone",
        phase="http_request_cache_settings",
        name="default",
        rules=[{
            "description": "Sites: cache what the origin marks cacheable",
            "expression": f"(http.host in {{{hosts}}})",
            "action": "set_cache_settings",
            "action_parameters": {"cache": True, "edge_ttl": {"mode": "bypass_by_default"}, "browser_ttl": {"mode": "respect_origin"}},
            "enabled": True,
        }],
    )

if redirects:
    cloudflare.Ruleset(
        "ruleset-redirects",
        zone_id=zone.id,
        kind="zone",
        phase="http_request_dynamic_redirect",
        name="default",
        rules=[{
            "description": f"{r['from']} to {r['to']}",
            "expression": f'(http.host eq "{r["from"]}")',
            "action": "redirect",
            "action_parameters": {"from_value": {"status_code": 301, "target_url": {"expression": f'concat("https://{r["to"]}", http.request.uri.path)'}, "preserve_query_string": False}},
            "enabled": True,
        } for r in redirects],
    )

pulumi.export("serviceTokens", pulumi.Output.secret(service_tokens))
pulumi.export("accountId", account_id)
pulumi.export("zoneId", zone.id)
pulumi.export("tunnelId", tunnel.id)
pulumi.export("tunnelName", tunnel.name)
