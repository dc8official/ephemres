# Ephemres SLA Calculation & Availability Methodology

This document outlines the mathematical principles, state machine transitions, and outage neutralization formulas used by Ephemres to calculate Service Level Agreement (SLA) uptime.

---

## 1. High-Precision Polling Architecture
Traditional monitoring tools send a single ICMP Echo Request every 60 seconds. In that model, a single dropped packet due to transient congestion falsely records a full minute of downtime (a 1.67% SLA penalty over an hour).

Ephemres eliminates false-positive SLA penalties through **5-Ping Sub-Cycle Burst Sweeping**:
* **1-Minute Master Cycle**: Every monitored endpoint is evaluated once per fixed 60-second window (`CYCLE_SECONDS = 60.0`).
* **5-Ping Sub-Cycle Sweep**: Within each 60-second window, `ephemres-engine` (`monitoring/engine.py`) dispatches **5 ICMP Echo Requests** spaced **8.0 seconds apart**, each with a **2.0-second reply timeout** (~32s typical, 42s worst case). Count and spacing come from `[monitoring] ping_count` / `ping_interval_seconds` via `resolve_ping_plan()`, falling back to `5` pings @ `8.0 s` if `count × 2 + (count - 1) × interval > 55 s`.
* **Metrics Captured per Cycle** (`PingResult` in `monitoring/ping.py`, stored on `endpoint_events` and per-cycle in `endpoint_probe_samples`):
  * `success_count`: replies received (`0` to `5`)
  * `failed_count`: probes without a reply
  * `avg_rtt_ms`: arithmetic mean RTT of the received replies (`NULL` when none)
  * `min_rtt_ms` / `max_rtt_ms`: minimum and maximum RTT across the received replies (`endpoint_probe_samples`)
  * `jitter_ms`: mean absolute difference between consecutive received reply RTTs (`endpoint_probe_samples`)
  * `health_score`: `success_count / (success_count + failed_count) × 100`

---

## 2. Four-State Classification Matrix
At the conclusion of each 5-ping cycle, `classify_ping_result()` (`monitoring/ping.py`) returns an operational state (`UP` / `DOWN`) and one of four detailed states. Loss sets the state; when all 5 replies arrive, latency is checked against the endpoint's hour-of-week baseline in the server's local timezone (endpoints with no baseline history yet, such as during their first 7 days or hours with null baseline data, judge state by loss alone):

| Operational State | Packets Lost (out of 5) | Packet Loss % | SLA Availability Credit | Operational Meaning |
| :--- | :--- | :--- | :--- | :--- |
| **`UP`** | `0` | `0%` | **Counted as Available (`1.0`)** | Healthy link: zero packet loss and average RTT within `μ + 3σ` of the baseline (or link with no baseline history yet; positive `σ` is floored at `2 ms`, and a `0` or `NULL` historical spread defaults to `15.0 ms`). |
| **`UP-UNSTABLE`** | `1 – 2`, or `0` with RTT `> μ + 3σ` | `0% – 40%` | **Counted as Available (`1.0`)** | Link is reachable and passing traffic, but experiencing minor loss or abnormal latency (when baseline history exists). Triggers early warning visibility without penalizing contractual uptime SLA. |
| **`DOWN-UNSTABLE`** | `3 – 4` | `60% – 80%` | **Counted as Unavailable (`0.0`)** | Severe packet loss rendering synchronous protocols unusable. Triggers standard `DOWN` operational alerting (detailed states are not matched as separate alert severities) and deducts from SLA availability. |
| **`DOWN`** | `5` | `100%` | **Counted as Unavailable (`0.0`)** | Complete loss of reachability across the entire sweep. Triggers standard `DOWN` operational alerting. |

---

## 3. In-Memory Flap Suppression (N=3)

State changes are confirmed on the **detailed** state (`UP`, `UP-UNSTABLE`, `DOWN-UNSTABLE`, `DOWN`), not just UP/DOWN. A new detailed state must be observed for **N consecutive cycles** (`[monitoring] state_confirmation_cycles`, default 3, i.e. ~3 minutes) before it replaces the confirmed state:

```mermaid
stateDiagram-v2
    [*] --> Confirmed
    Confirmed --> Confirmed : cycle result = confirmed state (pending cleared)
    Confirmed --> Pending : cycle result = new state S (count = 1)
    Pending --> Pending : result = S again (count + 1, while count < N)
    Pending --> Confirmed : result = S for the Nth time (S becomes the confirmed state)
    Pending --> Confirmed : result = confirmed state (pending cleared)
    Pending --> Pending : result = a different state T (pending restarts as T, count = 1)
```

