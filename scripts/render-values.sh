#!/usr/bin/env bash
# Writes the Helm values that depend on the AWS environment, from the Terraform outputs:
#   helm/platform/values-generated.yaml
#   helm/swiftdrop/values-generated.yaml
#   helm/traefik/values-generated.yaml (HTTPS path, var.public_https; "{}" when off)
# and downloads the Amazon RDS CA bundle the services use to verify Aurora's certificate.
# The generated files are git-ignored; re-run after every terraform apply.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
require terraform curl

log "Rendering Helm values from Terraform outputs"
tf_output helm_platform_values > "$ROOT/helm/platform/values-generated.yaml"
tf_output helm_swiftdrop_values > "$ROOT/helm/swiftdrop/values-generated.yaml"
tf_output helm_traefik_values > "$ROOT/helm/traefik/values-generated.yaml"

log "Downloading the Amazon RDS CA bundle"
mkdir -p "$ROOT/helm/swiftdrop/files"
bundle="$ROOT/helm/swiftdrop/files/rds-ca-bundle.pem"
curl -fsSL --proto '=https' --tlsv1.2 -o "$bundle.tmp" https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem
grep -q 'BEGIN CERTIFICATE' "$bundle.tmp" || die "downloaded RDS CA bundle is not a PEM file"
mv "$bundle.tmp" "$bundle"

log "Done: helm/platform/values-generated.yaml, helm/swiftdrop/values-generated.yaml, helm/traefik/values-generated.yaml, helm/swiftdrop/files/rds-ca-bundle.pem"
