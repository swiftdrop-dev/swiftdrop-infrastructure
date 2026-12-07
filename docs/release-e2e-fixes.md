# Release: E2E verification fixes (backend #50, frontend #31)

**State (2026-12-07): released.** Helm revision 15 runs backend `1ee6607cb43e` and frontend `90f2519f6123`.
Rollback target: revision 10 (`helm rollback swiftdrop 10 -n swiftdrop`, recorded as a new revision; the migrations
stay and the old images run on them). RDS snapshot before the migrations: `swiftdrop-pre-release-20261206`. E2E on
AWS: run `aws20261207044923`, 84 passed (incl. expected failures D15, D18, D42), 4 skipped, 0 failed. No custom
domain; plain HTTP until CloudFront is verified. Demo: `docs/demo-guide.md`. The deployment log (rows 35–65) has
every step, decision and result; the steps below are kept as the record of how it was done.

Every step below ran with the operator's approval (deployment log). Background and the per-service details are in
`swiftdrop-backend/swiftdrop-e2e/docs/aws-followups.md` §8.

## What this branch changes

| File | Change |
|---|---|
| `terraform/secrets.tf` | New secret `swiftdrop/gateway-service-token` (`GATEWAY_SERVICE_TOKEN`, 48 random characters) |
| `terraform/email.tf`, `variables.tf` | SES email-address identities: the OTP sender (`ses_sender_email`) and, while SES is in the sandbox, each demo inbox (`ses_sandbox_recipients`). AWS emails each one a verification link |
| `terraform/pod-identity.tf` | parcel-service may call `ses:SendEmail` only on those identities (none configured: grants nothing) |
| `terraform/ci-values.tf` | `global.otpMailFrom`: `SwiftDrop <sender>`, empty without a sender |
| `helm/swiftdrop/values.yaml` | `GATEWAY_SERVICE_TOKEN` for api-gateway and auth-service; `DELIVERY_PHOTO_BUCKET` is `required`; `PARCEL_OTP_SENDER` (`ses` with a From address, otherwise `none`) and `PARCEL_OTP_MAIL_FROM` (the full address); `PARCEL_OTP_LOCAL_DELIVERY_ENABLED` removed |
| `ci/swiftdrop-values.yaml` | placeholder `podBucket` and `otpMailFrom`, so CI's render passes the new `required` |
| `scripts/deploy.sh` | `--set-string` for the image tag (an all-digit SHA was parsed as a number, deployment log row 33) |

External Secrets already reads `swiftdrop/*`, so the new secret needs no IAM change. No NetworkPolicy, probe,
resource or ingress change.

## Order

The gateway goes last: a new gateway calls auth-service's `/internal/users/{id}/token-state`, which an old
auth-service does not have, and would answer 503 to signed-in users.

0. **Images.** Done: backend `1ee6607cb43e`, frontend `90f2519f6123` in ECR. Running now: `122478970948` (gateway
   held on it in step 3).
1. **Infra.** `terraform apply` (secret, SES identities, IAM, `otpMailFrom`), then `scripts/render-values.sh` to refresh
   `values-generated.yaml`. Wait until External Secrets has synced `gateway-service-token`.
2. **Migrations** with the new images, after an RDS snapshot (`swiftdrop-pre-release-<date>`) and a one-time
   `flyway repair` of `parcel_db` and `auth_db` (marks the orphan V7 and V4 from the Neon restore as deleted):
   auth-service (V5), parcel-service (V9, V10), merchant-service (V5, V6), dispatch-service (V3, V4, V5).
   Recipe: aws-followups.md §8.1. All additive; the running images keep working.
3. **Everything except the gateway:**
   ```bash
   helm upgrade swiftdrop helm/swiftdrop -n swiftdrop --atomic --timeout 15m \
     -f helm/swiftdrop/values-generated.yaml \
     --set-string global.imageTag=1ee6607cb43e \
     --set-string frontend.imageTag=90f2519f6123 \
     --set-string services.api-gateway.image.tag=122478970948
   ```
   The gateway pods restart (they get the new secret) but keep the old image. Check: smoke test, sign-in, a booking.
