#!/usr/bin/env bash
# koshpal's own Secrets (namespace `koshpal`). Run on sunny AFTER scripts/07-postgres-secrets.sh and
# BEFORE Flux applies apps/homelab/koshpal, and again after any rebuild. Its OAuth client and lookup key
# come from scripts/16-ory-secrets.sh.
#
# passwords.json (repo root, gitignored) is the record, section `.koshpal`. The key in it encrypts the
# tokens koshpal stores: a value in the file is reused, one that only exists in the cluster is copied
# into the file, and only if neither has it a new one is generated. Nothing secret is printed.
set -euo pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd)
FILE="$REPO/passwords.json"
NS=koshpal
PG_HOST=pg-rw.databases.svc.cluster.local

die() { echo "ERROR: $*" >&2; exit 1; }
for c in jq kubectl openssl base64; do command -v "$c" >/dev/null || die "$c is required"; done
git -C "$REPO" check-ignore -q "$FILE" || die "$FILE is not gitignored; refusing to write passwords there"
[[ -s $FILE ]] || die "$FILE is missing; run scripts/07-postgres-secrets.sh first"
jq -e 'type == "object"' "$FILE" >/dev/null 2>&1 || die "$FILE is not a JSON object; fix it by hand. Nothing was changed."

TMP=$(mktemp -d)
trap 'rm -rf "$TMP" "$FILE.tmp"' EXIT
umask 077
chmod 600 "$FILE"

# Only ever writes .koshpal: the result must leave every other top-level key exactly as it was,
# and it replaces the file in one rename so an interrupted run can't leave it half written.
save() {
  jq "$@" "$FILE" > "$FILE.tmp"
  [[ $(jq -S 'del(.koshpal)' "$FILE") == "$(jq -S 'del(.koshpal)' "$FILE.tmp")" ]] ||
    die "update would change sections other than koshpal; nothing was written"
  mv -f "$FILE.tmp" "$FILE"
}

jq -r '.postgres.users.koshpal // empty' "$FILE" | tr -d '\n' > "$TMP/pg"
[[ -s $TMP/pg ]] || die "no Postgres password for koshpal in $FILE; run scripts/07-postgres-secrets.sh first"
# The password is hex (script 07), so it needs no URL escaping.
grep -Eq '^[A-Za-z0-9]+$' "$TMP/pg" || die "the Postgres password for koshpal has characters that would need URL escaping"
{ printf 'postgres://koshpal:'; cat "$TMP/pg"; printf '@%s:5432/koshpal?sslmode=require' "$PG_HOST"; } > "$TMP/url"

jq -r '.koshpal.secret_key // empty' "$FILE" | tr -d '\n' > "$TMP/key"
if [[ ! -s $TMP/key ]]; then
  kubectl -n "$NS" get secret koshpal-key --ignore-not-found -o jsonpath='{.data.key}' > "$TMP/key.b64" ||
    die "the key is not in $FILE and the cluster could not be asked for it; nothing was generated"
  base64 -d < "$TMP/key.b64" > "$TMP/key"
  [[ -s $TMP/key ]] || openssl rand -base64 32 | tr -d '\n' > "$TMP/key"
  # shellcheck disable=SC2016 # $k is a jq variable
  save --rawfile k "$TMP/key" '.koshpal.secret_key = $k'
fi
[[ $(base64 -d < "$TMP/key" | wc -c) -eq 32 ]] || die ".koshpal.secret_key must be 32 bytes, base64 encoded"

kubectl create namespace "$NS" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
secret() {
  local name=$1; shift
  kubectl -n "$NS" create secret generic "$name" "$@" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  echo "    $NS/$name"
}
secret koshpal-db --from-file=url="$TMP/url"
secret koshpal-key --from-file=key="$TMP/key"
echo "Recorded in $FILE under .koshpal (mode 600, gitignored)."
echo "koshpal reads these at start: after a change, kubectl -n $NS rollout restart deploy/koshpal"
