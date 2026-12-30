"""Cloudflare DNS records and the homelab tunnel. Data in Pulumi.lab.yaml; run with scripts/14-cloudflare.sh."""
import ipaddress
import json
import os

import re

import pulumi
import pulumi_cloudflare as cloudflare
import yaml

RECORD_KEYS = {"name", "type", "content", "proxied"}
ROUTE_KEYS = {"hostname", "service", "path", "httpHostHeader", "matchSNItoHost"}
BOOL_KEYS = ("proxied", "matchSNItoHost")
SERVICE_APP_KEYS = {"name", "hostname"}
RATE_KEYS = {"hostname", "requestsPer10s"}
REDIRECT_KEYS = {"from", "to"}
PRIVATE_NET_KEYS = {"cidr", "comment", "adminOnly"}
USER_KEYS = {"email", "role"}
ROLES = ("admin", "user")
EMAIL_RE = re.compile(r"^[a-z0-9._%+-]+@[a-z0-9-]+(\.[a-z0-9-]+)+$")
# Gitignored: who may enroll WARP devices. Copy users.example.yaml to start.
USERS_FILE = os.environ.get("LAB_CF_USERS") or os.path.join(os.path.dirname(os.path.abspath(__file__)), "users.yaml")


def fail(msg):
    raise pulumi.RunError(msg)


def check_keys(item, allowed, what):
    if not isinstance(item, dict):
        fail(f"{what}: each entry must be a mapping, got {item!r}")
    unknown = set(item) - allowed
    if unknown:
        fail(f"{what} {item}: unknown keys {sorted(unknown)} (allowed: {sorted(allowed)})")
    for key, value in item.items():
        if key not in BOOL_KEYS and not isinstance(value, str):
            fail(f"{what} {item}: {key} must be a string")
    for key in BOOL_KEYS:
        if not isinstance(item.get(key, False), bool):
            fail(f"{what} {item}: {key} must be true or false")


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
        if "matchSNItoHost" in h and (h["matchSNItoHost"] is not True or not service.startswith("https://")):
            fail(f"tunnel hostname {host}: matchSNItoHost must be true and needs an https:// service")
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


def validate_private_networks(nets):
    """LAN ranges reachable by enrolled WARP devices through the tunnel. Keep them small: /32s, not the whole LAN."""
    if not isinstance(nets, list):
        fail("privateNetworks must be a list")
    seen = []
    for n in nets:
        if not isinstance(n, dict):
            fail(f"privateNetworks: each entry must be a mapping, got {n!r}")
        unknown = set(n) - PRIVATE_NET_KEYS
        if unknown:
            fail(f"privateNetworks entry {n}: unknown keys {sorted(unknown)} (allowed: {sorted(PRIVATE_NET_KEYS)})")
        if not isinstance(n.get("cidr"), str):
            fail(f"privateNetworks entry {n}: needs a cidr")
        if not isinstance(n.get("comment", ""), str):
            fail(f"privateNetworks entry {n}: comment must be a string")
        if not isinstance(n.get("adminOnly", False), bool):
            fail(f"privateNetworks entry {n}: adminOnly must be true or false")
        try:
            net = ipaddress.ip_network(n["cidr"], strict=True)
        except ValueError as e:
            fail(f"privateNetworks entry {n}: {e}")
        if not net.is_private:
            fail(f"privateNetworks entry {n}: {net} is not a private range")
        for other in seen:
            if net.version == other.version and net.overlaps(other):
                fail(f"privateNetworks entry {n}: {net} overlaps {other}")
        seen.append(net)
    if nets and all(n.get("adminOnly", False) for n in nets):
        fail("privateNetworks: at least one entry must be open to every user (not adminOnly)")


