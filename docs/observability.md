# Observability, SRE and Reliability Design

Scope: the Section 3 application. The frontend runs in AWS EKS, the backend API in Azure AKS, and the database is Azure PostgreSQL, all joined by a private interconnect. **The problem to solve:** there is no observability today, and users see **latency spikes and intermittent failures**.

Files:
- This document: the design.
- [alerts.yaml](alerts.yaml): recording and alerting rules.
- [alerts.test.yaml](alerts.test.yaml): unit tests for the rules, run in CI by [observability.yml](../.github/workflows/observability.yml) with `promtool check rules` and `promtool test rules`.

---

## 1. Goals

1. **See user pain first.** Measure what the user experiences at the edge and per service: request rate, errors and latency (RED).
2. **Find the cause fast.** One click from an alert to the right dashboard, then to the right trace and its logs, using shared correlation IDs.
3. **Page only for real user impact.** Paging uses SLO burn rates. Causes (saturation, a down link) raise warnings or tickets.
4. **Work across both clouds.** One telemetry standard (OpenTelemetry) and one place to query, with no dependency on cloud-specific APM.

## 2. Tool choice and architecture

**Stack:** OpenTelemetry (instrumentation and collection) + Prometheus/Mimir (metrics) + Loki (logs) + Tempo (traces) + Grafana (dashboards) + Alertmanager (alert routing).

| Decision | Why | Alternative and why not |
|---|---|---|
| **OpenTelemetry SDK + Collector** in both clusters | Vendor-neutral. One instrumentation for metrics, logs and traces. W3C `traceparent` propagation works across clouds. | Azure Monitor + CloudWatch X-Ray: two tools with two query languages, and traces would break at the cloud boundary. |
| **Self-hosted LGTM** (Loki, Grafana, Tempo, Mimir) in a dedicated *observability* spoke in Azure, with Azure Blob as the storage backend | Uses existing team skills. Cheap object storage. Telemetry stays on the private network. | Grafana Cloud or Datadog: less operational work, but higher cost at scale and telemetry leaves the network. **Good choice if the team is small.** |
| **Prometheus agent per cluster + local Alertmanager rules for cluster health** | Cluster-level alerts keep working even if the interconnect is down. | Only central evaluation: a network partition would hide its own alerts. |

```mermaid
flowchart LR
  subgraph AWS EKS
    FE[frontend pods<br/>OTel SDK] -->|OTLP| A1[OTel Collector<br/>DaemonSet agent]
    K1[kube-state-metrics<br/>node-exporter<br/>cAdvisor] --> A1
    YACE[CloudWatch exporter<br/>ALB, CloudFront, VPN, TGW] --> A1
    BB1[blackbox probes<br/>EKS -> Azure ingress] --> A1
  end
  subgraph Azure AKS backend
    BE[backend pods<br/>OTel SDK] -->|OTLP| A2[OTel Collector<br/>DaemonSet agent]
    K2[kube-state-metrics<br/>node-exporter<br/>cAdvisor] --> A2
    PGX[postgres_exporter +<br/>Azure Monitor exporter<br/>PG, Firewall, ExpressRoute] --> A2
  end
  A1 -->|OTLP gRPC + mTLS<br/>over private interconnect<br/>persistent queue| GW[OTel Collector gateway<br/>tail sampling, PII redaction]
  A2 -->|OTLP| GW
  subgraph Azure observability spoke
    GW --> M[(Mimir / Prometheus<br/>metrics)]
    GW --> L[(Loki<br/>logs)]
    GW --> T[(Tempo<br/>traces)]
    M & L & T --> G[Grafana]
    M --> AM[Alertmanager] --> P[PagerDuty / Teams]
  end
  EXT[External synthetic probe<br/>outside both clouds] --> M
```

How the pipeline behaves:
- **Collector agents** (DaemonSet) receive OTLP from the pods, collect node and Kubernetes metrics, and add Kubernetes metadata (`k8s.namespace`, `k8s.pod`, `cloud.provider`, `cloud.region`, `service.version`).
- **Interconnect outages:** the agents keep a **persistent sending queue**, so no telemetry is lost while the link is down.
- **The gateway collector** does tail sampling, PII redaction and routing to the backends.
- **External probe:** an external synthetic probe (e.g. Grafana Synthetic Monitoring or a small VM in another region) checks the public CloudFront URL. **This catches outages that internal probes cannot see.**

