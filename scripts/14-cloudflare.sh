#!/usr/bin/env bash
# Cloudflare as code: DNS records and the homelab tunnel, from the Pulumi program in infrastructure/iac/cloudflare. Run on sunny.
#
#   14-cloudflare.sh install         install the program's Python packages into infrastructure/iac/cloudflare/.venv (uv)
#   14-cloudflare.sh preview         show what would change (read-only)
#   14-cloudflare.sh up              apply; Pulumi shows the plan and asks before changing anything
#   14-cloudflare.sh refresh         compare Pulumi's state with Cloudflare; asks before saving
#   14-cloudflare.sh import-preview  like preview, but adopting the existing DNS records instead of creating them
#   14-cloudflare.sh import          like up, adopting the existing DNS records. Pulumi stops without changes if any
#                                    value in Pulumi.lab.yaml differs from Cloudflare.
#   14-cloudflare.sh tunnel-secret   fetch the tunnel's run token into passwords.json and Secret cloudflared/tunnel-token
#   14-cloudflare.sh adopt-rules     bring cache, redirect and rate limiting rules made in the dashboard under Pulumi
#                                    (once, when up fails because such a ruleset already exists); the next up rewrites them
#   14-cloudflare.sh access-tokens   save the Access service tokens (client id/secret) into passwords.json
#
# install and every Pulumi run happen in a capped scope: 5 GiB memory, no swap, 6 CPUs, lowest priority. Over the cap
# the job is killed, not the desktop.
#
# passwords.json (repo root, gitignored):
#   .pulumi.cloudflare.token, .pulumi.cloudflare.account_id   added by hand; this script only reads them
#   .pulumi.passphrase                                        generated once; encrypts secrets in the state
#   .cloudflare.access_tokens {<app>: {clientId, clientSecret, expiresAt}}   written by access-tokens
#   .cloudflare.tunnel {id, name, token}                      written by tunnel-secret; a different tunnel's entry
#                                                             is kept as .cloudflare.tunnel_old for rollback
# State lives outside the repo in ~/.local/state/pulumi.
#
# Account token (Cloudflare dashboard -> Manage Account -> Account API Tokens -> Create Token -> Custom token):
#   Zone / DNS / Edit, Zone / Zone / Read, Zone / Zone Settings / Edit, Zone / Zone WAF / Edit, Zone / Cache Rules / Edit and
#   Zone / Dynamic URL Redirects / Edit on sanskararora.in; Account / Cloudflare Tunnel / Edit,
#   Account / Access: Apps and Policies / Edit, Account / Access: Service Tokens / Edit,
#   Account / Access: Organizations, Identity Providers, and Groups / Edit, Account / Zero Trust / Edit
#
# infrastructure/iac/cloudflare/users.yaml (gitignored): who may enroll WARP devices; see users.example.yaml
set -euo pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd)
FILE="$REPO/passwords.json"
DIR="$REPO/infrastructure/iac/cloudflare"
STACK=lab
ZONE=sanskararora.in
STATE="${XDG_STATE_HOME:-$HOME/.local/state}/pulumi"
API=https://api.cloudflare.com/client/v4

die() { echo "ERROR: $*" >&2; exit 1; }
cmd=${1:-}
case $cmd in
  install | preview | up | refresh | import-preview | import | tunnel-secret | adopt-rules | access-tokens) ;;
  *) die "usage: $0 install|preview|up|refresh|import-preview|import|tunnel-secret|adopt-rules|access-tokens" ;;
esac

capped() {
  local ctl
  ctl="/sys/fs/cgroup/user.slice/user-$(id -u).slice/user@$(id -u).service/cgroup.controllers"
  if ! { grep -qw memory "$ctl" 2>/dev/null && grep -qw cpu "$ctl"; }; then
    die "user systemd cannot cap memory and CPU here ($ctl); refusing to run uncapped"
  fi
  systemd-run --user --scope --quiet -p MemoryMax=5G -p MemorySwapMax=0 -p CPUQuota=600% nice -n 19 "$@"
}

if [[ $cmd == install ]]; then
  for c in uv systemd-run; do command -v $c >/dev/null || die "$c is required"; done
  echo "==> Installing the program's Python packages into .venv (capped; the first run downloads them)"
  capped uv sync --directory "$DIR" || die "uv sync failed (errors above)"
  echo "    done; commit uv.lock if it changed"
  exit 0
fi

case $cmd in
  preview | up | refresh | import-preview | import)
    command -v uv >/dev/null || die "uv is required"
    [[ -f $DIR/uv.lock ]] || die "no uv.lock yet; run: $0 install"
    capped uv sync --directory "$DIR" --locked --offline --quiet ||
      die "pyproject.toml changed after the last install, or .venv is incomplete; run: $0 install"
    ;;
esac