4. **Gateway:** the same command without the `services.api-gateway.image.tag` override.
5. **Verify:** `scripts/smoke-test.sh`; then the E2E suite against the app URL (aws-followups.md §8.6).

Rollback: `helm rollback swiftdrop 10 -n swiftdrop` (the release running before this one). The migrations stay; the old images run on them.

## Step 6 in detail: snapshot, repair, migration Jobs (prepared 2026-12-06, not run)

All four migration Jobs must finish **before Stage A**: the new auth-service reads `users.token_version` (V5), and the
new parcel, merchant and dispatch images fail Hibernate validation without V9–V10, V5–V6 and V3–V5. The old images keep
working on the migrated schema (every change is additive or relaxes a constraint).

Checked read-only on RDS against main `1ee6607` with Flyway 11.7.2: every applied row matches main's checksum except
the two orphans (auth V4 `731404031`, parcel V7 `-145924211`). Each history table is owned by its service's DB user,
which is also the Flyway user. merchant (V1–V4) and dispatch (V1–V2) need no repair.

### 6a. RDS snapshot

```bash
aws rds create-db-snapshot --db-instance-identifier swiftdrop-prod-postgres \
  --db-snapshot-identifier swiftdrop-pre-release-20261206 --query 'DBSnapshot.Status' --output text
# expected: creating
aws rds wait db-snapshot-available --db-snapshot-identifier swiftdrop-pre-release-20261206
aws rds describe-db-snapshots --db-snapshot-identifier swiftdrop-pre-release-20261206 \
  --query 'DBSnapshots[0].[Status,AllocatedStorage,SnapshotCreateTime]' --output text
# expected: available  20  <time>   (a few minutes; single-AZ: I/O pauses for a few seconds at the start)
```

### 6b. Flyway repair, `auth_db` and `parcel_db` only (`scripts/flyway-cli.sh`, one-off pod, removed afterwards)

```bash
B=../swiftdrop-backend   # on main 1ee6607
scripts/flyway-cli.sh auth info $B;   scripts/flyway-cli.sh parcel info $B     # read-only
```
Expected: auth V1–V3 `Success`, **V4 "create audit logs" `Missing`**, V5 `Pending`; parcel V0–V6 and V8 `Success`,
**V7 "create parcel feedback" `Missing`**, V9 and V10 `Pending`. Anything else: stop.

```bash
scripts/flyway-cli.sh auth repair $B; scripts/flyway-cli.sh parcel repair $B
```
Expected, per database (version 4 for auth, 7 for parcel):
```
Repair of failed migration in Schema History table "public"."flyway_schema_history" not necessary. No failed migration detected.
Repairing Schema History table for version "7" (Marking as DELETED)  ...
Successfully repaired schema history table "public"."flyway_schema_history" (execution time …).
Please ensure the previous contents of the deleted migrations are removed from the database, or moved into an existing migration.
```
History change: one **new** row per database, `type = DELETE`, same version/description/checksum as the orphan
(auth `4 | create audit logs | DELETE | 731404031`, parcel `7 | create parcel feedback | DELETE | -145924211`).
No existing row is modified; the tables `audit_logs` and `parcel_feedback` stay. Then `info` shows V4/V7 as `Deleted`.
Undo: `DELETE FROM flyway_schema_history WHERE type = 'DELETE' AND version = '<4|7>'`, or the snapshot.

### 6c. Migration Jobs (new images, aws-followups.md §8.1 recipe), in this order

