#!/usr/bin/env bash
# Secrets for the Ory SSO stack (namespace `ory`). Run on sunny AFTER scripts/07-postgres-secrets.sh
# and BEFORE Flux applies apps/homelab/ory, and again after any rebuild.
#
# passwords.json (repo root, gitignored) is the record, section `.ory`. A value already in the file is
# reused, anything missing is generated; the GitHub OAuth App's client id and secret are asked for once.
# The file's values are then applied to the cluster. Nothing secret is printed or put on a command line.
#
# Changing a value later: runbooks/sso-secrets.md says what each one protects and how to replace it.
# Never edit kratos.secrets.cipher or hydra.secrets.system in the file.
#
# --recover: passwords.json was lost while the cluster still runs. Copies every value that is missing from
# the file back from the cluster's Secrets instead of generating it.
set -euo pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd)
FILE="$REPO/passwords.json"
NS=ory
PG_HOST=pg-rw.databases.svc.cluster.local
CLIENTS_FILE="$REPO/apps/homelab/ory/clients.yaml"
RECOVER=0
[[ ${1:-} == --recover ]] && RECOVER=1 && shift
[[ $# -eq 0 ]] || { echo "Usage: scripts/16-ory-secrets.sh [--recover]" >&2; exit 1; }

die() { echo "ERROR: $*" >&2; exit 1; }
for c in jq kubectl openssl base64; do command -v "$c" >/dev/null || die "$c is required"; done
git -C "$REPO" check-ignore -q "$FILE" || die "$FILE is not gitignored; refusing to write passwords there"

# One Secret per OAuth2Client in clients.yaml: the client id is the object's name, its Secret oidc-<name>.
mapfile -t CLIENTS < <(awk '$1 == "secretName:" { print $2 }' "$CLIENTS_FILE" | sed 's/^oidc-//')
[[ ${#CLIENTS[@]} -gt 0 ]] || die "no OAuth2Client with a secretName found in $CLIENTS_FILE"
for client in "${CLIENTS[@]}"; do
  [[ $client =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "unexpected secretName in $CLIENTS_FILE: oidc-$client"
  grep -qx "  name: $client" "$CLIENTS_FILE" || die "$CLIENTS_FILE: secretName oidc-$client has no OAuth2Client named $client"
done
[[ -s $FILE ]] || die "$FILE is missing; run scripts/07-postgres-secrets.sh first"
jq -e 'type == "object"' "$FILE" >/dev/null 2>&1 || die "$FILE is not a JSON object; fix it by hand. Nothing was changed."

TMP=$(mktemp -d)
trap 'rm -rf "$TMP" "$FILE.tmp"' EXIT
umask 077
chmod 600 "$FILE"

# Only ever writes .ory: the result must leave every other top-level key exactly as it was,
# and it replaces the file in one rename so an interrupted run can't leave it half written.
save() {
  jq "$@" "$FILE" > "$FILE.tmp"
  [[ $(jq -S 'del(.ory)' "$FILE") == "$(jq -S 'del(.ory)' "$FILE.tmp")" ]] ||
    die "update would change sections other than ory; nothing was written"
  mv -f "$FILE.tmp" "$FILE"
}

# Where the cluster keeps each value: "<secret> <key>".
declare -A LIVE=(
  [kratos-default]="kratos-secrets secretsDefault" [kratos-cookie]="kratos-secrets secretsCookie"
  [hydra-cookie]="hydra-secrets secretsCookie" [ui-cookie]="login-ui-secrets cookieSecret"
  [ui-csrf]="login-ui-secrets csrfSecret" [hook-key]="sso-ui-secrets tokenHookKey"
  [lookup-koshpal]="sso-ui-secrets lookupKoshpalKey"
  [reconciler-key]="iam-reconciler-secrets key" [reconciler-airflow]="iam-reconciler-secrets airflowPassword"
  [github-id]="kratos-secrets oidcProviders" [github-secret]="kratos-secrets oidcProviders"
)
for client in "${CLIENTS[@]}"; do LIVE[client-$client]="oidc-$client client-secret"; done

# recover <name> <json path>: with --recover, the cluster's value into $TMP/<name> and the file
recover() {
  local name=$1 path=$2 secret key
  [[ $RECOVER == 1 && -n ${LIVE[$name]:-} ]] || return 0 # keep() looks up its two itself
  read -r secret key <<< "${LIVE[$name]}"
  kubectl -n "$NS" get secret "$secret" --ignore-not-found -o "jsonpath={.data.$key}" > "$TMP/live.b64" ||
    die "the cluster could not be asked for ${path}; nothing was generated for it"
  base64 -d < "$TMP/live.b64" > "$TMP/$name"
  [[ -s $TMP/$name ]] || return 0
  case $name in
    github-id) jq -j '.[] | select(.id == "github") | .client_id' "$TMP/$name" > "$TMP/live"; mv "$TMP/live" "$TMP/$name" ;;
    github-secret) jq -j '.[] | select(.id == "github") | .client_secret' "$TMP/$name" > "$TMP/live"; mv "$TMP/live" "$TMP/$name" ;;
  esac
  # shellcheck disable=SC2016 # $p and $v are jq variables
  save --argjson p "$path" --rawfile v "$TMP/$name" '.ory |= ((. // {}) | setpath($p; $v))'
  echo "    copied ${path} from the cluster into the file"
}

# value <jq path under .ory, as a JSON array> <bytes of randomness> -> $TMP/<name>, generated if missing
value() {
  local name=$1 path=$2 bytes=$3
  jq -r --argjson p "$path" '.ory | getpath($p) // empty' "$FILE" | tr -d '\n' > "$TMP/$name"
  [[ -s $TMP/$name ]] || recover "$name" "$path"
  if [[ ! -s $TMP/$name ]]; then
    openssl rand -hex "$bytes" | tr -d '\n' > "$TMP/$name"
    # shellcheck disable=SC2016 # $p and $v are jq variables
    save --argjson p "$path" --rawfile v "$TMP/$name" '.ory |= ((. // {}) | setpath($p; $v))'
    echo "    generated ${path}"
  fi
}

# keep <name> <json path> <secret> <key> <bytes>: like value, but a value that exists only in the cluster
# is copied into the file, and nothing is generated unless the cluster answered that it has none.
# These two must never be replaced: data stored under them would be unreadable.
keep() {
  local name=$1 path=$2 secret=$3 key=$4 bytes=$5
  kubectl -n "$NS" get secret "$secret" --ignore-not-found -o "jsonpath={.data.$key}" > "$TMP/$name.b64" ||
    die "the cluster could not be asked for ${path}; nothing was generated for it"
  base64 -d < "$TMP/$name.b64" > "$TMP/$name.live"
  jq -r --argjson p "$path" '.ory | getpath($p) // empty' "$FILE" | tr -d '\n' > "$TMP/$name"
  if [[ -s $TMP/$name && -s $TMP/$name.live ]] && ! cmp -s "$TMP/$name" "$TMP/$name.live"; then
    die "${path} in $FILE differs from the cluster's value, which the stored data depends on. If the cluster is right, delete the entry from the file and run this again; it is then copied back"
  fi
  if [[ ! -s $TMP/$name ]]; then
    if [[ -s $TMP/$name.live ]]; then
      cp "$TMP/$name.live" "$TMP/$name"
      # shellcheck disable=SC2016 # $p and $v are jq variables
      save --argjson p "$path" --rawfile v "$TMP/$name" '.ory |= ((. // {}) | setpath($p; $v))'
      echo "    copied ${path} from the cluster into the file"
      return 0
    fi
  fi
  value "$name" "$path" "$bytes"
}

# ask <name> <jq path> <prompt> <silent: 0|1> -> $TMP/<name>, asked for if missing
ask() {
  local name=$1 path=$2 prompt=$3 silent=$4 answer
  jq -r --argjson p "$path" '.ory | getpath($p) // empty' "$FILE" | tr -d '\n' > "$TMP/$name"
  [[ -s $TMP/$name ]] || recover "$name" "$path"
  if [[ ! -s $TMP/$name ]]; then
    [[ -t 0 ]] || die "$prompt is not in $FILE and there is no terminal to ask on"
    if [[ $silent == 1 ]]; then read -rsp "$prompt (input hidden): " answer; echo; else read -rp "$prompt: " answer; fi
    [[ -n $answer ]] || die "empty value for $prompt"
    printf '%s' "$answer" > "$TMP/$name"
    unset answer
    # shellcheck disable=SC2016
    save --argjson p "$path" --rawfile v "$TMP/$name" '.ory |= ((. // {}) | setpath($p; $v))'
  fi
}

for user in kratos hydra keto sso_ui; do
  jq -r --arg u "$user" '.postgres.users[$u] // empty' "$FILE" | tr -d '\n' > "$TMP/pg-$user"
  [[ -s $TMP/pg-$user ]] || die "no Postgres password for $user in $FILE; run scripts/07-postgres-secrets.sh first"
  pool='&max_conns=10&max_idle_conns=4'
  [[ $user != sso_ui ]] || pool='&connect_timeout=3' # sso-ui sets its own pool
  # The passwords are hex (script 07), so they need no URL escaping.
  grep -Eq '^[A-Za-z0-9]+$' "$TMP/pg-$user" || die "Postgres password for $user has characters that would need URL escaping"
  { printf 'postgres://%s:' "$user"; cat "$TMP/pg-$user"; printf '@%s:5432/%s?sslmode=require%s' "$PG_HOST" "$user" "$pool"; } > "$TMP/dsn-$user"
done

# xchacha20-poly1305 needs exactly 32 characters: 16 random bytes as hex.
value kratos-default '["kratos","secrets","default"]' 32
value kratos-cookie  '["kratos","secrets","cookie"]'  32
keep  kratos-cipher  '["kratos","secrets","cipher"]'  kratos-secrets secretsCipher 16
keep  hydra-system   '["hydra","secrets","system"]'   hydra-secrets secretsSystem 32
value hydra-cookie   '["hydra","secrets","cookie"]'   32
value ui-cookie      '["login_ui","cookie_secret"]'   32
value ui-csrf        '["login_ui","csrf_secret"]'     32
value hook-key       '["sso_ui","token_hook_key"]'   32
value lookup-koshpal '["sso_ui","lookup_koshpal_key"]' 32
value reconciler-key '["iam_reconciler","key"]' 32
value reconciler-airflow '["iam_reconciler","airflow_password"]' 24
[[ $(wc -c < "$TMP/kratos-cipher") -eq 32 ]] || die ".ory.kratos.secrets.cipher must be exactly 32 characters"

ask github-id     '["github","client_id"]'     "GitHub OAuth App client ID" 0
ask github-secret '["github","client_secret"]' "GitHub OAuth App client secret" 1

# Kratos reads its sign-in providers from one environment variable holding a JSON list.
# Registration is off, so the mapper is never used to create anybody; it only has to be valid.
# user:email (read-only) lets sso-ui offer the person's verified addresses.
printf '%s' 'local claims = std.extVar("claims"); { identity: { traits: {} } }' | base64 -w0 > "$TMP/mapper"
jq -n --rawfile id "$TMP/github-id" --rawfile secret "$TMP/github-secret" --rawfile mapper "$TMP/mapper" \
  '[{id: "github", provider: "github", label: "GitHub", client_id: $id, client_secret: $secret, mapper_url: ("base64://" + $mapper), scope: ["user:email"]}]' \
  > "$TMP/oidc-providers"

# Hydra sends this header to sso-ui's token hook; sso-ui holds the bare key.
{ printf 'Bearer '; cat "$TMP/hook-key"; } > "$TMP/hook-auth"

kubectl create namespace "$NS" --dry-run=client -o yaml | kubectl apply -f - >/dev/null

apply() { # apply <secret name> <key=file>...
  local name=$1 args=() kv
  shift
  for kv in "$@"; do args+=(--from-file="$kv"); done
  kubectl -n "$NS" create secret generic "$name" "${args[@]}" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  echo "    applied $NS/$name"
}

apply kratos-secrets dsn="$TMP/dsn-kratos" secretsDefault="$TMP/kratos-default" secretsCookie="$TMP/kratos-cookie" \
  secretsCipher="$TMP/kratos-cipher" oidcProviders="$TMP/oidc-providers"
apply hydra-secrets dsn="$TMP/dsn-hydra" secretsSystem="$TMP/hydra-system" secretsCookie="$TMP/hydra-cookie" tokenHookAuth="$TMP/hook-auth"
apply keto-secrets dsn="$TMP/dsn-keto"
apply login-ui-secrets cookieSecret="$TMP/ui-cookie" csrfSecret="$TMP/ui-csrf"
apply sso-ui-secrets tokenHookKey="$TMP/hook-key" lookupKoshpalKey="$TMP/lookup-koshpal" dbURL="$TMP/dsn-sso_ui" reconcilerKey="$TMP/reconciler-key"
apply iam-reconciler-secrets key="$TMP/reconciler-key" airflowPassword="$TMP/reconciler-airflow"
# koshpal's copy of its lookup key, in its own namespace because a pod cannot read another one's Secrets.
kubectl create namespace koshpal --dry-run=client -o yaml | kubectl apply -f - >/dev/null
NS=koshpal apply sso-lookup key="$TMP/lookup-koshpal"

# hydra-maester registers each client with exactly these credentials, and Envoy Gateway's oidc policy
# reads the same Secret. The secret is hex on purpose: Envoy sends it in a Basic header without escaping.
for client in "${CLIENTS[@]}"; do
  value "client-$client" "[\"clients\",\"$client\",\"client_secret\"]" 24
  printf '%s' "$client" > "$TMP/client-id-$client"
  apply "oidc-$client" client-id="$TMP/client-id-$client" client-secret="$TMP/client-$client"
done

# Grafana and Airflow sign people in themselves and read their client secret as an environment variable.
kubectl create namespace monitoring --dry-run=client -o yaml | kubectl apply -f - >/dev/null
NS=monitoring apply grafana-oidc GF_AUTH_GENERIC_OAUTH_CLIENT_SECRET="$TMP/client-grafana"
kubectl create namespace airflow --dry-run=client -o yaml | kubectl apply -f - >/dev/null
NS=airflow apply airflow-oidc client-secret="$TMP/client-airflow"
NS=koshpal apply koshpal-oidc client-id="$TMP/client-id-koshpal" client-secret="$TMP/client-koshpal"

save '.ory |= ((. // {}) | .issuer = "https://auth.sanskararora.in" | .github.callback = "https://auth.sanskararora.in/self-service/methods/oidc/callback/github")'
echo "Ory secrets recorded in $FILE (section .ory, mode 600, gitignored)."
echo "Pods read these at start: after changing a value, restart with"
echo "    kubectl -n $NS rollout restart deploy/kratos deploy/hydra deploy/login-ui deploy/sso-ui deploy/iam-reconciler"
echo "A new Airflow password of iam-reconciler also needs: scripts/23-airflow-reconciler-account.sh"
echo "A changed OAuth client secret also needs the client re-registered: see runbooks/sso-secrets.md."
