# SwiftDrop deployment log

Every command that changed AWS, git or data, in order: what it did, the result, and how to undo it.
Secret values are never recorded here.

Account `929529202246`, region `ap-southeast-2`, caller `AccountFullAccessRole` (default profile).

## 2026-12-04: Phase 0, preflight

Read-only. No AWS, git or data changes. Findings: the organisation SCP region-locks most services to
ap-southeast-2 (us-east-1 only allows CloudFront, WAF, ACM, Route 53, IAM, Budgets, Logs) and denies
GuardDuty, Security Hub and Managed Grafana; On-Demand standard vCPU quota is 8.

## 2026-12-04: Phase 1, repositories and CI/CD pipelines

No AWS resources or GitHub settings were changed. Git only.

| # | Repo | Command | Result | Undo |
|---|------|---------|--------|------|
| 1 | swiftdrop-infrastructure | `git commit` on `feature/aws-infrastructure` (previously uncommitted infrastructure) and follow-up commits | committed | `git reset` on the branch |
| 2 | swiftdrop-infrastructure | `git push -u origin feature/aws-infrastructure` | new remote branch | `git push origin --delete feature/aws-infrastructure` |
| 3 | swiftdrop-infrastructure | `gh pr create --draft` → main | PR #1 | `gh pr close 1` |
| 4 | swiftdrop-backend | `git switch -c ci/aws-pipelines` (from `fix/swiftdrop-production-hardening`), commits, `git push -u` | new remote branch | `git push origin --delete ci/aws-pipelines` |
| 5 | swiftdrop-backend | `gh pr create --draft` → `fix/swiftdrop-production-hardening` | PR #31 | `gh pr close 31` |
| 6 | swiftdrop-frontend | `git switch -c ci/aws-pipelines` (from `fix/swiftdrop-production-hardening`), commits, `git push -u` | new remote branch | `git push origin --delete ci/aws-pipelines` |
| 7 | swiftdrop-frontend | `gh pr create --draft` → `fix/swiftdrop-production-hardening` | PR #18 | `gh pr close 18` |

## 2026-12-04: Phase 2, provisioning (in progress)

Decisions (operator): stay on the AWS Free plan ($100 credit) with the free-plan profile in
`terraform.tfvars.example` (single NAT, one Aurora instance, single-instance MQ, one Valkey node,
Spot app nodes, no interface endpoints or managed Prometheus; about $0.72/hour), domain
`swiftdrop.mooo.com` delegated from FreeDNS to Route 53, CodeBuild-hosted runner in the VPC for
the backend deploy job, vCPU quota request to 32 (not needed by the free profile). Cloudinary is not
used: proof-of-delivery photos go to the S3 POD bucket. The operator authorised running the remaining
phases end to end (2026-12-04).

| # | Target | Command | Result | Undo |
|---|--------|---------|--------|------|
| 1 | AWS Service Quotas | `aws service-quotas request-service-quota-increase --service-code ec2 --quota-code L-1216C47A --desired-value 32` | request `f92453f452d94513a518f382c72f462c3srwFTnq`, PENDING | none needed (a higher quota costs nothing); cannot be withdrawn once approved |
| 2 | swiftdrop-infrastructure | commits on `feature/aws-infrastructure`: lean profile, single-Region CloudTrail, CodeBuild runner; `git push` | PR #1 updated | `git revert` |
| 3 | swiftdrop-backend | commit on `ci/aws-pipelines`: deploy job on the CodeBuild runner; `git push` | PR #31 updated | `git revert` |
| 4 | bootstrap | `terraform plan` (preview, hosted zone off) | 10 to add, 0 change, 0 destroy; nothing applied | n/a |
| 5 | bootstrap | `terraform apply bootstrap.tfplan` (hosted_zone_name = swiftdrop.mooo.com) | 11 added: state bucket `swiftdrop-tfstate-929529202246` (versioning Enabled, SSE-KMS, Block Public Access 4/4), KMS key + alias, lock table `swiftdrop-tf-locks` (PITR on), Route 53 zone `Z08709267SO7EG4IQPEO` | `terraform -chdir=bootstrap destroy` after the main stack is destroyed and the state bucket is emptied |
| 6 | terraform | `terraform init -backend-config=backend.hcl`; `terraform plan -out main.tfplan` | 310 to add, 0 change, 0 destroy (free-plan profile); not applied | n/a |

Notes:
- The default profile uses `aws login` sessions (15-minute credentials), which Terraform 1.9.5's S3
  backend cannot read. Terraform runs with `AWS_CONFIG_FILE` pointing at a config whose `default`
  profile is `credential_process = aws configure export-credentials --profile default`, so it uses
  the same identity with automatic refresh. Nothing is stored or printed.
- Bootstrap state is local (`bootstrap/terraform.tfstate`, mode 600, git-ignored). Keep it until
  teardown; it is needed to destroy the bootstrap stack.
