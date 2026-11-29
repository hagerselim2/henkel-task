# Observability and Reliability

This covers the application from Section 3: a frontend on AWS EKS, a backend on Azure AKS and PostgreSQL in Azure. Right now there's no observability, and users see **latency spikes and random failures**. Below is how I would set up monitoring so we can see those problems, find the cause quickly, and get alerted only when users are actually affected.

The alert rules are in [alerts.yaml](alerts.yaml) and the tests for them are in [alerts.test.yaml](alerts.test.yaml). Both pass `promtool check rules` and `promtool test rules`; the output is in [alerts-promtool-output.txt](alerts-promtool-output.txt). CI runs the same checks in [observability.yml](../.github/workflows/observability.yml).

## Tools and how they fit together

I picked the stack I know best and that works the same way in both clouds:

- **OpenTelemetry** in the apps, for metrics, traces and logs, plus an OpenTelemetry Collector in each cluster.
- **Prometheus** for metrics. **Mimir** adds long-term storage.
- **Loki** for logs.
- **Tempo** for traces.
- **Grafana** for dashboards.
- **Alertmanager** for routing alerts.

Why not each cloud's own tool, such as Azure Monitor and CloudWatch? We'd end up with two tools, two query languages and broken traces at the cloud boundary. OpenTelemetry passes the trace context along with every request, so one trace can follow a user request from CloudFront all the way to PostgreSQL.

```mermaid
flowchart LR
  subgraph AWS EKS
    FE[frontend pods] --> A1[OTel Collector]
    X1[kube-state-metrics, node-exporter,<br/>CloudWatch exporter, probes] --> A1
  end
  subgraph Azure AKS
    BE[backend pods] --> A2[OTel Collector]
    X2[kube-state-metrics, node-exporter,<br/>postgres_exporter, Azure exporter] --> A2
  end
  A1 -- private interconnect --> GW[Central collector]
  A2 --> GW
  GW --> M[(Prometheus / Mimir)]
  GW --> L[(Loki)]
  GW --> T[(Tempo)]
  M & L & T --> G[Grafana]
  M --> AM[Alertmanager] --> P[PagerDuty / Teams]
```

How it fits together:
- **Where the backend runs:** the central storage sits in a separate observability VNet in Azure, with Azure Blob as cheap storage.
- **What each cluster runs:** its own collector, which adds Kubernetes and cloud labels to everything.
- **If the link between the clouds goes down:** each collector buffers data to disk, so nothing is lost. Each cluster also keeps evaluating its own basic health alerts, so a network problem can't hide its own alerts.
- **Outside view:** one probe runs from outside both clouds and checks the public website, so we notice outages that internal probes can't see.

I chose to self-host. That's more work than a managed service such as Grafana Cloud or Datadog, but it's cheaper at scale and the data stays on the private network. For a small team I'd honestly go with a managed service.

## Installing it with Helm

I install every component with the official community Helm charts. Each chart's values file lives in Git, the chart versions are pinned, and every install uses `helm upgrade --install`. That makes each step safe to re-run: it installs the first time and upgrades after that.

**Which chart goes where**

| Chart | Repo | Installed in | What it gives us |
|---|---|---|---|
| `kube-prometheus-stack` | prometheus-community | every cluster | Prometheus Operator, Prometheus, Alertmanager, kube-state-metrics, node-exporter. Grafana is enabled only in the central cluster |
| `opentelemetry-collector` | open-telemetry | every cluster as a DaemonSet (agent), central cluster as a Deployment (gateway) | receives OTLP from the apps and forwards it to the backends |
| `opentelemetry-operator` | open-telemetry | every cluster | auto-instrumentation for the Node.js pods through one annotation |
| `prometheus-blackbox-exporter` | prometheus-community | EKS, AKS and an external location | synthetic `/health` and cross-cloud probes |
| `prometheus-postgres-exporter` | prometheus-community | AKS | PostgreSQL metrics |
| `mimir-distributed` | grafana | central cluster | long-term metrics on Azure Blob |
| `loki` | grafana | central cluster | logs on Azure Blob |
| `tempo-distributed` | grafana | central cluster | traces on Azure Blob |

**Steps**

1. Add the chart repositories:
   ```bash
   helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
   helm repo add grafana https://grafana.github.io/helm-charts
   helm repo add open-telemetry https://open-telemetry.github.io/opentelemetry-helm-charts
   helm repo update
   ```