Consequences worth knowing:
* A single good cycle during an outage (or a single bad cycle while healthy) resets the count, so brief flaps never change the recorded state.
* Because confirmation compares detailed states, an endpoint alternating between `DOWN` and `DOWN-UNSTABLE` restarts the count every cycle and stays in its previous confirmed state until one of them repeats N times.
* A brand-new endpoint has no confirmed state yet: immediately upon onboarding, `ephemres-engine` sends a single-ping (`count=1`) baseline validation probe and records that result directly as the initial state. If that probe fails (`DOWN`), it counts as confirmation 1 of `N`, and `ephemres-engine` emits the alert once `N - 1` subsequent full-cycle `DOWN` confirmations occur (requiring `N` consecutive failures total). An engine restart before confirmation completes clears the pending alert counter.

---

## 4. Honest SLA Mathematics & Blackout Neutralization

### The Problem with Traditional SLA Calculators
If the monitoring server itself loses power or undergoes scheduled maintenance, traditional monitoring tools record the missing intervals as "outages" for all monitored clients, skewing SLA reports.

### The Ephemres Blackout Neutralization Formula
Ephemres computes availability in seconds exclusively over monitored intervals inside the requested reporting window `[effective_start, effective_end]`, where `effective_start = max(window_start, created_at)` and `effective_end = min(window_end, now)`:

```
SLA Availability (%) = clamp(0, 100, round([ T_online / (T_monitored_window - T_blackout_neutralized) ] * 100, 2))
```

Where:
* `T_online`: Cumulative seconds where `operational_state = 'UP'` within `[effective_start, effective_end]`, minus any overlap with merged monitoring gap intervals (time inside a gap is excluded from both numerator and denominator so it counts as neither up nor down).
* `T_monitored_window`: Total elapsed seconds (`effective_end - effective_start`, floored at `0`) across the clipped reporting window.
* `T_blackout_neutralized`: Total seconds covered by merged `monitoring_service_events` gap intervals (`SERVICE_RESTART` and `DATABASE_DISCONNECT`) overlapping `[effective_start, effective_end]`. Overlapping gaps are merged first so no interval is subtracted twice. When `T_monitored_window - T_blackout_neutralized <= 0`, availability defaults to `100.0%`.
* **How monitoring gaps are recorded:**
  * **`SERVICE_RESTART` (engine downtime):** Every probe cycle updates `duration_seconds` on the endpoint's open `endpoint_events` row (`start_time + duration_seconds` marks the last completed cycle). On startup, `ephemres-engine` closes each open period at its last cycle and records a `SERVICE_RESTART` row in `monitoring_service_events` spanning from the earliest of those last cycles until the settle window after startup (`STARTUP_SETTLE_SECONDS = 150 s`). Stops, crashes, reboots, and upgrades are all covered without relying on graceful shutdown hooks. If the engine restarts again before settling, the open gap extends continuously across the crash loop/reboots; endpoints paused more than 5 minutes before the outage do not extend the gap. An endpoint returning in the same state preserves its "In state since" timestamp.
  * **`DATABASE_DISCONNECT` (database outages):** During a PostgreSQL outage, the engine buffers up to `240` cycles (~4 hours) per endpoint in memory and replays them upon reconnection. If an outage exceeds 240 cycles and older buffered cycles are dropped, the lost span is recorded as a `DATABASE_DISCONNECT` gap row and neutralized identically.
  * *(Historical periods recorded prior to `v3.3.5` contain no `SERVICE_RESTART` gap rows and retain their originally recorded durations.)*
* **Passive / Unmonitored Endpoint Exclusion & Fleet SLA:** Endpoints with `monitoring_enabled = false` (such as passive `FLOW_EXPORTER` routers or paused devices) are excluded from Fleet SLA averages, report uptime durations, and executive PDF SLA summaries so non-pingable devices never artificially inflate or penalize fleet availability. Fleet SLA (`GET /reports/fleet-summary` and PDF reports) is the unweighted arithmetic mean of per-endpoint availability percentages across all monitored (`monitoring_enabled = true`) endpoints.

This formula applies identically to the Reports page, PDF compliance documents, and the 24-hour uptime on the endpoint list and detail views, ensuring complete mathematical parity across the UI.
