# Network Design: AWS Frontend, Azure Backend, Azure PostgreSQL

![Network diagram](network-diagram.png)

The editable version is in [network-diagram.drawio](network-diagram.drawio). The numbers in the diagram (1–9 for the request, D1–D3 for DNS) match the steps below.

## The setup and my assumptions

The application has three parts:
- a frontend on AWS EKS in Stockholm (`eu-north-1`),
- a backend API on Azure AKS in Sweden Central,
- a PostgreSQL Flexible Server, also in Azure.

The goal is that nothing except the website itself is reachable from the internet.

I assumed the following:
- **The frontend does the API calls itself.** It renders on the server or acts as a backend-for-frontend, so the user's browser never talks to the API directly. That is what makes a private API possible. If the frontend turns out to be a pure single-page app, I'd route its `/api` calls through CloudFront to the frontend, so the API still stays private.
- **The two regions are close (about 5–10 ms apart).** Every API call crosses clouds, so the latency between them matters.
- **The company has a central IP plan** and a security team that collects logs.
- **Only the backend talks to the database.** AWS never needs to reach it.

## Topology

**Azure** uses a classic hub and spoke:
- The **hub VNet** holds the shared network services: the ExpressRoute and VPN gateways, Azure Firewall, and the DNS Private Resolver.
- The **backend spoke VNet** holds the private AKS cluster, an internal load balancer for the API, and a private endpoint for PostgreSQL.
- New applications later get their own spokes and reuse the hub.

**AWS** mirrors that idea:
- The **frontend VPC** has only private subnets: EKS nodes, an internal ALB, a Route 53 Resolver endpoint, and VPC endpoints so the nodes can reach ECR and S3 without internet access.
- The VPC connects to a **Transit Gateway**, which is the AWS side's routing hub.
- Users come in through **CloudFront**, which reaches the internal ALB through a private VPC origin. No workload has a public IP.

**Between the clouds** I use two paths:
- **Primary:** a private interconnect. AWS Direct Connect and Azure ExpressRoute both terminate on a cloud-exchange router (Megaport or Equinix) in Stockholm, in two locations for redundancy.
- **Backup:** a site-to-site IPsec VPN between the Transit Gateway and the Azure VPN gateway.

## IP address plan

| Range | Used for | Routed between clouds? |
|---|---|---|
| `10.100.0.0/22` | Azure hub: gateways, firewall, DNS resolver, management | yes |
| `10.101.0.0/20` | Azure backend spoke: AKS nodes, ingress, private endpoints | yes, but the firewall only allows the ingress IP |
| `100.65.0.0/16` | AKS pods (overlay) | no, pods are NATed to the node IP |
| `172.20.0.0/16` | AKS services | no, only inside the cluster |
| `10.200.0.0/16` | AWS frontend VPC | yes |
| `100.64.0.0/16` | EKS pods (secondary CIDR) | no, NATed when leaving the VPC |

The main rules:
- **No overlaps.** Every range that crosses clouds comes from one central plan. Overlapping ranges between clouds are very painful to fix later.
- **Pod ranges stay private.** Pods use ranges that are never routed between clouds, which saves IP space and keeps the routing simple.
- **Only summaries in BGP.** Each side advertises one summary route: Azure sends `10.100.0.0/15` and AWS sends `10.200.0.0/16`. I also reserved the next few blocks on both sides for growth.

## Why a private interconnect with a VPN backup

| Option | Good | Bad | Decision |
|---|---|---|---|
| Expose the API publicly with TLS | cheapest, simplest | breaks the "no public endpoint" rule | no |
| Site-to-site IPsec VPN | encrypted, cheap, quick to set up | runs over the internet, so latency varies; about 1.25 Gbps per tunnel | backup, and a fine first phase |
| Direct Connect + ExpressRoute through a cloud exchange | private, stable latency, scales to 10 Gbps, has SLAs | costs more; the link itself isn't encrypted | primary |

**My choice:** the interconnect is the primary path, because the frontend calls the API on every page and needs steady latency.
- **Failover:** the VPN is the automatic backup. Its routes are made less attractive with BGP AS-path prepending, so traffic only uses it if the interconnect is down.
- **Phasing:** if traffic is small at first, it's fine to start with only the VPN and add the interconnect later. The IP plan and routing don't change.
- **Encryption:** the interconnect isn't encrypted, so I require mutual TLS between the frontend and the backend whichever path is in use.

## Traffic flow

