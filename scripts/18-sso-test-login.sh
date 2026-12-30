#!/usr/bin/env bash
# End-to-end check of the SSO: a real browser login through Hydra, Kratos and sso-ui with a
# temporary OAuth client that exists only while this script runs. Run on sunny.
# It prints the claims an app would receive, never the tokens or the client secret.
set -euo pipefail

NS=ory
ISSUER=https://auth.sanskararora.in
GROUPS_ALLOWED=admins
SCOPE="openid profile email offline_access"

usage() {
  cat <<'USAGE'
Usage: scripts/18-sso-test-login.sh [--groups <g1,g2>] [--scope "<scopes>"]

  --groups   groups the temporary app allows in (default: admins)
  --scope    scopes it asks for (default: "openid profile email offline_access")

Open the printed link in a browser and sign in. To see the "No access" page, pass a group you
are not in (for example --groups nobody); "Back to sso-test (temporary)" on that page ends the
script with the refusal.
USAGE
}

die() { echo "ERROR: $*" >&2; exit 1; }
for c in jq kubectl curl python3 openssl setsid; do command -v "$c" >/dev/null || die "$c is required"; done
while [[ $# -gt 0 ]]; do
  case $1 in
    --groups) GROUPS_ALLOWED=${2:?}; shift 2 ;;
    --scope) SCOPE=${2:?}; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) usage; exit 1 ;;
  esac
done

TMP=$(mktemp -d)
PF_PID=""
HYDRA=""
CLIENT_ID=""
cleanup() {
  trap '' INT TERM HUP # a second Ctrl-C must not cut the clean-up short
  set +e # the terminal may be gone, and a failing echo must not skip the rest
  if [[ -n $CLIENT_ID && -n $HYDRA ]]; then
    curl -fsS --max-time 10 -o /dev/null -X DELETE "$HYDRA/admin/clients/$CLIENT_ID" && echo "Temporary app $CLIENT_ID deleted." || echo "WARNING: could not delete the temporary app $CLIENT_ID; the next run of this script removes it." >&2
  fi
  [[ -n $PF_PID ]] && kill "$PF_PID" 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT
trap 'echo; echo "Stopped."; exit 130' INT TERM
umask 077

# The admin API has no login of its own: forward it on a random loopback address, which a page open in a
# browser cannot guess (other programs running on this machine still can find it).
ADDR="127.$((RANDOM % 254 + 1)).$((RANDOM % 254 + 1)).$((RANDOM % 254 + 1))"
# setsid: Ctrl-C must not reach the port-forward, cleanup still needs it to delete the app.
setsid kubectl -n "$NS" port-forward --address "$ADDR" svc/hydra-admin :4445 > "$TMP/pf.log" 2>&1 &
PF_PID=$!
for _ in $(seq 75); do
  port=$(sed -n "s/^Forwarding from ${ADDR//./\\.}:\([0-9]*\).*/\1/p" "$TMP/pf.log" | head -n1)
  [[ -n $port ]] && break
  sleep 0.2
done
[[ -n ${port:-} ]] || die "could not reach $NS/hydra-admin: $(tr '\n' ' ' < "$TMP/pf.log")"
HYDRA="http://$ADDR:$port"

# Apps left behind by a run that could not clean up.
curl -fsS "$HYDRA/admin/clients?client_name=sso-test%20%28temporary%29&page_size=100" | jq -r '.[] | select(.client_name == "sso-test (temporary)") | .client_id' | while read -r old; do
  curl -fsS --max-time 10 -o /dev/null -X DELETE "$HYDRA/admin/clients/$old" && echo "Removed leftover temporary app $old."
done

CB_PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
REDIRECT="http://127.0.0.1:$CB_PORT/callback"

jq -n --arg redirect "$REDIRECT" --arg scope "$SCOPE" --arg groups "$GROUPS_ALLOWED" '{
  client_name: "sso-test (temporary)",
  grant_types: ["authorization_code", "refresh_token"],
  response_types: ["code"],
  redirect_uris: [$redirect],
  scope: $scope,
  token_endpoint_auth_method: "client_secret_post",
  metadata: {allowed_groups: ($groups | split(","))}
}' > "$TMP/client-request.json"
code=$(curl -sS -o "$TMP/client.json" -w '%{http_code}' -X POST -H 'Content-Type: application/json' --data-binary "@$TMP/client-request.json" "$HYDRA/admin/clients")
[[ $code == 201 ]] || die "creating the temporary app failed (HTTP $code): $(jq -c 'del(.client_secret)' "$TMP/client.json" 2>/dev/null)"
CLIENT_ID=$(jq -r .client_id "$TMP/client.json")
jq -j .client_secret "$TMP/client.json" > "$TMP/secret"