2. Install the central backends first (central cluster, namespace `observability`). Storage uses Azure Blob through Workload Identity, so no storage keys go into the values files:
   ```bash
   helm upgrade --install mimir grafana/mimir-distributed -n observability --create-namespace -f values/mimir.yaml --version <pinned>
   helm upgrade --install loki  grafana/loki              -n observability -f values/loki.yaml  --version <pinned>
   helm upgrade --install tempo grafana/tempo-distributed -n observability -f values/tempo.yaml --version <pinned>
   ```

3. Install the monitoring stack in every cluster (namespace `monitoring`). The same chart is used everywhere, with a small values file per cluster:
   ```bash
   helm upgrade --install kps prometheus-community/kube-prometheus-stack -n monitoring --create-namespace \
     -f values/kps-common.yaml -f values/kps-<cluster>.yaml --version <pinned>
   ```
   - In EKS and AKS, Prometheus sends its data to Mimir with `remote_write` and keeps evaluating the local cluster health alerts.
   - In the central cluster, Grafana is enabled, with Mimir, Loki and Tempo set up as data sources in the values file.

4. Install the OpenTelemetry collectors and the operator:
   ```bash
   helm upgrade --install otel-agent open-telemetry/opentelemetry-collector -n monitoring \
     --set mode=daemonset -f values/otel-agent.yaml --version <pinned>
   helm upgrade --install otel-operator open-telemetry/opentelemetry-operator -n monitoring \
     -f values/otel-operator.yaml --version <pinned>
   # central cluster only:
   helm upgrade --install otel-gateway open-telemetry/opentelemetry-collector -n observability \
     --set mode=deployment -f values/otel-gateway.yaml --version <pinned>
   ```

5. Install the exporters:
   ```bash
   helm upgrade --install blackbox prometheus-community/prometheus-blackbox-exporter -n monitoring -f values/blackbox.yaml --version <pinned>
   helm upgrade --install pg-exporter prometheus-community/prometheus-postgres-exporter -n monitoring -f values/pg-exporter.yaml --version <pinned>   # AKS only
   ```

6. Load the alert rules. [alerts.yaml](alerts.yaml) goes into the `kube-prometheus-stack` values under `additionalPrometheusRulesMap`. The Prometheus Operator then turns it into a `PrometheusRule`, so the rules are deployed and versioned like everything else.

7. Instrument the apps. One annotation on the frontend and backend Deployments turns on Node.js auto-instrumentation:
   ```yaml
   instrumentation.opentelemetry.io/inject-nodejs: "monitoring/default"
   ```

8. Check it works:
   - `helm list -A` shows every release as `deployed`.
   - All targets are `UP` in Prometheus.
   - The three dashboards show data, and a test request appears in Tempo with its logs in Loki.

Later, the same charts and values files can be handed to Argo CD or Flux, so the installs happen through GitOps instead of by hand. Nothing in the steps changes.

## The four metrics I care about

| Signal | What I measure | Where |
|---|---|---|
| **Request rate** | requests per second per service and route | CloudFront/ALB, frontend, backend |
| **Error rate** | share of requests returning 5xx, plus failed calls from the frontend to the backend (these include network errors the backend never sees) | every service |
| **Latency** | p50, p95 and p99 from histograms | CloudFront/ALB, frontend, the frontend → backend call, backend, database queries |
| **Saturation** | CPU throttling, memory vs limit, DB connection pool usage, PostgreSQL connections and CPU, firewall throughput, interconnect bandwidth | Kubernetes, the database, the network |

The most useful trick for latency spikes is to **measure the same request at each hop**:
- **Frontend waits much longer than the backend took?** The time went into the network: the interconnect, the firewall or DNS.
- **Backend is slow, but the database is fast?** The problem is in the backend code.
- **The database itself is slow?** Look at queries and locks.

I put these timings next to each other on the application dashboard.

One rule for metrics: no user IDs, full URLs or request IDs as labels. They blow up the number of time series. That kind of detail belongs in logs and traces.

## SLOs

| What | Target (30 days) | Error budget |
|---|---|---|
| Availability: requests that don't fail with 5xx | 99.9 % | 0.1 % of requests may fail |
| Latency: requests faster than 500 ms | 99 % | 1 % of requests may be slower |

Both SLOs count requests, not minutes, so a short outage at night uses less budget than the same outage at peak traffic.

These targets are a starting point. I'd agree the real numbers with the product owner after a few weeks of data.

When the error budget runs low:
- **Below 25 %:** we only ship fixes and low-risk changes.
- **Used up:** we pause feature releases until things are stable again.

## Dashboards

All three dashboards can be filtered by environment, cloud and service. They also show markers for each deployment, because many spikes start right after a release.