def load_users(path):
    """Reads the gitignored users file. A missing file is an error, so a run elsewhere can't silently remove everyone."""
    if not os.path.exists(path):
        fail(f"{path} not found; copy users.example.yaml to users.yaml and list who may enroll")
    try:
        with open(path) as f:
            data = yaml.safe_load(f) or {}
    except yaml.YAMLError as e:
        fail(f"{path}: {e}")
    users = data.get("users") if isinstance(data, dict) else None
    if not isinstance(users, list) or not users:
        fail(f"{path}: needs a non-empty 'users' list")
    seen = set()
    for u in users:
        if not isinstance(u, dict) or set(u) != USER_KEYS:
            fail(f"{path}: each user needs exactly the keys {sorted(USER_KEYS)}, got {u!r}")
        email, role = u["email"], u["role"]
        if not isinstance(email, str) or not EMAIL_RE.match(email):
            fail(f"{path}: {email!r} is not a lowercase email address")
        if role not in ROLES:
            fail(f"{path}: {email} has role {role!r} (allowed: {', '.join(ROLES)})")
        if email in seen:
            fail(f"{path}: {email} is listed twice")
        seen.add(email)
    return users


def email_set(emails):
    """Wirefilter set literal, e.g. {"a@x.in" "b@y.com"}."""
    return "{" + " ".join(f'"{e}"' for e in emails) + "}"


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
hsts_max_age = cfg.get_int("hstsMaxAge")
if hsts_max_age is not None and not 0 <= hsts_max_age <= 31536000:
    fail("hstsMaxAge: seconds, from 0 (tells browsers to forget it) to 31536000 (a year)")
private_nets = cfg.get_object("privateNetworks") or []
validate_private_networks(private_nets)
users = load_users(USERS_FILE) if private_nets else []
# Hostnames role "user" may open on the shared entries. Envoy serves every *.lab app on one IP, so without this
# a friend allowed to reach Jellyfin could also reach Grafana and the rest. Matched on the TLS SNI (port 443 only).
user_hosts = cfg.get_object("userHosts") or []
if private_nets:
    if not isinstance(user_hosts, list) or not user_hosts:
        fail("userHosts: list the hostnames friends (role user) may open, e.g. [jellyfin.lab.sanskararora.in]")
    for h in user_hosts:
        if not isinstance(h, str) or h != h.lower() or not h.endswith("." + zone_name) or "*" in h:
            fail(f"userHosts: {h!r} must be a lowercase hostname under {zone_name}, no wildcards")
    if len(set(user_hosts)) != len(user_hosts):
        fail("userHosts: duplicate hostname")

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
    if h.get("httpHostHeader") or h.get("matchSNItoHost"):
        origin = cloudflare.ZeroTrustTunnelCloudflaredConfigConfigIngressOriginRequestArgs(
            http_host_header=h.get("httpHostHeader") or None, match_sn_ito_host=h.get("matchSNItoHost") or None,
        )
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

# HTTPS only, for every proxied name. HSTS covers each name a browser has visited, not all subdomains:
# *.lab names are not Cloudflare's. Removing these from the program leaves the zone as it is.
if hsts_max_age is not None:
    cloudflare.ZoneSetting("always-use-https", zone_id=zone.id, setting_id="always_use_https", value="on")
    cloudflare.ZoneSetting(
        "hsts",
        zone_id=zone.id,
        setting_id="security_header",
        value={"strict_transport_security": {
            "enabled": hsts_max_age > 0,
            "max_age": hsts_max_age,
            "include_subdomains": False,
            "preload": False,
            "nosniff": False,
        }},
    )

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

