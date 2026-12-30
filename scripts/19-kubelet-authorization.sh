#!/usr/bin/env bash
# Run on msi. Without an argument: read-only check. --apply: makes the kubelet ask the API server what a
# caller may do (Webhook), instead of allowing everything to anyone with a cluster login (AlwaysAllow).
# --apply restarts the control plane (running pods keep running), watches, and puts the old settings
# back by itself if anything stays unhealthy. --rollback does that by hand.
set -euo pipefail
[[ $EUID -eq 0 ]] && { echo "Run as your normal user; it will sudo where needed." >&2; exit 1; }

MODE=check
case "${1:-}" in
  "") ;;
  --apply) MODE=apply ;;
  --rollback) MODE=rollback ;;
  *) echo "usage: $0 [--apply | --rollback]" >&2; exit 2 ;;
esac
[[ $(hostname -s) == msi ]] || { echo "Run this on msi." >&2; exit 1; }

ARGS=/var/snap/microk8s/current/args
BACKUP=/var/snap/microk8s/common/kubelet-args.before-authorization
K=(sudo /snap/microk8s/current/kubectl --kubeconfig=/var/snap/microk8s/current/credentials/client.config)
GATE_TIMEOUT=300
GATE_STEP=10
GATE_PASSES=6
WHY=""
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
umask 077

restart() { sudo snap restart microk8s.daemon-kubelite; }

# kubelet <service account> <path> -> HTTP status the kubelet gives that account
kubelet() {
  local token
  token=$("${K[@]}" -n monitoring create token "$1" --duration=10m 2>/dev/null) || { echo none; return 0; }
  printf 'Authorization: Bearer %s\n' "$token" > "$TMP/auth"
  curl -sk -o /dev/null -w '%{http_code}' --max-time 10 -H @"$TMP/auth" "https://127.0.0.1:10250$2" || true
}

mode() { "${K[@]}" get --raw /api/v1/nodes/msi/proxy/configz 2>/dev/null | grep -o '"authorization":{"mode":"[A-Za-z]*"' | cut -d'"' -f6 || true; }

