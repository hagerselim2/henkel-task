# Multi-Cloud Network Design: AWS EKS frontend → Azure AKS backend → Azure PostgreSQL

![Network diagram](network-diagram.png)

Editable source: [network-diagram.drawio](network-diagram.drawio). Open it in draw.io or diagrams.net. The numbers 1–9 and D1–D3 in the diagram match the steps below.

## 1. Context, goals and assumptions

| | |
|---|---|
| Frontend | Runs in **AWS EKS**, region `eu-north-1` (Stockholm) |
| Backend API | Runs in **Azure AKS**, region Sweden Central (Gävle) |
| Database | **Azure Database for PostgreSQL Flexible Server**, same Azure region |
| Goal | Secure, scalable connectivity with **no public endpoint** except one protected entry point for end users |

Assumptions. Each one changes the design if it turns out to be wrong.

1. **The frontend is server-side rendered or uses a backend-for-frontend (BFF) pattern.** Browsers only talk to CloudFront. Only frontend pods call the backend API, so the API needs no public endpoint. If the frontend is a pure SPA, its `/api/*` calls go through CloudFront to the frontend BFF and then take the same private path. The backend still gets no public endpoint.
2. **The two regions sit close together.** Stockholm and Sweden Central are about 5–10 ms apart. Every API call crosses clouds, so latency between them is a top design driver.
3. **Enterprise baseline.** Central IP address management (IPAM), a central security operations team / SIEM, and Entra ID as the identity provider. Other spokes and on-premises networks may join later.
4. **Only the backend talks to PostgreSQL.** The database is never reachable from AWS.

## 2. Topology

**Azure (hub and spoke).**
- **Hub VNet** (`10.100.0.0/22`) holds the shared connectivity services:
  - ExpressRoute gateway and VPN gateway, both in `GatewaySubnet`, zone-redundant SKUs.
  - **Azure Firewall Premium**, the single inspection and egress point.
  - **Azure DNS Private Resolver**.
  - A management subnet with self-hosted CI runners and Bastion.
- **Backend spoke VNet** (`10.101.0.0/20`), peered to the hub, holds:
  - A **private AKS** cluster: API server VNet integration, Azure CNI Overlay.
  - An internal load balancer and ingress controller.
  - A private-endpoint subnet for PostgreSQL.
- Adding spokes later (more teams, environments, data services) changes nothing in the existing ones.

**AWS (Transit Gateway hub).**
- The **Frontend VPC** (`10.200.0.0/16`) has only private subnets spread across 3 AZs:
  - EKS worker nodes.
  - The internal ALB.
  - The Route 53 Resolver endpoint.
  - VPC interface endpoints (ECR, STS, S3, CloudWatch Logs), so nodes reach AWS APIs without a NAT gateway.
- The VPC attaches to an **AWS Transit Gateway**, which is the AWS-side routing hub towards Azure and any future VPCs.
- **CloudFront with VPC origins** delivers user traffic to the internal ALB. CloudFront needs an internet gateway attached to the VPC for this, but no subnet routes to it and no workload has a public IP.

**Between the clouds.**
- **Primary:** a private interconnect through a cloud-exchange router (e.g. Megaport MCR or Equinix Fabric Cloud Router) in two diverse Stockholm sites. It carries an **AWS Direct Connect** hosted transit VIF to the Direct Connect Gateway / TGW and **Azure ExpressRoute** private peering.
- **Backup:** a **Site-to-Site IPsec VPN** between the TGW and the Azure VPN gateway, with 2 tunnels per side and BGP.

## 3. Address plan (CIDR)

| Range | Use | Routed between clouds? |
|---|---|---|
| `10.100.0.0/22` | Azure hub: `GatewaySubnet /27`, `AzureFirewallSubnet /26`, resolver inbound / outbound `/28`, mgmt `/26` | yes |
| `10.101.0.0/20` | Azure backend spoke: AKS nodes `/22`, AKS API `/28`, ingress `/24`, private endpoints `/24` | yes (ingress subnet only allowed through the firewall) |
| `100.65.0.0/16` | AKS pod CIDR (overlay) | **no**, traffic is SNAT'ed to the node IP |
| `172.20.0.0/16` | AKS service CIDR | **no**, cluster-local |
| `10.200.0.0/16` | AWS frontend VPC: nodes `3×/19`, ALB `/22`, resolver `/28`, endpoints `/24`, TGW attachments `3×/28` | yes |
| `100.64.0.0/16` | EKS pod IPs (VPC CNI custom networking, secondary CIDR) | **no**, traffic is SNAT'ed when it leaves the VPC |
| `10.100–10.103.0.0/16` | Reserved for future Azure spokes, so Azure advertises the summary `10.100.0.0/15` | |
| `10.200–10.207.0.0/16` | Reserved for future AWS VPCs | |

