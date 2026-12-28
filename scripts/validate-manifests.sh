#!/usr/bin/env bash
# Builds every Flux path, fills ${VARS} with example values (as Flux would from
# cluster-settings) and validates the result against Kubernetes + CRD schemas.
set -euo pipefail
cd "$(dirname "$0")/.."

export POD_CIDR=10.42.0.0/16 DIRECT_HOSTS=mc.lab.example.com
export DOMAIN=lab.example.com ACME_EMAIL=admin@example.com TIMEZONE=UTC \
  METALLB_RANGE=10.10.20.200-10.10.20.250 TRAEFIK_IP=10.10.20.200 ADGUARD_IP=10.10.20.53 \
  LONGHORN_BACKUP_TARGET=s3://bucket@auto/longhorn \
  RACK_LED_NODE=k3s-srv-01 RACK_LED_SLOTS=k3s-srv-01 RACK_LED_IMAGE=ghcr.io/example/rack-led:latest \
  MGMT_NET=10.10.99 SWITCH_IP=10.10.99.2
vars='${DOMAIN} ${ACME_EMAIL} ${TIMEZONE} ${METALLB_RANGE} ${TRAEFIK_IP} ${ADGUARD_IP} ${LONGHORN_BACKUP_TARGET} ${RACK_LED_NODE} ${RACK_LED_SLOTS} ${RACK_LED_IMAGE} ${MGMT_NET} ${SWITCH_IP} ${POD_CIDR} ${DIRECT_HOSTS}'

stream=$({
  for d in kubernetes/infrastructure/controllers kubernetes/infrastructure/configs kubernetes/apps; do
    kubectl kustomize "$d"; echo '---'
  done
  for f in kubernetes/flux/*.yaml kubernetes/apps/rack-led.yaml kubernetes/apps/cloudflared.yaml kubernetes/apps/ddns.yaml kubernetes/apps/traefik-mesh-companion.yaml; do cat "$f"; echo '---'; done
} | envsubst "$vars")

# Schemas come from raw.githubusercontent.com, which throttles CI runners: keep them in a cache
# (restored by CI between runs) and retry, so only the ones still missing are fetched again.
cache=${KUBECONFORM_CACHE:-$HOME/.cache/kubeconform}
mkdir -p "$cache"
validate() {
  local input; input=$(cat)
  for attempt in 1 2 3; do
    out=$(kubeconform_run <<<"$input" 2>&1) && { echo "$out" | tail -1; return 0; }
    # Retry only a pass whose failures are all schema downloads (both kubeconform wordings);
    # an invalid manifest fails right away.
    if grep -qE 'Invalid: [1-9]' <<<"$out" \
      || ! grep -qE 'failed downloading schema|error while downloading schema' <<<"$out"; then
      echo "$out"; return 1
    fi
    [ "$attempt" -lt 3 ] || break
    echo "schema download throttled (attempt $attempt), retrying in $((attempt * 20))s" >&2
    sleep $((attempt * 20))
  done
  echo "$out"; return 1
}
kubeconform_run() {
  kubeconform -strict -summary -ignore-missing-schemas -cache "$cache" \
    -schema-location default \
    -schema-location 'https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'
}

echo "== Manifests"
validate <<<"$stream"

# Charts too, rendered with our values (needs helm + python3-yaml; skipped without helm).
if command -v helm >/dev/null; then
  echo "== Helm charts"
  python3 scripts/render-charts.py <<<"$stream" | validate
fi