## 3. Metrics: the four golden signals

Instrument each hop, so a latency spike can be traced to a specific hop.

| Signal | Definition (PromQL / source) | Where measured |
|---|---|---|
| **Request rate** | `sum by (job) (rate(http_server_request_duration_seconds_count[5m]))` | CloudFront / ALB (CloudWatch), frontend, backend (OTel `http.server.request.duration`) |
| **Error rate** | 5xx ÷ all requests: `job:slo_availability_error_ratio:rate5m` (recording rule). Client-side errors too: `http_client_request_duration_seconds_count{error_type!=""}` on the frontend → backend call | Every service, plus the frontend's *client* view of the backend, which includes network failures the backend never sees |
| **Latency** | p50/p95/p99 from histograms: `histogram_quantile(0.95, sum by (job, le) (rate(http_server_request_duration_seconds_bucket[5m])))` | Edge, frontend server, **frontend → backend client span**, backend server, DB client (`db.client.operation.duration`) |
| **Saturation** | CPU throttling, memory working set ÷ limit, DB pool `used/max`, PostgreSQL connections / CPU / IOPS, Azure Firewall throughput and SNAT ports, ExpressRoute / VPN bandwidth utilisation, node pressure | cAdvisor, kube-state-metrics, OTel DB metrics, postgres_exporter, Azure Monitor and CloudWatch exporters |

**Key idea: latency budget by hop.** Look at three timings for the same request:
- the frontend's **client** duration for the backend call,
- the backend's **server** duration,
- the DB client duration.

If client minus server is large, the time went into the network: the interconnect, the firewall or DNS. If server minus DB is large, the backend code is slow. If the DB duration itself is large, the database is the problem. Showing these side by side is the fastest way to localise a spike.

Cardinality rules:
- Labels: `route` (templated, e.g. `/orders/{id}`), method and status class.
- **Never** user IDs, raw URLs or request IDs as labels. Those belong in logs and traces.

## 4. SLOs and error budget policy

| SLO (30-day rolling) | Target | Budget | SLI source |
|---|---|---|---|
| Availability (non-5xx at the backend API, and at the edge) | 99.9 % | 43 min/month | `job:slo_availability_error_ratio:*` |
| Latency (requests ≤ 500 ms) | 99 % | 1 % of requests | `job:slo_latency_error_ratio:*` (histogram bucket `le="0.5"`) |
| Synthetic availability (external probe) | 99.9 % | – | `probe_success` |

Error budget policy:
- **Budget > 50 %:** ship normally.
- **Budget < 25 %:** only reliability fixes and low-risk changes.
- **Budget exhausted:** freeze feature releases until the burn stops, and run a post-incident review.

The SLOs are reviewed quarterly with the product owner.

## 5. Dashboards

All three dashboards share the template variables `env`, `cloud` and `service`, and show **deployment annotations** from the CI pipeline. Many spikes start right after a deploy.

### 5.1 Executive service health (management KPIs)
Audience: management and product. Refreshed every 5 minutes, defaults to the last 30 days.
- **SLO attainment** for availability and latency (current vs target) as stat panels with traffic-light colours.
- **Error budget remaining** (%) and burn-down chart for the 30-day window.
- User-facing availability from the external probe, with a monthly uptime %.
- Request volume trend (week over week) and peak RPS.
- p95 latency trend (daily).
- Incidents: count, MTTA and MTTR (from PagerDuty), and minutes of SLO breach.
- Change health: deployments per week and change failure rate (deploys followed by a burn alert).

### 5.2 Application observability (on-call, developers)
Audience: engineers during an incident. Defaults to the last 6 hours.
- RED per service and **per route**: rate, 5xx / 4xx ratio, p50/p95/p99 heatmap.
- **Hop latency breakdown:** edge → frontend server → frontend→backend client → backend server → DB (stacked p95, see section 3).
- Dependency panel: DB operation duration and errors, DB pool `used/max` and wait time, external calls.
- **Exemplars** on latency panels: click a slow point to open its trace in Tempo.
- Logs panel from Loki filtered by the same `service` and `trace_id`, with error-log rate by `error.type`.
- Tempo service graph (RED between services, generated from spans).
- Runtime: Node.js event-loop lag, GC pause, heap. Pod restarts and OOM kills per version.

