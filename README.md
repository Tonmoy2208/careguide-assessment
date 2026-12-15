# DevOps Task: build, ship, deploy and monitor a small web service

A FastAPI service taken from source to a containerised, scanned, deployed and observable state:
Docker → GitHub Actions (lint, test, scan, multi-arch push, SSM deploy with rollback) → Terraform/EC2 →
Kubernetes (kind) → Prometheus/Loki/Grafana stack → Bash health automation.

> Replace `OWNER/REPO` with your GitHub path in: `Dockerfile` (OCI source label), `terraform/envs/*.tfvars`, and the examples below.

## Contents

1. [Repository layout](#repository-layout)
2. [Architecture](#architecture)
3. [Prerequisites](#prerequisites)
4. [Run locally (app + observability)](#run-locally)
5. [Tests, lint, image size](#tests-lint-image-size)
6. [CI/CD pipeline](#cicd-pipeline)
7. [Terraform / AWS](#terraform--aws)
8. [Kubernetes](#kubernetes)
9. [Observability](#observability)
10. [system_health.sh](#system_healthsh)
11. [Design decisions](#design-decisions)
12. [Deployment & rollback strategy](#deployment--rollback-strategy)
13. [Security considerations](#security-considerations)
14. [Monthly cost estimate](#monthly-aws-cost-estimate)
15. [What I didn't cover](#what-i-didnt-cover)
16. [What I would improve with more time](#what-i-would-improve-with-more-time)
17. [AI usage note](#ai-usage-note)

## Repository layout

```
app/                      FastAPI service (config, JSON logging, Prometheus metrics)
tests/                    pytest unit tests + system_health.sh tests and /proc fixtures
Dockerfile, .dockerignore multi-stage, distroless, digest-pinned
docker-compose.yml        app on :8080
docker-compose.monitoring.yml   Prometheus, Loki, Alloy, node-exporter, cAdvisor, Grafana
monitoring/               Prometheus config + alert rules (+ promtool tests), Loki, Alloy, Grafana provisioning + dashboards
k8s/                      Kustomize manifests (+ kind config)
terraform/                EC2/IAM/CloudWatch/OIDC role (env via tfvars); bootstrap/ = state bucket + OIDC provider
scripts/                  system_health.sh, deploy.sh (runs on EC2), k8s-demo.sh, systemd timer / cron
.github/workflows/        pr.yml, release.yml, deploy.yml
```

## Architecture

```mermaid
flowchart LR
  dev[Developer] -->|PR| gh[GitHub]
  subgraph CI["GitHub Actions - on PR"]
    direction TB
    l[ruff + pytest + coverage] --> h[hadolint + shellcheck + terraform validate + kubeconform] --> b[build image] --> t{{Trivy: fail on CRITICAL}}
  end
  gh --> CI
  gh -->|merge to main| rel
  subgraph rel["GitHub Actions - on push to main"]
    direction TB
    bp[buildx amd64+arm64, GHA cache] --> sign[cosign sign + SBOM] --> reg[(GHCR<br/>:semver :sha-xxxxxxx)]
  end
  reg --> stg
  subgraph aws["AWS (Terraform)"]
    direction TB
    stg["deploy staging<br/>SSM Run Command (OIDC role)"] --> ec2s["EC2 staging<br/>docker + deploy-app.sh<br/>smoke /health, auto-rollback"]
    stg -->|approval gate| prd["deploy production"] --> ec2p["EC2 production"]
    ec2s -.stdout.-> cw[(CloudWatch Logs<br/>retention)]
    ec2p -.stdout.-> cw
  end
  reg -.kind load / pull.-> k8s["kind cluster<br/>Deployment x2, HPA, Ingress"]
```

Observability stack (docker compose, internal network; only Grafana is published):

```mermaid
flowchart LR
  app["app :8080<br/>/metrics + JSON logs"] -- scrape 15s --> prom[(Prometheus<br/>15d retention)]
  ne[node-exporter<br/>host metrics] -- scrape --> prom
  cad[cAdvisor<br/>container metrics] -- scrape --> prom
  docker[/Docker socket/] --> alloy[Grafana Alloy<br/>discovery.docker + JSON parse]
  alloy -- push --> loki[(Loki<br/>7d retention)]
  prom --> graf[Grafana :3000<br/>provisioned dashboards]
  loki --> graf
  prom -- rules --> alerts[[6 alert rules]]
  user((You)) -->|127.0.0.1:3000| graf
```

## Prerequisites

| Purpose | Tools |
|---|---|
| App + stack | Docker 24+ with Compose v2 |
| Tests | Python 3.11+ |
| Kubernetes | `kind`, `kubectl` |
| Terraform | Terraform ≥ 1.10, AWS account + credentials (for bootstrap/apply only) |
| Optional linting | `hadolint`, `shellcheck`, `promtool` |

## Run locally

```bash
# 1. app only  ->  http://localhost:8080
docker compose up -d --build
curl localhost:8080/            # {"message":"Hello from DevOps Task!","status":"running","version":"0.1.0"}
curl localhost:8080/health
curl localhost:8080/metrics | head

# 2. app + observability stack
cp .env.example .env            # set GRAFANA_ADMIN_PASSWORD (compose refuses to start without it)
docker compose -f docker-compose.yml -f docker-compose.monitoring.yml up -d --build

# 3. open Grafana: http://localhost:3000   (user from .env, default "admin")
#    Dashboards are provisioned into the "DevOps Task" folder: Application, Host, Containers.

# 4. generate traffic and a deliberate error spike (ENABLE_FAULT_ENDPOINT=true in compose)
for i in $(seq 1 200); do curl -s localhost:8080/ >/dev/null; curl -s localhost:8080/fault >/dev/null; done

# stop (add -v to also delete stored metrics/logs)
docker compose -f docker-compose.yml -f docker-compose.monitoring.yml down
```

Service configuration (all environment variables): `PORT` (8080 in the image), `LOG_LEVEL`, `APP_ENV`, `APP_VERSION`, `ENABLE_FAULT_ENDPOINT`.
The app handles `SIGTERM`: uvicorn stops accepting connections, drains in-flight requests (≤20 s), then exits (code 143 = terminated by SIGTERM).

> **Docker Desktop notes (verified on macOS):** cAdvisor and node-exporter observe the Docker VM's Linux kernel, not macOS itself, so host numbers are the VM's.
> cAdvisor needs the Docker socket bind-mounted to attach container names (otherwise only the root cgroup `id="/"` appears and the Containers dashboard is empty), and `cgroup: host` so it can see other containers' cgroups on cgroup v2.
> It logs `open /dev/kmsg: operation not permitted`: that only disables OOM-kill *events*, metrics are unaffected. If container metrics are still missing on a Linux host with SELinux, set `privileged: true` on cAdvisor.

## Tests, lint, image size

```bash
python3 -m venv .venv && source .venv/bin/activate
pip install -r requirements-dev.txt
ruff check . && ruff format --check .
pytest                          # unit tests + coverage gate (85%); currently ~97%
bash tests/test_system_health.sh                  # 14 black-box tests of the health script
promtool test rules monitoring/prometheus/alerts_test.yml   # alert rule unit tests
```

**Final image size: 64.1 MB** (`docker images devops-task`, linux/amd64). Most of it is the distroless Python runtime; the app and its dependencies are a few MB.
The PR pipeline also prints the size in the job summary.

## CI/CD pipeline

| Workflow | Trigger | What it does |
|---|---|---|
| `pr.yml` | pull request → main | ruff lint/format, pytest + coverage (fails < 85 %, summary + artifact), hadolint, shellcheck, script tests, `terraform fmt/validate`, kubeconform, image build and **Trivy: fails on CRITICAL** (HIGH reported, non-blocking) |
| `release.yml` | push to main | buildx **amd64 + arm64** with GHA layer cache → GHCR, SBOM + provenance, keyless **cosign** signature, then deploy staging → (approval) production |
| `deploy.yml` | called by release / manual | assumes AWS role via **OIDC**, runs the deploy script on instances via **SSM**, fails the job if the smoke test failed (the host has already rolled back) |

**Tags:** `X.Y.Z` (semver, `X.Y` from the `VERSION` file, `Z` = commit count on `main`: unique and monotonic), `sha-<7 chars>`, and `latest` (convenience only; deployments never use it).

**Secrets and variables** (no long-lived credentials anywhere):

| Name | Type | Where | Purpose |
|---|---|---|---|
| `GITHUB_TOKEN` | automatic | n/a | push to GHCR, cosign OIDC |
| `AWS_ROLE_ARN` | variable | GitHub Environments `staging` and `production` | role from `terraform output deploy_role_arn` (trust limited to this repo + that environment) |
| `AWS_REGION` | variable | both environments | e.g. `us-east-1` |
| required reviewers | protection rule | `production` environment | manual approval gate |
| `HEALTH_WEBHOOK_URL` | env var on the *server* | `/etc/system-health.env` | optional Slack/Discord alerts from `system_health.sh` |

Setup: Settings → Environments → create `staging` and `production`, add the two variables, add required reviewers to `production`.
After the first push, make the GHCR package **public** (Package settings → visibility) so EC2 can pull without credentials (see design decisions).

> The workflows are written and lint-checked but have not run on GitHub yet; see [What I didn't cover](#what-i-didnt-cover).

## Terraform / AWS

```bash
# one-time per account: state bucket (versioned, encrypted, private) + GitHub OIDC provider
cd terraform/bootstrap
terraform init && terraform apply -var state_bucket_name=<globally-unique-name>

# per environment (same code, different tfvars + isolated state key)
cd ..
# edit backend/staging.hcl (bucket name) and envs/staging.tfvars (github_repository, container_image)
terraform init -backend-config=backend/staging.hcl
terraform plan  -var-file=envs/staging.tfvars
terraform apply -var-file=envs/staging.tfvars
terraform output            # app_url, deploy_role_arn, log_group
# switch environment:
terraform init -reconfigure -backend-config=backend/production.hcl
terraform plan -var-file=envs/production.tfvars

terraform destroy -var-file=envs/staging.tfvars     # clean up after testing
```

What gets created per environment: security group (only TCP 80 in, **no SSH**), EC2 (AL2023, IMDSv2 required, encrypted gp3),
instance profile (SSM core + write to *its own* log group only), CloudWatch log group with retention, and a GitHub OIDC deploy role.
State: S3 with native locking (`use_lockfile`, Terraform ≥ 1.10: no DynamoDB table needed).
Access to the host is through SSM Session Manager: `aws ssm start-session --target <instance_id>`.

> Validated with `terraform fmt` and `terraform validate` only. I did not run `plan`/`apply` against an AWS account; see [What I didn't cover](#what-i-didnt-cover).

## Kubernetes

```bash
kind create cluster --name devops-task --config k8s/kind-config.yaml
docker build -t devops-task:0.1.0 --build-arg VERSION=0.1.0 . && kind load docker-image devops-task:0.1.0 --name devops-task
kubectl apply -k k8s/
kubectl -n devops-task create secret generic devops-task-secret --from-literal=EXAMPLE_API_KEY="$(openssl rand -hex 16)"
kubectl -n devops-task rollout status deploy/devops-task

# access without an ingress controller (documented alternative):
kubectl -n devops-task port-forward svc/devops-task 8081:80   # http://localhost:8081
# with ingress-nginx installed: http://app.localtest.me:8081  (localtest.me resolves to 127.0.0.1)
```

What the manifests do: 2 replicas, `RollingUpdate` with `maxUnavailable: 0, maxSurge: 1`; startup/readiness/liveness probes on `/health`
(readiness gates traffic, liveness is slower and only restarts a stuck process); requests/limits; non-root (uid 65532), read-only root
filesystem, all capabilities dropped, seccomp `RuntimeDefault`, enforced by the namespace's *restricted* Pod Security level;
`preStop` sleep so endpoint removal propagates before SIGTERM; PodDisruptionBudget; HPA (CPU 70 %, 2–5 pods, needs metrics-server).

**Secrets approach:** `ConfigMap` holds non-sensitive config. The `Secret` is **never committed**: `k8s/secret.example.yaml` is a template and is
deliberately excluded from `kustomization.yaml`; the real one is created with `kubectl create secret` (see above). The Deployment references it with
`secretKeyRef` (`optional: true`, as this demo app does not need a real secret).

### Zero-downtime rolling update and rollback

`scripts/k8s-demo.sh` runs the whole scenario and saves the output to `docs/k8s-demo.log`. It deploys v0.1.0, starts an in-cluster load
generator (≈10 req/s), rolls out v0.2.0, then runs `kubectl rollout undo`, and finally prints `RESULT ok=… bad=…` (`bad=0` proves no failed request).

```bash
./scripts/k8s-demo.sh
```

Core commands it executes:

```bash
kubectl -n devops-task set image deploy/devops-task app=devops-task:0.2.0
kubectl -n devops-task rollout status deploy/devops-task
kubectl -n devops-task rollout history deploy/devops-task
kubectl -n devops-task rollout undo deploy/devops-task
kubectl -n devops-task rollout status deploy/devops-task
```

Output from a run on kind (full log: [`docs/k8s-demo.log`](docs/k8s-demo.log)):

```
$ kubectl -n devops-task get deploy,pods,svc,hpa,pdb
NAME                          READY   UP-TO-DATE   AVAILABLE   AGE
deployment.apps/devops-task   2/2     2            2           9s

NAME                               READY   STATUS    RESTARTS   AGE
pod/devops-task-7dc97959dc-8dx9g   1/1     Running   0          9s
pod/devops-task-7dc97959dc-rm7j9   1/1     Running   0          9s

NAME                  TYPE        CLUSTER-IP      EXTERNAL-IP   PORT(S)   AGE
service/devops-task   ClusterIP   10.96.248.102   <none>        80/TCP    9s

NAME                                              REFERENCE                TARGETS              MINPODS   MAXPODS   REPLICAS   AGE
horizontalpodautoscaler.autoscaling/devops-task   Deployment/devops-task   cpu: <unknown>/70%   2         5         2          9s

NAME                                     MIN AVAILABLE   MAX UNAVAILABLE   ALLOWED DISRUPTIONS   AGE
poddisruptionbudget.policy/devops-task   1               N/A               1                     9s

$ kubectl -n devops-task set image deploy/devops-task app=devops-task:0.2.0
deployment.apps/devops-task image updated

$ kubectl -n devops-task rollout status deploy/devops-task --timeout=120s
Waiting for deployment "devops-task" rollout to finish: 1 out of 2 new replicas have been updated...
Waiting for deployment "devops-task" rollout to finish: 1 old replicas are pending termination...
deployment "devops-task" successfully rolled out

$ kubectl -n devops-task rollout history deploy/devops-task
REVISION  CHANGE-CAUSE
1         <none>
2         <none>

$ kubectl -n devops-task rollout undo deploy/devops-task
deployment.apps/devops-task rolled back

$ kubectl -n devops-task rollout status deploy/devops-task --timeout=120s
Waiting for deployment "devops-task" rollout to finish: 1 out of 2 new replicas have been updated...
Waiting for deployment "devops-task" rollout to finish: 1 old replicas are pending termination...
deployment "devops-task" successfully rolled out

$ kubectl -n devops-task get deploy devops-task -o jsonpath='{.spec.template.spec.containers[0].image}'
devops-task:0.1.0

$ kubectl logs loadgen
RESULT ok=600 bad=0
```

`ok=600 bad=0`: the load generator sent 600 requests through the Service during the update and the rollback, and none failed.
That is `maxUnavailable: 0`, readiness probes and the `preStop` sleep working together. (HPA shows `cpu: <unknown>` only because metrics-server had just started.)

`rollout undo` also prints a warning that the Deployment was created with `kubectl apply`, so the `last-applied-configuration` annotation still describes 0.2.0 and the next `kubectl apply` could flip it back.
It is fine as an emergency rollback, but in a real setup I'd roll back by reverting the image tag in git and re-applying (or letting Argo CD/Flux sync), so the cluster and the repo don't drift.

### How this changes on EKS (production)

- **Ingress:** AWS Load Balancer Controller → ALB per Ingress (TLS from ACM, WAF attachable), replacing ingress-nginx/kind port mapping.
- **Secrets:** External Secrets Operator (or Secrets Store CSI driver) syncing from AWS Secrets Manager / SSM Parameter Store; envelope-encrypt etcd with a KMS key.
- **Identity:** IAM Roles for Service Accounts (IRSA) or EKS Pod Identity: a per-ServiceAccount IAM role; `automountServiceAccountToken` only where needed.
- **Scaling:** HPA for pods + Karpenter (or Cluster Autoscaler) for nodes; spread replicas over AZs with `topologySpreadConstraints`.
- **Images/Delivery:** pull from ECR through node/IRSA roles, signature verification admission policy (cosign + Kyverno), GitOps (Argo CD / Flux) applying a Helm chart or Kustomize overlay per environment.
- **Observability:** `kube-prometheus-stack`, Loki via Alloy DaemonSet, Alertmanager routed to Slack/PagerDuty; NetworkPolicies (default deny) and Pod Security enforcement cluster-wide.

## Observability

Components (all versions pinned): Prometheus v3.17.0, Loki 3.7.11, Grafana Alloy v1.23.0, node-exporter v1.13.1, cAdvisor v0.61.1, Grafana 13.4.0.

**Metrics:** the app exposes `http_requests_total{method,path,status}`, `http_request_errors_total{method,path}` (5xx) and `http_request_duration_seconds` (histogram).
The `path` label is the *route template* (`unmatched` for unknown URLs), so a scanner hitting random URLs cannot blow up cardinality. `/metrics` itself is excluded.
Retention: Prometheus **15 d / 5 GB** (whichever first), Loki **7 d** (compactor retention enabled, otherwise the setting is silently ignored).

**Logs & label choices:** Alloy discovers containers through the Docker API and attaches only `container` and `service` (Compose service) as labels.
For the app's JSON logs it parses `level, path, method, status`:

| Field | Stored as | Why |
|---|---|---|
| `level` | **label** | ~4 values, the filter used first in every incident |
| `path`, `method`, `status` | **structured metadata** | still filterable (`| status="500"`) but not indexed, so no new stream per value |
| `duration_ms`, `msg` | stays in the log line | high cardinality / free text; use `| json` |

Rule of thumb: a label multiplies streams; keep labels to bounded, low-cardinality dimensions.

**Provisioning as code:** data sources (`monitoring/grafana/provisioning/datasources`) and dashboards (`provisioning/dashboards` → `monitoring/grafana/dashboards/*.json`, generated by `generate_dashboards.py`). UI editing is disabled so the repo is the source of truth.

**Dashboards**
 
| Dashboard | Contents |
|---|---|
| Application | instances up, request rate, error ratio, p95, request rate by status, 5xx by route, **p50/p95/p99**, log volume by level, **Loki error logs and all-logs panels on the same time axis** |
| Host | CPU (by mode), memory, disk % per mount (80 % line), disk I/O, network, load, uptime |
| Containers | per-container CPU and memory, **memory working set vs configured limit** (bar gauge + %), network, logs (variable-filtered) |

![Application dashboard](docs/screenshots/application.png)

![Host dashboard](docs/screenshots/host.png)

![Containers dashboard](docs/screenshots/containers.png)

### Alerting (Prometheus rules in `monitoring/prometheus/alerts.yml`, unit-tested with promtool)

| Alert | Expression (short) | Threshold | `for` | Reasoning |
|---|---|---|---|---|
| AppInstanceDown | `up{job="app"} == 0` | any | 1 m | binary and critical; 1 m = 4 missed 15 s scrapes, which ignores a single dropped scrape but pages fast |
| AppHighErrorRate | 5xx / all requests | > 5 % **and** > 0.1 req/s | 3 m | percentage, not count, so it scales with traffic; traffic floor stops "1 error out of 2 requests" noise; 3 m rides out a restart blip |
| AppHighLatencyP95 | p95 of histogram | > 500 ms | 5 m | the user-visible symptom for a lightweight API; 5 m avoids reacting to one slow batch |
| HostDiskUsageHigh | used % per real filesystem | > 80 % | 10 m | leaves hours-to-days of runway; disk fills slowly, so no need to be twitchy; tmpfs/overlay excluded |
| HostHighCpu | 100 − idle % | > 90 % | 10 m | short CPU spikes are normal; only sustained saturation matters |
| ContainerMemoryNearLimit | working set / limit | > 90 % | 5 m | working set is what the OOM-killer uses; 10 % headroom + 5 m catches a leak before the kill; only containers *with* a limit |

Alert delivery (Alertmanager → Slack/Discord) is not wired in: see "What I would improve".

### Walkthrough: "An error spike appears on the Application dashboard. How do you find the cause?"

1. **Scope it** on *Application*: *Error rate (5xx)* is broken down **by route**, so you see immediately whether it is `/` or one endpoint (e.g. `/fault`). *Request rate by status* shows when it began (compare with a deploy time) and whether traffic also changed. Drag-select the spike to zoom: every panel, including the log panels, follows the same time range.
2. **Check the symptom class:** is p95/p99 rising too (slow dependency/saturation), or are errors fast (a code/config bug)? Is *Instances up* below the expected count (crash/restart loop)?
3. **Read the evidence without leaving the page:** the **Error logs** panel (`{service="app", level="error"}`) shows the failing requests in that window. Open a line to see `path`, `status`, `method`, and the exception for unhandled errors. Switch to *All app logs* (`| json`) to see what preceded them. *Log volume by level* confirms the spike shape in logs matches the metric.
4. **Rule out the platform** on *Containers*: is the app near its memory limit (OOM-kill → restarts) or CPU-throttled? On *Host*: disk full, CPU/IO saturation, memory pressure?
5. **Correlate with change:** compare the spike start with the last deploy (image tag is in the container labels/`version` in `GET /`). If it lines up, roll back (below), then debug from the captured logs.
6. **Confirm the fix:** error ratio drops under the 5 % line on the stat panel and `AppHighErrorRate` resolves.

### Hygiene and security of the stack

- Only Grafana publishes a port, bound to **127.0.0.1:3000**; Prometheus, Loki, Alloy, node-exporter and cAdvisor sit on the `backend` network (`internal: true`, no egress). The app is on both networks so it is reachable from the host and from Prometheus.
- Grafana admin user/password come from `.env`/environment (`${GRAFANA_ADMIN_PASSWORD:?…}` aborts startup if unset); `.env` is git-ignored.
- Every image is pinned to an exact version. All monitoring containers have CPU/memory limits and `restart: unless-stopped`.
- **Host access granted, and why:**

| Container | Mounts / privileges | Reason |
|---|---|---|
| node-exporter | `/` → `/host` **read-only**, `--path.rootfs=/host` | read disk/filesystem stats of the host instead of the container |
| cAdvisor | `/`, `/var/run`, `/sys`, `/var/lib/docker`, `/dev/disk` **read-only**; device `/dev/kmsg`; *not* `privileged` | cgroup + Docker data to attribute CPU/memory/network per container; kmsg for OOM events |
| Alloy | `/var/run/docker.sock` (mounted `:ro`) | Docker service discovery and log reading. **Note:** `:ro` on a socket does not restrict API calls; this is effectively root-equivalent. In production use a `docker-socket-proxy` (read-only API subset) or run the agent as a systemd service |

- Known trade-off: node-exporter runs in a bridge network namespace (needed to keep it off the host network), so *Network throughput* on the Host dashboard reflects its own namespace. For true host NIC stats run it with `network_mode: host` bound to localhost, or rely on CloudWatch/cAdvisor.

## system_health.sh

```bash
scripts/system_health.sh --help
scripts/system_health.sh                       # text report, appends to ./health_log.txt
scripts/system_health.sh --json --disk 75 --cpu 85 --mem 80
echo $?                                        # 0 healthy, 1 warning, 2 critical, 3 usage/internal error
```

Collects CPU (two `/proc/stat` samples), memory (`MemAvailable`), every real mounted filesystem, load average (also per core) and the top 5 processes by memory.
Prints `[WARNING]`/`[CRITICAL]` messages (to stderr in `--json` mode so stdout stays pure JSON). Critical = threshold + `--crit-margin` (default 10 points, capped at 100).
Log rotation: when the log reaches `--max-size` (1 MiB) it rotates to `health_log.txt.1 … .N` (`--keep`, default 5). A `flock` prevents overlapping runs.
Optional: `HEALTH_WEBHOOK_URL` (Slack or Discord) is notified on warning/critical (the URL is read from the environment only).
Quality: `set -euo pipefail`, shellcheck-clean, Bash 3.2-compatible, 14 tests against fake `/proc` fixtures (`PROC_DIR` override).

Schedule every 5 minutes (systemd, recommended; or cron):

```bash
sudo install -m 0755 scripts/system_health.sh /usr/local/bin/
sudo install -m 0644 scripts/systemd/system-health.{service,timer} /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable --now system-health.timer
systemctl list-timers system-health.timer        # next/last run
# cron alternative: sudo install -m 0644 scripts/systemd/system-health.cron /etc/cron.d/system-health
```

The unit treats exit codes 1 and 2 as *successful runs* (`SuccessExitStatus=1 2`), since they are results, not failures of the unit.

## Design decisions

- **Distroless vs Alpine.** Distroless `python3-debian12:nonroot`: no shell/package manager (smaller attack surface, nothing for an attacker to `sh` into), glibc (no musl surprises with wheels), already non-root, multi-arch. Cost: no shell for debugging (use `kubectl debug` / ephemeral containers) and the health check has to be a Python one-liner. Alpine would be smaller but musl compatibility and busybox tooling add risk. Base images are pinned by **tag + digest**; the build stage uses the same Python minor version as the runtime so wheels match.
- **EC2 vs ECS vs EKS.** The task needs one small service deployed safely: EC2 + SSM is the least moving parts and cheapest (Free Tier), and the deploy/rollback logic is explicit and visible. ECS/Fargate would be my production pick for a small team (no hosts to patch, native rolling deploys + circuit breaker, ALB integration). EKS is justified only when there are many services or a Kubernetes platform is already a requirement, as the control plane alone costs ~$73/month. Kubernetes is demonstrated locally as asked.
- **Deploy via SSM, not SSH.** No inbound port 22, no key distribution, IAM-authorised and audited in CloudTrail. The pipeline role may only `SendCommand` to instances tagged with its own environment.
- **Registry: GHCR** (free, built-in token, no extra secret). The cost is the package must be public for credential-less pulls. For private images use ECR with the instance profile (`ecr:GetAuthorizationToken` + `BatchGetImage`) which is the better production choice.
- **Tagging.** Immutable `semver` + `sha-…` tags; deployments pin the semver tag, so any version can be redeployed exactly. `latest` exists only as a convenience pointer. Semver patch = commit count gives unique, ordered, reproducible versions without a manual release step; bump `VERSION` for minor/major.
- **Secrets.** None are needed by the pipeline: OIDC for AWS, `GITHUB_TOKEN` for GHCR. Runtime secrets come from the environment (Grafana, k8s Secret created out-of-band). Nothing sensitive in git, state, or workflow files; Terraform has no secret variables.
- **Terraform state & environments.** One codebase, `-var-file` + `-backend-config` per environment, separate state keys. S3 native locking avoids a DynamoDB table. The bootstrap stack uses local state on purpose (it creates the state bucket).
- **Log labels:** see [Observability](#observability): only `container`, `service`, `level` are labels.
- **Alerts on symptoms** (errors, latency, down) plus a few saturation signals (disk, CPU, memory-vs-limit), each with a `for` that matches how quickly the condition becomes harmful.
- **App metrics registry per app instance** (no global state): makes the app unit-testable without duplicate-metric errors.

## Deployment & rollback strategy

**Release path:** PR (lint, tests, coverage, Dockerfile/shell/IaC lint, build, Trivy gate) → review → merge → multi-arch image built once, signed, pushed with immutable tags → **staging** deploy via SSM → smoke test → **production** deploy only after manual approval on the GitHub Environment. The *same image digest/tag* moves through environments (build once, promote).

**On the host** (`scripts/deploy.sh`): remember the current image → pull the new one → start it → smoke test `/health` (15 × 2 s) → on success record it as current; on failure print the container logs, **restart the previous image automatically**, verify it, and exit non-zero so the pipeline goes red. Overlap protection: workflow `concurrency` group.

**Manual rollback:** Actions → *Deploy* → Run workflow → environment + an older image tag (e.g. `ghcr.io/OWNER/REPO:0.1.41`); or on the box `sudo /usr/local/bin/deploy-app.sh $(cat /var/lib/app/previous_image)`. **Kubernetes:** `kubectl rollout undo deploy/devops-task`.

Limits of this approach (and what I'd add): a single instance means a few seconds of downtime per deploy: acceptable here, but production would use an ALB with two instances or ECS rolling/blue-green so traffic shifts only after health passes.

## Security considerations

- **Secrets management:** no static credentials anywhere (OIDC → short-lived role credentials; instance profile; `GITHUB_TOKEN`). `.env`, tfvars with secrets, state files are git-ignored. Kubernetes Secret created out-of-band; EKS plan uses External Secrets + KMS.
- **Image scanning & supply chain:** Trivy on every PR (fails on CRITICAL, `ignore-unfixed` so we don't block on things with no fix; HIGH is reported). Distroless, non-root, read-only filesystem, no capabilities. Digest-pinned base images, pinned dependencies, SBOM + provenance attached, **cosign keyless signature** on the pushed digest. Hadolint in CI. Actions are pinned to major versions here; pinning to commit SHAs (via Dependabot) is the stricter option.
- **IAM / least privilege:** the instance role can only register with SSM and write to *its own* log group (no ECR/S3/wildcards needed). The CI role trusts only `repo:OWNER/REPO:environment:<env>` and may only `ssm:SendCommand` with the `AWS-RunShellScript` document on instances tagged for that environment. IMDSv2 enforced. EBS encrypted. State bucket private, versioned, encrypted.
- **Network exposure:** security group allows only TCP 80 (restrict `http_allowed_cidrs`, or put an ALB with TLS in front for production). No SSH; management via SSM. Locally, only Grafana (loopback) and the app are published; the monitoring backend is an internal Docker network.
- **Runtime hardening:** Pod Security `restricted`, seccomp, dropped capabilities, no service-account token, resource limits everywhere; docker-compose app is read-only with `cap_drop: ALL` and `no-new-privileges`.
- **Known gaps:** no TLS (add ALB + ACM), Docker socket mounted into Alloy (use a socket proxy), `0.0.0.0/0` on port 80 by default, no WAF/rate limiting.

## Monthly AWS cost estimate

Rough, us-east-1, on-demand, 730 h/month, early 2025-era list prices (check the calculator before relying on it):

| Item | Staging | Production |
|---|---|---|
| EC2 (t3.micro $7.6 / t3.small $15.2) | $7.6 (free for 12 months on a new account) | $15.2 |
| EBS 8 GB gp3 | $0.7 | $0.7 |
| Public IPv4 address | $3.7 | $3.7 |
| CloudWatch Logs (≈ 2 GB / 5 GB ingest at $0.50/GB + storage) | $1.0 | $2.6 |
| Data transfer out (first 100 GB/mo free aggregate) | ~$0 | ~$1–5 |
| S3 state, SSM, OIDC, GHCR, GitHub Actions free tier | ~$0 | ~$0 |
| **Total** | **≈ $13** | **≈ $23–27** |

Production hardening adds: ALB ≈ $17–22, a second instance for HA +$15, NAT-less design keeps NAT Gateway ($33+) out, a self-hosted monitoring host (t3.medium ≈ $30) or Grafana Cloud free tier, EKS control plane ≈ $73 if Kubernetes were used. A realistic HA production footprint is therefore ≈ $80–110 / month.

## What I didn't cover

I ran short on time, so I prioritised getting the core of each step right over the AWS parts and the bonus items. To be clear about what is and isn't verified:

**Done and tested locally**
- App, unit tests (97% coverage), Docker image (64.1 MB, non-root, healthcheck passes, graceful SIGTERM), docker compose.
- Full monitoring stack running on Docker Desktop: all Prometheus targets up, logs arriving in Loki with the `level` label, dashboards provisioned from the repo.
- `system_health.sh` with its tests, lint/validation for everything (shellcheck, hadolint, `terraform validate`, kubeconform, promtool rule tests).

**Written but not executed**
- **Terraform on AWS:** no `plan`/`apply` was run against a real account, so there is no apply evidence and nothing to destroy.
- **CI/CD on GitHub:** the workflows have not run yet, so there are no workflow logs. The release/deploy jobs also depend on the AWS resources above, so the EC2 deploy, smoke test and automatic rollback are untested end to end.
- **Alert firing:** rules are unit-tested with promtool, but I did not keep the stack running long enough to capture `AppHighErrorRate` firing live.

**Bonus items not attempted**
- Alertmanager routing to Slack/Discord
- Monitoring stack on Kubernetes (kube-prometheus-stack)
- OpenTelemetry tracing with Tempo
- Helm chart with staging/production values
- Ansible hardening playbook

Partly done: image signing with cosign and SBOM generation are in `release.yml` (untested, same reason as above), and `system_health.sh` can post to a Slack/Discord webhook.

## What I would improve with more time

- Alertmanager with routing to Slack/Discord (and a runbook link in each alert), plus a synthetic external probe (blackbox exporter) of the public URL.
- ALB + ACM TLS and two instances/ASG (or move to ECS Fargate) for true zero-downtime deploys; deploy health gate against the load balancer, not just localhost.
- Helm chart with `values-staging.yaml` / `values-production.yaml`, GitOps (Argo CD), kube-prometheus-stack on the cluster, admission policy that verifies the cosign signature.
- Tracing (OpenTelemetry → Tempo) linked from logs via trace IDs.
- Terraform: modules, `tflint`/`checkov` in CI, plan-on-PR comment, drift detection, ECR with lifecycle policy, ASG with launch template instead of a single instance.
- Ansible role for server hardening + deploying the health script; shipping the health script's JSON log into Loki.
- Pin GitHub Actions by SHA with Dependabot/Renovate; scheduled Trivy re-scan of the deployed image.
- Load test to set the HPA/limits from data instead of estimates.

## AI usage note

I used an AI assistant (Claude, through Claude Code) for a large part of this task. With the limited time I had, I used it to draft most of the files (app, Dockerfile, workflows, Terraform, Kubernetes manifests, monitoring config, the health script and this README) and to look up current image versions and digests.

I use AI tools as a normal part of how I work, the same way I'd use documentation or Stack Overflow: to move faster, not to skip understanding. For this task I:

- went through the design choices and the reasoning behind them, so I can explain and defend every part of the submission;
- ran and debugged it locally. Two real problems only showed up when running the stack on Docker Desktop and were fixed: node-exporter's `rslave` mount failed, and cAdvisor exported no per-container metrics until the Docker socket was mounted;
- ran the checks listed above (tests, linters, `terraform validate`, kubeconform, promtool).

What was not run is listed honestly in [What I didn't cover](#what-i-didnt-cover).