| 7 | terraform | `terraform apply main.tfplan` (00:40Z) | 277 of 310 created (VPC, EKS control plane, MQ, Valkey, buckets, IAM, KMS, secrets, ECR). Failed: apps node group (Free plan refuses non-Free-Tier EC2 types), Aurora parameter group (PG18 `log_connections`), Config rule id, WAF description, CodeBuild webhook (connection PENDING). Interrupted at 01:22Z while ACM validation waited on DNS | `terraform destroy` |
| 10 | operator | decision: no custom domain; use the CloudFront URL | `use_custom_domain = false` | set it back to true |
| 11 | terraform | `terraform apply main2.tfplan`: 30 add, 3 change, 20 destroy (domain resources removed, node group m7i-flex.large On-Demand, Aurora created, carried-over webhook/OTP keys) | in progress | `terraform destroy` |
| 8 | swiftdrop-backend | branch `feat/s3-delivery-photos`: S3 delivery photo storage; PR #32 → `ci/aws-pipelines`; fast-forwarded `ci/aws-pipelines` | pushed | `git revert 9b54b95` |
| 9 | swiftdrop-infrastructure | commits: parcel-service gets `DELIVERY_PHOTO_BUCKET`, Cloudinary secret removed from the chart; `replicas: 0` fix and `values-bootstrap.yaml`; `scripts/github-setup.sh` | pushed to PR #1 | `git revert` |

## 2026-12-04: Phases 2-4 completed (Free plan), PRs merged

| # | Target | Action | Result | Undo |
|---|--------|--------|--------|------|
| 12 | terraform | applies 3-5: `database_mode = rds` (RDS PostgreSQL 18.7, db.t4g.micro), `enable_cloudfront = false` (CloudFront refused until AWS Support verifies the account), `api_origin_ready = true` | applied | `terraform destroy` |
| 13 | cluster | `helm install platform` (LB controller, External Secrets, Cluster Autoscaler, metrics-server) | deployed | `helm uninstall platform -n kube-system` |
| 14 | cluster | `helm install swiftdrop` with `values-bootstrap.yaml` (hooks only, zero replicas) | 8 databases and roles, MQ users, 11 secrets synced | `helm uninstall swiftdrop -n swiftdrop` |
| 15 | data | `scripts/migrate-neon.sh` (Neon read-only, TLS verified) | 8 databases, 41 tables, row counts equal to Neon | drop and recreate the databases (db-bootstrap Job); Neon is unchanged |
| 16 | ECR | backend images `9b54b95da36c`, frontend `55dda923776d`, built locally (GitHub Actions incident) | pushed | images are immutable; delete by tag if needed |
| 17 | cluster | `helm upgrade swiftdrop` with images | 11 workloads Ready; smoke test passes | `helm rollback swiftdrop` |
| 18 | GitHub | merged infra #1, backend #31 (retargeted to main), frontend #18 (retargeted to main) | main has the pipelines; no deploy ran (no repository variables yet) | `git revert -m 1 <merge commit>` |

