#!/usr/bin/env bash
# Runs one Flyway CLI command (info, validate, repair) against a service's RDS database from inside the cluster,
# with that service's own DB credentials and the migration files of a swiftdrop-backend checkout.
#
#   scripts/flyway-cli.sh <auth|parcel> <info|validate|repair> /path/to/swiftdrop-backend
#
# Used once for the E2E-fixes release (docs/release-e2e-fixes.md): `repair` marks the orphan migrations from the Neon
# restore (auth V4, parcel V7) as deleted. Migrations themselves run as per-service Jobs, not with this.
set -euo pipefail
svc="${1:?service: auth or parcel}"; cmd="${2:?command: info, validate or repair}"; backend="${3:?swiftdrop-backend path}"
backend="$(cd "$backend" && pwd)"
case "$svc" in auth|parcel) ;; *) echo "only auth or parcel" >&2; exit 2 ;; esac
case "$cmd" in info|validate|repair) ;; *) echo "only info, validate or repair" >&2; exit 2 ;; esac
ns=swiftdrop; U=$(tr a-z A-Z <<<"$svc"); name="flyway-$cmd-$svc"
sql="$backend/services/$svc-service/src/main/resources/db/migration"
git -C "$backend" diff --quiet HEAD -- "$sql" || { echo "$sql has uncommitted changes" >&2; exit 1; }
url=$(kubectl -n $ns get cm "$svc-service-config" -o jsonpath="{.data.${U}_DB_URL}")

kubectl -n $ns create configmap "flyway-sql-$svc" --from-file="$sql" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
trap 'kubectl -n $ns delete pod "$name" --ignore-not-found >/dev/null; kubectl -n $ns delete cm "flyway-sql-$svc" --ignore-not-found >/dev/null' EXIT
cat <<YAML | kubectl apply -f - >/dev/null
apiVersion: v1
kind: Pod
metadata: {name: $name, namespace: $ns, labels: {app.kubernetes.io/part-of: swiftdrop-debug}}
spec:
  restartPolicy: Never
  securityContext: {runAsNonRoot: true, runAsUser: 1000, runAsGroup: 1000, seccompProfile: {type: RuntimeDefault}}
  containers:
  - name: flyway
    image: flyway/flyway:11.7.2
    args: ["$cmd"]
    securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
    env:
    - {name: FLYWAY_URL, value: "$url"}
    - {name: FLYWAY_USER, valueFrom: {secretKeyRef: {name: $svc-service-secrets, key: ${U}_FLYWAY_USER}}}
    - {name: FLYWAY_PASSWORD, valueFrom: {secretKeyRef: {name: $svc-service-secrets, key: ${U}_FLYWAY_PASSWORD}}}
    - {name: FLYWAY_LOCATIONS, value: "filesystem:/flyway/sql"}
    - {name: FLYWAY_OUT_OF_ORDER, value: "true"}
    - {name: FLYWAY_BASELINE_VERSION, value: "0"}
    resources: {requests: {cpu: 100m, memory: 256Mi}, limits: {memory: 512Mi}}
    volumeMounts:
    - {name: sql, mountPath: /flyway/sql, readOnly: true}
    - {name: rds-ca, mountPath: /etc/rds-ca, readOnly: true}
    - {name: tmp, mountPath: /tmp}
  volumes:
  - {name: sql, configMap: {name: flyway-sql-$svc}}
  - {name: rds-ca, configMap: {name: rds-ca-bundle}}
  - {name: tmp, emptyDir: {}}
YAML
for _ in $(seq 150); do  # up to 5 minutes
  phase=$(kubectl -n $ns get pod "$name" -o jsonpath='{.status.phase}'); [[ $phase == Succeeded || $phase == Failed ]] && break; sleep 2
done
kubectl -n $ns logs "pod/$name" | grep -vE "^(See release notes|Flyway upgrade recommended|$)|redgate|https://"
[[ "$(kubectl -n $ns get pod "$name" -o jsonpath='{.status.phase}')" == Succeeded ]]