**1. Service health (for management)**
- Are we meeting the SLOs? Shown as simple green, amber or red tiles.
- How much error budget is left this month.
- Uptime as measured from outside.
- Traffic trend week over week.
- Latency trend.
- Number of incidents, and how long they took to fix.
- Deployments per week, and how many caused problems.

**2. Application (for engineers on call)**
- Request rate, errors and latency per service and per route.
- The hop-by-hop latency breakdown described above.
- Database query time, errors and connection pool usage.
- Clicking a slow point on a latency graph opens an example trace of that request in Tempo.
- The logs for the same service and trace in Loki.
- A service map built from the traces.
- Node.js runtime health: event loop delay, garbage collection, memory, pod restarts.

**3. Infrastructure (for the platform team)**
- **Kubernetes in both clusters:**
  - node CPU, memory and disk,
  - pod restarts and pending pods,
  - CPU throttling per container,
  - autoscaler activity.
- **Network:**
  - interconnect and VPN status, including which path is active right now,
  - cross-cloud latency from a probe,
  - firewall throughput and dropped connections,
  - DNS errors.
- **PostgreSQL:** CPU, storage, connections, replication lag, slow queries and locks.
- **Edge:** CloudFront and ALB errors, and requests blocked by the WAF.

## Logging

Every service logs **JSON to stdout, one event per line**:

```json
{
  "timestamp": "2026-11-28T21:26:51.123Z",
  "level": "error",
  "message": "order lookup failed",
  "service.name": "backend-api",
  "service.version": "b11724c",
  "deployment.environment": "prod",
  "trace_id": "4bf92f3577b34da6a3ce929d0e0e4736",
  "span_id": "00f067aa0ba902b7",
  "request_id": "f3c1d2e4-7b1a-4c55-9d1e-2a4c6f0b8e91",
  "http.route": "/orders/{id}",
  "http.response.status_code": 503,
  "duration_ms": 1240,
  "error.type": "DbPoolTimeoutError"
}
```

The rules:
- **Required fields:** every line has a timestamp in UTC, level, message, service name and version, `trace_id`, `span_id` and `request_id`.
- **Field names** follow the OpenTelemetry naming, so logs, metrics and traces can be joined on the same fields.
- **Log levels:**
  - `error`: someone should look at it.
  - `warn`: something degraded but we handled it.
  - `info`: normal events.
  - `debug`: off in production.
- **No personal data or secrets.** The app masks them, and the collector removes anything that slips through.
- **Loki labels:** only a few fixed labels (cluster, namespace, service, level, environment). Trace IDs and routes stay inside the log line; otherwise Loki gets slow and expensive.

**How a request is followed end to end:**
1. A small CloudFront Function on viewer requests creates an `X-Request-ID` header (a UUID) if the request doesn't have one. CloudFront doesn't do this by itself.
2. The frontend starts a trace and passes `traceparent` and `X-Request-ID` to the backend.
3. The backend continues the same trace, and every log line includes the trace ID.
4. In Grafana I can go from a latency graph to a trace, and from the trace to its logs.

We also return the request ID to the client. When a user reports an error, support can search for exactly that request.

## Traces

- **Instrumentation:** OpenTelemetry auto-instrumentation covers HTTP calls, database queries and DNS. Manual spans only for important business steps.
- **Sampling** happens centrally, after a trace is complete:
  - **all** traces with an error,
  - **all** traces slower than 500 ms,
  - **10 %** of everything else.

  This keeps the cost low without losing the traces we actually need for spikes and failures.

## Retention

| Data | Kept for | Why |
|---|---|---|
| Metrics | 15 days at full detail, 13 months at 5-minute resolution | debugging now, capacity planning and yearly comparison later |
| Application logs | 14 days searchable, 90 days archived | most debugging happens within days |
| Audit and security logs | 1 year in Azure Blob Storage with a time-based immutability (WORM) policy, so nobody can change or delete them early | compliance and investigations |
| Traces | 7 days | only useful for recent problems |

## How I'd hunt the latency spikes and random failures

For this setup, these are the usual suspects, roughly from most to least likely:

1. **CPU throttling.** Tight CPU limits make Node.js pause, even when average CPU looks fine. Check the throttling metric. Fix it by raising the limit or adding replicas.
2. **Database connection pool full.** Requests wait for a connection and then time out. Check pool usage and look for timeout errors in the logs. Fix slow queries or leaks, tune the pool, or add PgBouncer.
3. **Interconnect failover.** If a link drops, traffic moves to the VPN and every call gets 20–50 ms slower. Check the BGP status and the cross-cloud latency probe.
4. **DNS.** With `ndots: 5`, Kubernetes tries several names before the real one, and here each try crosses clouds. Check DNS time in traces. Fix with `ndots: 2` or a DNS cache on each node.
5. **Firewall limits** at peak times. Check firewall throughput and dropped connections.
6. **Pods restarting** after running out of memory, failing probes or a bad deploy. Check restarts and whether the spikes line up with deployments.
7. **Slow queries or locks** in PostgreSQL. Check query times and lock waits.