need=(pulumi jq curl openssl systemd-run)
[[ $cmd == tunnel-secret ]] && need+=(kubectl)
for c in "${need[@]}"; do command -v "$c" >/dev/null || die "$c is required"; done
git -C "$REPO" check-ignore -q "$FILE" || die "$FILE is not gitignored; refusing to write secrets there"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP" "$FILE.tmp"' EXIT
umask 077
[[ -s $FILE ]] || die "$FILE missing"
jq -e 'type == "object"' "$FILE" >/dev/null 2>&1 || die "$FILE is not a JSON object; fix it by hand. Nothing was changed."
chmod 600 "$FILE"

# save KEEP JQ_ARGS...: KEEP deletes the paths this write may change; anything else changing aborts the write.
save() {
  local keep=$1
  shift
  jq "$@" "$FILE" > "$FILE.tmp"
  [[ $(jq -S "$keep" "$FILE") == "$(jq -S "$keep" "$FILE.tmp")" ]] ||
    die "update would change other parts of $FILE; nothing was written"
  mv -f "$FILE.tmp" "$FILE"
}

jq -r '.pulumi.cloudflare.token // empty' "$FILE" | tr -d '\n' > "$TMP/token"
account_id=$(jq -r '.pulumi.cloudflare.account_id // empty' "$FILE")
if [[ ! -s $TMP/token ]] && jq -e '.pulumi.clouflare' "$FILE" >/dev/null 2>&1; then
  die "found .pulumi.clouflare: rename it to .pulumi.cloudflare and re-run"
fi
[[ -s $TMP/token ]] || die "no .pulumi.cloudflare.token in $FILE"
[[ $account_id =~ ^[0-9a-f]{32}$ ]] || die ".pulumi.cloudflare.account_id is missing or not a 32-character id"

# The token goes to curl through a header file, never on the command line.
printf 'Authorization: Bearer %s\n' "$(cat "$TMP/token")" > "$TMP/auth"
cf() { curl -fsS --max-time 20 -H @"$TMP/auth" "$API$1"; }

[[ $(cf "/accounts/$account_id/tokens/verify" | jq -r '.result.status') == active ]] ||
  die "Cloudflare says this is not an active token of account .pulumi.cloudflare.account_id"
cf "/zones?name=$ZONE" > "$TMP/zone.json" || die "token cannot list zones"
zone_id=$(jq -r '.result[0].id // empty' "$TMP/zone.json")
[[ -n $zone_id ]] || die "token cannot read zone $ZONE (needs Zone / Zone / Read on it)"
[[ $(jq -r '.result[0].account.id' "$TMP/zone.json") == "$account_id" ]] ||
  die "zone $ZONE belongs to a different account than .pulumi.cloudflare.account_id"
cf "/zones/$zone_id/dns_records?per_page=1" >/dev/null || die "token cannot read DNS records of $ZONE (needs Zone / DNS / Edit)"
cf "/accounts/$account_id/cfd_tunnel?is_deleted=false&per_page=1" >/dev/null || die "token cannot read tunnels (needs Account / Cloudflare Tunnel / Edit)"
cf "/zones/$zone_id/settings/always_use_https" >/dev/null || die "token cannot read the HTTPS settings of $ZONE (needs Zone / Zone Settings / Edit)"
# 200 or 404 (no such ruleset yet) means the token may look; 403 means a missing permission.
status() { curl -sS -o /dev/null -w '%{http_code}' --max-time 20 -H @"$TMP/auth" "$API$1"; }
for check in "http_ratelimit:Zone / Zone WAF / Edit" "http_request_cache_settings:Zone / Cache Rules / Edit" "http_request_dynamic_redirect:Zone / Dynamic URL Redirects / Edit"; do
  [[ $(status "/zones/$zone_id/rulesets/phases/${check%%:*}/entrypoint") =~ ^(200|404)$ ]] || die "token cannot read the ${check%%:*} rules of $ZONE (needs ${check#*:})"
done
cf "/accounts/$account_id/access/apps?per_page=1" >/dev/null || die "token cannot read Access applications (needs Account / Access: Apps and Policies / Edit)"
cf "/accounts/$account_id/access/service_tokens?per_page=1" >/dev/null || die "token cannot read Access service tokens (needs Account / Access: Service Tokens / Edit)"
echo "    token is active, sees zone $ZONE, its rules, the account's tunnels and Access"

jq -r '.pulumi.passphrase // empty' "$FILE" | tr -d '\n' > "$TMP/passphrase"
if [[ ! -s $TMP/passphrase ]]; then
  openssl rand -hex 32 | tr -d '\n' > "$TMP/passphrase"
  # shellcheck disable=SC2016 # $p is a jq variable
  save 'del(.pulumi.passphrase)' --rawfile p "$TMP/passphrase" '.pulumi.passphrase = $p'
  echo "    generated .pulumi.passphrase"
fi

mkdir -p "$STATE" && chmod 700 "$STATE"
export PULUMI_BACKEND_URL="file://$STATE"
export PULUMI_CONFIG_PASSPHRASE_FILE="$TMP/passphrase"
export PULUMI_SKIP_UPDATE_CHECK=true
CLOUDFLARE_API_TOKEN=$(cat "$TMP/token")
export CLOUDFLARE_API_TOKEN

