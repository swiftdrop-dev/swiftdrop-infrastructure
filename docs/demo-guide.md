# Viva demo guide (AWS, 2026-12-07)

**App:** `http://swiftdrop-prod-791731269.ap-southeast-2.elb.amazonaws.com` (public, plain HTTP: show it loading,
but **never sign in on it**). Sign in only through the local tunnel, `http://localhost:18000`.

**HTTPS (pending AWS Support):** the account may not create load balancers or CloudFront distributions yet, so
`https://3-105-54-9.sslip.io` is not live. When AWS allows it, `scripts/deploy-https.sh traefik` and the steps in
`docs/deployment-log.md` (rows 67-71) bring it up; until then everything below stays tunnel-based.

**Accounts:** `~/.swiftdrop/qa2-accounts.env` (600). `qa2.<role>@swiftdrop.test` for customer, merchant, courier,
dispatcher and admin; `QA2_PASSWORD` for all but admin, which has its own `QA2_ADMIN_PASSWORD`. Do not show the file.

Every parcel's recipient email must be **`dinethdilshan321@gmail.com`**: SES is in the sandbox and that is the only
verified inbox. Delivery codes come from `dinethdilshan64@gmail.com`; **check spam**.

## Before (at least 30 minutes ahead)

1. Scaled down? Scale up: `docs/release-e2e-fixes.md`, "Between demos". kubectl times out: `scripts/allow-my-ip.sh`.
2. Start the tunnel and leave it running: `scripts/demo-tunnel.sh` (port-forwards plus a proxy on localhost:18000).
3. Open one browser window per role. Sessions are per origin, so use separate browser profiles (or one normal, one
   private window, one other browser) for customer, dispatcher and courier; merchant and admin can reuse one later.
4. Webhook and auto-dispatch were rehearsed on AWS on 2026-12-07 (deployment log rows 80 and 83). Rehearse again
   only if the release changed. If the tunnel ever answers 502, a port-forward lost its pod: it restarts itself
   within seconds; reload the page.

## Just before presenting (within 10 minutes)

1. `scripts/demo-precheck.sh`: qa2.courier on duty, a fresh Colombo location, in the courier directory, holding no
   offer. A location is "fresh" for 15 minutes: rerun it if more time passes before the dispatcher step.
2. As qa2.customer, make one fresh booking (this is also demo step 1). Without it the dashboard may cycle through
   older parcels and briefly lose live tracking.
3. `scripts/demo-precheck.sh SWF-2026-XXXXXXXX` with that tracking number: the dispatcher's candidate list must be
   non-empty and include qa2.courier. Expected: `ready`.
4. Avoid reloading the customer dashboard several times within a minute (each reload opens live streams; the
   limit is 5 per user and a closed one is released after up to ~40 s).

## Demo script

1. **Customer books** (qa2.customer, `/customer/book`): pickup in Colombo, delivery anywhere priced, recipient
   email `dinethdilshan321@gmail.com`. **Do not drop a pickup pin**: without one, auto-dispatch leaves the job to a
   dispatcher. Show the tracking number on the dashboard.
2. **Dispatcher assigns** (qa2.dispatcher, `/dispatcher/assign`): open the new job. The candidate list reads
   "pickup location unknown: courier is inside zone ZONE_WP_COLOMBO". Assign qa2.courier. The courier has a
   **60-second** window to accept.
3. **Courier delivers** (qa2.courier, `/courier`): accept within 60 s, then picked up, in transit, out for delivery.
   On `/courier/proof` enter the delivery code emailed to `dinethdilshan321@gmail.com` (check spam) and add a photo;
   the parcel is delivered.
4. **Customer sees live tracking**: keep the customer window on the dashboard (or `/customer/parcels`) during step 3.
   Each status appears without a reload, and the courier's position shows while the parcel is on its way.