# Private network access: enrolled WARP devices reach these LAN addresses through the tunnel, nothing else.
# Not a public hostname, so streaming here is not CDN traffic. Who may enroll comes from the gitignored
# users.yaml; the emails are marked secret so they stay encrypted in the Pulumi state too.
#   admin: every privateNetworks entry on any port, and may switch WARP modes or leave the org
#   user:  entries without adminOnly, on 443 only (Envoy's HTTPS listener)
if private_nets:
    all_cidrs = [n["cidr"] for n in private_nets]
    shared_cidrs = [n["cidr"] for n in private_nets if not n.get("adminOnly", False)]
    admins = [u["email"] for u in users if u["role"] == "admin"]
    everyone = [u["email"] for u in users]

    for n in private_nets:
        cloudflare.ZeroTrustTunnelCloudflaredRoute(
            f"private-route-{n['cidr'].replace('/', '-').replace('.', '-').replace(':', '-')}",
            account_id=account_id,
            tunnel_id=tunnel.id,
            network=n["cidr"],
            comment=n.get("comment") or None,
        )

    # Account-wide singleton: the TCP/UDP proxy that private routing needs.
    cloudflare.ZeroTrustDeviceSettings(
        "device-settings",
        account_id=account_id,
        gateway_proxy_enabled=True,
        gateway_udp_proxy_enabled=True,
    )

    # Enrollment: One-time PIN login, and a WARP app whose policy lists everyone in users.yaml.
    otp = cloudflare.ZeroTrustAccessIdentityProvider(
        "idp-onetimepin",
        account_id=account_id,
        name="One-time PIN",
        type="onetimepin",
        config={},
    )
    enroll_policy = cloudflare.ZeroTrustAccessPolicy(
        "access-policy-warp-enroll",
        account_id=account_id,
        name="WARP enrollment: users.yaml",
        decision="allow",
        includes=pulumi.Output.secret([{"email": {"email": e}} for e in everyone]),
    )
    cloudflare.ZeroTrustAccessApplication(
        "access-app-warp",
        account_id=account_id,
        name="Warp Login App",
        type="warp",
        allowed_idps=[otp.id],
        auto_redirect_to_identity=True,
        policies=[{"id": enroll_policy.id, "precedence": 1}],
    )

    def profile_includes(cidrs):
        return [{"address": c, "description": next(n.get("comment") or c for n in private_nets if n["cidr"] == c)} for c in cidrs]

    # Split tunnel in include mode: only these addresses go through WARP; the device's other traffic stays local.
    # The default profile (users) gets the shared entries; admins get a custom profile with everything.
    cloudflare.ZeroTrustDeviceDefaultProfile(
        "device-default-profile",
        account_id=account_id,
        includes=profile_includes(shared_cidrs),
        allow_mode_switch=False,
        allowed_to_leave=True,
        switch_locked=False,
    )
    if admins:
        cloudflare.ZeroTrustDeviceCustomProfile(
            "device-profile-admins",
            account_id=account_id,
            name="Admins",
            description="users.yaml role admin: all privateNetworks",
            match=pulumi.Output.secret(f"identity.email in {email_set(admins)}"),
            precedence=100,
            enabled=True,
            includes=profile_includes(all_cidrs),
            allow_mode_switch=True,
            allowed_to_leave=True,
            switch_locked=False,
        )

    # Enforcement at Cloudflare's Gateway (split tunnel lists are only client-side routing).
    # Lower precedence runs first: admin allow, user allow, then block the rest of the routed ranges.
    if admins:
        cloudflare.ZeroTrustGatewayPolicy(
            "gateway-allow-admins",
            account_id=account_id,
            name="Private networks: admins, any port",
            action="allow",
            filters=["l4"],
            traffic=f"net.dst.ip in {{{' '.join(all_cidrs)}}}",
            identity=pulumi.Output.secret(f"identity.email in {email_set(admins)}"),
            precedence=1000,
            enabled=True,
        )
    cloudflare.ZeroTrustGatewayPolicy(
        "gateway-allow-users",
        account_id=account_id,
        name="Private networks: users, HTTPS to userHosts only",
        action="allow",
        filters=["l4"],
        traffic=(
            f"net.dst.ip in {{{' '.join(shared_cidrs)}}} and net.dst.port == 443"
            f" and net.sni.host in {email_set(user_hosts)}"
        ),
        identity=pulumi.Output.secret(f"identity.email in {email_set(everyone)}"),
        precedence=1010,
        enabled=True,
    )
    cloudflare.ZeroTrustGatewayPolicy(
        "gateway-block-private",
        account_id=account_id,
        name="Private networks: block everything else",
        action="block",
        filters=["l4"],
        traffic=f"net.dst.ip in {{{' '.join(all_cidrs)}}}",
        precedence=1020,
        enabled=True,
    )

pulumi.export("serviceTokens", pulumi.Output.secret(service_tokens))
pulumi.export("accountId", account_id)
pulumi.export("zoneId", zone.id)
pulumi.export("tunnelId", tunnel.id)
pulumi.export("tunnelName", tunnel.name)