cd "$DIR"
pulumi stack select "$STACK" >/dev/null 2>&1 || pulumi stack init "$STACK" --secrets-provider passphrase

# "TYPE name" -> record id for the zone's existing records, only for names with a single record of that type.
import_ids() {
  cf "/zones/$zone_id/dns_records?per_page=100" > "$TMP/records.json"
  [[ $(jq '.result_info.total_pages' "$TMP/records.json") == 1 ]] || die "more than 100 records; add paging to this script"
  LAB_CF_IMPORT_IDS=$(jq -c '[.result[] | {key: "\(.type) \(.name)", value: .id}] | group_by(.key) | map(select(length == 1) | .[0]) | from_entries' "$TMP/records.json")
  export LAB_CF_IMPORT_IDS
}

case $cmd in
  preview) capped pulumi preview --diff ;;
  up) capped pulumi up --diff ;;
  refresh) capped pulumi refresh --diff ;;
  import-preview) import_ids && capped pulumi preview --diff ;;
  import) import_ids && capped pulumi up --diff ;;
  adopt-rules)
    pulumi stack export > "$TMP/state.json"
    for pair in http_request_cache_settings:ruleset-cache http_request_dynamic_redirect:ruleset-redirects http_ratelimit:ruleset-ratelimit; do
      phase=${pair%%:*} name=${pair#*:}
      if jq -e --arg n "::$name" '.deployment.resources[]? | select(.urn | endswith($n))' "$TMP/state.json" >/dev/null; then
        echo "    $phase: already managed by Pulumi"
        continue
      fi
      if [[ $(status "/zones/$zone_id/rulesets/phases/$phase/entrypoint") == 404 ]]; then
        echo "    $phase: none in Cloudflare yet; up creates it"
        continue
      fi
      id=$(cf "/zones/$zone_id/rulesets/phases/$phase/entrypoint" | jq -r '.result.id // empty')
      [[ $id =~ ^[0-9a-f]{32}$ ]] || die "unexpected ruleset id for $phase: $id"
      capped pulumi import --yes --generate-code=false cloudflare:index/ruleset:Ruleset "$name" "zones/$zone_id/$id"
      echo "    $phase: adopted ruleset $id; the next preview shows how up will rewrite its rules"
    done
    ;;
  access-tokens)
    pulumi stack output serviceTokens --show-secrets --json > "$TMP/tokens.json" 2>/dev/null || die "the stack has no serviceTokens output yet; run up first"
    jq -e 'type == "object"' "$TMP/tokens.json" >/dev/null || die "unexpected serviceTokens output"
    # shellcheck disable=SC2016 # $t is a jq variable
    save 'del(.cloudflare.access_tokens)' --slurpfile t "$TMP/tokens.json" '.cloudflare.access_tokens = $t[0]'
    jq -r 'to_entries[] | "    \(.key): client id \(.value.clientId), expires \(.value.expiresAt)"' "$TMP/tokens.json"
    echo "    saved under .cloudflare.access_tokens in $FILE; show a secret with:"
    echo "    jq -r '.cloudflare.access_tokens[\"<app>\"].clientSecret' $FILE"
    ;;
  tunnel-secret)
    tunnel_id=$(pulumi stack output tunnelId 2>/dev/null) || die "the stack has no tunnelId output yet; run import first"
    [[ $tunnel_id =~ ^[0-9a-f-]{36}$ ]] || die "unexpected tunnelId output: $tunnel_id"
    tunnel_name=$(pulumi stack output tunnelName)
    cf "/accounts/$account_id/cfd_tunnel/$tunnel_id/token" | jq -r '.result // empty' | tr -d '\n' > "$TMP/tunnel_token"
    [[ -s $TMP/tunnel_token ]] || die "Cloudflare returned no run token for tunnel $tunnel_id"
    KEEP='del(.cloudflare.tunnel, .cloudflare.tunnel_old)'
    if jq -e '.cloudflare.tunnel' "$FILE" >/dev/null && [[ $(jq -r '.cloudflare.tunnel.id // empty' "$FILE") != "$tunnel_id" ]]; then
      save "$KEEP" '.cloudflare.tunnel_old = .cloudflare.tunnel'
      echo "    previous tunnel entry kept as .cloudflare.tunnel_old"
    fi
    # shellcheck disable=SC2016 # $id, $n and $t are jq variables
    save "$KEEP" --arg id "$tunnel_id" --arg n "$tunnel_name" --rawfile t "$TMP/tunnel_token" \
      '.cloudflare.tunnel = {id: $id, name: $n, token: $t}'
    kubectl create namespace cloudflared --dry-run=client -o yaml | kubectl apply -f - >/dev/null
    kubectl -n cloudflared create secret generic tunnel-token --from-file=token="$TMP/tunnel_token" \
      --dry-run=client -o yaml | kubectl apply -f - >/dev/null
    echo "    .cloudflare.tunnel and Secret cloudflared/tunnel-token now hold the run token of $tunnel_name ($tunnel_id)"
    echo "    Running cloudflared pods keep their current token until they restart."
    ;;
esac