When a spike happens:
1. Open the application dashboard and find which hop got slower, and whether it's one route, one pod or one cloud.
2. Click into an example trace.
3. Read its logs.
4. Check saturation for that component, and whether something was deployed at the same time.

Afterwards, if an alert or graph was missing, we add it.

## Alerts

I only want to page people when users are actually affected. Causes like high CPU or a failed link create warnings or tickets instead.

For the SLOs I use **burn-rate alerts**. They fire when the error budget is being used up much faster than normal:
- **Total outage:** pages within about 2 minutes.
- **Small error rate** (for example 0.2 %): never pages, but creates a ticket if it keeps going for days.
- **Recovery:** the alert clears quickly once the problem is fixed.

A plain threshold like "error rate > 1 %" either pages too often or too late.

| Area | Alert | When | Severity |
|---|---|---|---|
| Availability | `AvailabilityErrorBudgetBurnFast` | errors use the budget 14× faster than allowed (1 h) or 6× (6 h) | page |
| | `AvailabilityErrorBudgetBurnSlow` | 3× over a day, or 1× over 3 days | ticket |
| | `EndpointDown` | the external probe fails for 2 minutes | page |
| | `TargetDown` | more than half the pods can't be scraped | warning |
| Latency | `LatencyErrorBudgetBurnFast` / `Slow` | too many requests slower than 500 ms, same logic as above | page / ticket |
| | `LatencyP95High` | p95 above 1 second for 10 minutes | warning |
| | `CrossCloudLatencyDegraded` | AWS → Azure probe above 50 ms (probably on the VPN backup) | warning |
| Errors | `HighErrorRate` | more than 5 % errors for 5 minutes | warning |
| Saturation | CPU throttling, DB pool full, PostgreSQL connections, crash-looping pods | see `alerts.yaml` | warning |
| Network | `InterconnectBGPDown`, `VPNBackupTunnelDown` | a link or tunnel is down | warning / ticket |
| Other | `TLSCertificateExpiringSoon` | less than 14 days left | ticket |

**Routing:**
- **Pages** go to the on-call person through PagerDuty.
- **Warnings** go to a Teams channel.
- **Tickets** go to Jira for the next working day.
- **No duplicate pages:** if the interconnect is down, we don't also page for the latency alerts it causes.
- **Runbook link:** every alert has one.

```yaml
route:
  receiver: teams-platform
  group_by: [alertname, job, cloud]
  routes:
    - matchers: [severity="page"]
      receiver: pagerduty-oncall
    - matchers: [severity="ticket"]
      receiver: jira-sre
inhibit_rules:
  - source_matchers: [alertname="InterconnectBGPDown"]
    target_matchers: [alertname="CrossCloudLatencyDegraded"]
    equal: [env]
  - source_matchers: [alertname="EndpointDown"]
    target_matchers: [alertname=~"HighErrorRate|LatencyP95High"]
    equal: [env]
```

The tests in `alerts.test.yaml` prove four behaviours:
- 5 % errors pages.
- A healthy service stays quiet.
- 0.2 % errors does not page.
- A failing probe pages after 2 minutes.

## Rollout

1. **Week 1:** Prometheus, Grafana and external probes. Basic availability alerts.
2. **Weeks 2–3:** OpenTelemetry in both apps, Loki and Tempo, JSON logs with trace IDs.
3. **Week 4:** burn-rate paging, routing, runbooks and the management dashboard.
4. **After that:** monthly SLO reviews, cleaning up noisy alerts, and practice failovers of the interconnect.

## Tradeoffs and limits

- **Running the stack ourselves takes effort:** upgrades, storage and scaling. I accept that for the cross-cloud setup, but a managed service is a valid alternative.
- **None of this runs on the demo cluster.** The free-tier node is already almost full, with 94 % of its CPU reserved by system pods. So I proved the alert logic with tests instead of a live stack.
- **Some cloud metric names** (ExpressRoute BGP, VPN tunnel state) depend on how the exporters are configured. The exporters need to be set up to match the names in `alerts.yaml`.
- **The SLO numbers are my starting guess.** They need to be confirmed with real traffic data.
