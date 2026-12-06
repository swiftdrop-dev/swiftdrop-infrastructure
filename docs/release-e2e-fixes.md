# Release: E2E verification fixes (backend #50, frontend #31)

Prepared, not applied. Every step below needs approval before it runs. Background and the per-service details are in
`swiftdrop-backend/swiftdrop-e2e/docs/aws-followups.md` §8.

## What this branch changes

| File | Change |
|---|---|
| `terraform/secrets.tf` | New secret `swiftdrop/gateway-service-token` (`GATEWAY_SERVICE_TOKEN`, 48 random characters) |
| `terraform/pod-identity.tf` | parcel-service may call `ses:SendEmail` on the SES domain identity (none without a domain: grants nothing) |
| `terraform/ci-values.tf` | `global.emailDomain`: the SES identity's domain, empty without one |
| `helm/swiftdrop/values.yaml` | `GATEWAY_SERVICE_TOKEN` for api-gateway and auth-service; `DELIVERY_PHOTO_BUCKET` is `required`; `PARCEL_OTP_SENDER` (`ses` with a domain, otherwise `none`) and `PARCEL_OTP_MAIL_FROM`; `PARCEL_OTP_LOCAL_DELIVERY_ENABLED` removed |
| `ci/swiftdrop-values.yaml` | placeholder `podBucket` and `emailDomain`, so CI's render passes the new `required` |
| `scripts/deploy.sh` | `--set-string` for the image tag (an all-digit SHA was parsed as a number, deployment log row 33) |

External Secrets already reads `swiftdrop/*`, so the new secret needs no IAM change. No NetworkPolicy, probe,
resource or ingress change.

## Order

The gateway goes last: a new gateway calls auth-service's `/internal/users/{id}/token-state`, which an old
auth-service does not have, and would answer 503 to signed-in users.

0. **Images.** Merge frontend #31, then backend #50. Build and push both main SHAs (`scripts/build-push-images.sh`,
   or the repos' deploy workflows once their variables exist). Note the SHA now running:
   `helm get values swiftdrop -n swiftdrop -a -o json | jq -r .global.imageTag`.
1. **Infra.** `terraform apply` (secret, IAM, `emailDomain`), then `scripts/render-values.sh` to refresh
   `values-generated.yaml`. Wait until External Secrets has synced `gateway-service-token`.
2. **Migrations** with the new images: auth-service (V4), parcel-service (V9, V10), merchant-service (V5, V6),
   dispatch-service (V3, V4, V5). Recipe: aws-followups.md §8.1. All additive; the running images keep working.
3. **Everything except the gateway:**
   ```bash
   helm upgrade swiftdrop helm/swiftdrop -n swiftdrop --atomic --timeout 15m \
     -f helm/swiftdrop/values-generated.yaml \
     --set-string global.imageTag=<new backend sha> \
     --set-string frontend.imageTag=<new frontend sha> \
     --set-string services.api-gateway.image.tag=<sha running now>
   ```
   The gateway pods restart (they get the new secret) but keep the old image. Check: smoke test, sign-in, a booking.
4. **Gateway:** the same command without the `services.api-gateway.image.tag` override.
5. **Verify:** `scripts/smoke-test.sh`; then the E2E suite against the app URL (aws-followups.md §8.6).

Rollback: `helm rollback swiftdrop <revision> -n swiftdrop` per step. The migrations stay; the old images run on them.

## Open before step 1

- **No SES identity exists** (`use_custom_domain = false`), so `emailDomain` renders empty, parcel-service gets
  `PARCEL_OTP_SENDER=none`, and the courier's "send code" answers 503: no parcel can be delivered on AWS until there is
  a sending identity. See the release report for the options.