5. **Optional, auto-dispatch**: as the customer, book a second parcel and **drop a pickup pin in Colombo**. Within
   about 15 s auto-dispatch offers it to the nearest courier with a fresh location (after the precheck that is
   usually qa2.courier). Show the offer on the courier screen or as "assigned, pending acceptance" for the dispatcher;
   unanswered, it expires after 60 s and goes to the next courier. **Finish it**: accept and deliver it, or have
   the dispatcher cancel the job afterwards. An unanswered pinned job keeps being offered to one courier after
   another, and each courier holding the offer drops out of the dispatcher's candidate lists. Rehearsed on AWS on
   2026-12-07: offered to qa2.courier 3 s after booking (deployment log row 83).
6. **Merchant order with API key and webhook** (qa2.merchant, "QA2 Demo Traders", approved):
   - `/merchant/api-keys`: create a key. It is shown once: copy it.
   - `/merchant/webhooks`: add an endpoint. It must be a **public HTTPS** URL (localhost, private addresses and plain
     HTTP are refused), e.g. a request bin you control. The payload carries this demo parcel's tracking number and
     status; use test data only. Copy the signing secret if you want to show signature checking.
   - Create the order from a terminal, through the tunnel (the key never crosses plain HTTP):
     ```bash
     read -rs KEY    # paste the API key; not echoed
     curl -s http://localhost:18000/api/v1/merchants/orders \
       -H "X-API-Key: $KEY" -H "Idempotency-Key: demo-$(date +%s)" -H 'content-type: application/json' \
       -d '{"merchantOrderRef":"DEMO-001","recipientName":"Demo Recipient","recipientPhone":"0771234567",
            "recipientEmail":"dinethdilshan321@gmail.com",
            "pickupAddress":{"street":"45 Galle Rd","city":"Colombo 03","district":"Colombo","postalCode":"00300"},
            "deliveryAddress":{"street":"12 Temple Rd","city":"Kandy","district":"Kandy","postalCode":"20000"},
            "description":"Demo order","weightKg":1.5,"size":"STANDARD","fragile":false,"paymentMethod":"COD"}' \
       | jq '[.. | .trackingNumber? // empty] | first'
     unset KEY
     ```
     Sending the same request again with the same `Idempotency-Key` returns the same order (no duplicate).
   - Show `/merchant/orders` and `/merchant/webhooks/deliveries` (PARCEL_CREATED delivered, with the HTTP status).
7. **Admin reports** (qa2.admin, its own password): Reports (`/dispatcher/reports`), users (`/admin/users`),
   merchants (`/admin/merchants`). Known: the status-distribution chart counts assigned parcels twice (D18).

## If something goes wrong

- **Candidate list empty**: rerun `scripts/demo-precheck.sh` (locations older than 15 minutes do not count).
- **qa2.courier stuck on an old offer** (precheck: "holds N pending offer(s)"): offers expire after 60 s by
  themselves; or accept/decline it in the courier app. If one never expires (D40, an offer without an expiry; none
  are left today), the dispatcher cancels that job (Cancel on the job; test data only).
- **Live tracking does not start** (429 in the browser console): wait a minute without reloading (D41).
- **No delivery code email**: check spam; the recipient must be exactly `dinethdilshan321@gmail.com`.
- **kubectl `i/o timeout`**: the laptop's IP changed: `scripts/allow-my-ip.sh`, then restart the tunnel.

## Known limitations

- Plain HTTP on the ALB name: sign in (all roles, API keys) only through the tunnel. HTTPS comes with CloudFront once
  AWS verifies the account (Support case open).
- No Google sign-in on the public URL (it needs HTTPS; the frontend says so). It works through the tunnel
  (`http://localhost:18000` is an authorized origin).
- SES sandbox: only `dinethdilshan321@gmail.com` receives mail.
- Open defects: D15, D18 (expected failures in E2E), D40, D41, D42 (`swiftdrop-e2e/docs/aws-followups.md` §10–12).

## After the demo

Scale down: `docs/release-e2e-fixes.md`, "Between demos" (nodes to 0, RDS stopped; data kept).