```bash
reg=929529202246.dkr.ecr.ap-southeast-2.amazonaws.com
for svc in auth-service parcel-service merchant-service dispatch-service; do
  img=$reg/swiftdrop/$svc:1ee6607cb43e
  kubectl -n swiftdrop get deploy "$svc" -o json | jq --arg img "$img" --arg n "migrate-$svc" '{
    apiVersion: "batch/v1", kind: "Job", metadata: {name: $n},
    spec: {backoffLimit: 0, ttlSecondsAfterFinished: 3600, template: {
      metadata: {labels: {"app.kubernetes.io/part-of": "swiftdrop"}},
      spec: (.spec.template.spec | .restartPolicy = "Never"
        | .containers |= [.[0] | .image = $img | del(.livenessProbe, .readinessProbe, .startupProbe)
          | .env += [{name: "SWIFTDROP_DB_MIGRATE", value: "true"}, {name: "SWIFTDROP_MIGRATION_MODE", value: "shared"},
                     {name: "SWIFTDROP_SHARED_MIGRATION_CONFIRM", value: "yes"}, {name: "SWIFTDROP_MIGRATE_EXIT", value: "true"},
                     {name: "SPRING_MAIN_WEB_APPLICATION_TYPE", value: "none"}]])}}}' | kubectl -n swiftdrop apply -f -
  kubectl -n swiftdrop wait --for=condition=complete "job/migrate-$svc" --timeout=10m || break
  kubectl -n swiftdrop logs "job/migrate-$svc" | grep -E "Migrating|Successfully applied|up to date|ERROR"
done
```
Expected (the loop stops at the first Job that does not complete):

| Job | Log lines | History afterwards |
|---|---|---|
| auth-service | `Migrating schema "public" to version "5 - users token version"`; `Successfully applied 1 migration … now at version v5` | V1–V3, V4 SQL + V4 DELETE, **V5** |
| parcel-service | `… "9 - parcel contact emails"`, `… "10 - parcel pickup delivery coordinates"`; `Successfully applied 2 migrations … v10` | V0–V8 (V7 + DELETE), **V9, V10** |
| merchant-service | `… "5 - merchant document files"`, `… "6 - merchant order status tracking"`; `Successfully applied 2 migrations … v6` | V1–V4, **V5, V6** |
| dispatch-service | `… "3 - job zone code"`, `… "4 - courier cache optional contact"`, `… "5 - seed dispatch zones"`; `Successfully applied 3 migrations … v5` | V1–V2, **V3, V4, V5** |

Each Job starts the full service once (without HTTP) and exits after migrating, so for a few seconds it behaves like an
extra replica (queue consumers, outbox worker). Confirm each history with `scripts/flyway-cli.sh <auth|parcel> info`
and the read-only psql pod for merchant and dispatch.

## Open before step 1

- **No custom domain.** `swiftdrop.mooo.com` is not ours: bootstrap no longer creates its hosted zone, and
  `hosted_zone_name` is empty. Nothing in the main stack used it.
- **SES is in the sandbox.** The sender and every demo inbox must click their verification emails before any code
  is delivered (`aws sesv2 list-email-identities` shows `VerificationStatus`).