1. A user opens the site. **CloudFront** terminates HTTPS, and AWS WAF and Shield filter bad traffic.
2. CloudFront forwards to the **internal ALB** through a private VPC origin. The ALB only accepts traffic from CloudFront.
3. A **frontend pod** handles the request and calls `https://api.az.henkel.internal`.
4. That name resolves to `10.101.4.10` (see DNS below). The VPC route sends Azure traffic to the **Transit Gateway**.
5. The Transit Gateway sends it to the **Direct Connect Gateway**, or to the VPN if the interconnect is down.
6. The traffic crosses the **cloud exchange** to ExpressRoute.
7. It arrives at the **ExpressRoute gateway** in the Azure hub. A route table on the gateway subnet forces it through **Azure Firewall**.
8. The firewall only allows `10.200.0.0/16` to reach `10.101.4.10:443`. Everything else is dropped and logged. Allowed traffic goes over VNet peering to the **internal load balancer and ingress**, which checks the client certificate.
9. A **backend pod** queries PostgreSQL through its **private endpoint** `10.101.5.4`. It logs in with its Entra ID workload identity, so there is no database password.

Responses take the same way back. The spoke's route table sends everything through the firewall, so the path stays symmetric. Asymmetric routing is the classic way to break a stateful firewall. Internet access from AKS, such as pulling images, also goes through the firewall with an allow-list of domains.

## DNS flow

Each cloud owns its own private zone: `aws.henkel.internal` and `az.henkel.internal`.

- **D1:** the frontend pod looks up `api.az.henkel.internal`. A Route 53 Resolver rule says that `az.henkel.internal` lives in Azure and sends the query to the outbound resolver endpoint.
- **D2:** the outbound endpoint forwards the query over the interconnect to the Azure DNS Private Resolver's inbound endpoint `10.100.2.4`.
- **D3:** the resolver answers from the Azure Private DNS zone: `api → 10.101.4.10`.

Inside Azure, PostgreSQL resolves through the `privatelink.postgres.database.azure.com` zone, so the backend always gets the private IP.

One practical detail: Kubernetes' default `ndots: 5` makes pods try several search domains before the real name. Each of those lookups would cross clouds, so I set `ndots: 2` in the frontend pods, or use a fully qualified name.

## Security controls

- **One public door.** CloudFront with WAF and Shield is the only internet-facing endpoint. Everything else has private IPs only.
- **Enforced, not just agreed.**
  - Azure Policy blocks public IPs and public access on PaaS services.
  - AWS service control policies (SCPs) block public subnets and public load balancers.
  - The AKS and EKS API servers are private.
- **Least-privilege network.**
  - Azure Firewall acts as a central allow-list, with network security groups (NSGs) on subnets.
  - AWS security groups, including security groups for pods.
  - Default-deny NetworkPolicies inside both clusters.
- **Encryption.** Mutual TLS between frontend and backend with certificates from a private CA, TLS to PostgreSQL, and IPsec on the VPN path.
- **No secrets.** Pods use workload identities in both clouds, and the database uses Entra ID login. CI uses OIDC, as in Section 1.
- **Admin access** goes only through Bastion or self-hosted runners in the hub's management subnet, with Entra ID Privileged Identity Management (PIM).
- **Logging.** Flow logs, firewall logs and DNS query logs from both clouds go to the central SIEM.

## Scaling and resilience

- **Gateways:** both sides use zone-redundant gateways.
- **Links:** there are two interconnect links plus the VPN, so one failure doesn't take the app down.
- **Workloads:** both clusters spread across three availability zones and autoscale. PostgreSQL runs with zone-redundant HA.
- **Growth:** more applications become new spokes or VPCs. The reserved IP blocks and summary routes mean nothing needs to be renumbered.

## Compared to the demo from Section 1

The running demo on the free tier is much simpler, on purpose:
- its API server is public,
- the app is exposed through a public load balancer,
- there's no hub or firewall (Azure Firewall alone costs well over €1,000 a month).

What it does share with this design: Azure CNI Overlay, NetworkPolicies, OIDC instead of secrets, and Entra ID-only access to the cluster. The README lists the gaps.

## Open questions

I'd want answers to these before building it:
- Is the frontend server-rendered, or a single-page app?
- How much traffic flows between the clouds at peak?
- Is mutual TLS enough for compliance, or do they require encryption on the link itself?
- Is there already an Azure landing zone or AWS network account to connect to?