App: http://swiftdrop-prod-791731269.ap-southeast-2.elb.amazonaws.com (plain HTTP until CloudFront is enabled).
| 19 | swiftdrop-backend | PR #40 `dev → main` (Gemini timeouts, webhook DB default), CI 27/27 green | merged `6ae1a45` | `git revert -m 1 6ae1a45` |
| 20 | ECR | backend `6ae1a45d552b`, frontend `7a331135a794` (frontend PR #23: nginx 1.29-alpine, fixes 3 critical CVEs) | pushed | images are immutable |
| 21 | cluster | `helm upgrade --atomic` to backend main | FAILED: parcel-service `missing table [customer_parcel_history]` (no migration for the new `customer_parcels` entity); automatically rolled back to revision 5 (`9b54b95da36c`), app verified healthy | n/a (rolled back) |
| 22 | GitHub | merged backend #42 (V8 `customer_parcels` migration), backend #43 (Spring Boot 3.5.16, Tomcat 10.1.62, Netty 4.1.141), infra #4 (parcel-service `PRICING_BASE_URL`/`FRONTEND_ORIGIN`), frontend #23 (nginx 1.29-alpine), infra #3 (log) | merged | `git revert -m 1 <merge>` per repo |
| 23 | RDS `parcel_db` | applied `V8__create_customer_parcels.sql` as `parcel_service` and recorded it in `flyway_schema_history` (checksum -886329188) | tables `customer_parcels`, `customer_parcel_history` created | `DROP TABLE customer_parcel_history, customer_parcels; DELETE FROM flyway_schema_history WHERE version='8';` |
| 24 | ECR | backend `cc5ee87ab1bb`, frontend `113679272a63`; Trivy: frontend 0 critical, each Java image 2 (spring-webmvc CVE-2026-47884/47890, fixed only in Spring 7) | pushed and scanned | images are immutable |
| 25 | cluster | `helm upgrade --atomic` to backend `cc5ee87ab1bb` / frontend `113679272a63` | revision 6 deployed; 13 pods Ready, 0 restarts; smoke test passed; 0 errors in service logs | `helm rollback swiftdrop 5 -n swiftdrop` |
| 26 | RDS `parcel_db` | requeued 3 `PARCEL_CREATED` outbox events from 2026-12-03 local-dev runs (1 FAILED, 2 published to a local broker) whose parcels had no dispatch job or tracking state | all 150 parcels now have dispatch and tracking records; outbox all PUBLISHED | not needed (events are idempotent; the downstream rows are the correct state) |
| 27 | auth (via API) | registered QA accounts `qa.{merchant,courier,dispatcher,admin}@swiftdrop.test` (customer role until promoted); E2E customer booking `SWF-2026-14FD2073` | created | deactivate via admin API |
| 28 | GitHub | merged frontend #25 (UUID fallback for plain HTTP, shared notification stream, Google sign-in HTTPS guard, report charts) and backend #44 (gateway and notification-service handle stream client disconnects) | merged | `git revert -m 1 <merge>` per repo |
| 29 | ECR | backend `6052fed6f2d3`, frontend `28c02bd6ee70`; Trivy: frontend 0 critical, each Java image 2 (spring-webmvc, Spring 7 only) | pushed and scanned | images are immutable |
| 30 | cluster | `helm upgrade --atomic` to backend `6052fed6f2d3` / frontend `28c02bd6ee70` | revision 7 deployed; 13 pods Ready, 0 restarts; smoke 9/9; customer E2E passed; 0 gateway/notification errors on stream disconnects | `helm rollback swiftdrop 6 -n swiftdrop` |
| 31 | swiftdrop-backend | PR #48 into `dev`: restored `CourierCandidateService` Javadoc closing (`dev` did not compile dispatch-service); PR #47 `dev → main` (signup role selection with approval, chatbot tracking lookup, courier location → dispatch queue), CI 32/32 | merged `1224789` | `git revert -m 1 <merge>` |
| 32 | swiftdrop-frontend | PR #28 `dev → main` (role selection and approval flow, chatbot update), 112 tests | merged `bdead04` | `git revert -m 1 <merge>` |
| 33 | cluster | first upgrade used `--set global.imageTag=122478970948`: Helm parsed the all-digit tag as a number (`%!s(int64=…)`), all backend pods `InvalidImageName` | rolled back automatically to revision 7 (site stayed up) | n/a |
| 34 | cluster | `helm upgrade --atomic --set-string` backend `122478970948` / frontend `bdead041aa63` | revision 10 deployed; 13 pods Ready, 0 restarts; smoke 9/9; customer E2E, signup roles (admin refused, courier pending), chatbot lookup verified | `helm rollback swiftdrop 7 -n swiftdrop` |

## 2026-12-06: E2E-fixes release (backend #50, frontend #31), in progress

Running now: Helm **revision 10**, backend `122478970948`, frontend `bdead041aa63` (old code, without the 22 E2E fixes).
**Rollback target for this release: revision 10.** Usage cost before credits ≈ $22.81/day (≈ $0.95/h, Dec 4).

| # | Target | Action | Result | Undo |
|---|--------|--------|--------|------|
| 35 | GitHub | merged backend #50 (`1ee6607`) and frontend #31 (`90f2519`): 22 E2E fixes, auth token-version migration shipped as **V5** | merged; CI green (24/24, e2e workflow) | `git revert -m 1 <merge>` per repo |
| 36 | ECR | backend `1ee6607cb43e` (11 services incl. webhook-service), frontend `90f2519f6123` (built with the Google client ID), linux/amd64, built locally | pushed, all 12 tags confirmed in ECR | images are immutable |
| 37 | read-only | `flyway_schema_history` on RDS: parcel V8 matches main (-886329188); **orphans from the Neon restore**: `parcel_db` V7 "create parcel feedback" and `auth_db` V4 "create audit logs" (both `neondb_owner`, 2026-12-03, no file in any branch). Flyway validation fails on both until repaired; merchant V1–V4 and dispatch V1–V2 match | recorded | n/a |
| 38 | CloudFront | create-and-delete test of a disabled distribution | **refused**: "Your account must be verified before you can add new CloudFront resources"; nothing created. AWS Support case opened by the operator | n/a |
| 39 | operator | decision: **no custom domain**; `swiftdrop.mooo.com` is not ours. Plain HTTP until CloudFront is verified (then the existing CloudFront setup, as a separate change). NLB + Let's Encrypt on sslip.io kept as a written fallback only | `hosted_zone_name = ""`, `create_hosted_zone = false` | n/a |
| 40 | bootstrap | `terraform apply`: destroyed the Route 53 zone `swiftdrop.mooo.com` (`Z08709267SO7EG4IQPEO`, NS/SOA only) | 0 added, 0 changed, 1 destroyed; no hosted zones remain | recreate with `create_hosted_zone = true` (new name servers) |

**Known limitations while on plain HTTP (ALB DNS name):**
- Passwords travel unencrypted on the public URL. Admin and QA sign-ins happen only through `kubectl port-forward`
  (`kubectl -n swiftdrop port-forward svc/api-gateway 18080:8080`), never on the public URL.
- Google sign-in cannot work (Google accepts `http://` origins only for localhost). The frontend does not load Google
  Identity Services on an insecure page and shows "Google Sign-In needs a secure (HTTPS) connection. Please use email
  and password." With CloudFront later: add `https://<id>.cloudfront.net` as an Authorized JavaScript origin (the
  button uses the popup flow; no redirect URI).