state=$(openssl rand -hex 16)
nonce=$(openssl rand -hex 16)
openssl rand -hex 32 | tr -d '\n' > "$TMP/verifier"
challenge=$(openssl dgst -sha256 -binary "$TMP/verifier" | openssl base64 -A | tr '+/' '-_' | tr -d '=')

url="$ISSUER/oauth2/auth?$(jq -rn --arg c "$CLIENT_ID" --arg r "$REDIRECT" --arg s "$SCOPE" --arg st "$state" --arg n "$nonce" --arg ch "$challenge" \
  '{client_id: $c, response_type: "code", redirect_uri: $r, scope: $s, state: $st, nonce: $n, code_challenge: $ch, code_challenge_method: "S256"} | to_entries | map("\(.key)=\(.value | @uri)") | join("&")')"

echo "Temporary app $CLIENT_ID created (allowed groups: $GROUPS_ALLOWED)."
echo
echo "Open this in a browser on this machine and sign in:"
echo
echo "  $url"
echo
echo "Waiting up to 5 minutes for the browser to come back ..."
echo "(On a refusal page, click \"Back to sso-test (temporary)\" to report it here, or press Ctrl-C.)"

python3 - "$CB_PORT" "$TMP/callback" <<'PY'
import http.server, sys, time, urllib.parse

port, out = int(sys.argv[1]), sys.argv[2]

class Handler(http.server.BaseHTTPRequestHandler):
    timeout = 2  # a browser may open a spare connection and send nothing on it

    def do_GET(self):
        parsed = urllib.parse.urlparse(self.path)
        if parsed.path != "/callback":
            self.send_error(404)
            return
        with open(out, "w") as f:
            f.write(parsed.query)
        self.send_response(200)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.end_headers()
        self.wfile.write(b"Done. Go back to the terminal.\n")
        self.server.done = True

    def log_message(self, *args):
        pass

server = http.server.HTTPServer(("127.0.0.1", port), Handler)
server.done = False
deadline = time.monotonic() + 300
try:
    while not server.done and time.monotonic() < deadline:
        server.timeout = max(1, deadline - time.monotonic())
        server.handle_request()
except KeyboardInterrupt:
    pass
PY
[[ -s $TMP/callback ]] || die "the browser did not come back (timeout, or the sign-in was refused)"

param() { python3 -c 'import sys, urllib.parse; print(urllib.parse.parse_qs(open(sys.argv[1]).read()).get(sys.argv[2], [""])[0], end="")' "$TMP/callback" "$1"; }
err=$(param error)
[[ -z $err ]] || die "Hydra returned an error: $err: $(param error_description)"
[[ $(param state) == "$state" ]] || die "state mismatch in the callback"
param code > "$TMP/code"

token() { # token <output file> <curl form args...>
  local out=$1 code
  shift
  code=$(curl -sS -o "$out" -w '%{http_code}' -X POST "$ISSUER/oauth2/token" --data-urlencode "client_id=$CLIENT_ID" --data-urlencode "client_secret@$TMP/secret" "$@")
  [[ $code == 200 ]] || die "token request failed (HTTP $code): $(jq -c '{error, error_description}' "$out" 2>/dev/null)"
}
claims() { jq -r '.id_token | split(".")[1] | gsub("-"; "+") | gsub("_"; "/") | . + ("=" * ((4 - length % 4) % 4)) | @base64d | fromjson' "$1"; }
show() { jq '{sub, preferred_username, name, email, groups, amr, acr, aud, iss, lifetime_seconds: (.exp - .iat)}'; }