### 5.3 Infrastructure observability (platform team)
Audience: platform / SRE. Defaults to the last 24 hours.
- **Kubernetes (EKS and AKS):** node CPU / memory / disk, pressure conditions, pod restarts, pending pods, **CPU throttling per container**, HPA current vs desired replicas, cluster-autoscaler events.
- **Network:**
  - ExpressRoute and Direct Connect BGP state and throughput, VPN tunnel state.
  - Which path is active: DX/ER or VPN backup.
  - Cross-cloud probe latency (EKS → Azure ingress), packet drops.
  - Azure Firewall throughput, latency probe, SNAT port use and deny rate.
  - DNS resolver query volume and failures (Route 53 Resolver, Azure DNS Private Resolver).
- **PostgreSQL:** CPU, memory, IOPS and storage, connections vs `max_connections`, replication lag (HA standby), slow queries, deadlocks, locks.
- **Edge:** CloudFront / ALB 5xx, target response time, WAF blocked requests.

## 6. Logging

### Structure (JSON, one event per line, stdout)
```json
{
  "timestamp": "2026-11-28T21:26:51.123Z",
  "level": "error",
  "message": "order lookup failed",
  "service.name": "backend-api",
  "service.version": "b11724c",
  "deployment.environment": "prod",
  "cloud.provider": "azure",
  "k8s.namespace.name": "backend",
  "k8s.pod.name": "backend-api-7584d97446-hw44z",
  "trace_id": "4bf92f3577b34da6a3ce929d0e0e4736",
  "span_id": "00f067aa0ba902b7",
  "request_id": "f3c1d2e4-...",
  "http.request.method": "GET",
  "http.route": "/orders/{id}",
  "http.response.status_code": 503,
  "duration_ms": 1240,
  "error.type": "DbPoolTimeoutError",
  "error.message": "timeout acquiring connection after 1000 ms"
}
```

Requirements:
- **Field names follow OpenTelemetry semantic conventions**, so logs, metrics and traces join on the same keys.
- **Mandatory fields:** `timestamp` (UTC, ISO 8601), `level`, `message`, `service.name`, `service.version`, `trace_id`, `span_id`, `request_id`.
- **Levels:** `error` = needs attention, `warn` = degraded but handled, `info` = business or lifecycle events, `debug` = off in production and switchable at runtime.
- **No PII or secrets.** Tokens, passwords, emails and full IPs are removed at the source with logger redaction, and again in the collector gateway with the `redaction` / `transform` processors as a safety net.
- **Access logs:** one line per request at the ingress or ALB, with the same `request_id` and `trace_id`.

### Correlation IDs
1. A **CloudFront Function** sets `X-Request-ID` (a UUID) if the request has none, and logs it in the CloudFront access logs.
2. The frontend's OTel SDK starts the trace and propagates **W3C `traceparent`** and `X-Request-ID` on the call to the backend. The same headers cross the interconnect unchanged.
3. The backend continues the trace. Every log line carries `trace_id` / `span_id`, injected automatically by the OTel log bridge.
4. Grafana links them: **metric → exemplar → trace (Tempo) → logs (Loki, filtered by `trace_id`)**, and back. The `request_id` is returned to the client in a response header, so support can search for a user-reported failure.

### Loki labels (low cardinality only)
`cluster`, `namespace`, `service_name`, `level`, `env`. Everything else (trace ID, route, status) stays in the log body as structured metadata and is filtered at query time.

## 7. Traces

- Auto-instrumentation (OTel Node.js) for HTTP server, HTTP client, PostgreSQL client and DNS. Manual spans only around business-critical steps.
- **Tail sampling** in the gateway collector:
  - keep **100 % of traces with errors**,
  - keep **100 % slower than 500 ms** (exactly the spikes we hunt),
  - keep **10 % of the rest**.

  This keeps cost flat but never drops an interesting trace.
