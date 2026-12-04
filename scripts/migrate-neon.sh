#!/usr/bin/env bash
# Copies the eight service databases from Neon into Aurora, once, from a short-lived pod in the
# cluster (Aurora is private). Neon is only read (pg_dump) and stays untouched as the rollback copy.
#
# Run after `scripts/deploy.sh` (its db-bootstrap Job creates the Aurora roles and databases) and
# with the services scaled to zero, on a frozen source (stop writing to the local stack first).
#
#   export NEON_URL_TEMPLATE='postgresql://<user>:<password>@<endpoint>.neon.tech/{db}?sslmode=verify-full&sslrootcert=system'
#   scripts/migrate-neon.sh            # all databases
#   scripts/migrate-neon.sh parcel_db  # one database
#
# Use Neon's direct endpoint, not the -pooler one: pg_dump needs a session connection. Keep
# sslrootcert=system: the pod sets PGSSLROOTCERT to the RDS CA bundle, which cannot verify Neon.
# Each target database must be empty; the script refuses to restore over existing tables.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
require terraform aws kubectl

: "${NEON_URL_TEMPLATE:?set NEON_URL_TEMPLATE (see the header of this script)}"
[[ "$NEON_URL_TEMPLATE" == *"{db}"* ]] || die "NEON_URL_TEMPLATE must contain {db}"

# database -> owning service (matches terraform/locals.tf)
declare -A OWNER=(
  [auth_db]=auth-service
  [parcel_db]=parcel-service
  [pricing_db]=pricing-service
  [merchantdb]=merchant-service
  [dispatcherdb]=dispatch-service
  [courier_db]=courier-service
  [tracking_db]=tracking-service
  [notification_db]=notification-service
)
databases=("$@")
[[ ${#databases[@]} -gt 0 ]] || databases=("${!OWNER[@]}")
for db in "${databases[@]}"; do [[ -n "${OWNER[$db]:-}" ]] || die "unknown database $db"; done

use_cluster
db_host="$(tf_output aurora_writer_endpoint)"
image="public.ecr.aws/docker/library/postgres:18.7-alpine"
pod="neon-migration-$(date +%s)"

kubectl -n "$NAMESPACE" get secret swiftdrop-bootstrap >/dev/null 2>&1 \
  || die "secret swiftdrop-bootstrap not found: run scripts/deploy.sh first"

running=$(kubectl -n "$NAMESPACE" get deploy -l app.kubernetes.io/part-of=swiftdrop -o jsonpath='{range .items[*]}{.status.replicas}{"\n"}{end}' | awk '{s+=$1} END {print s+0}')
if [[ "$running" -gt 0 ]]; then
  die "services are running ($running pods). Scale them down first:
  kubectl -n $NAMESPACE scale deploy -l app.kubernetes.io/part-of=swiftdrop --replicas=0
  (and disable the HPAs, or they scale back up: kubectl -n $NAMESPACE delete hpa --all)"
fi

cleanup() {
  kubectl -n "$NAMESPACE" delete pod "$pod" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl -n "$NAMESPACE" delete secret "$pod" --ignore-not-found >/dev/null 2>&1 || true
}
trap cleanup EXIT

log "Starting migration pod $pod"
kubectl -n "$NAMESPACE" create secret generic "$pod" --from-literal=NEON_URL_TEMPLATE="$NEON_URL_TEMPLATE" >/dev/null
kubectl -n "$NAMESPACE" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: $pod
  labels:
    app.kubernetes.io/name: neon-migration
    app.kubernetes.io/part-of: swiftdrop-bootstrap
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 70
    runAsGroup: 70
    seccompProfile: { type: RuntimeDefault }
  containers:
    - name: pg
      image: $image
      command: ["sleep", "7200"]
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: { drop: ["ALL"] }
      envFrom:
        - secretRef: { name: swiftdrop-bootstrap }
        - secretRef: { name: $pod }
      env:
        - { name: PGHOST, value: "$db_host" }
        - { name: PGPORT, value: "5432" }
        - { name: PGSSLMODE, value: verify-full }
        - { name: PGSSLROOTCERT, value: /etc/rds-ca/rds-ca-bundle.pem }
      resources:
        requests: { cpu: 250m, memory: 256Mi }
        limits: { memory: 1Gi }
      volumeMounts:
        - { name: rds-ca, mountPath: /etc/rds-ca, readOnly: true }
        - { name: work, mountPath: /work }
  volumes:
    - name: rds-ca
      configMap: { name: rds-ca-bundle }
    - name: work
      emptyDir: { sizeLimit: 5Gi }
YAML
kubectl -n "$NAMESPACE" wait --for=condition=Ready "pod/$pod" --timeout=180s >/dev/null

in_pod() { kubectl -n "$NAMESPACE" exec -i "$pod" -- sh -ec "$1"; }

for db in "${databases[@]}"; do
  service="${OWNER[$db]}"
  prefix="$(echo "$service" | tr 'a-z-' 'A-Z_')"
  log "$db (owner $service)"

  in_pod "
    src=\$(printf '%s' \"\$NEON_URL_TEMPLATE\" | sed 's/{db}/$db/')
    role=\$(printenv ${prefix}_DB_USER)
    export PGUSER=\"\$MASTER_USER\" PGPASSWORD=\"\$MASTER_PASSWORD\" PGDATABASE=$db

    existing=\$(psql -XAtc \"select count(*) from pg_tables where schemaname not in ('pg_catalog','information_schema')\")
    [ \"\$existing\" = 0 ] || { echo \"$db already has \$existing tables in Aurora: refusing to restore over them\"; exit 1; }

    echo '  dumping from Neon (read-only)'
    pg_dump --format=custom --no-owner --no-privileges --file=/work/$db.dump \"\$src\"

    echo \"  restoring into Aurora as \$role\"
    pg_restore --no-owner --no-privileges --role=\"\$role\" --exit-on-error --dbname=$db /work/$db.dump
    rm -f /work/$db.dump

    count_sql=\"select format('select %L, count(*) from %I.%I', schemaname || '.' || tablename, schemaname, tablename)
               from pg_tables where schemaname not in ('pg_catalog','information_schema') order by 1 \\\\gexec\"
    echo \"\$count_sql\" | psql -XAt -F ' ' \"\$src\" | sort > /work/neon.counts
    echo \"\$count_sql\" | psql -XAt -F ' ' | sort > /work/aurora.counts
    if diff -u /work/neon.counts /work/aurora.counts > /work/diff; then
      echo \"  row counts match (\$(wc -l < /work/aurora.counts) tables)\"
    else
      echo '  ROW COUNTS DIFFER (neon vs aurora):'; cat /work/diff; exit 1
    fi
    psql -XAtc \"select '  flyway_schema_history: ' || count(*) || ' migrations' from flyway_schema_history\" 2>/dev/null \
      || echo '  (no flyway_schema_history table)'
  "
done

log "Migration finished. Start the services again:"
echo "  kubectl -n $NAMESPACE scale deploy -l app.kubernetes.io/part-of=swiftdrop --replicas=2"
echo "  SKIP_PLATFORM=1 scripts/deploy.sh <tag>   # restores the HPAs and per-service replica counts"
