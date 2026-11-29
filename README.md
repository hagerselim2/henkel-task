# Henkel Platform Engineering Exercise

A small Node.js API, packaged as a container, deployed to Azure Kubernetes Service (AKS) with GitHub Actions. The infrastructure is managed with Terraform.

**Health check: http://4.166.108.34/health**

```json
{"status":"healthy","message":"Henkel assessment API is running"}
```

## What is in this repository

| Section | What was done | Where |
|---|---|---|
| 1. Platform baseline | Dockerfile, Terraform infrastructure, CI/CD pipeline that builds, tests, scans, pushes and deploys | [Dockerfile](Dockerfile), [infra/](infra/), [k8s/](k8s/), [ci-cd.yml](.github/workflows/ci-cd.yml) |
| 2. Security hardening | Non-root minimal image, dependency and image scans that fail the build, OIDC instead of secrets | [Security](#security) below, scan results in [docs/security/](docs/security/) |
| 3. Network design | Private connectivity between AWS EKS, Azure AKS and PostgreSQL | [docs/network-design.md](docs/network-design.md), [diagram](docs/network-diagram.png) |
| 4. Observability | Metrics, dashboards, logging and alerts with OpenTelemetry, Prometheus, Grafana, Loki and Tempo | [docs/observability.md](docs/observability.md), [alerts.yaml](docs/alerts.yaml) |

## Architecture

```
GitHub push ──► GitHub Actions: test ─► build + scan ─► deploy
                                                         │ OIDC login (no secrets)
                                                         ▼
                Azure Container Registry ◄── push ── Azure
                         │ pull (managed identity)
                         ▼
   Users ──► Load Balancer :80 ──► AKS: 2 pods of henkel-api :8080
```

| Azure resource | Purpose |
|---|---|
| AKS `henkel-aks` | Runs the app. Free control-plane tier (no charge for the control plane); one `Standard_D2s_v5` worker node, whose VM, disk and network are billed normally. Entra ID login only, network policies on |
| ACR `henkelsoumks` | Stores the images. Admin user disabled |
| Log Analytics `henkel-law` | Log workspace |
| Role assignments | AKS can pull from ACR. The GitHub identity can push images, deploy to AKS and read the resource group |

## How to run

**Locally (Node.js 22):**
```bash
npm ci
npm test
npm start
curl http://localhost:8080/health
```

**With Docker:**
```bash
docker build -t henkel-api .
docker run --rm -p 8080:8080 henkel-api
```

**Infrastructure:**
```bash
cd infra
cp terraform.tfvars.example terraform.tfvars   # fill in your values
terraform init
terraform plan -out tfplan
terraform apply tfplan
```

Some things must exist before Terraform runs. An administrator creates them once:

| Prerequisite | Value |
|---|---|
| Resource group for the app | `rg-henkel-dev` |
| Terraform state | resource group `rg-henkel-tfstate`, storage account `sthenkelstate12345`, container `tfstate`, key `henkel.terraform.tfstate` |
| State authentication | Entra ID (`use_azuread_auth`), no storage account key. The caller needs `Storage Blob Data Contributor` on the storage account |
| GitHub identity | an app registration with a federated credential for this repo's `main` branch |
| Who runs `terraform apply` | someone with Owner or User Access Administrator on `rg-henkel-dev`, because Terraform creates role assignments. The GitHub identity deliberately does not have these rights |

**Deploy:** push to `main`. The pipeline needs these repository variables:
- `AZURE_CLIENT_ID`, `AZURE_TENANT_ID`, `AZURE_SUBSCRIPTION_ID`
- `AZURE_RESOURCE_GROUP`, `AKS_CLUSTER_NAME`
- `ACR_NAME`, `ACR_LOGIN_SERVER`

These are IDs, not secrets.

## CI/CD pipeline

| Job | Steps |
|---|---|
| **test** | install, unit tests, `npm audit`, Trivy scan of the repo (dependencies, secrets, Terraform and Kubernetes misconfigurations) |
| **build** | build the image with layer caching, start it and check `/health`, Trivy image scan, create an SBOM |
| **deploy** (main only) | push the exact image that was scanned to ACR, deploy to AKS, wait for the rollout, check the public `/health`. If the rollout **or** the public health check fails, the previous revision is restored and checked, and the run still fails |

Two more workflows:
- [terraform.yml](.github/workflows/terraform.yml) runs `terraform plan` weekly and on infra changes. It fails when Azure and the code differ. That can be drift (a change made outside Terraform) or a code change that hasn't been applied yet.
- [observability.yml](.github/workflows/observability.yml) tests the alert rules with `promtool`.

## Design decisions and assumptions

- **AKS** as the hosting service, because the exercise is Kubernetes-focused. It uses the Free control-plane tier and a single worker node to keep costs low. Only the control plane is free; the node is billed.
- **GitHub Actions** instead of Azure DevOps, because the code lives on GitHub and GitHub can log in to Azure with OIDC.
- **Small runtime image:** plain Alpine with only the `node` binary copied in. npm, yarn and corepack are not in the final image.
- **Public load balancer on port 80,** so the health check can be opened from a browser.
- **Assumption:** one environment (`dev`), deployed straight from `main`.

## Security

### What I hardened and why

- **No stored credentials:**
  - GitHub logs in to Azure with OIDC, so no client secret or registry password is stored anywhere.
  - In the CI/CD workflow, only the deploy job gets `id-token: write` (the permission to request an Azure token). The separate Terraform plan workflow also logs in with OIDC, to read Azure and the Terraform state.
  - AKS pulls images with its managed identity.
- **Least privilege:**
  - The GitHub identity can only push to this one registry and deploy to this one cluster.
  - AKS local admin accounts are disabled, so access is Entra ID only.
- **Minimal, non-root container:**
  - It runs as user 1000, without npm or other package managers, and is 53.5 MB compressed.
  - Production dependencies are installed with `--ignore-scripts`.
- **Kubernetes restrictions:**
  - read-only root filesystem, all Linux capabilities dropped, no privilege escalation, seccomp,
  - no service account token,
  - resource limits and health probes,
  - a default-deny NetworkPolicy.
- **Scans that block the build.** Any HIGH or CRITICAL finding that has a fix fails the pipeline, and the image is never pushed:

  | Scan | Tool |
  |---|---|
  | Dependencies | `npm audit` |
  | Repository (dependencies, secrets, misconfigurations) | Trivy |
  | Container image | Trivy |

### Evidence

| File | Result |
|---|---|
| [trivy-image-before.txt](docs/security/trivy-image-before.txt) | Original base image: 10 HIGH vulnerabilities, all inside npm |
| [trivy-image-after.txt](docs/security/trivy-image-after.txt) | The image running in AKS (`henkel-api:0f1128b`, scanned by digest from ACR): 0 HIGH/CRITICAL |
| [trivy-fs-scan.txt](docs/security/trivy-fs-scan.txt) | Repository scan: 0 HIGH/CRITICAL. One known finding, `AZU-0041` (public AKS API server), is suppressed on purpose as an accepted risk (see Tradeoffs). It is not absent |
| [npm-audit.txt](docs/security/npm-audit.txt) | 0 vulnerabilities |
| [k8s-runtime-check.txt](docs/security/k8s-runtime-check.txt) | Live pod runs as user 1000, read-only filesystem, no capabilities |

### Tradeoffs

- **The AKS API server is public.** GitHub-hosted runners use changing IPs, so I couldn't restrict it. Trivy flags this (AZU-0041), and I accepted it with a comment in [main.tf](infra/main.tf). Access still requires Entra ID.
- **The app is on plain HTTP** with a public IP, so it can be reached for the review. It only serves a health check.
- **Unfixed vulnerabilities don't block the build.** Only findings that have a fix available do.

### What I'd fix with more time

- A private AKS cluster with self-hosted runners.
- HTTPS through an ingress controller with a certificate, and a WAF.
- Image signing, and only allowing signed images from our registry.
- Azure Policy to enforce the pod security rules across the cluster.
- Dependabot or Renovate for dependency updates.

## Issues I hit and how I solved them

| Issue | Root cause | What I did |
|---|---|---|
| Pipeline failed on Trivy `AZU-0041` (CRITICAL): the AKS API server is open to all IPs | GitHub-hosted runners have no fixed IPs, so an IP allow-list would block deployments | Accepted the risk on purpose, with an inline suppression and justification in `main.tf`, and Entra ID-only access as mitigation. I did not disable the scan |
| Image scan found 10 HIGH CVEs | All of them were inside npm, which ships with `node:alpine`. Deleting npm with `rm` in a later layer doesn't remove it from the image | Rebuilt the runtime stage as plain Alpine with only the `node` binary copied in: 0 HIGH/CRITICAL, 62 → 53.5 MB |
| `AADSTS700213: No matching federated identity record found` | GitHub's OIDC token subject now includes the owner and repo IDs (`repo:owner@id/repo@id:ref:...`). The federated credential still had the old format | Added a federated credential that matches the new subject |
| New pod stuck `Pending`, rollout timed out | Single node: AKS system pods already request 94 % of its CPU, so the extra pod for the rolling update didn't fit | The pipeline rolled back automatically. I switched to `maxSurge: 0` (replace one pod at a time) and lowered the CPU request |
| `terraform plan` showed changes nobody made in code | Managed Prometheus/Grafana had been enabled from the portal (drift and extra cost). AKS also applies default upgrade settings | Removed the portal-created resources, declared the defaults in code, and added a weekly drift-detection workflow. The plan is clean now |

## Known limitations

- **Single node, single environment:** no high availability.
- **Rollouts replace one pod at a time,** because the small node has little spare CPU.
- **Some resources were created by hand:** the GitHub identity and the Terraform state storage.
- **The Section 3 and 4 designs are documented, not deployed,** to stay within the free tier.

## Missing improvements

- Helm or Kustomize for per-environment config.
- Separate dev and prod environments, with approvals.
- Autoscaling (HPA) and a PodDisruptionBudget.
- Structured logging and metrics in the app itself (see Section 4).