- Span metrics / service graph generated in Tempo. Exemplars link metrics to traces.

## 8. Retention

| Data | Hot (fast query) | Long-term | Why |
|---|---|---|---|
| Metrics, raw resolution | 15 days (Prometheus agent / Mimir) | 13 months, downsampled to 5 minutes (Mimir on Blob) | Year-over-year capacity planning and SLO reports |
| Application logs | 14 days (Loki) | 90 days in Blob cool tier | Most debugging happens within days. 90 days covers late incident reviews |
| Audit and security logs (Kubernetes audit, Azure Activity, CloudTrail, firewall, WAF) | 90 days in SIEM | **1 year**, immutable storage | Compliance and forensics |
| Traces | 7 days (Tempo) | – | Only useful for recent debugging. Sampling keeps the volume small |
| Alert and incident history | – | 2 years | Trend reviews (MTTR, noisy alerts) |

## 9. Playbook: latency spikes and intermittent failures

This works by hypothesis. Each check has a metric that confirms or rules it out, ordered from most to least likely for **this** architecture.

| # | Hypothesis | Confirm with | Typical fix |
|---|---|---|---|
| 1 | **CPU throttling** from tight CPU limits. Node.js pauses, and p99 spikes while CPU usage looks normal. | `PodCPUThrottlingHigh`, throttled-periods ratio | Raise or remove the CPU limit (keep requests), scale out with HPA |
| 2 | **DB connection pool exhaustion.** Requests wait for a connection, then time out (intermittent 5xx). | `db_client_connection_count{state="used"}` = max, rising pool wait time, `DbPoolTimeoutError` in logs | Fix slow queries and connection leaks, tune the pool size, add PgBouncer |
| 3 | **Network path change:** interconnect BGP flap and failover to the VPN, adding 20–50 ms and some resets | `InterconnectBGPDown`, `CrossCloudLatencyDegraded`; frontend client span ≫ backend server span | Fix or replace the circuit. Tune BGP timers (BFD). Make sure retries are idempotent |
| 4 | **DNS:** `ndots:5` search-domain lookups crossing clouds, resolver throttling | DNS spans in traces, resolver query logs, CoreDNS latency | `ndots: 2` / FQDN with a trailing dot, NodeLocal DNSCache |
| 5 | **Azure Firewall / SNAT saturation** at peaks | Firewall throughput, latency probe, SNAT port metrics | Scale the firewall, use more public IPs for SNAT, put private endpoints where possible |
| 6 | **Pod restarts / rollouts** (OOMKilled, failing liveness probes, deploys without graceful shutdown) | `PodCrashLooping`, deployment annotations line up with spikes | Fix memory limits, use readiness ≠ liveness, handle SIGTERM (already done in the demo app) |
| 7 | **Noisy neighbour / node pressure** | Node CPU steal, disk pressure, evictions | Separate system and user node pools, set resource requests correctly |
| 8 | **Slow queries / locks** in PostgreSQL | DB client span duration, `pg_stat_statements`, lock waits | Add indexes, fix queries, move reads to a replica |

How to run it:
1. On the Application dashboard, check which **hop** gets slower, and whether the problem is in one route, one pod, one AZ or one cloud.
2. Open an **exemplar trace** from the spike.
3. Read that trace's **logs**.
4. Check the **saturation** panels for the matching component.
5. Check for a **deploy annotation** at the same time.

Record the finding in the incident review, and add an alert or dashboard panel if it was missing.

## 10. Alerts

Full rules: [alerts.yaml](alerts.yaml). Behaviour is proven by [alerts.test.yaml](alerts.test.yaml):
- 5 % errors pages.
- A healthy service stays quiet, and its SLI shows `0`, not "no data".
- 0.2 % errors does **not** page.
- A failed probe pages after 2 minutes.