Rules:
- **Every routed range comes from central IPAM and never overlaps.** Overlaps between clouds are the most expensive mistake to fix later.
- **Pod ranges stay non-routable.** This saves RFC 1918 space and keeps per-pod routes out of BGP. The cost: Azure Firewall and NSG logs show node IPs, not pod IPs, so pod-level attribution comes from Kubernetes flow logs (Cilium/Hubble, VPC CNI) instead.
- **BGP advertises summaries only.** Azure sends `10.100.0.0/15` and AWS sends `10.200.0.0/16`, which keeps route tables small and below the route limits of ExpressRoute and the TGW.

## 4. Choosing the connectivity

| Option | Encryption | Bandwidth / SLA | Exposure | Cost | Verdict |
|---|---|---|---|---|---|
| Public endpoints + TLS (API exposed to the internet) | TLS | internet, no SLA | **public API** | lowest | ❌ breaks the "no public endpoint" requirement |
| **Site-to-Site IPsec VPN** (TGW ↔ Azure VPN GW) | IPsec | ~1.25 Gbps per AWS tunnel, ECMP possible; internet jitter | gateway public IPs only, no workload exposure | low (~hundreds of €/month) | ✅ **backup path**, and a valid phase-1 start |
| **Direct Connect + ExpressRoute through a cloud-exchange router** | none at L2/L3, so mTLS is needed at L7 | 1–10 Gbps, provider SLAs, stable latency | none | medium–high (ports + exchange + circuits) | ✅ **primary path** |
| Physical cross-connects in a colocation facility, own routers | MACsec possible | highest | none | highest, plus hardware operations | ❌ too heavy for one application |

**Decision:** use the private interconnect as the primary path and the IPsec VPN as an automatic BGP failover.
- **Why:** predictable latency for chatty API calls, no dependency on the internet, and it scales to more workloads.
- **Failover routing:** the VPN routes carry AS-path prepend in both directions, so the private path is preferred.
- **Phased rollout:** start with the VPN only while traffic stays below about 1 Gbps. Add the interconnect when the bandwidth or SLA needs it. Neither the routing design nor the IP plan changes.
- **Encryption:** the private interconnect is **not encrypted**, so **end-to-end mTLS** between frontend and backend is mandatory, whichever path carries the traffic.

## 5. Traffic flow (request path)

| # | Hop | Control |
|---|---|---|
| 1 | User → **CloudFront** (HTTPS) | AWS WAF managed rules, rate limiting, Shield; TLS 1.2+ |
| 2 | CloudFront → **internal ALB** through a **VPC origin** (private) | The ALB security group only allows the CloudFront managed prefix list |
| 3 | ALB → **frontend pod**. The pod calls `https://api.az.henkel.internal` and the name resolves to `10.101.4.10` (see DNS) | Security groups for pods; egress NetworkPolicy allows only the API destination |
| 4 | VPC route `10.100.0.0/15` → **Transit Gateway** | The TGW route table for the frontend VPC only knows the Azure summary |
| 5–6 | TGW → **Direct Connect Gateway** → cloud exchange (MCR) | BGP; failover to the VPN when the DX/ER BGP sessions drop |
| 7 | **ExpressRoute** private peering → ExpressRoute gateway in the Azure hub | The `GatewaySubnet` route table sends `10.101.0.0/20` to the **Azure Firewall** |
| 8 | Firewall → spoke (VNet peering) → **internal LB / ingress `10.101.4.10:443`** | Firewall rule: `10.200.0.0/16 → 10.101.4.10:443` only, IDPS on, everything else denied and logged. Ingress requires a **client certificate** (mTLS, private CA) |
| 9 | Backend pod → **PostgreSQL private endpoint `10.101.5.4:5432`** | NetworkPolicy allows the DB only from backend pods; TLS; **Entra ID token auth via Workload Identity** (no DB passwords) |

**Return path is symmetric.**
- The spoke route table sends `0.0.0.0/0` and `10.200.0.0/16` to the firewall, and BGP route propagation is **disabled** on the spoke. This avoids asymmetric routing, which stateful firewalls drop.
- Internet egress from AKS (image pulls, OS updates) also goes through the firewall, with an FQDN allow-list.
- Azure services are reached through private endpoints, not over the internet.

## 6. DNS flow

Namespaces: `aws.henkel.internal` (AWS) and `az.henkel.internal` (Azure). Each cloud is authoritative for its own namespace.

| Step | What happens |
|---|---|
| D1 | A frontend pod asks CoreDNS for `api.az.henkel.internal`. CoreDNS forwards to the VPC resolver (`.2`). A **Route 53 Resolver forwarding rule** for `az.henkel.internal` sends the query to the **outbound endpoint**. |
| D2 | The outbound endpoint forwards to the **Azure DNS Private Resolver inbound endpoint `10.100.2.4`** over the private interconnect, or over the VPN on failover. |
| D3 | The resolver answers from the **Private DNS zone** `az.henkel.internal` linked to the hub: `api → 10.101.4.10`. |

