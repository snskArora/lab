#!/usr/bin/env bash
# Secrets for the public site (my_site) and GoatCounter. Run on sunny BEFORE listing apps/homelab/exposed_sites/automation (only for automatic deploys) and
# apps/homelab/goatcounter in apps/homelab/kustomization.yaml, after 07-postgres-secrets.sh knows the goatcounter
# user, and again after a password change.
#
#   flux-system/exposed-sites-receiver token          HMAC secret for the Flux Receiver   .exposed_sites.receiver_token (generated once)
#   flux-system/lab-image-updates   identity, ...  read-write deploy key on lab        .exposed_sites.image_updates_key (generated once)
#   goatcounter/goatcounter-db      dsn            Postgres DSN for GoatCounter        from .postgres.users.goatcounter (read only;
#                                                                                        skipped until 07 knows the goatcounter user)
#
# After the first run, add the printed public key to github.com/snskarora/lab as a deploy key WITH write access,
# and put the receiver token into the my_site repo secret FLUX_RECEIVER_TOKEN.
set -euo pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd)
FILE="$REPO/passwords.json"
DB_HOST=pg-rw.databases.svc:5432
GITHUB_ED25519=SHA256:+DiY3wvvV6TuJJhbpZisF/zLDA0zPMSvHdkr4UvCOqU # docs.github.com, "GitHub's SSH key fingerprints"

die() { echo "ERROR: $*" >&2; exit 1; }
for c in jq kubectl openssl ssh-keygen ssh-keyscan; do command -v $c >/dev/null || die "$c is required"; done
git -C "$REPO" check-ignore -q "$FILE" || die "$FILE is not gitignored; refusing to write passwords there"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP" "$FILE.tmp"' EXIT
umask 077
[[ -s $FILE ]] || die "$FILE missing; run scripts/07-postgres-secrets.sh first"
jq -e 'type == "object"' "$FILE" >/dev/null 2>&1 || die "$FILE is not a JSON object; fix it by hand. Nothing was changed."
chmod 600 "$FILE"

# Only ever writes .exposed_sites (same guard as 07, 09 and 12).
save() {
  jq "$@" "$FILE" > "$FILE.tmp"
  [[ $(jq -S 'del(.exposed_sites)' "$FILE") == "$(jq -S 'del(.exposed_sites)' "$FILE.tmp")" ]] ||
    die "update would change sections other than exposed_sites; nothing was written"
  mv -f "$FILE.tmp" "$FILE"
}

jq -r '.postgres.users.goatcounter // empty' "$FILE" | tr -d '\n' > "$TMP/dbpw"
if [[ -s $TMP/dbpw ]]; then
  grep -Eq '^[A-Za-z0-9._~-]+$' "$TMP/dbpw" || die ".postgres.users.goatcounter has characters that need URL encoding; regenerate it with 07"
else
  echo "    no .postgres.users.goatcounter yet: skipping goatcounter/goatcounter-db (add goatcounter:pg-goatcounter to 07, run it, then rerun this)"
fi

jq -r '.exposed_sites.receiver_token // empty' "$FILE" | tr -d '\n' > "$TMP/token"
if [[ ! -s $TMP/token ]]; then
  openssl rand -hex 32 | tr -d '\n' > "$TMP/token"
  echo "    generated .exposed_sites.receiver_token"
fi

jq -r '.exposed_sites.image_updates_key // empty' "$FILE" > "$TMP/identity"
if [[ ! -s $TMP/identity ]]; then
  rm -f "$TMP/identity"
  ssh-keygen -q -t ed25519 -N '' -C flux-image-updates@lab -f "$TMP/identity"
  echo "    generated .exposed_sites.image_updates_key"
fi
ssh-keygen -y -f "$TMP/identity" > "$TMP/identity.pub"
ssh-keyscan -t ed25519 github.com 2>/dev/null > "$TMP/known_hosts"
[[ -s $TMP/known_hosts ]] || die "ssh-keyscan github.com returned nothing"
[[ $(ssh-keygen -lf "$TMP/known_hosts" | awk '{print $2}') == "$GITHUB_ED25519" ]] ||
  die "github.com host key does not match GitHub's published fingerprint $GITHUB_ED25519"

# shellcheck disable=SC2016 # $t and $k are jq variables
save --rawfile t "$TMP/token" --rawfile k "$TMP/identity" '.exposed_sites.receiver_token = $t | .exposed_sites.image_updates_key = $k'


secret() {
  local ns=$1 name=$2; shift 2
  kubectl create namespace "$ns" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  kubectl -n "$ns" create secret generic "$name" "$@" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  echo "    $ns/$name"
}
secret flux-system exposed-sites-receiver --from-file=token="$TMP/token"
secret flux-system lab-image-updates --from-file=identity="$TMP/identity" --from-file=identity.pub="$TMP/identity.pub" --from-file=known_hosts="$TMP/known_hosts"
if [[ -s $TMP/dbpw ]]; then
  printf 'postgresql+postgres://goatcounter:%s@%s/goatcounter?sslmode=require' "$(cat "$TMP/dbpw")" "$DB_HOST" > "$TMP/dsn"
  secret goatcounter goatcounter-db --from-file=dsn="$TMP/dsn"
fi

echo "Recorded in $FILE under .exposed_sites (mode 600, gitignored)."
echo "Deploy key for github.com/snskarora/lab (allow write access):"
cat "$TMP/identity.pub"