| Area | Alert | Condition | Severity |
|---|---|---|---|
| Availability | `AvailabilityErrorBudgetBurnFast` | burn > 14.4× (1 h & 5 m) or > 6× (6 h & 30 m) | **page** |
| | `AvailabilityErrorBudgetBurnSlow` | burn > 3× (1 d & 2 h) or > 1× (3 d & 6 h) | ticket |
| | `EndpointDown` | synthetic probe fails for 2 minutes | **page** |
| | `TargetDown` | < 50 % of scrape targets up | warning |
| Latency | `LatencyErrorBudgetBurnFast` / `Slow` | same burn windows on the "> 500 ms" ratio | **page** / ticket |
| | `LatencyP95High` | p95 > 1 s for 10 minutes | warning |
| | `CrossCloudLatencyDegraded` | EKS → Azure probe > 50 ms for 10 minutes | warning |
| Error rate | `HighErrorRate` | 5xx > 5 % for 5 minutes (with traffic > 1 rps) | warning |
| Saturation | `PodCPUThrottlingHigh`, `DBConnectionPoolSaturated`, `PostgresConnectionsHigh`, `PodCrashLooping` | see the rules | warning |
| Connectivity | `InterconnectBGPDown`, `VPNBackupTunnelDown` | BGP < 100 %, tunnel down | warning / ticket |
| Security / hygiene | `TLSCertificateExpiringSoon` | < 14 days | ticket |

**Why multi-window burn rates?**
- **Fast detection:** a total outage pages within about 2 minutes.
- **Fast recovery:** the short window (5 minutes) clears the alert soon after the problem stops.
- **No paging for blips:** a 0.2 % error rate never wakes anyone up.

Plain thresholds such as "error rate > 1 %" either page too much or too late.

### Routing (Alertmanager)
```yaml
route:
  receiver: teams-platform          # default: chat channel
  group_by: [alertname, job, cloud]
  routes:
    - matchers: [severity="page"]
      receiver: pagerduty-oncall    # 24/7 on-call
    - matchers: [severity="ticket"]
      receiver: jira-sre            # next working day
inhibit_rules:
  # When the interconnect is down, do not also page for every backend symptom on the frontend
  - source_matchers: [alertname="InterconnectBGPDown"]
    target_matchers: [alertname="CrossCloudLatencyDegraded"]
    equal: [env]
  - source_matchers: [alertname="EndpointDown"]
    target_matchers: [alertname=~"HighErrorRate|LatencyP95High"]
    equal: [env]
```

Alert hygiene:
- **Runbook link:** every alert has a `runbook_url`.
- **Pages are actionable:** each page needs a human action. Any page that turns out not to be actionable is fixed or downgraded in the weekly review.
- **Tested:** the rules are unit-tested in CI.

## 11. Rollout plan

| Phase | Scope | Outcome |
|---|---|---|
| 1 (week 1) | kube-prometheus-stack + blackbox probes (internal and external) + Grafana; SLO recording rules | Basic availability alerts and infrastructure dashboard |
| 2 (weeks 2–3) | OTel SDK in frontend and backend, collectors, Tempo + Loki, JSON logging with trace IDs | Application dashboard, exemplars, end-to-end traces across clouds |
| 3 (week 4) | Burn-rate paging, Alertmanager routing, runbooks, executive dashboard | Paging moves from "something is broken" to "users are affected" |
| 4 (ongoing) | Error budget reviews, alert noise reviews, game days (fail over the interconnect on purpose) | Proven alerts and a reliability backlog |

## 12. Tradeoffs and limitations

- **Self-hosted LGTM costs operations time** (upgrades, capacity, storage). That cost is accepted for neutrality between the clouds and lower data cost. A managed service is the better choice for a small team.
- **Not deployed on the demo cluster.** The single free-tier node already has 94 % of its CPU requested by system pods (see README, problem 5). A full LGTM stack would not fit. The design is validated through the tested rule file, not a running stack. Azure Managed Prometheus/Grafana were tried briefly, then removed: they cost about $60/month and were not in Terraform.
- **Tail sampling needs a stateful gateway.** All spans of a trace must reach the same gateway instance, which needs a load-balancing exporter in the agents.
- **Metric names** for cloud sources (`expressroute_bgp_availability_percent`, `aws_vpn_tunnel_state`) depend on the exporter's relabelling configuration, which must be set to match these rules.
- **SLO targets (99.9 % / 500 ms) are starting points.** They must be agreed with the product owner, based on a few weeks of baseline data.