**Pending, each needs operator approval** (infra branch `feat/e2e-fixes-release`: `ade0798`, `4b5df00`, `6810c13`,
`e1d2f72`; runbook `docs/release-e2e-fixes.md`):
1. SES email-address identities: the OTP sender and the demo inboxes (sandbox), addresses from the operator; each
   must show `Verified`.
2. Step 5: one combined `terraform plan` (gateway-service-token secret, SES identities, parcel `ses:SendEmail` on
   them, `otpMailFrom`; expected 0 destroys; the RDS `rds.force_ssl` apply-method and alarm subscription drift also
   appear) and a Helm diff with the new tags.
3. Migrations: RDS snapshot `swiftdrop-pre-release-<date>` (wait until available) → `flyway repair` on `parcel_db`
   and `auth_db` only (adds a DELETE marker for parcel V7 and auth V4; existing rows and tables untouched; rehearsed
   locally) → migration Jobs: auth V5, parcel V9 V10, merchant V5 V6, dispatch V3 V4 V5 → check each history.
4. Release, `helm --atomic` per stage: auth-service → frontend and the other services with api-gateway held on
   `122478970948` → api-gateway. All pods Ready and 0 restarts after 5 minutes. On failure: `helm rollback swiftdrop 10`.
5. Verify: smoke test, then E2E with `E2E_TARGET=aws` using new `qa2.*` accounts created through port-forward
   (`--grep-invert D13` unless no courier is on duty), and the operator's manual delivery with an emailed OTP.
6. After the release: CloudWatch cost cuts (INFO logs, 3–7 day retention), plan first; scale-down/up commands.

| # | Target | Action | Result | Undo |
|---|--------|--------|--------|------|
| 41 | SES | `terraform apply -target=aws_sesv2_email_identity.sender`: sender identity (email address, `ses_sender_email` in tfvars) | verified 13:03 UTC | `terraform destroy -target` |
| 42 | SES | `terraform apply -target=aws_sesv2_email_identity.sandbox_recipient`: one demo inbox identity (all demo recipients use it) | verified 13:06 UTC | `terraform destroy -target` |
| 43 | SES | one OTP-style test email, sender → demo inbox (`aws sesv2 send-email`) | sent 13:06:31 UTC; arrival to be confirmed by the operator | n/a |
| 44 | read-only | step 5 combined `terraform plan` + Helm render diff | 4 add, 4 change, 0 destroy; awaiting approval | n/a |