Inside Azure:
- The AKS VNets use Azure-provided DNS, with the hub and spoke linked to the Private DNS zones, so PostgreSQL resolves through `privatelink.postgres.database.azure.com` to the private endpoint `10.101.5.4`.
- Lookups for `aws.henkel.internal`, if ever needed, use a forwarding ruleset on the resolver **outbound endpoint** that points to a Route 53 inbound endpoint.

Points that matter in practice:
- Lower `ndots` in the frontend pods (e.g. `ndots: 2`), or call the API by its fully qualified name with a trailing dot. Otherwise Kubernetes search domains multiply every lookup across the interconnect.
- Run a resolver endpoint in at least 2 AZs on each side.

## 7. Security controls (defence in depth)

| Layer | Control |
|---|---|
| Edge | CloudFront is the **only** public entry: WAF (OWASP + bot rules), Shield, TLS 1.2+, geo / rate limits |
| No public exposure, enforced | Azure Policy: deny public IPs on NICs and LBs in spokes, deny `publicNetworkAccess` on PaaS. AWS SCPs: deny public subnets, public ALBs and EIPs in workload accounts. AKS and EKS **private API endpoints** |
| Network segmentation | Azure Firewall as the central allow-list (east-west and egress), NSGs per subnet, AWS security groups + security groups for pods, Kubernetes **default-deny NetworkPolicy** on both clusters |
| Encryption in transit | mTLS frontend ↔ backend (private CA, short-lived certificates, e.g. cert-manager + Key Vault / AWS Private CA); TLS to PostgreSQL; IPsec on the VPN path |
| Identity instead of secrets | EKS IRSA / Pod Identity and AKS Workload Identity; PostgreSQL with Entra ID auth; CI uses OIDC federation (as in Section 1) |
| Admin access | Private AKS API and database admin only from the hub management subnet (Bastion / self-hosted runners), Entra ID PIM, no SSH to nodes |
| Visibility | VPC Flow Logs, VNet flow logs, Azure Firewall logs, Route 53 Resolver query logs, all sent to the central SIEM. Alerts on BGP or tunnel state and on firewall deny spikes (Section 4) |

## 8. Scalability and resilience

- **Gateways:** zone-redundant ExpressRoute and VPN gateways (`*AZ` SKUs). The TGW is multi-AZ by design.
- **Links:** 2 diverse interconnect locations (2 × DX + 2 × ER circuits / VIFs), plus the VPN as a third path through BGP.
- **Workloads:** AKS and EKS nodes and both ingress tiers span 3 AZs. The cluster autoscaler and HPA scale with load. PostgreSQL runs zone-redundant HA, and read replicas can be added for read scale.
- **Growth:** new workloads become new spokes or VPCs attached to the existing hubs. Summarised BGP routes and reserved CIDR blocks mean no re-addressing. Bandwidth scales by upgrading VIF / circuit size or adding a gateway SKU.
- **Failure modes covered:**
  - One interconnect link fails → BGP moves to the second link.
  - The exchange fails entirely → the VPN takes over (higher latency, monitored).
  - One AZ fails → zone-redundant components keep running.
  - DNS forwarding fails → resolver endpoints run in 2 AZs on each side. The frontend also caches DNS with sensible TTLs.

## 9. How this relates to the Section 1 deployment

The running demo (`henkel-aks`) is deliberately much simpler, because of the free-tier budget. The README documents each gap:

| Target design | Demo today | Why |
|---|---|---|
| Private AKS, API server in the VNet | Public API server, protected by Entra ID + Azure RBAC | GitHub-hosted runners deploy from the internet |
| Internal LB + mTLS ingress | Public `LoadBalancer` on port 80 | Reviewers need a link to open |
| Hub and spoke with Azure Firewall | One VNet created by AKS | Azure Firewall Premium costs ~€1k+/month |
| Pod CIDR `100.65.0.0/16` | Pod CIDR `10.244.0.0/16`, service CIDR `10.20.0.0/16` | Defaults chosen before this design existed |

What carries over unchanged: Azure CNI Overlay, NetworkPolicy enforcement, Workload Identity / OIDC, and Entra ID-only cluster access.

## 10. Open questions for the stakeholders

1. Is the frontend SSR/BFF or a pure SPA? This decides whether the API can stay private (assumption 1).
2. Expected peak traffic between the clouds and the latency budget. These size the interconnect, and decide whether a VPN-only phase 1 is enough.
3. Does compliance require encryption at the network layer (IPsec/MACsec), or is L7 mTLS enough?
4. Is there an existing enterprise hub (Azure Virtual WAN or landing zone) and AWS network account to plug into, instead of building new hubs?
