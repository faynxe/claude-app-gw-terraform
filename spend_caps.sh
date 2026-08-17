#!/bin/bash
# Spend caps are RUNTIME calls to the running gateway (they write to the
# gateway's Postgres, not to any AWS resource) — so Terraform does NOT own them.
# Run this AFTER `terraform apply` + a healthy deployment, from on-VPC.
#
# Usage: GATEWAY_URL=http://<alb-dns> ADMIN_KEY=<key> ./spend_caps.sh
set -euo pipefail

: "${GATEWAY_URL:?set GATEWAY_URL to the gateway base URL}"
: "${ADMIN_KEY:?set ADMIN_KEY (the demo-admin write key)}"

post() {  # scope_json  amount_cents  period
  curl -s -X POST "$GATEWAY_URL/v1/organizations/spend_limits" \
    -H "x-api-key: $ADMIN_KEY" -H "Content-Type: application/json" \
    -d "{\"scope\":$1,\"amount\":\"$2\",\"period\":\"$3\"}"
  echo
}

# --- examples: edit to taste -------------------------------------------------
# Org-wide monthly ceiling ($5,000):
post '{"type":"organization"}' 500000 monthly

# Per-seat daily cap on the pilot group ($20/dev/day):
post '{"type":"rbac_group","rbac_group_id":"pilot-engineers"}' 2000 daily

# Per-user override by OIDC sub ($100/day):
# post '{"type":"user","user_id":"<oidc-sub>"}' 10000 daily

echo "== effective (period-to-date per dev) =="
curl -s "$GATEWAY_URL/v1/organizations/spend_limits/effective" -H "x-api-key: $ADMIN_KEY"
echo
