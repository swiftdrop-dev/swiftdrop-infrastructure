#!/usr/bin/env bash
# Adds the chart repositories that helm/platform depends on, so `helm dependency build` works on a
# fresh machine or CI runner (Helm requires every repository in Chart.lock to be known locally).
set -euo pipefail
chart="$(cd "$(dirname "$0")/.." && pwd)/helm/platform/Chart.yaml"
i=0
grep -oE 'repository: *"?https://[^" ]+' "$chart" | sed -E 's/repository: *"?//' | sort -u | while read -r url; do
  i=$((i + 1))
  helm repo add "platform-dep-$i" "$url" --force-update >/dev/null
done
helm repo update >/dev/null
