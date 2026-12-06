# Release: E2E verification fixes (backend #50, frontend #31)

**State (2026-12-06):** PRs merged. Images in ECR: backend `1ee6607cb43e`, frontend `90f2519f6123`. Running: Helm
revision 10 (backend `122478970948`, frontend `bdead041aa63`), which is the **rollback target**. Route 53 zone removed;
no custom domain; plain HTTP until CloudFront is verified. Not yet applied: SES identities, step 1 below, migrations,
release. The deployment log (rows 35–40 and "Pending") has the decisions and limitations.

Prepared, not applied. Every step below needs approval before it runs. Background and the per-service details are in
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
