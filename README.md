# DevOps Task: build, ship, deploy and monitor a small service

A small FastAPI service taken from source code to a containerised, tested, scanned and observable state,
with CI/CD, infrastructure as code, a Kubernetes deployment, a full monitoring and logging stack,
and a Linux health-check script.

Everything in this repository was run, and the evidence is linked next to each claim. Where something
could **not** be run (no real AWS account), this README says so plainly in
[Verification limits](#verification-limits).

## Contents

1. [What was verified, and how](#what-was-verified-and-how)
2. [Architecture](#architecture)
3. [Repository layout](#repository-layout)
4. [Quick start](#quick-start)
5. [Step 1: application and container](#step-1-application-and-container)
6. [Step 2: CI/CD](#step-2-cicd)
7. [Step 3: Terraform](#step-3-terraform)
8. [Step 4: Kubernetes](#step-4-kubernetes)
9. [Step 5: observability](#step-5-observability)
10. [Step 6: health script](#step-6-health-script)
11. [Design decisions](#design-decisions)
12. [Deployment and rollback strategy](#deployment-and-rollback-strategy)
13. [Security considerations](#security-considerations)
14. [Monthly AWS cost estimate](#monthly-aws-cost-estimate)
15. [Problems I hit and how I fixed them](#problems-i-hit-and-how-i-fixed-them)
16. [What I would improve with more time](#what-i-would-improve-with-more-time)
17. [Verification limits](#verification-limits)
18. [Use of AI tools](#use-of-ai-tools)

## What was verified, and how

| Area | How it was verified | Evidence |
|---|---|---|
| App, tests, Docker, Compose | Run locally. 4 tests pass, 92% coverage. Container runs as UID 10001 and is `healthy`. | this README |
| CI (pull requests) | Green on GitHub Actions: ruff, pytest with a coverage gate, hadolint, shellcheck, Trivy. | PR checks on every PR |
| Build and push | Multi-arch image pushed to GHCR on every merge to `main`. | [screenshot](#step-2-cicd) |
| Observability stack | Run locally with Docker Compose: 6 components, 3 dashboards, 4 alert rules. An error spike and an outage were produced on purpose. | [screenshots](#step-5-observability) |
| Kubernetes | Local kind cluster. Rolling update and rollback with **0 failed requests** in two runs. | `docs/k8s-rollout-demo.txt`, [screenshot](#step-4-kubernetes) |
| Terraform | `plan` and `apply` against a **local AWS Emulator**, not real AWS. | `docs/terraform-plan.txt`, `docs/terraform-emulator-apply.txt` |
| Deploy with smoke test and rollback | The logic (`scripts/deploy.sh`) was run for real with Docker, including a broken image that was rolled back. The SSM job that calls it is **not run** (no AWS account). | `docs/deploy-rollback-demo.txt` |
| Health script | Run on WSL: exit codes 0, 1 and 2, JSON output and log rotation. shellcheck is clean in CI. | [Step 6](#step-6-health-script) |

## Architecture

### CI/CD and deployment flow

```mermaid
flowchart LR
  Dev[Developer] -->|push / pull request| GH[GitHub repository]
  GH --> PR["PR checks<br/>ruff, pytest + coverage gate,<br/>hadolint, shellcheck, Trivy"]
  PR -->|merge to main| BUILD["Build amd64 + arm64<br/>layer cache"]
  BUILD --> GHCR[("GHCR registry<br/>tags: commit SHA, semver, latest")]
  GHCR --> DEPLOY["Deploy job (off by default)<br/>GitHub OIDC + SSM"]
  DEPLOY --> EC2["EC2 with Docker<br/>deploy.sh: smoke test /health<br/>rollback on failure"]
  EC2 -->|awslogs driver| CWL[CloudWatch Logs]
  GHCR -.->|image loaded into cluster| K8S["kind cluster<br/>rolling update, rollout undo"]
  TF["Terraform<br/>EC2, IAM, SG, log group"] -.-> EC2
```

### Observability flow

```mermaid
flowchart LR
  APP["app :8000"] -->|/metrics| PROM[Prometheus]
  NODE[Node Exporter] --> PROM
  CAD[cAdvisor] --> PROM
  APP -->|JSON logs on stdout| DOCKER[Docker engine]
  DOCKER -->|Docker service discovery| ALLOY[Grafana Alloy]
  ALLOY -->|labels: container, service, level| LOKI[Loki]
  PROM -->|alert rules| PROM
  PROM --> GRAF["Grafana :3000<br/>the only port published to the host"]
  LOKI --> GRAF
```

## Repository layout

```
app/                  FastAPI service (/, /health, /metrics)
tests/                Unit tests
Dockerfile            Multi-stage, non-root image
docker-compose.yml    App on port 8080
docker-compose.monitoring.yml   Prometheus, Grafana, Loki, Alloy, Node Exporter, cAdvisor
monitoring/           Config for every component. Datasources, dashboards and alert rules are files.
k8s/                  Kubernetes manifests (Kustomize)
terraform/            EC2, IAM, security group, CloudWatch; staging and production variables
scripts/              system_health.sh and deploy.sh
systemd/              Timer and service for the health script, plus a cron alternative
.github/workflows/    pr.yml (checks) and main.yml (build, push, deploy)
docs/                 Evidence files and screenshots
```

## Quick start

### Prerequisites

- Docker with the Compose plugin, Git, `curl`, Python 3.10+ (tests only)
- For Kubernetes: `kubectl` and `kind`
- For Terraform: Terraform 1.10+; without a real AWS account, the local AWS Emulator
- For shell linting: `shellcheck`

### Run the app and the observability stack

```bash
git clone https://github.com/kishan9182736/devops-task.git
cd devops-task

cp .env.example .env
# Put a generated Grafana password into .env (this file is git-ignored):
sed -i "s/^GRAFANA_ADMIN_PASSWORD=.*/GRAFANA_ADMIN_PASSWORD=$(openssl rand -base64 18 | tr -d '/+=')/" .env

docker compose -f docker-compose.yml -f docker-compose.monitoring.yml up -d
docker compose -f docker-compose.yml -f docker-compose.monitoring.yml ps
```

- App: <http://localhost:8080> (also `/health` and `/metrics`)
- Grafana: <http://localhost:3000>, user `admin`, password from `.env` (`grep PASSWORD .env`)
- Dashboards **Application**, **Host** and **Containers** are loaded from files: *Dashboards* in the left menu.
- Alert rules: *Alerting → Alert rules*.
- Only Grafana is published to the host (bound to `127.0.0.1`). The other components talk over the internal Docker network.

Stop everything with `docker compose -f docker-compose.yml -f docker-compose.monitoring.yml down`
(add `-v` to also delete stored data).

> **Docker 29 and cAdvisor.** Docker 29 raised its minimum API version to 1.44, but the pinned cAdvisor v0.49.1
> talks API 1.41, so it reported no per-container data. On Docker 29 I set `"min-api-version": "1.41"` in
> `/etc/docker/daemon.json` and restarted Docker. In production I would upgrade cAdvisor instead of lowering
> a daemon setting. This setting lives on the host, not in this repo.

### Run the tests

```bash
python3 -m venv .venv && source .venv/bin/activate
pip install -r requirements-dev.txt
ruff check .
pytest --cov=app
```

## Step 1: application and container

### The service

| Endpoint | Behaviour |
|---|---|
| `GET /` | `{"message": "Hello from DevOps Task!", "status": "running", "version": "<APP_VERSION>"}` |
| `GET /health` | Liveness and readiness check: `{"status": "ok"}` |
| `GET /metrics` | Prometheus format: `http_requests_total`, `http_errors_total` (5xx), `http_request_duration_seconds` histogram |

All configuration comes from environment variables:

| Variable | Default | Meaning |
|---|---|---|
| `PORT` | `8000` | Port inside the container |
| `LOG_LEVEL` | `INFO` | Log verbosity |
| `ENVIRONMENT` | `local` | Environment name, written into every log line |
| `APP_VERSION` | `1.0.0` | Returned by `GET /` (set at image build time) |
| `ENABLE_FAULTS` | `false` | When `true`, adds `GET /error` (HTTP 500). Used only to demonstrate alerts. |

- **Structured logs:** one JSON object per line on stdout, with `time`, `level`, `message`, `env`, `method`, `path`, `status`, `duration_ms`. Requests with status 5xx are logged at `ERROR`.
- **Graceful shutdown:** uvicorn handles SIGTERM, stops accepting new connections and finishes in-flight requests.
- **Low metric cardinality:** the `path` label is the route template, and unknown routes become `unmatched`, so random URLs cannot create unlimited series.
- **Tests:** 4 unit tests (endpoints, metrics, and a check that `/error` is hidden by default). Coverage is 92%; the uncovered lines are the opt-in `/error` handler and the `__main__` block.

### The image

| Property | Value |
|---|---|
| Base image | `python:3.12-slim-bookworm` (pinned to a version tag, not a digest) |
| **Final image size** | **139 MB** (`docker images devops-task:local`) |
| User | non-root, UID/GID 10001 (`docker exec devops-app id` shows `uid=10001(app)`) |
| Build | multi-stage: dependencies are installed in a builder stage and copied into the final stage |
| Health | `HEALTHCHECK` using Python's `urllib` (the slim image has no `curl`) |
| Metadata | OCI labels: title, description, version, revision (git SHA), source |
| Hygiene | `.dockerignore` excludes `.git`, `.venv`, tests, secrets, docs |

`docker-compose.yml` runs the app on **port 8080** with a health check, `restart: unless-stopped`,
and resource limits (0.5 CPU, 256 MB).

## Step 2: CI/CD

Workflows live in `.github/workflows/`.

**`pr.yml`, on every pull request** (3 parallel jobs; all green on every PR):

| Job | What it does |
|---|---|
| Lint and test | `ruff check`, `pytest --cov` with `--cov-fail-under=80`, uploads `coverage.xml` as an artifact |
| Dockerfile and shell lint | hadolint on the Dockerfile, shellcheck on `scripts/*.sh` |
| Build and Trivy scan | Builds the image (layer cache) and scans it with Trivy. **The job fails on CRITICAL** findings (`exit-code: 1`, `ignore-unfixed: true`). |

<!-- ADD after taking a screenshot of a PR with 3 green checks:
![PR checks all green](docs/screenshots/ci-checks-green.png)
-->

**`main.yml`, on push to `main`:**

| Job | What it does |
|---|---|
| `build-push` | Builds **linux/amd64 and linux/arm64** (QEMU + buildx) with the GitHub Actions layer cache. Pushes to **GHCR** with three tags: the **commit SHA**, the **semantic version** (`1.0.0`), and `latest` (convenience only). Authenticates with the built-in `GITHUB_TOKEN`: no stored credentials. |
| `deploy` | Deploys the SHA-tagged image to EC2 through **SSM**, using **GitHub OIDC** (no AWS keys). Runs `scripts/deploy.sh`, which smoke-tests `/health` and rolls back to the previous image on failure. **Skipped unless `DEPLOY_ENABLED` is `true`** (see below). |

![Build and push runs on GitHub Actions, both green](docs/screenshots/github-actions-build-push.png)

*Two successful "Build and push" runs on `main`. The deploy job is skipped because no AWS account was available.*

### Secrets and variables

No secret is hardcoded. The workflows need no secrets of their own.

| Name | Kind | Used for |
|---|---|---|
| `GITHUB_TOKEN` | automatic | Push images to GHCR |
| `DEPLOY_ENABLED` | repository variable | Set to `true` to turn the deploy job on |
| `AWS_REGION` | repository variable | Region of the EC2 instance |
| `EC2_INSTANCE_ID` | repository variable | Target instance (`terraform output instance_id`) |
| `AWS_ROLE_ARN` | repository variable | IAM role that GitHub assumes through OIDC |

Set them under *Settings → Secrets and variables → Actions → Variables*. The GitHub environment `staging` can be given
required reviewers for a manual approval before each deploy. The EC2 instance pulls from GHCR, so the package
must be **public** (or the instance needs a pull token).

### Deploy script and rollback

`scripts/deploy.sh <image>` starts the new container, calls `/health` up to 15 times, and **if it never passes, restarts the previous image** and exits with code 1 (so the pipeline step fails).
It was tested for real on a laptop (`docs/deploy-rollback-demo.txt`):

```
=== 2. Update to 1.1.0 ===
Smoke test passed (attempt 2)
Deployed devops-task:1.1.0
=== 3. Deploy a BROKEN image (no /health): must roll back to 1.1.0 ===
Smoke test FAILED after 4 attempts
Deployment of devops-task:broken failed; rolling back
Smoke test passed (attempt 3)
Rolled back to devops-task:1.1.0
deploy script exit code: 1
```

## Step 3: Terraform

Everything is under `terraform/`.

| File | Purpose |
|---|---|
| `versions.tf` | Terraform >= 1.10, AWS provider >= 5 and < 7 |
| `backend.tf` | S3 remote state with native locking (`use_lockfile`). Bucket and key are passed at `init`, not hardcoded. |
| `variables.tf` | Inputs, with validation (`environment` must be `staging` or `production`) |
| `main.tf` | Log group, security group, IAM role and instance profile, EC2 instance |
| `user_data.sh.tftpl` | Installs Docker and runs the container with the `awslogs` driver |
| `outputs.tf` | instance id, public IP, security group id, log group, instance profile |
| `envs/staging.tfvars`, `envs/production.tfvars` | Per-environment values (instance size, retention, log level) |
| `envs/*.backend.hcl` | Per-environment state location (replace the `CHANGE-ME` bucket name) |
| `emulator/` | Settings for running against the local emulator |

What it creates:

- **EC2 instance** in the default VPC (or a VPC and subnet you pass in). IMDSv2 required, encrypted gp3 root volume.
- **Security group** that opens **only the application port (8080)**. There is **no SSH**: access is through SSM.
- **IAM role and instance profile**, least privilege: an inline policy that allows only `logs:CreateLogStream`, `logs:PutLogEvents` and `logs:DescribeLogStreams` on the one log group, plus `AmazonSSMManagedInstanceCore` so CI can deploy. No static access keys anywhere.
- **CloudWatch log group** with a retention period (14 days staging, 30 days production). Container logs are shipped by Docker's `awslogs` driver.
- **Staging and production** come from the same code with different `.tfvars` files.

### Run it on real AWS

```bash
cd terraform
# 1. Create an S3 bucket for state once, and put its name into envs/staging.backend.hcl
terraform init -backend-config=envs/staging.backend.hcl
terraform plan  -var-file=envs/staging.tfvars
terraform apply -var-file=envs/staging.tfvars
terraform destroy -var-file=envs/staging.tfvars     # when finished
```

### Run it against the local AWS Emulator (what I did)

With the emulator running in another terminal (`aws-emulator`, endpoint `https://127.0.0.1:9297`):

```bash
cd terraform
source emulator/env.sh                                   # points Terraform and the AWS CLI at the emulator
cp emulator/backend_override.tf.example backend_override.tf   # local state: the emulator has no real S3 state
terraform init -reconfigure
aws ec2 describe-images --query 'Images[].[ImageId,Name]' --output table   # pick an AMI the emulator knows

terraform plan  -var-file=envs/staging.tfvars -var use_emulator=true \
  -var ami_id=<emulator-ami> -var instance_type=m5.large -var availability_zone=us-east-1a -out=emulator.tfplan
terraform apply emulator.tfplan
```

The emulator needed three small accommodations, each behind a variable so the code is unchanged on real AWS:
`use_emulator` (skips AWS-only validation calls and omits the explicit allow-all egress rule, because the emulator already has that default rule and rejects the duplicate),
`availability_zone` (the emulator rejects an empty zone; on AWS it comes from the subnet), and an explicit `ami_id` and `instance_type`.

Evidence: `docs/terraform-plan.txt` (clean plan) and `docs/terraform-emulator-apply.txt` (`Apply complete!`).
The emulator keeps everything in memory, so stopping it removes all resources.

## Step 4: Kubernetes

Manifests are in `k8s/` (Kustomize): `configmap.yaml`, `deployment.yaml`, `service.yaml`, `ingress.yaml`, `hpa.yaml`, `kustomization.yaml`.

| Requirement | How it is met |
|---|---|
| 2+ replicas, rolling update | `replicas: 2`, `maxUnavailable: 0`, `maxSurge: 1` (a new pod must be ready before an old one is removed) |
| Probes | readiness and liveness on `/health` |
| Requests and limits | CPU 50m / 250m, memory 64Mi / 128Mi |
| Service and Ingress | ClusterIP Service on port 80; an NGINX Ingress for `devops-task.local`. A plain kind cluster has no ingress controller, so I used **port-forward** (documented alternative). |
| ConfigMap and Secret | ConfigMap for `PORT`, `LOG_LEVEL`, `ENVIRONMENT`. The Secret is **created from the command line and never committed**. |
| Security context | non-root (UID 10001), **read-only root filesystem**, all capabilities dropped, no privilege escalation, `RuntimeDefault` seccomp, and an `emptyDir` on `/tmp` |
| Autoscaling | HPA on CPU (70% target, 2 to 5 replicas) |
| Graceful stop | `preStop` sleep of 5 seconds and a 30-second grace period, so traffic drains before a pod stops |

### Run it

```bash
kind create cluster --name devops

docker build -t devops-task:1.0.0 --build-arg APP_VERSION=1.0.0 .
docker build -t devops-task:1.1.0 --build-arg APP_VERSION=1.1.0 .
kind load docker-image devops-task:1.0.0 devops-task:1.1.0 --name devops

kubectl create namespace devops-task
kubectl -n devops-task create secret generic devops-task-secret \
  --from-literal=EXAMPLE_API_KEY="$(openssl rand -hex 16)"       # the secret is not stored in any file
kubectl apply -k k8s/
kubectl -n devops-task rollout status deployment/devops-task

kubectl -n devops-task port-forward svc/devops-task 8081:80      # then: curl localhost:8081
```

### Zero-downtime update and rollback

A tester pod called the Service about 20 times per second for 90 seconds while I updated to 1.1.0 and then rolled back:

```bash
kubectl -n devops-task set image deployment/devops-task app=devops-task:1.1.0
kubectl -n devops-task rollout status deployment/devops-task
kubectl -n devops-task rollout undo deployment/devops-task
kubectl -n devops-task rollout status deployment/devops-task
```

![Rolling update to 1.1.0, rollback, and the load-test result](docs/screenshots/k8s-rollout-demo.png)

Result, from two runs: **1,647 requests and 1,706 requests, none failed.** Both versions served traffic during the update (the saved run shows `{'answered by 1.0.0': 1252, 'answered by 1.1.0': 454}` with no `FAILED` key). The full output is in `docs/k8s-rollout-demo.txt`.

<details>
<summary>The load-test pod</summary>

```bash
kubectl -n devops-task run loadtest --image=devops-task:1.0.0 --image-pull-policy=Never --restart=Never --command -- python -c '
import urllib.request, time, collections
c = collections.Counter()
end = time.time() + 90
while time.time() < end:
    try:
        r = urllib.request.urlopen("http://devops-task/", timeout=2).read().decode()
        c["answered by 1.1.0" if "1.1.0" in r else "answered by 1.0.0"] += 1
    except Exception:
        c["FAILED"] += 1
    time.sleep(0.05)
print(dict(c))
'
kubectl -n devops-task logs loadtest
```
</details>

Checks of the security settings: `kubectl exec ... -- id` printed `uid=10001(app)`, and `touch /test-permission` failed with `Read-only file system`.

**Known limitation:** the HPA shows `cpu: <unknown>/70%` because a plain kind cluster has no metrics-server. The HPA object is valid; it needs metrics-server to act.

### How this changes for production on EKS

- **Ingress:** install the AWS Load Balancer Controller (ALB) or an NGINX ingress behind an NLB, add TLS with ACM or cert-manager, and use real DNS instead of `devops-task.local`.
- **Secrets:** use AWS Secrets Manager through the External Secrets Operator or the Secrets Store CSI driver, instead of a hand-created Secret. Turn on envelope encryption for etcd secrets.
- **Node autoscaling:** Karpenter or Cluster Autoscaler for nodes, plus metrics-server so the HPA works. Spread replicas across AZs (topology spread constraints) and add a PodDisruptionBudget.
- **IAM roles for service accounts (IRSA)** or EKS Pod Identity: give a pod only the AWS permissions it needs, instead of putting permissions on the node role.
- **Images:** pull from ECR with node or pod roles, tagged by commit SHA and scanned on push. Network policies to limit pod-to-pod traffic.

## Step 5: observability

All six components are mandatory and all run in `docker-compose.monitoring.yml`. Every image is pinned.

| Component | Image | Role |
|---|---|---|
| Prometheus | `prom/prometheus:v3.10.0` | Scrapes app, Node Exporter, cAdvisor every 15 s; evaluates alert rules |
| Grafana | `grafana/grafana:12.4.2` | Dashboards and log search. **The only port published to the host.** |
| Loki | `grafana/loki:3.6.0` | Log storage |
| Grafana Alloy | `grafana/alloy:v1.15.0` | Reads container logs through Docker service discovery and ships them to Loki |
| Node Exporter | `prom/node-exporter:v1.10.1` | Host metrics |
| cAdvisor | `gcr.io/cadvisor/cadvisor:v0.49.1` | Per-container metrics |
| loki-init | `busybox:1.37.0` | One-shot helper: gives the Loki volume to Loki's non-root user |

![Prometheus scraping the app](docs/screenshots/prometheus-targets.png)

*Early check: Prometheus scraping the app and itself (Node Exporter and cAdvisor were added right after).*

### Retention

- **Prometheus: 15 days** (`--storage.tsdb.retention.time=15d`). Enough to compare with last week and investigate an old incident, while keeping the disk small.
- **Loki: 7 days** (`retention_period: 168h`, compactor retention enabled). Logs are larger and less useful once an incident is a week old.

### Logs: parsing and labels

Alloy discovers containers through the Docker socket and parses the app's JSON lines. **Only three labels are used: `container`, `service` and `level`.**
Fields such as `path`, `status`, `method` and `duration_ms` stay inside the log line and are filtered at query time with `| json`.
Reason: every distinct label value creates a separate stream in Loki, so labels must be few and low-cardinality (`level` has about four values). A label such as `path` or `status` would multiply streams, slow queries and bloat the index.

### Dashboards (provisioned from files, not created in the UI)

| Dashboard | Panels |
|---|---|
| **Application** | Request rate per path, error rate (5xx per second), latency p50 / p95 / p99, and a **Loki logs panel next to the metrics** |
| **Host** | CPU %, memory %, disk % per filesystem, network traffic (Node Exporter) |
| **Containers** | CPU and memory per container, and **memory used vs. the configured limit (%)** (cAdvisor) |

The datasources (Prometheus and Loki) are provisioned from `monitoring/grafana/provisioning/datasources/`, the dashboards from `monitoring/grafana/provisioning/dashboards/`.

![Application dashboard during the error spike, with logs beside the charts](docs/screenshots/grafana-application.png)

<!-- ADD after taking screenshots of the other two dashboards:
![Host dashboard](docs/screenshots/grafana-host.png)
![Containers dashboard](docs/screenshots/grafana-containers.png)
-->

### Alert rules

The rules are in `monitoring/prometheus/alerts.yml` (versioned, reviewed like code) and appear in Grafana under *Alerting*.

| Alert | Condition | `for` | Why this threshold |
|---|---|---|---|
| **AppInstanceDown** (critical) | `up{job="app"} == 0` | 1 m | Scrapes run every 15 s, so 1 minute is four missed scrapes in a row. It ignores a quick restart but reacts fast to a real outage. |
| **HighErrorRate** (warning) | 5xx ratio over 5 m `> 5%` | 5 m | A few errors are normal; a sustained 5% means users are affected. The 5-minute window smooths short bursts. |
| **HostDiskUsageHigh** (warning) | filesystem usage `> 80%` | 10 m | Disks fill slowly, so there is no need for a fast alarm. 80% still leaves time to act. WSL-only mounts (`/mnt/*`, `/usr/lib/wsl/*`) are excluded. |
| **ContainerMemoryNearLimit** (warning) | working set `> 90%` of the container limit | 5 m | A container at its limit is killed (OOM). 90% gives a warning first, and 5 minutes avoids alerting on a short spike. |

The alert evaluation was tested by stopping the app (`docker stop devops-app`): **Normal → Pending → Firing**, then back to **Normal** after `docker start devops-app`.

![AppInstanceDown pending](docs/screenshots/alert-app-down-pending.png)

![AppInstanceDown firing](docs/screenshots/alert-app-down-firing.png)

![All four alert rules back to Normal](docs/screenshots/alert-rules-normal.png)

The disk alert also fired on my own laptop for a real reason: WSL exposes the Windows C: drive (84% full) as `/mnt/c`, and the rule went **Pending** until I excluded those mounts. It shows the alert reading real data.

![Disk alert pending on the Windows drive](docs/screenshots/alert-disk-pending-wsl.png)

Alerts are visible in Grafana but **not routed anywhere yet** (no Alertmanager; see improvements).

### Walkthrough: "An error spike appears on the Application dashboard. How do you find the cause?"

I reproduced this with `ENABLE_FAULTS=true`, which adds `/error`, then ran a loop with one normal and one failing request per second.

1. **Notice and time-box it.** On the *Application* dashboard, the *Error rate* panel jumps from 0. Note the start time and select that window.
2. **Compare with the other panels.** The *Request rate* panel shows which path got traffic, and the *Latency* panel shows whether requests also became slow. Here latency rose too, but the error rate pointed to a specific path.
3. **Read the logs of the same moment.** The *App logs (Loki)* panel on the same dashboard shows the lines from that window. Lines with `"level": "ERROR"`, `"path": "/error"`, `"status": 500` name the failing endpoint.
4. **Filter precisely in Explore (Loki).** `level` is a label, so it is cheap to filter on; `path` is read from the JSON:
   ```
   {service="app", level="ERROR"} | json | path="/error"
   ```
5. **Rule out resources.** On the *Containers* dashboard, check whether CPU or memory of `devops-app` also jumped, or approached its limit. If they did not, the cause is in the code or a dependency, not a lack of resources. The *Host* dashboard rules out the machine itself.
6. **Correlate with a change.** Check whether a deploy happened at that time (the image tag is the commit SHA). If so, `kubectl rollout undo` or the deploy script's rollback restores the previous version while the fix is prepared.

![The error label in Loki](docs/screenshots/loki-error-label.png)

*A log line expanded in Loki: `level = ERROR`, `container = devops-app`, `service = app`.*

### Hygiene and security of the monitoring stack

- **Grafana credentials** come from `.env` (git-ignored); only `.env.example` is committed. Compose refuses to start Grafana if the password is not set.
- **Only Grafana is exposed** (`127.0.0.1:3000`). There are no `ports:` on Prometheus, Loki, Alloy, Node Exporter or cAdvisor.
- **Host access, and why:**

| Component | Mounts and privileges | Why |
|---|---|---|
| Node Exporter | `/` mounted **read-only** at `/host`, `pid: host`, `--path.rootfs=/host` | To read host CPU, memory and disk statistics. I removed the `rslave` mount option because it is unsupported on WSL, so sub-mounts may not appear. |
| cAdvisor | **read-only** mounts of `/`, `/var/run`, `/sys`, `/var/lib/docker`; not privileged | To read container cgroup and filesystem statistics |
| Alloy | **read-only** mount of `/var/run/docker.sock` | To discover containers and read their logs. The Docker socket is powerful even when read-only, so it is a risk I accept for a local stack (see Security). |
| loki-init | runs as root once, then exits | To `chown` the Loki data volume to UID 10001 |

- **Known limitation:** Node Exporter runs on the Docker bridge network (to keep Prometheus access internal), so the network panel can show the container's interfaces rather than the host's. Host networking would fix that at the cost of the isolation.

## Step 6: health script

`scripts/system_health.sh` checks CPU usage, memory usage, **every mounted filesystem**, load average and the **top 5 processes by memory**.

```bash
scripts/system_health.sh --help
scripts/system_health.sh                          # text report, appends to ./health_log.txt
scripts/system_health.sh --json                   # JSON on stdout and in the log
scripts/system_health.sh --cpu 90 --mem 85 --disk 80 --crit 95
scripts/system_health.sh --exclude '^/(mnt|usr/lib/wsl)'   # ignore mounts matching a regex
scripts/system_health.sh --log /var/log/system_health/health_log.txt --max-size 1024
```

- Thresholds are flags with defaults (CPU 90, memory 85, disk 80, critical 95). A breach prints `[WARNING] ...`, or `[CRITICAL] ...` at the critical level.
- **Exit codes:** `0` healthy, `1` warning, `2` critical, `3` usage error, so monitoring tools can act on it.
- **Log rotation:** when the log passes `--max-size` KB (default 1024), it is rotated to `.1`, `.2` ... up to 5 files.
- `set -euo pipefail`, option validation, and **shellcheck passes with no warnings** (also enforced in CI).

Tested on my laptop: without `--exclude`, the script printed `[WARNING] Disk /mnt/c is at 85%` and exited with **1** (the Windows drive again); with `--exclude` it printed `Status: OK` and exited with **0**; with `--crit 1` it exited with **2**; the JSON output parsed with `python3 -m json.tool`; and repeated runs with `--max-size 1` produced rotated files.

### Run it every 5 minutes

```bash
sudo install -m 0755 scripts/system_health.sh /usr/local/bin/system_health.sh
sudo cp systemd/system-health.service systemd/system-health.timer /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now system-health.timer
systemctl list-timers system-health.timer
```

The service treats exit code 1 (warning) as success and exit code 2 (critical) as a failure. A cron alternative is in `systemd/cron.example`.

## Design decisions

- **`python:3.12-slim` vs. distroless vs. Alpine.** I chose slim (Debian, glibc): Python wheels install without compiling, it is easy to debug, and it is 139 MB. Alpine (musl) can break wheels and behave differently, and distroless would be smaller and have a smaller attack surface, but it has no shell, which makes troubleshooting harder. I did not build a distroless variant, so I cannot give its size. The Trivy CRITICAL gate protects the image either way.
- **EC2 vs. ECS vs. EKS.** One small stateless service does not justify a cluster. EC2 with Docker is the simplest and cheapest thing that satisfies the task, and SSM gives access without SSH. ECS on Fargate would be my next step (no servers to patch), and EKS only when there are many services. Kubernetes is demonstrated separately on kind.
- **Tagging.** Images are tagged with the **commit SHA** (immutable, used for deploys and rollbacks), a **semantic version** (for people), and `latest` (convenience only, never deployed). The version is currently a constant in the workflow; I would derive it from git tags.
- **Secrets.** Nothing is stored in the repo. CI uses `GITHUB_TOKEN` for the registry and OIDC for AWS (short-lived credentials). Grafana's password is in an ignored `.env`. The Kubernetes Secret is created imperatively.
- **Registry.** GHCR instead of ECR: free, and authentication needs no stored secret. The cost is that the EC2 instance pulls from outside AWS, so the package must be public or use a pull token.
- **Log label choices.** Three labels only, to keep Loki's index small (see Step 5).
- **Alert rules in Prometheus, not Grafana.** Rules are plain files in the repository, so they are reviewed, versioned and tested with `promtool check rules`.
- **A separate `docker-compose.monitoring.yml`.** It keeps the app's Compose file simple, and the two files are combined with `-f`.
- **Deploy by script, not by logic in YAML.** `deploy.sh` can be tested on a laptop and reused, which is how I proved the rollback without AWS.
- **Terraform emulator flags.** `use_emulator` and a few variables make a local run possible without changing what real AWS receives.

## Deployment and rollback strategy

**How a release reaches production safely**

1. Work happens on a branch and goes through a **pull request**. Required checks: lint, tests with a coverage gate, hadolint, shellcheck, and a Trivy scan that fails on CRITICAL.
2. Merging to `main` builds a multi-arch image and pushes it tagged with the **commit SHA**.
3. The deploy job (when enabled) can be gated by a GitHub **environment** with required reviewers. It sends `deploy.sh` to the instance through SSM.
4. `deploy.sh` starts the new container and **smoke-tests `/health`**. Only a passing check keeps the new version.
5. Production uses the same flow with `production.tfvars` and a protected environment. Infrastructure changes go through `terraform plan` in review, then a manual `apply`.

**How to roll back**

- **Automatic:** if the smoke test fails, `deploy.sh` restarts the previous image and the job fails (shown in `docs/deploy-rollback-demo.txt`).
- **Manual, EC2:** run `deploy.sh` with a previous SHA tag (re-run an earlier workflow, or send the script through SSM).
- **Manual, Kubernetes:** `kubectl -n devops-task rollout undo deployment/devops-task`. With `maxUnavailable: 0` the old pods are kept until the new ones are ready, so a bad version never takes all capacity.
- Because every deploy uses an immutable SHA tag, a rollback is exact and never depends on `latest`.

## Security considerations

- **Secrets management:** no secrets in git (`.env`, `*.pem` and Terraform state are ignored; `.env.example` is committed). CI needs no long-lived keys: `GITHUB_TOKEN` and OIDC only. Kubernetes Secret created at deploy time.
- **Image scanning:** Trivy runs on every pull request and fails the build on CRITICAL vulnerabilities. `ignore-unfixed` is on, which avoids failing on findings nobody can fix yet, but it also hides them; a scheduled scan of the published image would cover that. The Trivy action is pinned to a release tag; pinning it to a commit SHA would be stronger, because tags can be moved.
- **IAM:** the instance role can only write to its own log group and use SSM. No static access keys exist anywhere. The deploy role is assumed through OIDC.
- **Network exposure:** the EC2 security group opens only port 8080, with no SSH (SSM instead). IMDSv2 is required. Locally, only Grafana is published, and only on `127.0.0.1`. The app's CIDR range defaults to open for the demo and should be restricted (or placed behind an ALB with TLS) in production.
- **Runtime hardening:** containers run as a non-root user; in Kubernetes, with a read-only root filesystem, dropped capabilities and `RuntimeDefault` seccomp.
- **Accepted risks:** Alloy mounts the Docker socket (read-only, but still powerful); cAdvisor and Node Exporter mount host paths read-only; Docker's `min-api-version` was lowered on my laptop to run an old cAdvisor.

## Monthly AWS cost estimate

Rough estimate for **production in us-east-1**, running 24/7 (730 hours). Prices are on-demand, from AWS's public pages at the time of writing; use the AWS Pricing Calculator for a precise number.

| Item | Basis | Per month |
|---|---|---|
| EC2 `t3.small` (production) | $0.0209 / hour | about $15.30 |
| EBS 8 GB gp3 | about $0.08 / GB-month | about $0.65 |
| Public IPv4 address | about $0.005 / hour | about $3.65 |
| CloudWatch Logs | roughly 2 GB ingested at about $0.50/GB, plus small storage | about $1 to $2 |
| S3 bucket for Terraform state | a few KB | under $0.10 |
| Data transfer out | small API traffic | about $0 to $1 |
| SSM, GHCR, GitHub Actions (public repo) | free for this use | $0 |
| **Production total** | | **about $21 to $23** |
| Staging (`t3.micro` at $0.0104/hour, about $7.60, plus the same extras) | | about $12 |
| **Both environments** | | **about $33 to $35** |

Not included: an Application Load Balancer with TLS (about $16 to $20 more per month, recommended for real traffic), a NAT gateway if the instance moves to a private subnet (about $33 plus data), and the monitoring stack. Prometheus, Grafana and Loki would need their own instance (very roughly $30 per month for a `t3.medium` class machine) or a managed service.

## Problems I hit and how I fixed them

| Problem | Cause | Fix |
|---|---|---|
| The Trivy step failed in 2 seconds | The action version tag I used did not exist | Used the tag from the release list (`v0.36.0`) |
| Node Exporter stayed in `Created` | Docker refused the `rslave` mount: "not a shared or slave mount" (WSL) | Removed `rslave`; documented the consequence |
| cAdvisor showed only the whole machine, no containers | Docker 29 requires API >= 1.44; cAdvisor v0.49.1 uses 1.41 | Set `min-api-version` on the host (workaround); upgrade cAdvisor in production |
| Loki crashed in a loop | `mkdir /loki/chunks: permission denied`: the volume belonged to root, Loki runs as UID 10001 | Added a one-shot `loki-init` container that runs `chown` |
| Disk alert went Pending on my laptop | The Windows C: drive appears as `/mnt/c` and was 84% full | Excluded WSL mounts from the rule and the dashboard |
| `pytest` could not import `app` | The project root was not on the import path | Added `pytest.ini` with `pythonpath = .` |
| Terraform on the emulator: duplicate egress rule | The emulator keeps AWS's default allow-all rule | Declared the rule only when `use_emulator` is false |
| Terraform on the emulator: EC2 launch failed twice | An unknown AMI, then an empty availability zone | Used an AMI the emulator lists, and added an `availability_zone` variable |

## What I would improve with more time

- **Run it for real on AWS:** apply Terraform, boot the instance, and capture a real deploy and rollback through SSM, plus CloudWatch log delivery.
- **Terraform:** create the GitHub OIDC provider and deploy role in code, bootstrap the S3 state bucket (and verify state locking), add a VPC module, use ECR or a pull secret for private images, and add a CI job running `terraform fmt`, `validate` and `plan` on pull requests.
- **Alerting:** add Alertmanager with routes to Slack or Discord, and send alerts from `system_health.sh` to a webhook.
- **Supply chain:** pin base images and GitHub Actions by digest or SHA, generate an SBOM and sign images with Cosign, and run scheduled Trivy scans of the published image.
- **Releases:** derive the semantic version from git tags automatically instead of a constant in the workflow.
- **Monitoring:** upgrade cAdvisor to a release that supports the current Docker API, give Node Exporter host networking for accurate network panels, add SLO-style burn-rate alerts and tracing (OpenTelemetry and Tempo), and install metrics-server in kind so the HPA works.
- **Kubernetes:** a Helm chart or Kustomize overlays with staging and production values, a PodDisruptionBudget, network policies, and the monitoring stack on the cluster (kube-prometheus-stack).
- **Tests:** cover the `/error` handler, add an integration test that runs the container, and add a load-test job.
- **Security:** TLS in front of the app, a restricted CIDR for the application port, and branch protection with required reviews.

## Verification limits

- **No real AWS account was available.** Terraform was applied against a **local AWS Emulator** (in-memory, no real EC2). It created the IAM role, security group, log group, instance profile and an instance record.
- **Not exercised:** the instance never booted, so the `user_data` script (Docker install and container start), CloudWatch log shipping, and the S3 remote state with locking were **not run**. The emulator run used a local state file (`backend_override.tf`). The real S3 settings are in `backend.tf` and `envs/*.backend.hcl`.
- **The emulator run used `m5.large`**, an emulator AMI and an explicit availability zone. `envs/staging.tfvars` uses `t3.micro`, which real AWS would use.
- **The SSM deploy job has never run.** It is written for real AWS (OIDC, SSM) and is switched off until `DEPLOY_ENABLED` is `true`. What I did prove is the deploy and rollback **logic** (`scripts/deploy.sh`), locally, with real containers.
- **Kubernetes** ran on a local kind cluster only, without an ingress controller or metrics-server.
- **Everything else** (app, CI, observability, health script) ran as described, on a WSL laptop with Docker 29.

## Use of AI tools

I used **Claude (Anthropic's AI assistant)** throughout this task. Claude drafted most of the code and configuration (application, Dockerfile, workflows, monitoring config, Terraform, scripts, and the first version of this README). I created and ran every file, executed every command, debugged each failure with it (the table above lists them), and checked results against real output, such as the pipeline runs, Grafana, the rollout test and the emulator.
I can explain every file in this repository, including the trade-offs listed above. The pricing numbers come from AWS's public pricing pages and should be re-checked before relying on them.
