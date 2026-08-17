# Claude Apps Gateway on AWS — Terraform

Terraform for a self-hosted [Claude apps gateway](https://code.claude.com/docs/en/claude-apps-gateway)
on **ECS Fargate** with an **Amazon Bedrock** upstream. Developers sign in to Claude Code with your
corporate SSO (any OIDC IdP) instead of holding AWS credentials or API keys; the gateway holds the one
upstream credential (an IAM task role — no static keys anywhere), enforces per-group model access and
managed settings, meters per-developer spend with hard caps, and relays OpenTelemetry usage metrics to
your observability stack.

The design mirrors the AWS worked example
([aws-samples/anthropic-on-aws → claude-apps-gateway](https://github.com/aws-samples/anthropic-on-aws/tree/main/claude-apps-gateway))
expressed as Terraform.

> **Scope: proof of concept — not production.** This stack is scoped for a POC in a
> **sandboxed AWS account**. Its defaults deliberately trade durability and network hardening
> for low cost and clean teardown (disposable database, public demo subnets, short log
> retention). Do **not** point production workloads at it, and do not let a long-running POC
> drift into shadow production: real users who sign in put their real identity (email, name,
> IdP groups) and per-person spend records into a database that `terraform destroy` erases
> without a snapshot. Production use requires working through **[Before
> production](#before-production)** first — every item there is a variable or small config
> change, not a re-architecture.

## Architecture

```
Developers (VPN / corp network)
      │  HTTPS (bring-your-own ACM cert)
      ▼
Route 53 private zone ──► internal ALB (IPv4-only, HTTPS:443, 80→443)
      │                        health check: /healthz
      ▼
ECS Fargate service (2 replicas) — claude gateway, config injected via Secrets Manager
      │            │                     │
      ▼            ▼                     ▼
Amazon Bedrock   RDS Postgres 16     OTLP destination
(task role,      (device grants,     (Datadog / collector)
 optional VPC     spend ledger,
 endpoint)        audit, PII)
```

- **TLS**: the ALB terminates TLS with a certificate you **bring** (`cert_arn`) — never issued here.
- **Config**: `gateway.yaml` is rendered from `templates/gateway.yaml.tftpl` at apply time and delivered
  through Secrets Manager; a policy change is `terraform apply` + `--force-new-deployment`, no image rebuild.
- **Image**: built by CI (or the included CodeBuild project) around the pinned, **GPG-verified** `claude`
  binary — see [Image supply chain](#image-supply-chain). Terraform never builds images or blocks on builds.
- **Optional private connectivity** (`create_vpc_endpoints`): interface endpoints for Bedrock runtime,
  Secrets Manager, ECR, and CloudWatch Logs plus a free S3 gateway endpoint, so AWS-service traffic never
  touches the internet. The IdP and OTLP legs still need NAT or public egress.

## Module layout

```
main.tf                  wires the modules; renders gateway.yaml (templatefile)
variables.tf             all inputs
templates/
  gateway.yaml.tftpl     gateway config: policies, models, spend, telemetry (version-controlled)
modules/
  vpc/        OPTIONAL VPC (2 subnets / 2 AZs + IGW)             — create_vpc
  endpoints/  OPTIONAL VPC endpoints for private AWS traffic     — create_vpc_endpoints
  network/    security groups (alb → task → rds)
  data/       RDS Postgres 16 + force_ssl parameter group
  image/      ECR repo + optional CodeBuild builder (verified image build)
  secrets/    Secrets Manager (JWT/admin keys auto-generated in-stack)
  compute/    IAM, internal ALB, ECS cluster/task/service
  dns/        Route 53 private zone (optional) + A-alias record
spend_caps.sh            post-deploy spend caps (runtime API, not Terraform)
import-cert.sh           mint + import a test CA/cert to ACM (testing only)
```

## Prerequisites

| Prerequisite | Notes |
|---|---|
| **OIDC IdP** (issuer, client_id, client_secret) | Register a confidential web app with redirect URI `https://<gateway-fqdn>/oauth/callback`. Okta, Entra ID, Google Workspace, Cognito, Keycloak, etc. SAML/LDAP are not supported. |
| **Bedrock model access** | Console → Model access: enable the Anthropic models in the deploy region, and submit Anthropic's one-time use-case form for the account. Without it, invokes 403 (often naming `aws-marketplace:*`) even with correct IAM. |
| **ACM certificate** for the gateway FQDN | **Brought, never issued here.** Prod: a public DNS-validated cert (no client-side trust setup). Testing: `./import-cert.sh <fqdn>` mints a mini-CA + CA-signed leaf and imports the chain — clients must then trust the CA (see [Connect developers](#connect-developers)). A bare self-signed leaf does **not** work: the CLI hard-fails on untrusted chains. |
| **Networking** | Either `create_vpc = true` (self-contained) or an existing VPC with ≥2 subnets across 2 AZs. The gateway hostname must resolve to **private IPs only** — Claude Code rejects public addresses at `/login` by design. |
| **Claude Code version** | Gateway and developer CLIs should run the **same pinned version** (`claude_version`, currently 2.1.229; requires ≥2.1.195). Disable client auto-update (`DISABLE_AUTOUPDATER=1`). |
| **Deploy credentials** | Rights to create ECS, RDS, ELBv2, IAM, Secrets Manager, ECR, CodeBuild, CloudWatch Logs, Route 53, EC2 (VPC/SG/endpoints). |
| **Remote state** (strongly recommended) | See [Security notes](#security-notes) — the state file contains live credentials. |

## Deploy

```bash
cp terraform.tfvars terraform.tfvars.bak   # start from the example values, then edit
$EDITOR terraform.tfvars

# Secrets ride the environment, never the tfvars file:
export TF_VAR_db_password='<postgres master password>'
export TF_VAR_oidc_client_secret='<idp client secret>'
export TF_VAR_dd_api_key='<otlp header value>'          # if forwarding telemetry

terraform init
```

The only ordering constraint is **image before service** (ECS crash-loops on a missing tag, and the
deployment circuit breaker fails a first deploy that can't start). Two-phase apply handles it:

```bash
# Phase 1 — repo + builder only
terraform apply -target=module.image

# Phase 2 — build & push the verified image (or have your CI push to the repo)
aws codebuild start-build --project-name <name_prefix>-gateway-builder

# Phase 3 — everything else
terraform apply
```

Verify, in order (each failure isolates a layer):

```bash
curl https://<fqdn>/healthz                                  # 200: boot + config OK
curl https://<fqdn>/.well-known/oauth-authorization-server   # discovery: OIDC OK
curl -X POST https://<fqdn>/oauth/device_authorization       # device grant: Postgres writable
```

Then set spend caps (a **runtime** API, deliberately not Terraform-managed):

```bash
GATEWAY_URL=https://<fqdn> ADMIN_KEY=<from Secrets Manager: <name_prefix>/admin-key> ./spend_caps.sh
```

## Key configuration

Demo-friendly values ship in `terraform.tfvars`; prod-safe values are the variable defaults where it
matters. The gateway's **policies, model catalog, and telemetry** live in
`templates/gateway.yaml.tftpl` — edit there, `terraform apply`, then
`aws ecs update-service --force-new-deployment`.

| Variable | Demo | Production |
|---|---|---|
| `create_vpc` | `true` (self-contained, destroy cleans up) | `false` + your VPC/subnets |
| `assign_public_ip` | `true` (public subnets, no NAT) | `false` + private subnets behind NAT |
| `create_vpc_endpoints` | either | `true` for private AWS traffic (~$7.3/mo per endpoint per AZ) |
| `endpoint_client_sg_ids` | — | any **other** in-VPC workload calling the endpointed services must be listed here — endpoint private DNS intercepts those hostnames VPC-wide |
| `ingress_cidrs` | `[]` (whole VPC CIDR) | developer VPN/corp CIDRs only |
| `desired_count` | `1` | `2`+ (default; stateless replicas, shared RDS) |
| `db_deletion_protection` / `db_backup_retention_days` / `db_skip_final_snapshot` | relaxed in tfvars | keep defaults (`true` / `7` / `false`) — see warning below |
| `fail_closed_on_error` | `false` (spend check fails open) | `true` to block rather than run unmetered |
| `image_tag` | pinned `claude_version` | pinned git SHA from your CI |

> **Spend limits make Postgres precious.** The `admin:` block is enabled in the shipped config, which
> makes RDS the durable system of record for spend counters, the caps themselves, an audit trail, and
> per-developer PII. Losing that database silently deletes **every cap** (everyone unlimited until
> re-set). Keep the durability knobs at their prod defaults anywhere spend limits are real.

## Connect developers

Deploy a managed-settings file to each developer machine (MDM, or directly):

| OS | Path |
|---|---|
| Linux / WSL | `/etc/claude-code/managed-settings.json` (note: `claude-code`, not `claude`) |
| macOS | `/Library/Application Support/ClaudeCode/managed-settings.json` |
| Windows | `C:\Program Files\ClaudeCode\managed-settings.json` or HKLM Group Policy |

```json
{
  "forceLoginMethod": "gateway",
  "forceLoginGatewayUrl": "https://<gateway-fqdn>"
}
```

These keys are honored **only** from the managed tier — a developer can't set them in their own
settings. With the file in place, `/login` opens directly on the **Cloud gateway** screen; the developer
presses Enter and completes browser SSO. Sessions renew silently; removing the user from the IdP ends
access within `session.ttl_hours`.

**TLS trust**: with a public DNS-validated cert, nothing to do. With a private CA (testing), install the
CA in each client's OS trust store, or set `NODE_EXTRA_CA_CERTS=<ca.pem>`.

**Headless/remote machines**: the device flow separates the polling CLI from the approving browser — run
`/login` on the remote box and open the printed verification URL in any browser that can reach the
gateway (e.g. your laptop over VPN, or an SSM port-forward to the ALB on local port 443 plus a hosts
entry for the FQDN — the OAuth callback URL is portless, so it must be port 443).

**CI pipelines cannot authenticate** — the gateway only supports browser SSO. Point CI at Bedrock
directly with IAM.

## Spend caps

Caps are set through the gateway's admin API (mirrors Anthropic's public Admin API), enforced
server-side on every request. Amounts are **strings of USD cents**; group/org caps are per-seat
defaults, not shared pools; resolution is user override → most-restrictive group → org → unlimited.

```bash
# Org default: $500/month per developer
curl -X POST https://<fqdn>/v1/organizations/spend_limits \
  -H "x-api-key: $ADMIN_KEY" -H "Content-Type: application/json" \
  -d '{"scope":{"type":"organization"},"amount":"50000","period":"monthly"}'

# One user (by OIDC sub), $10/day
curl -X POST https://<fqdn>/v1/organizations/spend_limits \
  -H "x-api-key: $ADMIN_KEY" -H "Content-Type: application/json" \
  -d '{"scope":{"type":"user","user_id":"<oidc-sub>"},"amount":"1000","period":"daily"}'

# Who's spending what (period-to-date, resolved caps)
curl -s "https://<fqdn>/v1/organizations/spend_limits/effective" -H "x-api-key: $ADMIN_KEY"
```

Over-cap requests return `429 billing_error` with the reset time and your configured
`blocked_message`; the CLI warns developers at 75% and 95% utilization. Caps count period-to-date spend
(including spend from before the cap was created) and reset on UTC calendar boundaries. Postgres outage
→ enforcement fails open unless `fail_closed_on_error = true`.

## Image supply chain

The CodeBuild builder (or your CI, replicating `modules/image/buildspec.yml`) never trusts a download:

1. Import Anthropic's release-signing GPG key and **fail unless its fingerprint matches the pinned value**.
2. Verify the release's `manifest.json` against its detached signature.
3. Verify the binary's SHA-256 against the signed manifest.
4. Only then build: `debian:12-slim` + `ca-certificates` + the verified binary. Config is **not** baked in.

Upgrading the gateway = bump `claude_version`, rebuild, `terraform apply` with the new tag, roll the
service. The gateway self-migrates its database schema at boot (migrations are append-only; rollback to
an older binary is safe).

## Operations

- **Health**: ALB targets `/healthz` (liveness) — deliberately not `/readyz`, which fails during a
  Postgres blip and would drain every replica even though signed-in developers' inference still works.
  During a Postgres outage: existing sessions and inference keep working, new sign-ins fail, spend
  enforcement fails open (by default).
- **Logs**: the gateway writes an audit event stream (single-line JSON: `session.mint`, `auth.denied`,
  `inference`, `spend.blocked`, …) and operational logs to stderr → CloudWatch (`/ecs/<name_prefix>`).
  `CLAUDE_GATEWAY_LOG_LEVEL=debug` additionally logs id_token claim *names* for OIDC diagnosis.
- **Deploys**: rolling, zero-downtime at `desired_count ≥ 2`; a bad config/image trips the deployment
  circuit breaker and rolls back instead of crash-looping. Boot gets a 120s health-check grace period.
- **Secret rotation**: JWT secret supports arrays (prepend new, roll, drop old after `ttl_hours`).
  Replacing it outright force-logs-out every session — also the only way to revoke sessions early.

## Security notes

- **⚠ Terraform state contains live credentials** — the JWT signing secret (mints valid sessions), the
  admin key, the OIDC client secret, and the DB password, in plaintext (`sensitive` only masks CLI
  output). Use an encrypted, access-controlled remote backend (S3 + KMS + locking, `versions.tf`) and
  treat state-read access as credential access.
- The gateway must only be reachable on your private network — that's enforced client-side at `/login`
  and is why the ALB is internal. A trusted gateway can push settings that execute on developer
  machines; treat gateway config access like MDM admin access.
- Model access and spend caps are enforced **server-side** (a patched client can't bypass them). Tool
  permissions/hooks delivered via managed settings are applied **client-side** — defense in depth, not a
  hard boundary.
- The gateway sends nothing to Anthropic: inference goes to Bedrock in your account; telemetry, audit,
  and identity go only where you configure.

## Before production

Beyond the table above: private task subnets behind NAT, `ingress_cidrs` restricted to VPN ranges, RDS
durability knobs at defaults (+ `db_multi_az`), a public ACM cert, remote state, your CI owning the
image build (git-SHA tags), and your org's existing private hosted zone (`create_private_zone = false`
+ `zone_id`).

Additional hardening a production security review will expect (none are POC blockers; all are small,
additive changes):

- **ALB**: `drop_invalid_header_fields = true` (header-smuggling defense on an auth-bearing LB) and
  **access logs** to S3 — noting that spend-admin queries (`/effective?q=…&user_ids[]=…`) carry PII in
  the query string, so pair access logs with a scrubbing/retention policy. Optionally deletion protection.
- **VPC**: flow logs, and pin the VPC's unused **default security group** to no rules.
- **Logs**: raise the CloudWatch log-group retention (demo: 14 days) — that group carries the gateway's
  security audit event stream, so align it with your audit policy (the Postgres audit table keeps 365 days).
- **KMS CMKs**: everything is encrypted with AWS-managed keys; substitute customer-managed keys on
  Secrets Manager, CloudWatch Logs, ECR, CodeBuild, and RDS if your compliance baseline requires CMKs.
- **CI IAM**: scope the build role's `logs:*`/ECR statements to the specific log group and repository
  (`ecr:GetAuthorizationToken` legitimately requires `*`).
- **RDS observability**: Postgres log exports, enhanced monitoring, and Performance Insights if you'll
  operate spend limits at scale.

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| `/login` shows the standard provider picker, no Cloud gateway screen | Managed-settings file missing or at the wrong path (Linux: `/etc/claude-code/…`, not `/etc/claude/…`) |
| `/login`: gateway host "resolves to public address" | Internal ALBs must be **IPv4-only** (dual-stack returns public AAAA records); ensure the FQDN resolves to private IPs only |
| CLI: "unable to verify the first certificate" | Client doesn't trust the cert chain. Private CA → install CA in OS trust store or `NODE_EXTRA_CA_CERTS`. Bare self-signed leaves never verify — use a CA-signed chain (`import-cert.sh`) or a public cert |
| Bedrock invoke 403 naming `aws-marketplace:*` | Account-level model access not enabled — a Bedrock console action, **not** an IAM policy to add to the task role |
| Boot fails: `no pg_hba.conf entry … no encryption` | RDS `force_ssl` — the store URL needs `?sslmode=require` (already rendered by this stack) |
| First greenfield deploy: `ResourceInitializationError … staging label AWSCURRENT` | Task launched before a secret *value* existed. This stack orders on secret versions; if you fork the wiring, keep that dependency |
| In-VPC tooling hangs calling Secrets Manager/ECR/Logs | With `create_vpc_endpoints=true`, endpoint private DNS intercepts those hostnames VPC-wide and the endpoint SG only admits the gateway tasks — add the caller's SG to `endpoint_client_sg_ids` |
| Client keeps contacting a previous gateway | Cached server-managed settings: `/logout`, then remove `~/.claude/remote-settings.json` and `~/.claude/.credentials.json` |
| Changed `public_url` / policies but clients see no change | Config is delivered via a secret: `terraform apply` then `aws ecs update-service --force-new-deployment`; add the new `https://<fqdn>/oauth/callback` to the IdP client if the URL changed |

## Official references

- Gateway overview: https://code.claude.com/docs/en/claude-apps-gateway
- Config reference (`gateway.yaml`): https://code.claude.com/docs/en/claude-apps-gateway-config
- Deployment & operations: https://code.claude.com/docs/en/claude-apps-gateway-deploy
- Spend limits: https://code.claude.com/docs/en/claude-apps-gateway-spend-limits
- AWS worked example (CDK): https://github.com/aws-samples/anthropic-on-aws/tree/main/claude-apps-gateway