- **No HTTPS yet.** CloudFront is still refused for this account (tested 2026-12-06: "Your account must be verified
  before you can add new CloudFront resources"). Decision: plain HTTP on the ALB name until AWS Support verifies the
  account (case opened), then the existing CloudFront setup as a separate change. Admin/QA sign-in only through
  `kubectl port-forward`; Google sign-in is hidden on http (the frontend shows "needs a secure (HTTPS) connection").
  Fallback, not built: `docs/https-fallback-no-domain.md`.
- **SES is in the sandbox: every recipient must be a verified identity.** During the demo, each parcel's recipient
  email must be `dinethdilshan321@gmail.com` (the only verified inbox; the sender is `dinethdilshan64@gmail.com`).
  Any other address: SES rejects the delivery-code email and the courier cannot complete the delivery. Add inboxes
  with `ses_sandbox_recipients` in `terraform.tfvars` (each must click its verification link), or request SES
  production access.
- **kubectl stops working (`dial tcp …:443: i/o timeout`)**: the laptop's public IP changed and the EKS API only
  allows `admin_cidrs`. Check with `curl -s https://checkip.amazonaws.com`, then run `scripts/allow-my-ip.sh`: it adds
  that IP to `admin_cidrs`, shows a plan targeted at the cluster only (0 add, 1 change, 0 destroy), applies it after
  you answer `y`, and waits until kubectl works (usually under a minute). The app itself stays up meanwhile.

## Between demos: scale down and back up

Cost at list price before credits: **about $0.95/hour** running (2026-12-05, the last complete day: $22.76; biggest
items Amazon MQ $4.88, EC2 nodes $5.75, CloudWatch $4.50, EKS control plane $2.40). Scaled down, an estimated
**$0.45–0.55/hour** remains: the EKS control plane, Amazon MQ, ElastiCache, the NAT gateway, the ALB and WAF, public
IPv4 addresses and Secrets Manager cannot be paused without destroying them. Nothing is deleted below; data stays.

**Scale down (after the demo):**
```bash
ng=$(aws eks list-nodegroups --cluster-name swiftdrop-prod --query 'nodegroups[0]' --output text)
aws eks update-nodegroup-config --cluster-name swiftdrop-prod --nodegroup-name "$ng" \
  --scaling-config minSize=0,desiredSize=0,maxSize=3
aws rds stop-db-instance --db-instance-identifier swiftdrop-prod-postgres --query 'DBInstance.DBInstanceStatus' --output text
# expected: stopping. AWS restarts a stopped instance by itself after 7 days: stop it again if the pause is longer.
```
The app is down while scaled down (the ALB answers 503). The node group's 0/0/3 differs from Terraform's 2/2/3:
scale up before any `terraform apply`, or the apply puts the nodes back.

**Scale up (at least 30 minutes before the demo), in this order:**
```bash
aws rds start-db-instance --db-instance-identifier swiftdrop-prod-postgres --query 'DBInstance.DBInstanceStatus' --output text
aws rds wait db-instance-available --db-instance-identifier swiftdrop-prod-postgres     # 5–10 minutes
ng=$(aws eks list-nodegroups --cluster-name swiftdrop-prod --query 'nodegroups[0]' --output text)
aws eks update-nodegroup-config --cluster-name swiftdrop-prod --nodegroup-name "$ng" \
  --scaling-config minSize=2,desiredSize=2,maxSize=3
aws eks wait nodegroup-active --cluster-name swiftdrop-prod --nodegroup-name "$ng"
kubectl wait --for=condition=Ready nodes --all --timeout=10m
kubectl -n swiftdrop wait --for=condition=Ready pods -l app.kubernetes.io/part-of=swiftdrop --timeout=15m
scripts/smoke-test.sh          # expected: all checks pass (the signed-in part needs the tunnel)
```
If kubectl times out first, the laptop's IP changed: `scripts/allow-my-ip.sh` (see "Open before step 1").

## CloudWatch cost plan (proposed 2026-12-07, not applied)

CloudWatch was $4.50 of $22.76 on 2026-12-05. Apps already log at INFO, so the log level gives nothing.

| Change | Where | Saves (estimate) | Cost to us |
|---|---|---|---|
| Turn off enhanced Container Insights and Application Signals in the `amazon-cloudwatch-observability` add-on (`configuration_values`: `containerInsights.enhanced=false`, `applicationSignals` off; drop the `global.observability.applicationSignals` pod annotation) | `terraform/eks.tf`, Helm values | ~$2.2/day (ObservationUsage $1.36 + Application Signals $0.89 on 12-06) | No per-pod dashboards or service map; app logs and alarms stay |
| EKS control-plane logs: `audit` only (drop api, authenticator, controllerManager, scheduler) | `terraform/eks.tf` `enabled_log_types` | most of the vended-logs $0.48/day | Less to debug control-plane problems with |
| `log_retention_days` 7 → 3 | `terraform/variables.tf` | storage only, small | Logs older than 3 days are gone |
| Retention (3–7 days) on the groups that keep logs forever: `/aws/application-signals/data`, the service-events groups, Amazon MQ, RDS | Terraform (`aws_cloudwatch_log_group` imports) or `aws logs put-retention-policy` | stops slow growth | none |

Together roughly **$2.5–3/day** (about $0.10–0.12/hour). The alarms (`OK` today) do not depend on any of these.
Apply as a separate, approved change: targeted `terraform plan`, review, apply.
