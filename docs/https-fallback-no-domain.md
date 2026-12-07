# HTTPS without a domain or CloudFront (fallback, not built)

Decision 2026-12-06: plain HTTP until AWS Support verifies the account for CloudFront, then the existing CloudFront
setup (`enable_cloudfront = true`, default `*.cloudfront.net` certificate). This page keeps the alternative in case
verification does not come.

## Design

Internet → NLB with one Elastic IP → in-cluster ingress controller (TLS) → frontend / api-gateway, as today.

- Certificate from Let's Encrypt (HTTP-01) for `<eip-with-dashes>.sslip.io`, which resolves to the Elastic IP.
- Controller: **Traefik**, not ingress-nginx (ingress-nginx maintenance ended in March 2026). Traefik's built-in ACME
  issues and renews the certificate, so cert-manager is not needed.
- Routes as the ALB has them: `/api/*` and the SSE stream paths to api-gateway (read timeout ≥ 30 s, no buffering),
  everything else to the frontend; HTTP → HTTPS redirect except the ACME challenge path.
- `CORS_ALLOWED_ORIGINS` = `https://<eip-with-dashes>.sslip.io`. The frontend is not rebuilt (it calls `/api/v1` on
  its own origin).
- NetworkPolicies: allow the controller's namespace to reach api-gateway and the frontend (today only the ALB subnets
  may).
- Remove the ALB ingress (and its WAF) once the new path works.

## Effort and cost

About half a day: Terraform (Elastic IP, NLB annotations), Traefik Helm release, chart ingress class and TLS, the
NetworkPolicy change, then smoke and E2E. Cost: NLB and one public IPv4 ≈ $0.03–0.04/h; removing the ALB and WAF saves
about the same.

## Risks

- sslip.io is a free third-party DNS service: if it is down, the URL does not resolve.
- No WAF (it cannot attach to an NLB).
- Let's Encrypt rate limits can block repeated re-issues while setting it up.
- Google may refuse an `*.sslip.io` JavaScript origin; check in the Google Cloud console before relying on it.