Operator pre-approved steps 6a–9 on 2026-12-06 (stop on any deviation from the runbook's expected output; rollback to revision 10 approved).
SES test email (13:06:31 UTC) arrived; alarm email subscription confirmed by the operator.

| # | Target | Action | Result | Undo |
|---|--------|--------|--------|------|
| 45 | RDS | 6a: create snapshot `swiftdrop-pre-release-20261206` (started 13:21Z) | available 13:26Z, 20 GB | n/a |
| 46 | auth_db, parcel_db | 6b: `flyway info` (read-only) | as expected: auth V1–V3 Success, V4 Missing, V5 Pending; parcel V0–V6, V8 Success, V7 Missing, V9–V10 Pending (first attempt failed before reaching the DB: helper path bug, fixed) | n/a |
| 47 | auth_db, parcel_db | 6b: `flyway repair` | as expected: one new DELETE row each (auth rank 5 V4, parcel rank 10 V7), no other row changed; `info` shows V4/V7 Deleted | delete the DELETE rows, or the snapshot |
| 48 | cluster | 6c: migration Jobs auth → parcel → merchant → dispatch, image `1ee6607cb43e` (first attempt landed in `default` ns: recipe lacked `-n`; never ran, deleted, recipe fixed) | all Complete 13:30–13:31Z: auth v5, parcel v10, merchant v6, dispatch v5; no Pending/Failed; 13 old pods Ready, 0 restarts | per migration: drop + delete history row; or the snapshot |
| 49 | cluster | 7 Stage A: `helm upgrade --atomic` backend `1ee6607cb43e` (api-gateway held on `122478970948`), frontend `90f2519f6123` (started 13:33Z) | helm upgrade returned success 13:39Z (no atomic rollback); ALB serves the new frontend bundle, `/actuator/health` 200. After access restored (row 50): 13 pods Ready, 0 restarts (~55 min); GATEWAY_SERVICE_TOKEN (48 chars, same) in api-gateway and auth-service secrets; smoke 9/9 public checks; qa2.customer sign-in via port-forward and booking `SWF-2026-317ABEC6` (201), public tracking 200 | `helm rollback swiftdrop 10` |
| 50 | EKS | targeted apply: API allowlist `admin_cidrs` = 212.104.229.109/32 + 192.248.9.141/32 (laptop IP changed) (started 14:26Z) | 0 added, 1 changed 14:27Z; kubectl works again | re-apply with the old list |
| 51 | cluster | 7 Stage B: `helm upgrade --atomic`, api-gateway → `1ee6607cb43e` (started 14:39Z) | revision 12 deployed 14:41Z, smoke 10/10, but **signed-in requests 503 `AUTH_CHECK_UNAVAILABLE`**: auth-service rejected the gateway credential. Cause: the Stage A auth-service pod started 13:34:10, before External Secrets added `GATEWAY_SERVICE_TOKEN`; `envFrom` reads secrets only at start (log 13:34:37 "GATEWAY_SERVICE_TOKEN is not set") | rolled back (row 52) |
| 52 | cluster | `helm rollback swiftdrop 10` (approved rollback) | revision 13 = revision 10, 14:47Z: all pods Ready, 0 restarts, images `122478970948`\/`bdead041aa63`; smoke 10\/10; signed-in request 200. Database stays migrated (auth v5, parcel v10, merchant v6, dispatch v5) | n/a |
| 53 | cluster | Stage A retry, (a): apply only the ExternalSecrets api-gateway-secrets and auth-service-secrets from the Stage A render; wait for GATEWAY_SERVICE_TOKEN (started 14:55Z) | both Secrets have the key 14:55Z (same value) | helm rollback swiftdrop 10 |
| 54 | cluster | Stage A retry, (b)–(d): `helm upgrade --atomic` (gateway held on `122478970948`), then `rollout restart deployment\/auth-service`, then checks (started 14:55Z) | revision 14 15:01Z; auth restarted 15:02Z; token set in auth + both gateway pods (test -n); 0 "not set" lines; auth token-state 200 with credential, 403 without; 13 pods Ready, 0 restarts after 5+ min; fixed smoke 14/14 (booking SWF-2026-80F217E4) | `helm rollback swiftdrop 10` |
| 55 | cluster | Stage B retry: `helm upgrade --atomic`, api-gateway → `1ee6607cb43e` (started 15:11Z) | revision 15 15:14Z; fixed smoke 14/14 through the new gateway (booking SWF-2026-2404E0C2); 5-min watch: 10/10 signed-in probes 2xx, 0 token-check failures in gateway logs, 13 pods Ready, 0 restarts. **Release complete: all services `1ee6607cb43e`, frontend `90f2519f6123`** | `helm rollback swiftdrop 10` |
| 56 | auth_db | Promote qa2.admin to admin (operator-approved; reason: no working admin credential on AWS). Single transaction, guarded: `UPDATE users SET role='admin', token_version=token_version+1 WHERE id='310d3a6c-8898-45fb-b5dc-1d3401d77ebf' AND email='qa2.admin@swiftdrop.test' AND role='customer' AND provider='local' AND active=true`, rollback unless exactly 1 row. Before: role customer, active, token_version 0 (registered 2026-12-06 15:19Z) (started 03:25Z) | 03:26:10Z: `DO`; after: role admin, active t, token_version 1 (first attempt: psql syntax error before the transaction, Kubernetes turned `$$` into `$`; nothing changed; delimiter changed to `$q$`) | same UPDATE back to role='customer' |
| 57 | app (qa2.admin) | 8a: courier and dispatcher activated, merchant QA2 Demo Traders approved (STANDARD), courier profile created and on duty (Colombo location); qa2.admin signs in with role admin | done 03:28Z | deactivate via admin API |
| 58 | app (E2E) | 8b: E2E_TARGET=aws via localhost tunnel, qa2 seeds, recipient dinethdilshan321@gmail.com, --grep-invert D13 (run aws20261207032937; first attempt aborted at load: stray sql() line, fixed in e2e 'test/e2e-aws-recipient') | 68 passed, 6 failed, 4 skipped, 2 expected-fail (D15/D18). Failures: Google GSI request refused for origin localhost:18000; CORS contract expects the tunnel origin; JWT-claims contract hard-codes customer@demo.com; admin-portal UI signs in with demo1234; 2 dispatch-candidate tests: candidates empty because 52 open jobs + 18 outstanding offers (auto-dispatch offers every available courier; offered couriers are excluded). Awaiting operator | n/a |
| 59 | app (qa2.dispatcher) | Cleanup group A: cancel 28 open dispatch jobs whose parcels are tagged e2e-/smoke- via POST /api/v1/dispatch/jobs/{id}/cancel (operator-approved; no rows deleted). Group B (Oct–Nov, 34 incl. 25 EXPIRED) and D (23 untagged Dec 3–4) held for a decision (started 03:56Z) | 28/28 HTTP 200, status CANCELLED (checked in dispatcherdb). DLQs 0 before (03:58Z) and after (04:00Z); outbox 426 PUBLISHED, 0 pending. D40 found: 5 legacy offers (Nov) with no offer_expires_at never expire | n/a (jobs stay, status CANCELLED) |
| 60 | app (qa2.dispatcher) | Cleanup group B (operator-approved): cancel all 34 Oct–Nov open dispatch jobs (team test data from Neon) via POST /api/v1/dispatch/jobs/{id}/cancel; no rows deleted (04:12Z) | 34/34 HTTP 200, CANCELLED (dispatcherdb). DLQs 0 before (04:13Z) and after (04:15Z); outbox 460 PUBLISHED, 0 pending; no open pinned jobs left; the 5 D40 couriers hold no offers | n/a |
| 61 | app (E2E) | 8b re-run: same env + E2E_FRONTEND_ORIGIN=ALB, test fixes e08b3f2/24045cb on test/e2e-aws-recipient, --grep-invert D13 (04:16Z) | run aws20261207041616: 78 passed, 2 failed, 4 skipped, 3 did not run; D15/D18 expected-fail. Fixed since run 1: CORS, JWT claims, admin portal, both dispatch-candidate tests, Google origin. New: (1) smoke UI sign-in 429 on tracking streams: dispatcher cancel (cleanup A) left 5 qa2.customer parcels CREATED in parcel-service but cancelled in tracking, so the dashboard cycles through them opening a stream each; reload within ~40 s hits the 5-streams/user cap (passes after 60 s idle). Also fixed a stream leak in demo-tunnel.sh. (2) courier directory returns phone for 12 Neon couriers; test expects none. Awaiting operator | n/a |
| 62 | app (qa2.dispatcher) | Cleanup group D, test bookings only (operator-approved): cancel 15 of 23 untagged Dec 3–4 jobs whose parcels are plainly tests (E2E/webhook/API-key/realtime/CloudFront test descriptions); the 8 realistic manual bookings left untouched; no rows deleted (04:43Z) | 15/15 HTTP 200, CANCELLED (dispatcherdb); the 8 kept: 7 PENDING_DISPATCH, 1 EXPIRED, unchanged. DLQs 0 before (04:44Z) and after (04:46Z); outbox 534 PUBLISHED, 0 pending | n/a |
| 63 | app (E2E) | 8b final run: fresh qa2.customer booking first (smoke SWF-2026-A21C786A, B94C44D6; smoke-test 14/14 across two runs); D42 split into its own expected failure; expected failures D15, D18, D42 (D41 only if the dashboard churn recurs) (04:49Z) | run aws20261207044923: **84 passed (incl. expected failures D15, D18, D42), 4 skipped (local-only DB checks, JWT secret, opt-in D19 repro), 0 failed, 0 not run; exit 0**. D13 tests excluded as before. Smoke UI sign-in passed (no D41 churn with a fresh booking) | n/a |
| 64 | verify | 8c after run aws20261207044923 (04:58Z) | DLQs 6/6 empty; outbox pending 0 (parcel 312, dispatch 595, merchant 124 PUBLISHED); 13 pods Ready, 0 restarts; 12/12 alarms OK; Helm rev 15 deployed, backend 1ee6607cb43e ×10, frontend 90f2519f6123 | n/a |
| 65 | auth_db (qa2.admin) | Password rotation, last production change (operator-approved): dry run first (forced rollback), then new random password, BCrypt hash via temporary secret qa2-admin-rotate (deleted afterwards), guarded UPDATE of exactly 1 row (password, token_version + 1) with audit rows; password stored only in ~/.swiftdrop/qa2-accounts.env (600) as QA2_ADMIN_PASSWORD (04:59Z) | Dry run: guard matched 1 row, rolled back (token_version stayed 1). Real run committed 1 row: before admin/active/token_version 1, after token_version 2. Temporary secret deleted; QA2_ADMIN_PASSWORD in the env file (600), never printed. New password signs in as admin (200), old shared password refused (401); E2E admin specs pass with E2E_SEED_PASSWORD_ADMIN (11 passed, 2 skipped) | snapshot swiftdrop-pre-release-20261206 predates it; the old password is not kept |
| 66 | GitHub | Step 9: infra branch feat/e2e-fixes-release pushed, PR #8 to main (not merged); backend test/e2e-aws-recipient pushed, PR #51 to main (not merged). CloudWatch cost plan and scale-down/up commands in the runbook, not applied | PRs open for review | close the PRs |
| 67 | aws account | Part 1a: CloudFront probe (create a disabled distribution) | refused again: "Your account must be verified before you can add new CloudFront resources"; nothing created. Decision: HTTPS fallback (NLB + Traefik + Let's Encrypt, sslip.io), branch feat/public-https-nlb | n/a |
| 68 | terraform | Plan: public_https (1 Elastic IP in ap-southeast-2a, app host <ip>.sslip.io, https), ALB kept | applied: +1 Elastic IP eipalloc-0604c62c7f451fcc0 (3.105.54.9, ap-southeast-2a); rendered values: appHost 3-105-54-9.sslip.io, appScheme https, publicIngress on, ALB kept, extra CORS origin = ALB; SSM helm values and S3 pod-bucket CORS updated; DB parameter group apply_method only (rds.force_ssl stays 1); CI policy unchanged | set public_https.enabled = false |
| 69 | helm platform | Upgrade rev 1 -> 2: adds Traefik 43.1.0 (v3.8.0, NLB on the Elastic IP, pods pinned to ap-southeast-2a, HTTP->HTTPS redirect with ACME bypass, SSE timeouts) and cert-manager v1.21.3 (CRDs). Diff: 59 added, 0 removed, existing changed: only the LBC webhook CA bundle (regenerated each render). --atomic --timeout 15m | FAILED, auto-rolled back (rev 2 failed, rev 3 = rollback to 1). Cause: the LBC chart renders a new self-signed webhook CA on every upgrade; Helm applied the new caBundle and created the Traefik Service in the same apply, while the LBC pods still served the old certificate, so its Service webhook failed x509 "unknown authority". After rollback: LBC 2/2, webhooks admit (server dry-run of a LoadBalancer Service and a pod OK), no Traefik/cert-manager pods or Service, no NLB; 6 cert-manager CRDs remain (helm keep policy, inert). App unaffected: swiftdrop rev 15, ALB 200. STOPPED for the operator (rollback rule) | helm rollback platform 1 -n kube-system |
| 70 | kube-system / cert-manager | HTTPS controllers as separate releases (operator-approved after row 69): platform chart changes reverted (platform stays rev 3 = rev 1 content); terraform output helm_traefik_values added (outputs only + DB parameter group apply_method); 6 leftover cert-manager CRDs re-annotated to release cert-manager (metadata only); install cert-manager v1.21.3 (scripts/deploy-https.sh cert-manager: render 50 objects, --atomic), then LBC webhook dry runs | done: cert-manager rev 1 deployed, 3 pods Running (node 2a), webhook dry runs OK | helm uninstall cert-manager -n cert-manager (CRDs kept) |
| 71 | kube-system | Install Traefik 43.1.0 as release traefik (scripts/deploy-https.sh traefik: render, --atomic): NLB swiftdrop-prod-https on EIP 3.105.54.9 (2a), redirect + ACME bypass, SSE timeouts; then LBC webhook dry runs | FAILED, auto-rolled back by --atomic after 15 min (release uninstalled: no Traefik pods/Service/IngressClass left, no NLB created). Cause: ELBv2 CreateLoadBalancer 400 OperationNotPermitted "This AWS account currently does not support creating load balancers. For more information, please contact AWS Support." (account-level restriction, like CloudFront). After: LBC webhook dry runs OK, ALB 200, swiftdrop rev 15, platform rev 3, cert-manager rev 1 (idle). EIP 3.105.54.9 kept (~$0.005/h) so the URL does not change. STOPPED: lifting the restriction needs AWS Support (console) | helm uninstall traefik -n kube-system |
| 72 | github | Part 2 merged (merge commits, CI green): backend #52 D41 (0bee7167866e), #53 D40 (84655ee7dd43), #54 D42 (347ab5d82cbb), #55 D18 (a76896d1b3cc), #56 D15 (1d56a206060b); frontend #32 D42 (26c5053d93ee). #55/#56 first failed CI only because their E2E expected-failure marks now passed; marks moved into each fix commit, re-run green | merged | n/a |
| 73 | ECR | Images from merged mains: backend 1d56a206060b (12), frontend 26c5053d93ee (Google client ID build arg), linux/amd64, local build (temporary Docker config, removed after) | … | immutable tags |
| 74 | cluster | Release plan (staged, same as rows 49-55): chart = infra main 83e9dba with revision 15's exact values (`helm get values --revision 15`; renders identical to live, object by object incl. hooks), NOT the regenerated values (they now carry the HTTPS host, not live yet). Pre-checks: dispatch Flyway v5, V6 target rows 0, pending offers 0, DLQs 6/6 empty. Steps: (1) ExternalSecrets all synced; (2) migration Job dispatch-service V6 with the new image (only new migration); (3) Stage A `helm upgrade --atomic` backend+frontend new tags, api-gateway held on 1ee6607cb43e; restart auth-service if its pod did not roll; smoke test; (4) Stage B gateway -> 1d56a206060b; smoke test. Any failure: `helm rollback swiftdrop 15` and stop | … | helm rollback swiftdrop 15 -n swiftdrop |
| 75 | cluster | Step 2 done: migration Job dispatch-service 1d56a206060b: "Migrating schema to version 6 - stamp expiry on open offers", "Successfully applied 1 migration ... now at version v6". ExternalSecrets 11/11 synced. Step 3 Stage A started 06:51Z | … | helm rollback swiftdrop 15 -n swiftdrop |
| 76 | cluster | Stage A done: revision 16 deployed 06:59Z (06:51:37-06:58:25Z, no atomic rollback); all services 1d56a206060b, frontend 26c5053d93ee, api-gateway held 1ee6607cb43e; auth-service rolled 06:52:52Z (0 restarts). Fixed smoke 14/14 (booking SWF-2026-0449AD83). Stage B (gateway -> 1d56a206060b) started | … | helm rollback swiftdrop 15 -n swiftdrop |
| 77 | terraform | Operator IP changed (EKS API timed out from the laptop): add the new /32 to admin_cidrs (EKS public endpoint allowlist; the 3 old entries kept). Plan first | full plan also showed 6 EKS add-on in-place updates (versions read at apply), so applied with -target on the cluster only: 1 changed (public_access_cidrs), 17 s; kubectl works | remove the entry and apply |
| 78 | MQ | Stage B done: revision 17 deployed 07:01Z (gateway 1d56a206060b), smoke 14/14 (SWF-2026-2666D0E4). D41 reconciliation of the 5 stranded qa2.customer parcels (CREATED in parcel_db, jobs CANCELLED, outbox events PUBLISHED 2026-12-07 03:59Z) through the fixed event path, no SQL writes: one-off pod (dispatch-service's MQ credentials) re-publishes each job's original DispatchJobCancelledEvent payload (read-only from dispatch outbox_events) to swiftdrop.exchange / dispatch.dispatchjobcancelledevent, Spring's wire format, publisher confirms, mandatory. Same eventIds: tracking-service skips them as duplicates; parcel-service cancels; temporary ConfigMap deleted after | done 08:08Z: 5/5 published with broker confirms (first attempt failed before connecting: python -I ignored PYTHONPATH; nothing sent). Result: 5/5 parcels cancelled in parcel_db, 1 status-history row and 1 PARCEL_CANCELLED outbox event each; tracking_db still exactly 1 cancelled event each (duplicates skipped); DLQs 0; ConfigMaps deleted | n/a (cancelled parcels stay cancelled) |
| 79 | verify | #57 merged (0700e8093b5a, CI green). Part 3 E2E against AWS (E2E_TARGET=aws, through the localhost:18000 tunnel since HTTPS is blocked), D15/D18/D42 marks removed, D41 contract added | … | n/a |
| 80 | verify | Part 3 webhook rehearsal 08:12Z: tagged e2e merchant (rh run, approved by qa2.admin) with endpoint https://webhook.site/2fc805f1-5e3b-435e-9b1e-1071c255e267; API order SWF-2026-2D810F83 -> webhook.site got POST PARCEL_CREATED 5 s later, UA SwiftDrop-Webhook/1.0, X-SwiftDrop-Signature t=..,v1=.. verified with the endpoint secret (HMAC-SHA256 over "t.body") = valid; payload contains no email address; merchant delivery log SUCCESS, 1 attempt; endpoint then toggled inactive. Secret/API key never printed | pass | n/a |
| 81 | verify | E2E run aws20261207081058 (main 0700e80): 80 passed, 4 failed, 4 skipped, 1 did not run. Root causes: (1) D15 contract booked Kandy->Galle, which AWS prices (unpriced only in seed data) -> test fixed to book that route only if pricing refuses it (backend #58); (2) admin portal UI test used the shared seed password, qa2.admin has its own -> fixed (#59); (3) customer portal error boundary and merchant SSE 502 on /settings: 502 body came from the local tunnel (gateway logged no 502), not reproduced in 3 rounds or a UI re-run 10/10; attributed to the local kubectl port-forward, not the app | fail -> fixed | n/a |
| 82 | verify | #58 (452aa58dfa50) and #59 (56fd20d14027) merged after green CI. Full E2E run aws20261207083719 on main 56fd20d via the tunnel: 85 passed, 0 failed, 4 skipped (local-only checks: gateway token forging, bcrypt row, outbox row, D19 reconnect) | pass | n/a |
| 83 | verify | Pinned auto-dispatch rehearsal 08:46Z (qa2 accounts, API): precheck 0 pending offers; SWF-2026-1CF8BF9B booked with pickup pin 6.9022,79.8612 -> auto-offered to qa2.courier after 3 s -> accepted -> picked_up, in_transit, out_for_delivery. Delivery waits for the emailed code | pass (to out for delivery) | n/a |
| 84 | verify | Manual browser journey 08:46-08:47Z (qa2 accounts): customer booked SWF-2026-66F41078 in the wizard (no pin), live tracking on; dispatcher assigned qa2.courier in the browser; courier accepted and moved it to out_for_delivery; each status appeared on the customer's open page without reload; notifications 5/5; no console/network errors. Delivery waits for the emailed code | pass (to out for delivery) | n/a |
| 85 | verify | 8c at 09:08Z: DLQs 0 (all queues 0); outbox not-published: parcel_db none, dispatcherdb all 740 PUBLISHED, merchantdb all 196 PUBLISHED; CloudWatch 0 of 12 alarms in ALARM; 13 pods Running, 0 restarts; Helm swiftdrop rev 17 deployed. (A local network drop at ~09:05Z broke the operator tunnel's port-forwards: "lost connection to pod"; it self-restarted, which supports row 81's diagnosis) | pass | n/a |
