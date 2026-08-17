#!/bin/bash
# Mint a private mini-CA + CA-signed server cert for the gateway hostname and
# IMPORT it (with chain) to ACM, printing the ARN to pass as `cert_arn`.
# Mirrors the AWS sample's approach: the cert is a PREREQUISITE the IaC
# attaches, never issues.
#
# Why a CA + leaf instead of a bare self-signed cert: the Claude Code CLI
# HARD-FAILS on untrusted gateway certs ("unable to verify the first
# certificate") — a lone self-signed leaf does not verify even via
# NODE_EXTRA_CA_CERTS. The working pattern (verified live 2026-08): CA-signed
# chain served by the ALB + the CA installed in the client's OS trust store
#   sudo cp ca.pem /usr/local/share/ca-certificates/<name>.crt && sudo update-ca-certificates
# (or NODE_EXTRA_CA_CERTS=<ca.pem>). For prod, skip this script and bring a
# public DNS-validated ACM cert — no client-side trust setup at all.
#
# Re-running for the same gateway? Reimport into the SAME ARN (no TF change):
#   aws acm import-certificate --certificate-arn <arn> ...
#
# Usage: ./import-cert.sh <fqdn> [region]
set -euo pipefail
FQDN="${1:?usage: import-cert.sh <fqdn> [region]}"
REGION="${2:-us-east-1}"
OUT="./certs-$FQDN"
mkdir -p "$OUT"

# 1. mini-CA (proper CA extensions — keyCertSign matters for strict validators)
openssl req -x509 -newkey rsa:2048 -nodes -days 730 \
  -keyout "$OUT/ca.key" -out "$OUT/ca.pem" \
  -subj "/CN=$FQDN demo CA" \
  -addext "basicConstraints=critical,CA:TRUE" \
  -addext "keyUsage=critical,keyCertSign,cRLSign" 2>/dev/null

# 2. server key + CSR + CA-signed leaf (SAN + serverAuth)
openssl req -newkey rsa:2048 -nodes -keyout "$OUT/server.key" \
  -out "$OUT/server.csr" -subj "/CN=$FQDN" 2>/dev/null
cat > "$OUT/ext.cnf" << EOF
subjectAltName=DNS:$FQDN
keyUsage=digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
basicConstraints=CA:FALSE
EOF
openssl x509 -req -in "$OUT/server.csr" -CA "$OUT/ca.pem" -CAkey "$OUT/ca.key" \
  -CAcreateserial -days 365 -out "$OUT/server.pem" -extfile "$OUT/ext.cnf" 2>/dev/null
openssl verify -CAfile "$OUT/ca.pem" "$OUT/server.pem" >&2

# 3. import leaf + chain to ACM
ARN=$(aws acm import-certificate --region "$REGION" \
  --certificate "fileb://$OUT/server.pem" \
  --private-key "fileb://$OUT/server.key" \
  --certificate-chain "fileb://$OUT/ca.pem" \
  --tags "Key=Name,Value=ccgw-demo-$FQDN" \
  --query 'CertificateArn' --output text)

echo "cert_arn = \"$ARN\""
echo "# CA to distribute to clients (OS trust store or NODE_EXTRA_CA_CERTS): $OUT/ca.pem"
echo "# CA SHA-256: $(openssl x509 -in "$OUT/ca.pem" -noout -fingerprint -sha256 | sed 's/.*=//')"
