#!/usr/bin/env bash
# Domain + cert binding step (spec section 6.3). Runs in CI for the service
# labelled x-azure-expose=true only.
#
#   1. Pull the internal-CA-issued TLS cert (PFX) from the shared Key Vault.
#   2. Upload it to the shared Container Apps Environment (idempotent).
#   3. az containerapp hostname add + bind for the app.
#   4. Create the private DNS A record (all records point at the CAE's single
#      static internal IP; per-app routing is by SNI/hostname at the Envoy
#      layer, not by IP).
#   5. Print the resulting URL for the job summary.
#
# The CI identity holds ONLY the narrow roles the provisioner granted it:
# Key Vault Secrets User on the cert, a custom cert-binding role on the CAE,
# and Private DNS Zone Contributor on the zone. No secrets are stored in the
# repo or in GitHub — the PFX is fetched at run time over OIDC-authenticated
# Azure RBAC and written to the runner's ephemeral disk only.
set -euo pipefail

usage() {
  echo "usage: bind_domain.sh --app <name> --resource-group <rg> --environment-id <cae id> \\" >&2
  echo "         --key-vault <vault> --cert-name <kv cert/secret name> \\" >&2
  echo "         --dns-zone <zone name> --dns-zone-rg <rg>" >&2
  exit 2
}

APP="" RG="" ENV_ID="" KEY_VAULT="" CERT_NAME="" DNS_ZONE="" DNS_ZONE_RG=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --app) APP="$2"; shift 2 ;;
    --resource-group) RG="$2"; shift 2 ;;
    --environment-id) ENV_ID="$2"; shift 2 ;;
    --key-vault) KEY_VAULT="$2"; shift 2 ;;
    --cert-name) CERT_NAME="$2"; shift 2 ;;
    --dns-zone) DNS_ZONE="$2"; shift 2 ;;
    --dns-zone-rg) DNS_ZONE_RG="$2"; shift 2 ;;
    *) usage ;;
  esac
done
[[ -n "$APP" && -n "$RG" && -n "$ENV_ID" && -n "$KEY_VAULT" && -n "$CERT_NAME" \
   && -n "$DNS_ZONE" && -n "$DNS_ZONE_RG" ]] || usage

ENV_NAME="${ENV_ID##*/}"
ENV_RG="$(sed -n 's|.*/resourceGroups/\([^/]*\)/.*|\1|p' <<<"$ENV_ID")"
HOSTNAME="${APP}.${DNS_ZONE}"

echo "==> binding ${HOSTNAME} to container app ${APP}"

# --- 1. Fetch PFX from Key Vault (never echoed; removed on exit) -----------
PFX_FILE="$(mktemp -t cert-XXXXXX.pfx)"
trap 'rm -f "$PFX_FILE"' EXIT
az keyvault secret show --vault-name "$KEY_VAULT" --name "$CERT_NAME" \
  --query value -o tsv | base64 -d > "$PFX_FILE"

# --- 2. Upload cert to the shared environment (skip if already present) ----
CERT_ID="$(az containerapp env certificate list -g "$ENV_RG" -n "$ENV_NAME" \
  --query "[?name=='${CERT_NAME}'].id | [0]" -o tsv || true)"
if [[ -z "$CERT_ID" ]]; then
  echo "==> uploading certificate ${CERT_NAME} to ${ENV_NAME}"
  CERT_ID="$(az containerapp env certificate upload -g "$ENV_RG" -n "$ENV_NAME" \
    --certificate-file "$PFX_FILE" --certificate-name "$CERT_NAME" \
    --query id -o tsv)"
else
  echo "==> certificate ${CERT_NAME} already present on ${ENV_NAME}"
fi

# --- 3. Hostname add + bind (idempotent) ------------------------------------
if ! az containerapp hostname list -g "$RG" -n "$APP" \
    --query "[?name=='${HOSTNAME}']" -o tsv | grep -q .; then
  az containerapp hostname add -g "$RG" -n "$APP" --hostname "$HOSTNAME"
fi
az containerapp hostname bind -g "$RG" -n "$APP" --hostname "$HOSTNAME" \
  --environment "$ENV_ID" --certificate "$CERT_ID"

# --- 4. Private DNS A record -> CAE static internal IP ----------------------
STATIC_IP="$(az containerapp env show --ids "$ENV_ID" \
  --query properties.staticIp -o tsv)"
if ! az network private-dns record-set a show -g "$DNS_ZONE_RG" \
    -z "$DNS_ZONE" -n "$APP" >/dev/null 2>&1; then
  az network private-dns record-set a create -g "$DNS_ZONE_RG" \
    -z "$DNS_ZONE" -n "$APP" --ttl 300 >/dev/null
fi
EXISTING_IP="$(az network private-dns record-set a show -g "$DNS_ZONE_RG" \
  -z "$DNS_ZONE" -n "$APP" --query "aRecords[0].ipv4Address" -o tsv || true)"
if [[ "$EXISTING_IP" != "$STATIC_IP" ]]; then
  [[ -n "$EXISTING_IP" ]] && az network private-dns record-set a remove-record \
    -g "$DNS_ZONE_RG" -z "$DNS_ZONE" -n "$APP" -a "$EXISTING_IP" \
    --keep-empty-record-set >/dev/null
  az network private-dns record-set a add-record -g "$DNS_ZONE_RG" \
    -z "$DNS_ZONE" -n "$APP" -a "$STATIC_IP" >/dev/null
fi

echo "==> bound: https://${HOSTNAME} (A record -> ${STATIC_IP})"
echo "BOUND_HOSTNAME=${HOSTNAME}" >> "${GITHUB_OUTPUT:-/dev/null}"