# May the API server itself keep using the kubelet (logs, exec, port-forward)?
apiserver_allowed() {
  local cert subject cn verb args=()
  cert=$(sudo grep -h -- '--kubelet-client-certificate' "$ARGS/kube-apiserver" | cut -d= -f2)
  # shellcheck disable=SC2016 # expanded by hand below: the args file uses the literal text ${SNAP_DATA}
  cert=${cert/'${SNAP_DATA}'//var/snap/microk8s/current}
  [[ -n $cert ]] || { echo "    FAIL the API server has no client certificate for the kubelet"; return 1; }
  subject=$(sudo openssl x509 -in "$cert" -noout -subject -nameopt multiline) || return 1
  cn=$(sed -n 's/^ *commonName *= //p' <<< "$subject")
  while read -r group; do [[ -n $group ]] && args+=(--as-group="$group"); done < <(sed -n 's/^ *organizationName *= //p' <<< "$subject")
  for verb in get create; do
    if ! "${K[@]}" auth can-i --quiet --as="$cn" "${args[@]}" "$verb" nodes --subresource=proxy 2>/dev/null; then
      echo "    FAIL $cn may not $verb nodes/proxy: kubectl logs and exec would stop working"
      return 1
    fi
  done
  echo "    ok   API server ($cn) may use the kubelet"
}

gate() {
  local bad code
  WHY=""
  "${K[@]}" get --raw /readyz >/dev/null 2>&1 || { WHY="API not ready"; return 1; }
  [[ $("${K[@]}" get node msi --no-headers 2>/dev/null | awk '{ print $2 }') == Ready ]] || { WHY="node msi not Ready"; return 1; }
  [[ $(mode) == Webhook ]] || { WHY="kubelet does not report Webhook"; return 1; }
  code=$(kubelet victoria-metrics /metrics/cadvisor)
  [[ $code == 200 ]] || { WHY="VictoriaMetrics cannot scrape the kubelet ($code)"; return 1; }
  code=$(kubelet default /pods)
  [[ $code == 403 ]] || { WHY="an ordinary service account still gets $code from the kubelet, expected 403"; return 1; }
  "${K[@]}" -n monitoring logs victoria-metrics-0 --all-containers --tail=1 >/dev/null 2>&1 || { WHY="kubectl logs fails"; return 1; }
  bad=$("${K[@]}" get pods -A --field-selector spec.nodeName=msi --no-headers 2>/dev/null |
    awk '$4 == "Completed" { next } { split($3, r, "/"); if ($4 != "Running" || r[1] != r[2]) print $1 "/" $2 }' | sort | comm -23 - "$TMP/bad-before")
  [[ -z $bad ]] || { WHY="pods not ready: $(tr '\n' ' ' <<< "$bad")"; return 1; }
}

rollback() {
  sudo test -s "$BACKUP" || { echo "No backup at $BACKUP; nothing was changed." >&2; exit 1; }
  sudo cp "$BACKUP" "$ARGS/kubelet"
  restart
  echo "Old kubelet settings are back."
}

sudo -v
if [[ $MODE == rollback ]]; then rollback; exit 0; fi

echo "==> Now"
echo "    kubelet mode: $(mode)"
echo "    an ordinary service account asking for all pods gets: $(kubelet default /pods) (200 = open, 403 = closed)"
metrics=$(kubelet victoria-metrics /metrics/cadvisor)
echo "    VictoriaMetrics asking for metrics gets: $metrics"
[[ $metrics == 200 ]] || { echo "    FAIL expected 200. Nothing was changed." >&2; exit 1; }
apiserver_allowed || { echo "Nothing was changed." >&2; exit 1; }
"${K[@]}" auth can-i --quiet --as=system:serviceaccount:monitoring:victoria-metrics get nodes --subresource=metrics 2>/dev/null ||
  { echo "    FAIL VictoriaMetrics may not get nodes/metrics. Nothing was changed." >&2; exit 1; }
echo "    ok   VictoriaMetrics may read kubelet metrics"

if [[ $MODE == check ]]; then echo; echo "Check passed; nothing was changed."; exit 0; fi
if [[ $(mode) == Webhook ]]; then echo; echo "Already on; nothing was changed."; exit 0; fi

"${K[@]}" get pods -A --field-selector spec.nodeName=msi --no-headers |
  awk '$4 == "Completed" { next } { split($3, r, "/"); if ($4 != "Running" || r[1] != r[2]) print $1 "/" $2 }' | sort > "$TMP/bad-before"
[[ ! -s $TMP/bad-before ]] || echo "    not ready already, ignored: $(tr '\n' ' ' < "$TMP/bad-before")"

echo "==> Turning on kubelet authorization (control plane restarts; running pods keep running)"
sudo cp "$ARGS/kubelet" "$BACKUP"
sudo sed -i '/^--authorization-mode/d' "$ARGS/kubelet"
sudo sed -i -e '$a\' "$ARGS/kubelet"
echo '--authorization-mode=Webhook' | sudo tee -a "$ARGS/kubelet" >/dev/null
restart || echo "WARN: restart reported an error; the health watch decides whether to roll back"

echo "==> Watching (up to ${GATE_TIMEOUT}s, needs $GATE_PASSES clean checks in a row)"
start=$SECONDS passes=0
while (( SECONDS - start < GATE_TIMEOUT )); do
  if gate; then
    passes=$((passes + 1))
    echo "    clean check $passes/$GATE_PASSES"
    if (( passes >= GATE_PASSES )); then echo; echo "Done: the kubelet now checks permissions."; exit 0; fi
  else
    passes=0
    echo "    waiting: $WHY"
  fi
  sleep "$GATE_STEP"
done
echo; echo "==> Unhealthy after ${GATE_TIMEOUT}s: $WHY"; echo "==> Rolling back"
rollback
echo "Paste this output."
exit 1
