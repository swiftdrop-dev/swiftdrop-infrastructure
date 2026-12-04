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
