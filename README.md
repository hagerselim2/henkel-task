# Henkel Platform Engineering Exercise

This repository holds a small Node.js API. It is built as a container, scanned, and deployed to Azure Kubernetes Service (AKS) by a GitHub Actions pipeline. The Azure infrastructure is managed with Terraform.

| | |
|---|---|
| Live endpoint | **http://4.166.108.34/health** |
| Cloud | Azure (subscription on the free tier, region `swedencentral`) |
| Hosting | AKS (Free control-plane tier, 1 × `Standard_D2s_v5` node) |
| Registry | Azure Container Registry (Basic SKU) |
| CI/CD | GitHub Actions: [.github/workflows/ci-cd.yml](.github/workflows/ci-cd.yml) |
| IaC | Terraform: [infra/](infra/) |

### Where each exercise section lives

| Section | Deliverable |
|---|---|
| 1 – Platform engineering baseline | This README, [Dockerfile](Dockerfile), [infra/](infra/), [k8s/](k8s/), [ci-cd.yml](.github/workflows/ci-cd.yml) |
| 2 – Security hardening | [Security](#security) section below + scan evidence in [docs/security/](docs/security/) |
| 3 – Multi-cloud connectivity | [docs/network-design.md](docs/network-design.md) + [network-diagram.png](docs/network-diagram.png) / [.drawio](docs/network-diagram.drawio) |
| 4 – SRE and observability | [docs/observability.md](docs/observability.md) + [alerts.yaml](docs/alerts.yaml) with unit tests ([alerts.test.yaml](docs/alerts.test.yaml), run by [observability.yml](.github/workflows/observability.yml)) |

> The exercise names `.azuredevops/pipeline.yaml` as an example. I used GitHub Actions because the code is hosted on GitHub. It also supports OIDC federation to Azure without extra service connections. The pipeline stages are the same as they would be in Azure DevOps.

---

## Contents

1. [Architecture](#architecture)
2. [Repository layout](#repository-layout)
3. [How to run](#how-to-run)
4. [CI/CD pipeline](#cicd-pipeline)
5. [Design decisions and assumptions](#design-decisions-and-assumptions)
6. [Security](#security)
7. [Known limitations](#known-limitations)
8. [Missing improvements](#missing-improvements)
9. [Problems hit and how they were solved](#problems-hit-and-how-they-were-solved)

---

## Architecture

```mermaid
flowchart LR
    dev[Developer push / PR] --> gha

    subgraph gha[GitHub Actions]
        t[test<br/>jest, npm audit,<br/>Trivy fs] --> b[build<br/>buildx + GHA cache,<br/>smoke test, Trivy image, SBOM]
        b --> d[deploy - main only<br/>OIDC login, push, kubectl apply,<br/>rollout + public health check]
    end

    d -- "OIDC federated token<br/>(no stored secret)" --> entra[Microsoft Entra ID]
    d -- docker push --> acr[(ACR<br/>henkelsoumks)]
    d -- kubectl apply<br/>Azure RBAC --> aks

    subgraph azure[Azure - rg-henkel-dev]
        acr
        subgraph aks[AKS henkel-aks]
            lb[Service type LoadBalancer :80] --> p1[pod henkel-api :8080]
            lb --> p2[pod henkel-api :8080]
        end
        law[Log Analytics workspace]
    end

    aks -- "AcrPull<br/>(kubelet managed identity)" --> acr
    user[Reviewer / browser] -- "HTTP :80" --> lb
```

### Identities (all created in Terraform except the bootstrap ones)

| Identity | Used by | Roles | Scope |
|---|---|---|---|
| AKS kubelet managed identity | nodes pulling images | `AcrPull` | ACR |
| GitHub Actions service principal (OIDC) | `deploy` job | `AcrPush` | ACR |
| | | `Azure Kubernetes Service Cluster User Role` | AKS |
| | | `Azure Kubernetes Service RBAC Writer` | AKS (Kubernetes data plane) |
| | `terraform.yml` (drift detection) | `Reader` | `rg-henkel-dev` |
| | | `Storage Blob Data Contributor` | Terraform state storage account (bootstrap) |

---

## Repository layout

```
.
├── src/                  # Express app: GET /health, graceful SIGTERM shutdown
├── tests/                # Jest + supertest
├── Dockerfile            # Multi-stage, alpine + node binary only, non-root
├── k8s/
│   ├── deployment.yaml   # 2 replicas, probes, limits, restricted securityContext
│   ├── service.yaml      # LoadBalancer :80 -> 8080
│   └── networkpolicy.yaml# default-deny, allow 8080 in + DNS out
├── infra/                # Terraform: ACR, AKS, Log Analytics, role assignments
├── docs/
│   ├── security/         # Scan evidence (Trivy, npm audit, live cluster checks)
│   ├── network-design.md # Section 3 + network-diagram.png / .drawio
│   ├── observability.md  # Section 4
│   └── alerts.yaml       # Prometheus rules + alerts.test.yaml
└── .github/workflows/
    ├── ci-cd.yml         # test -> build/scan -> deploy
    ├── terraform.yml     # plan-only drift detection
    └── observability.yml # promtool check + test of alert rules
```

---

## How to run

### 1. Locally with Node.js (no Docker or admin rights needed)

```bash
npm ci
npm test
npm start                 # listens on http://localhost:8080
curl http://localhost:8080/health
# {"status":"healthy","message":"Henkel assessment API is running"}
```

### 2. Locally with Docker (if available)

```bash
docker build -t henkel-api .
docker run --rm -p 8080:8080 --read-only --tmpfs /tmp --cap-drop ALL henkel-api
curl http://localhost:8080/health
```

> I had no local Docker on my laptop (no admin rights). Every image build, smoke test and image scan runs in the pipeline. The pipeline output and its artifacts are the evidence for those steps.

### 3. Provision the infrastructure (Terraform)

Do these steps once, by hand. They create the things that Terraform and the pipeline need before they can run:

1. Resource group `rg-henkel-dev` (Terraform reads it as a `data` source).
2. A state storage account `sthenkelstate12345` with container `tfstate` in `rg-henkel-tfstate`.
3. An Entra app registration and service principal for GitHub Actions, with a federated credential:
   - issuer `https://token.actions.githubusercontent.com`
   - audience `api://AzureADTokenExchange`
   - subject `repo:<owner>@<owner-id>/<repo>@<repo-id>:ref:refs/heads/main` (see [Problems hit](#problems-hit-and-how-they-were-solved))

Then run:

```bash
cd infra
cp terraform.tfvars.example terraform.tfvars   # fill in subscription + SP object id
terraform init
terraform plan -out tfplan
terraform apply tfplan
```

Apply is a **human step** run by an Owner, because creating role assignments needs Owner or User Access Administrator, and the CI identity should never hold that. The **Terraform Plan (drift detection)** workflow runs `fmt`, `validate` and `plan -detailed-exitcode` on every `infra/**` change on `main`, every Monday, and on demand. It **fails when Azure differs from the code** (exit code 2), so changes made in the portal are caught.

### 4. Deploy

Push to `main`. The `deploy` job reads these repository **variables**. They are IDs, not secrets, and the pipeline needs no secrets at all:

| Variable | Example |
|---|---|
| `AZURE_CLIENT_ID` / `AZURE_TENANT_ID` / `AZURE_SUBSCRIPTION_ID` | OIDC login |
| `AZURE_RESOURCE_GROUP` | `rg-henkel-dev` |
| `AKS_CLUSTER_NAME` | `henkel-aks` |
| `ACR_NAME` / `ACR_LOGIN_SERVER` | `henkelsoumks` / `henkelsoumks.azurecr.io` |

The job summary of every `main` run shows the deployed image and the public health URL.

### 5. Check the running service

```bash
az aks get-credentials -g rg-henkel-dev -n henkel-aks
kubelogin convert-kubeconfig -l azurecli
kubectl get deploy,pods,svc,netpol
kubectl get svc henkel-api -o jsonpath='{.status.loadBalancer.ingress[0].ip}'
curl http://<EXTERNAL-IP>/health
```

---

## CI/CD pipeline

```
test ──► build ──► deploy (main only)
```

| Job | Steps | Fails when |
|---|---|---|
| **test** | `npm ci` (npm cache) → `jest` → `npm audit --audit-level=high` → Trivy fs (vuln + secret + IaC misconfig) | a test fails, or any HIGH/CRITICAL finding |
| **build** | buildx build (GitHub Actions layer cache) → smoke test (`--read-only --cap-drop ALL`, `curl /health`) → Trivy image scan → CycloneDX SBOM → `docker save` the image as an artifact | the container is unhealthy, or any HIGH/CRITICAL image finding |
| **deploy** | download artifact → `docker load` → OIDC `azure/login` → push to ACR → `kubectl apply` → `rollout status` (automatic `rollout undo` on failure) → wait for LB IP → `curl` the public `/health` | rollout fails, or the public health check fails |

Key properties:

- **The image that is scanned is the image that is deployed.** `build` exports the tested image as a tarball. `deploy` pushes that same tarball and does not rebuild.
- **Caching:** npm cache from `setup-node`, Docker layer cache `type=gha` (`mode=max`), and an npm cache mount in the Dockerfile.
- **Least privilege:** the workflow default is `contents: read`. Only `deploy` gets `id-token: write`.
- **Safe re-runs:** `kubectl apply` is idempotent and image tags are the commit SHA. `concurrency` stops two deploys to `main` from running at the same time, and PR runs cancel their own older runs.
- **Reports:** `trivy-fs-report`, `trivy-image-report` and the SBOM are uploaded as workflow artifacts on every run, also when the run fails.

---

## Design decisions and assumptions

| Decision | Why | Alternative considered |
|---|---|---|
| **AKS** as the hosting service | Matches the Kubernetes focus of the exercise and Sections 2–4 (NetworkPolicy, Azure RBAC, workload identity). | Azure Container Apps: cheaper and simpler, but less to show for Kubernetes. |
| **AKS Free tier, 1 node** | The subscription is on the free tier. One `D2s_v5` node is enough for a demo. | Paid uptime SLA and 3 nodes across zones for production. |
| **Azure CNI Overlay + Azure network policy** | Pod IPs do not use VNet address space, and the cluster can enforce NetworkPolicy. | Cilium dataplane: more features, but heavier for a demo. |
| **Entra ID + Azure RBAC, local accounts disabled** | No static kubeconfig admin certificate exists. All access goes through Entra ID and is audited. | Kubernetes RBAC with an admin group. |
| **ACR Basic, admin user disabled** | Cheapest SKU. Pulls use managed identity and pushes use OIDC, so no registry passwords exist. | Premium for private endpoints and geo-replication. |
| **Public LoadBalancer on port 80** | The exercise asks for a link that reviewers can open. | Ingress controller + TLS, or an internal LB (see Section 3 design). |
| **Alpine + copied `node` binary** | Smallest practical Node runtime with no package managers in the image. | Distroless `nodejs22`: no shell (even better), but larger and harder to debug. |
| **GitHub Actions** | The repo is on GitHub. Native OIDC to Azure. | Azure DevOps (`.azuredevops/pipeline.yaml`). |

Assumptions:

- `rg-henkel-dev`, the Terraform state account and the GitHub service principal exist before Terraform runs (bootstrap, see above).
- One environment (`dev`). Promotion between environments is out of scope.
- The API has no state and no outbound dependencies.

---

## Security

### What I hardened and why

Ordered by risk reduction per hour spent:

**1. No long-lived credentials anywhere (highest impact)**
- GitHub → Azure uses **OIDC workload identity federation**. GitHub stores no client secret and no ACR password. The federated credential only trusts `refs/heads/main` of this repo.
- `id-token: write` is granted **only to the `deploy` job**. Test and build jobs, which also run for pull requests, cannot get an Azure token.
- AKS pulls from ACR with the **kubelet managed identity** (`AcrPull`). The ACR admin user is disabled.
- AKS **local accounts are disabled** (`local_account_disabled = true`), so no static admin certificate can leak. Access is **Entra ID + Azure RBAC** only.
- The GitHub service principal has only `AcrPush` on one registry and `RBAC Writer` on one cluster. It has no Owner or Contributor role.

**2. Supply-chain gates in the pipeline**

| Gate | Tool | Policy on HIGH/CRITICAL |
|---|---|---|
| Dependency (SCA) | `npm audit --audit-level=high` | **Fail the build** |
| Dependency + secrets + IaC misconfig | `trivy fs --scanners vuln,secret,misconfig` | **Fail the build** |
| Container image | `trivy image --scanners vuln,secret` | **Fail the build**, and the image is never pushed |
| SBOM | Trivy CycloneDX | Stored as a run artifact |

The build fails on any HIGH/CRITICAL finding that has a fix (`ignore-unfixed: true`). Findings that have no fixed version yet are not actionable, and blocking on them would only teach people to ignore the gate. Each accepted risk is suppressed **inline, next to the code, with a written justification** (see the AKS API server below). I did not use a blanket ignore file.

**3. Minimal, non-root container**
- Multi-stage build. The runtime stage is **plain `alpine:3.24` + the `node` binary + `libstdc++`**. npm, npx, corepack and yarn are never copied in.
- Runs as **UID 1000 (non-root)**. Application files are root-owned, so the process cannot change its own code.
- `npm ci --omit=dev --ignore-scripts`: no dev dependencies, and no third-party install scripts run during the build.
- Tight `.dockerignore`: only `package*.json` and `src/` reach the build context, so no `.env` or `.git` can end up in a layer.
- The app does not send the `X-Powered-By: Express` header, so clients cannot see the framework. A unit test checks this.

**4. Kubernetes runtime restrictions**
- `runAsNonRoot`, `readOnlyRootFilesystem`, `allowPrivilegeEscalation: false`, `capabilities.drop: [ALL]`, `seccompProfile: RuntimeDefault`.
- `automountServiceAccountToken: false`: the app never talks to the Kubernetes API.
- CPU and memory requests and limits. Readiness and liveness probes.
- **NetworkPolicy, default deny**: ingress only on TCP 8080, egress only DNS.
- Graceful `SIGTERM` handling, so rolling updates do not drop in-flight requests.
- The pipeline smoke test runs the image with the same restrictions (`--read-only --cap-drop ALL --security-opt no-new-privileges`). A pod that would break under these restrictions fails CI before it reaches the cluster.

### Evidence

| File | What it shows |
|---|---|
| [docs/security/trivy-image-before.txt](docs/security/trivy-image-before.txt) | **Before:** the original runtime base `node:22-alpine` had **10 HIGH** CVEs, all inside npm's bundled packages (brace-expansion, pacote, picomatch, sigstore, ip-address). |
| [docs/security/trivy-image-after.txt](docs/security/trivy-image-after.txt) | **After:** the deployed image in ACR has **0 HIGH/CRITICAL**. |
| [docs/security/trivy-fs-scan.txt](docs/security/trivy-fs-scan.txt) | Repo scan (dependencies, secrets, Terraform, Dockerfile, K8s): 0 HIGH/CRITICAL, exit code 0. |
| [docs/security/npm-audit.txt](docs/security/npm-audit.txt) | `found 0 vulnerabilities`. |
| [docs/security/k8s-runtime-check.txt](docs/security/k8s-runtime-check.txt) | Live cluster: pods run as `uid=1000`, the root filesystem is read-only, no npm in the image, the NetworkPolicy is applied, and the public `/health` returns 200. |
| GitHub Actions run artifacts | `trivy-fs-report`, `trivy-image-report` (+ `sbom.cdx.json`) for every run. |

Image size in ACR (compressed): **53.5 MB**, down from **62 MB** for the original `node:22-alpine` based image. Most of what is left is the `node` binary itself. Trivy also reports 11 LOW/MEDIUM Alpine findings (informational, listed at the end of the "after" file).

### Tradeoffs I made under the time limit

- **AKS API server is public (Trivy `AZU-0041`, CRITICAL), accepted and suppressed inline** in [infra/main.tf](infra/main.tf). GitHub-hosted runners deploy from changing IP ranges, so an IP allow-list would block the pipeline. Mitigation: local accounts disabled, Entra ID + Azure RBAC only, least-privilege service principal. In production: a private cluster with self-hosted runners in the VNet, or authorized IP ranges.
- **The service is public over plain HTTP.** The exercise needs a reachable link, and the free tier rules out paid TLS or WAF options. The app serves only a health endpoint and has no data. `loadBalancerSourceRanges` is prepared in `service.yaml` as a comment.
- **`ignore-unfixed: true`**: a CVE that has no fix does not block a deploy. This is a common, pragmatic policy, but those findings must be reviewed on a schedule.
- **Image tags instead of digests.** Tags are commit SHAs and immutable by convention, but ACR tag locking or digest pinning is not enforced.
- **No admission control** (Azure Policy / Gatekeeper). The pod security settings are written in the manifest but not enforced cluster-wide.
- **The scan reports are artifacts, not GitHub code-scanning alerts.** The repo is private, and SARIF upload needs GitHub Advanced Security.

### What I would still fix with more time

1. Private AKS cluster (or API server VNet integration) + self-hosted runners. Remove the `AZU-0041` exception.
2. Ingress controller (or Application Gateway for Containers) with TLS from cert-manager or Key Vault, and WAF. Close the plain-HTTP LoadBalancer.
3. Sign images (cosign / Notation) and verify signatures at admission. Deploy by digest.
4. Azure Policy for AKS (restricted Pod Security baseline, allowed registries = our ACR only).
5. Dedicated namespace with a `ResourceQuota`/`LimitRange`. Separate `dev` and `prod` with GitHub Environments and required reviewers.
6. Defender for Containers for runtime threat detection and continuous registry scanning.
7. Dependabot or Renovate for npm, base images and GitHub Actions. Pin actions to commit SHAs.
8. Manage the bootstrap resources (state account, GitHub SP and federated credentials) in a separate Terraform stack. Today they are created by hand.

---

## Known limitations

- Single node, single zone: no high availability for node failure or upgrades (the Free tier has no SLA).
- The node is small. System pods request about 94% of its CPU, and the 30 GB OS disk briefly showed `DiskPressure` (image garbage collection). Rollouts therefore replace pods one at a time (`maxSurge: 0`), so capacity drops to one pod during a deploy.
- One environment, and deploys go straight from `main`.
- The Terraform service principal object ID in `terraform.yml` is hard-coded. It is not a secret, but it should be a repository variable.
- `IMAGE_PLACEHOLDER` + `sed` instead of Kustomize/Helm (Trivy `KSV-0013`, MEDIUM, reports the missing tag in the raw manifest).
- The Log Analytics workspace exists but is unused. The Section 4 design uses OpenTelemetry + Prometheus/Loki/Tempo/Grafana instead, and it is not deployed on the demo cluster (see [observability.md](docs/observability.md#12-tradeoffs-and-limitations)).
- My `RBAC Cluster Admin` role assignment was created by hand, not in Terraform.

## Missing improvements

- Kustomize overlays per environment, and a Helm chart for reuse.
- Horizontal Pod Autoscaler and PodDisruptionBudget (the second needs at least 2 nodes to be useful).
- Structured JSON logging, metrics and traces (Section 4).
- `terraform plan` on pull requests, with the plan posted as a PR comment. This needs a federated credential for the `pull_request` subject.

---

## Problems hit and how they were solved

| # | Symptom | Root cause | Fix |
|---|---|---|---|
| 1 | `Test and Security Scan` failed, `exit code 1` | Trivy fs found `AZU-0041` (CRITICAL): the AKS API server is open to all IPs. | Documented risk acceptance with an inline `trivy:ignore` + justification (see Security). I did not open the API server range blindly or switch off the scan. |
| 2 | Warning: *Node.js 20 is deprecated* | `checkout@v4`, `setup-node@v4`, `setup-buildx@v3`, `use-kubelogin@v1` use the Node 20 runtime. | Moved to the Node 24 majors. Replaced `use-kubelogin` with `az aks install-cli`. |
| 3 | Trivy image scan: 10 HIGH | CVEs inside npm's bundled dependencies in `node:22-alpine`, which the app never uses. | New runtime stage: plain Alpine + the `node` binary only. |
| 4 | `AADSTS700213: No matching federated identity record found for presented assertion subject 'repo:hagerselim2@77938816/henkel-task@1475669996:ref:refs/heads/main'` | GitHub now sends OIDC subjects that include the owner and repo IDs. The Entra federated credential still had the old `repo:owner/repo:ref:...` format. | Added a federated credential with the new subject format (`az ad app federated-credential create`). |
| 5 | Deploy: new pod stuck `Pending` and `rollout status` timed out. The pipeline ran `rollout undo` automatically and the old pods kept serving. | The single node had 94% of its CPU **requested** by AKS system pods. The default rolling update surges a 3rd pod, which did not fit. | `maxSurge: 0, maxUnavailable: 1` (replace one pod at a time) and a CPU request of 50m. In production: more nodes or the cluster autoscaler. |
| 6 | Portal: `namespaces is forbidden ... User does not have access to the resource in Azure` | With Azure RBAC enabled, subscription **Owner** gives no Kubernetes data-plane access. | Assigned `Azure Kubernetes Service RBAC Cluster Admin` on the cluster. It took about 5 minutes to propagate. |
| 7 | Drift check: `terraform plan` showed `1 to change` on the AKS cluster | (a) AKS adds default `upgrade_settings` (max surge 10%) that the code did not declare. (b) Opening the portal's monitoring page enabled **Managed Prometheus** and created a **Managed Grafana (Standard)** outside Terraform. | (a) Declared in `main.tf`. (b) Removed the click-ops resources (they cost credit and were not in code). `terraform plan` now reports `No changes. Your infrastructure matches the configuration.` |