check() { # check <file>: the ID token is for this app, from this issuer, short-lived and carries groups
  claims "$1" | jq -e --arg iss "$ISSUER" --arg aud "$CLIENT_ID" \
    '.iss == $iss and .aud == [$aud] and (.exp - .iat) <= 300 and (.groups | length) > 0' >/dev/null ||
    die "unexpected ID token (issuer, audience, lifetime over 300 s, or no groups): see the claims above"
}

token "$TMP/tokens.json" --data-urlencode grant_type=authorization_code --data-urlencode "code@$TMP/code" --data-urlencode "redirect_uri=$REDIRECT" --data-urlencode "code_verifier@$TMP/verifier"
[[ $(claims "$TMP/tokens.json" | jq -r .nonce) == "$nonce" ]] || die "nonce mismatch in the ID token"

echo
echo "== ID token claims after sign-in"
claims "$TMP/tokens.json" | show
check "$TMP/tokens.json"

{ printf 'Authorization: Bearer '; jq -j .access_token "$TMP/tokens.json"; } > "$TMP/auth-header"
echo "== /userinfo with the access token"
code=$(curl -sS -o "$TMP/userinfo.json" -w '%{http_code}' -H "@$TMP/auth-header" "$ISSUER/userinfo")
[[ $code == 200 ]] || die "/userinfo answered HTTP $code"
jq '{sub, preferred_username, name, email, groups}' "$TMP/userinfo.json"
[[ $(jq -r .sub "$TMP/userinfo.json") == "$(claims "$TMP/tokens.json" | jq -r .sub)" ]] || die "/userinfo names another account than the ID token"
life=$(jq -r .expires_in "$TMP/tokens.json")
echo "== access token lifetime: $life seconds"
[[ $life -le 300 ]] || die "the access token lives longer than 300 seconds"

if [[ $(jq -r '.refresh_token // empty | length' "$TMP/tokens.json") -gt 0 ]]; then
  jq -j .refresh_token "$TMP/tokens.json" > "$TMP/refresh"
  token "$TMP/refreshed.json" --data-urlencode grant_type=refresh_token --data-urlencode "refresh_token@$TMP/refresh"
  echo "== ID token claims after a refresh"
  claims "$TMP/refreshed.json" | show
  check "$TMP/refreshed.json"
  sid=$(claims "$TMP/refreshed.json" | jq -r '.sid // empty')
  [[ -n $sid && $sid == "$(claims "$TMP/tokens.json" | jq -r .sid)" ]] || die "the refreshed ID token lost its sid: signing out from an app would fail"

  # The token hook must refuse a refresh once the app no longer allows any of the person's groups.
  echo '[{"op": "replace", "path": "/metadata/allowed_groups", "value": ["sso-test-nobody"]}]' > "$TMP/patch.json"
  code=$(curl -sS -o /dev/null -w '%{http_code}' -X PATCH -H 'Content-Type: application/json' --data-binary "@$TMP/patch.json" "$HYDRA/admin/clients/$CLIENT_ID")
  [[ $code == 200 ]] || die "changing the temporary app's groups failed (HTTP $code)"
  jq -j .refresh_token "$TMP/refreshed.json" > "$TMP/refresh"
  code=$(curl -sS -o "$TMP/refused.json" -w '%{http_code}' -X POST "$ISSUER/oauth2/token" --data-urlencode "client_id=$CLIENT_ID" --data-urlencode "client_secret@$TMP/secret" \
    --data-urlencode grant_type=refresh_token --data-urlencode "refresh_token@$TMP/refresh")
  [[ $code == 403 ]] || die "the token hook did not stop a refresh for a removed group (HTTP $code, expected 403)"
  echo "== refresh after the group was taken away: refused, as it must be"
else
  echo "== no refresh token issued (scope offline_access not requested or not granted)"
fi
echo
echo "All checks passed."
