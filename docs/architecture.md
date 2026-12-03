# Ephemres Architecture Overview — Version 3.3.6

Ephemres v3.3.6 is engineered around a **Vertical Integration Architecture** — a decoupled, asynchronous, high-performance monitoring platform built with minimal runtime dependencies (`uvicorn`, `httptools`, `uvloop`, `asyncpg`, and system OpenSSL `libcrypto`) while implementing all web routing, ORM, validation, in-memory IPC, PDF rendering, and templating engines natively in-tree (`backend/app/core/`).

By replacing 13 heavy third-party frameworks with 12 primary native core engines (plus 5 internal support modules) in `backend/app/core/`, Ephemres achieves sub-second cold starts, low worker memory usage (~47 MB per worker), deterministic timing, and robust active/passive multi-protocol network observability.

---

## Core System Components

### 1. Data Access & Repository Layer
* **Native Async ORM (`app.core.orm`):** All database interactions are mediated by zero-dependency strongly typed declarative models inheriting from `DeclarativeBase` (`backend/app/models/`). SQL statements are dynamically compiled into dialect-specific parameterized queries and executed directly over `asyncpg` without SQLAlchemy reflection overhead or mapper delay.
* **Repository Pattern:** Hot query paths live in repositories under `backend/app/repositories/` (`BaseRepository`, `EndpointRepository`, `AuthRepository`, `ReportRepository`); other routers and services, such as bandwidth and settings, query through `app.core.orm` directly.
* **SQL-Level Pagination:** Paginated listings (endpoints, events, incidents, alert history) apply `LIMIT`/`OFFSET` in SQL; the CSV export streams with keyset pagination.
* **Native Schema Engine (`app.core.schema`):** API request validation, response serialization, and system configuration parsing are powered by `SchemaModel` without Pydantic Rust binary dependencies.

### 2. Concurrency Sweeper & Timing Budget (The Poller)
* **Cycle Timing Budget (5 pings @ 8.0s):** Each sweep sends `ping_count` probes (default 5) spaced `ping_interval_seconds` apart (default 8.0s), each waiting up to 2.0s for its reply. A sweep typically takes ~32s and at most `count × 2s + (count − 1) × interval` = 42s with the defaults.
* **Cycle Headroom:** The cycle is a fixed 60 seconds. At startup the engine rejects any configured ping plan whose worst-case sweep exceeds 55s (leaving at least 5s for the database write and slot realignment), logs an error, and falls back to 5 pings @ 8.0s.
* **Deterministic Slot Staggering:** Each endpoint is assigned a fixed second within the minute (`UUID mod 60`) and every cycle starts on that slot, so sweeps spread evenly across the minute instead of all firing at once. There is no random jitter.
* **Per-Cycle Probe History (`endpoint_probe_samples` & `endpoint_probe_hourly`):** Each 60-second sweep computes `rtt_min_ms`, `rtt_avg_ms`, `rtt_max_ms`, `jitter_ms`, and `sent`/`received` counts (`PingResult`), writing a row to the `endpoint_probe_samples` hypertable (compressed after 2 days, retained 30 days) with an hourly continuous aggregate `endpoint_probe_hourly` (retained 365 days).
* **Dynamic In-Memory Registry:** `EndpointRegistry` maintains a thread-safe, concurrent registry allowing sub-minute endpoint additions, updates, and removals with zero engine downtime.

### 3. Dual-Driver Storage Architecture
The platform supports pluggable, dual-driver storage via `StorageDriverManager`:
* **PostgreSQL-Native Driver:**
  - `PostgresSessionStore`: Manages authenticated sessions within the `user_sessions` PostgreSQL table.
  - `PostgresEventBroker`: Uses PostgreSQL `LISTEN / NOTIFY` asynchronous channels to publish and broadcast telemetry events.
* **FastStore In-RAM Driver (`app.core.faststore`):**
  - `FastStoreEventBroker`: Uses native in-memory Pub/Sub channels for high-throughput, low-latency inter-process messaging.
  - **Zero-Daemon Architecture:** Completely replaces external `redis-server` daemon instances, eliminating Unix domain socket timeouts, socket permission drift, and memory bloat.
* **Multi-Worker Settings & Driver Cluster Synchronization (`SYSTEM_SETTINGS_SYNC`):**
  When running under multiple Uvicorn workers, modifying active storage settings via the Admin UI triggers a PostgreSQL `NOTIFY system_settings_sync` signal. All listening worker processes dynamically reload driver configurations and synchronize active session stores without service downtime or cluster restarts.
* **Sessions and sign-in lockouts stay in PostgreSQL in both modes:** every request reads the user from the database anyway, and FastStore's file is cleared on reboot. So switching Performance Mode or rebooting signs nobody out. FastStore carries live events and ephemeral caches only (`flow:unmatched:*`, `flow:sampled:exporters`).

### 4. Real-Time Telemetry & Server-Sent Events (SSE)
* **Native ASGI 3.0 SSE Stream (`GET /api/v1/events/stream`):** Delivers continuous telemetry directly to web browsers using `text/event-stream` mediated by `EventSourceResponse` in `app.core.asgi`.
* **Structured Event Envelopes:** Emits strongly typed JSON events on every monitoring transition and topology change (`STATE_TRANSITION`, `NODE_STATE_CHANGE`, `RCA_INCIDENT`, `ROUTE_HINT`, `TOPOLOGY_UPDATED`).
* **Connection Heartbeat:** Emits a 15-second heartbeat comment (`: heartbeat\n\n`) to keep reverse-proxy connections (Nginx, Traefik, HAProxy) alive.

### 5. Multi-Protocol Synthetic Probes & SSRF Defense
> [!NOTE]
> The probe implementations below exist in `monitoring/synthetic.py` (`run_tcp_probe`, `run_http_probe`, `run_ssl_probe`), but **they are not yet scheduled by `ephemres-engine`, configurable through the API, or shown in the UI**. Endpoint health today is ICMP-only.

* **Synthetic Probes:**
  - `TCP_PORT`: Validates service port reachability and TCP 3-way handshake latency.
  - `HTTP_STATUS`: Validates HTTP/HTTPS response codes and round-trip time.
  - `SSL_EXPIRY`: Inspects remote TLS certificates and computes days until expiration.
* **Probe Target Restrictions:** Probe targets are resolved and the connection is pinned to the validated IP. Loopback (`127.0.0.0/8`, `::1`), link-local and cloud metadata (`169.254.0.0/16`, `fe80::/10`, `fd00:ec2::254`), and `0.0.0.0/8` are rejected. RFC 1918 private addresses are **allowed**, because probing internal appliances is the purpose of synthetic monitoring. (Outbound alert webhooks use the stricter `app.core.http_client` policy, which also rejects private ranges.)

### 6. High-Fidelity Route Diagnostics, NetFlow Route Augmentation & RCA Engine
* **High-Fidelity Traceroute:** Executes a native in-process raw-socket ICMPv4 traceroute (`SOCK_RAW` / `IPPROTO_ICMP` via `CAP_NET_RAW`, max 30 hops) with multi-probe latency parsing, falling back to `traceroute -n -q 2 -w 1 -m 20 -I`, UDP `traceroute`, and `tracepath -n -m 30` when needed.
* **Layer-2 Auto-Bypass:** Automatically skips redundant multi-hop traceroutes for devices located on the same direct Layer-2 subnet broadcast domain.
* **NetFlow Route Augmentation (`flow_path_observations`, `flow_route_changes`, `ROUTE_HINT`):**
  - `ephemres-flowd` decodes IPv4/IPv6 next-hop addresses from NetFlow v5/v9 and IPFIX and records each exporter's forwarding path `(in_if, out_if, next_hop)` per monitored endpoint in `flow_path_observations`.
  - `PathTracker` (`monitoring/flow/path_tracker.py`) tracks the dominant forwarding path per arrival minute. When a new path dominates for `[flow] route_change_minutes` consecutive minutes (default `3`, ignoring multi-path ECMP load-balancing above `[flow] route_ecmp_share`), it records a `flow_route_changes` row and emits a `ROUTE_HINT` event.
  - The leader `ephemres-api` worker's `TelemetryRelay` receives `ROUTE_HINT` and queues a targeted background traceroute for the endpoint (only while `UP` and `enable_scheduled_discovery` is enabled, with a 15-minute per-endpoint cooldown and a 10/minute global cap).
* **Topological RCA (`INFERRED_DOWN` & `flow_evidence`):** When an upstream aggregation node fails, downstream dependent devices are marked `INFERRED_DOWN`, preventing cascading alert storms. Each RCA incident also records a `flow_evidence` JSONB snapshot showing the last observed flow paths, recent route changes, and whether traffic continued flowing after ICMP probes started failing.

### 7. Interactive Crossing-Free Topology Map
* **4-Phase Sugiyama & Gansner Framework**:
  1. **Phase 1: BFS DAG Longest-Path Layering (`Level(v) = max(Level(u) + 1)`)**: Assigns every node to its exact discrete hop depth tier.
  2. **Phase 2: Crossing Reduction (`edgeMinimization: true`)**: Sugiyama barycenter reordering of sibling nodes to eliminate overlapping diagonal links.
  3. **Phase 3: Coordinate Assignment (`blockShifting: true`, `parentCentralization: true`)**: Gansner coordinate alignment centering parents directly over child clusters.
  4. **Phase 4: Directional Spline Routing (`cubicBezier`)**: Tangent-constrained spline channels with Horizontal (`LR`) ⇄ Vertical (`UD`) switching.
* **NetFlow Link Verification (`refresh_flow_status`):** Every 5 minutes (and across topology rebuilds), `TopologyGraphManager` compares baseline traceroute hops against recent `flow_path_observations` (last 15 minutes), annotating edges as `confirmed`, `differs`, or `inferred` (naming silent `* * *` hops via `flow_inferred_ip`).
* **Frozen Physics Real-Time Recoloring:** Updates node state colors in place on SSE `NODE_STATE_CHANGE` events with `physics: { enabled: false }` to prevent canvas shaking.

### 8. Enterprise Alerting Subsystem & Decoupling Invariant
* **Decoupling Invariant:** Outbound webhooks and email notifications can experience unpredictable network delays, TLS handshakes, or third-party API rate limits (100ms – 10s+). Running alert dispatching inside the `ephemres-engine` monitoring sweep would stall raw ICMP socket reading and blow the critical 32-second sweep budget. To preserve deterministic timing, the **Alert Dispatcher operates entirely within the `ephemres-api` service as an independent asynchronous background task pool**.
* **Inter-Process Decoupling Pipeline:**
  1. `ephemres-engine` executes ICMP probes and publishes transitions to `EventBroker` (`LISTEN/NOTIFY` or FastStore Pub/Sub) in sub-millisecond time.
  2. `TelemetryRelay` running in `ephemres-api` receives the event and enqueues it into an in-memory `asyncio.Queue`.
  3. `AlertDispatcher` pulls from the queue and applies multi-layer filtering:
     - **Scope Filter:** Evaluates target scope (`all` vs. explicit endpoint UUIDs) and severity bitmasks.
     - **RCA Cascade Suppression:** Suppresses individual downstream endpoint notifications when an upstream parent node generates an active `RCA_INCIDENT`.
     - **Flapping & Rate Limits:** An endpoint with $\ge 4$ state transitions in a sliding 10-minute window is treated as flapping: deliveries are skipped and logged as `THROTTLED` until the window drops below 4. Independently, each (channel, endpoint, severity) combination sends at most one alert per 5 minutes.
     - **Cryptographic & SSRF Defense:** Derives AES-256-GCM decryption keys via HKDF-SHA256 (`app.core.crypto`) and validates outbound destination IPs against loopback and cloud metadata ranges using `app.core.http_client`.
     - **Polyglot Formatters:** Adapts payload to Microsoft Teams (Adaptive Cards v1.4 & HTML fallback), Discord (Rich Embeds), Slack (Block Kit), or SMTP TLS 1.2+ MIME.
     - **Delivery Audit Logging:** Persists each attempt's status (`DELIVERED`, `FAILED`, `THROTTLED`), HTTP status code, retry count, response detail and dispatch time (`delivered_at`) into `alert_delivery_logs`.

### 9. Network Flow Telemetry Ingestion Pipeline (`ephemres-flowd`)
* **Autonomous Ingestion Daemon:** `ephemres-flowd` runs as an independent `systemd` daemon completely isolated from `ephemres-engine` and `ephemres-api`. Even under massive multi-gigabit traffic bursts, ICMP polling and REST API responsiveness remain completely unperturbed.
* **Async Datagram Sockets & Buffer Allocation:** Listens on UDP port 2055 (NetFlow v5/v9), UDP port 4739 (IPFIX), and UDP port 6343 (sFlow v5), and requests a 4MB kernel receive buffer (`SO_RCVBUF = 4 * 1024 * 1024`) to absorb high-pps microbursts. The kernel caps the request at `net.core.rmem_max` (about 208 KB on a stock install), so the installer and upgrade raise that limit to 8 MB with `/etc/sysctl.d/90-ephemres.conf` when the host's is lower. `ephemres-flowd` logs the size it was granted and warns when capped.
* **Zero-Allocation Binary Decoders:** High-throughput `struct.unpack_from` byte-slice parsers with dynamic template caching (1,800s TTL) for NetFlow v9 and IPFIX options/flow records. Data FlowSets that arrive before their template are buffered per `(exporter, source/observation domain)` in a bounded ring buffer (100 FlowSets, 10-second TTL) and decoded once the template arrives.
* **sFlow v5 Samples:** `monitoring/flow/sflow_parser.py` reads flow samples (raw packet headers or pre-decoded IPv4/IPv6 records) and converts each into a one-packet flow scaled by the sample's own rate (falling back to the global multiplier only when sample rate is `0`); counter samples are skipped, since interface counters come from `ephemres-snmpd`. sFlow sent to the NetFlow or IPFIX port is recognized by its 32-bit version field.
* **Dual-Role $\mathcal{O}(1)$ In-Memory Correlator:**
  - Maintains pre-indexed hash maps for fast in-memory matching without SQL queries.
  - **Exporter Resolution:** Resolves exporter IP against endpoint primary IPs and `flow_exporter_ips` secondary aliases. The collector asks the correlator before parsing each packet (`admit_exporter`) and drops packets from unknown exporters, so they never reach the aggregator or the database. Unknown exporter IPs are recorded in FastStore (rate-limited to one write per IP every 10 seconds) as a `flow:unmatched:<ip>` key with a 15-minute TTL, a member of `flow:unmatched:set`, and a `flow:unmatched:zset` sorted set pruned to the last 24 hours (capped at 1,000 IPs). These drive the Unmatched Exporter Discovery Banner in the UI.
  - **Traffic Participant Resolution:** Resolves source and destination IPs against monitored inventory endpoints to attribute traffic to internal infrastructure vs. external internet.
* **Port Normalization & Cardinality Shield:** Normalizes ephemeral client ports (1024–65535) unless recognized as well-known server services (e.g. 8080, 8443, 3306, 5432, 6379, 9200) into a single aggregate representation. This prevents high-entropy ephemeral client ports from exploding TimescaleDB hypertable B-tree index sizes.
* **In-Process Hand-Off:** The collector passes each datagram's parsed flows straight to the aggregator (`FlowAggregator.ingest`) in the same process; nothing is buffered in FastStore. The aggregator writes its 1-minute sums every 10 seconds and keeps them in memory while the database is unreachable, up to `[flow] buffer_memory_limit_mb` (default 512 MB, about 1 KB per conversation and minute); past that it drops new conversations and logs an error. `ephemres-flowd` logs flows received, rows stored, and any socket or buffer drops every minute.
* **Untrusted Record Validation:** Export packets are unauthenticated UDP, so each record is validated before aggregation (`FlowAggregator.ingest`):
  - *Impossible values:* bytes or packets above 2^50, a protocol above 255, or a port above 65535 are dropped at intake (counted, logged at most once per minute), preventing malformed datagrams from poisoning flush batches.
  - *Refused writes:* when the database refuses a batch for a value in it, the batch is written again in pieces down to single rows and only the refused rows are dropped; an unreachable database keeps the entire batch for the next flush.
  - *Exporter clocks:* the v5, v9, and IPFIX parsers pass on the exporter's clock at sending (`export_time`). More than 2 minutes from the arrival time means the clock is offset by that difference, and the flow's times are shifted accordingly; a start still in the future or over a day old is dated at arrival. sFlow is dated at arrival.
* **4-Tier Hierarchical Storage Lifecycle:**
  1. *Tier 1 (In-Memory Accumulator):* flowd's 1-minute sums, flushed every 10 seconds (held longer only while the database is unreachable). A flowd crash loses about 15 seconds of flows: the unwritten 10 seconds plus the 5-second restart, while the UDP ports are closed.
  2. *Tier 2 (1-Minute Rollups):* TimescaleDB hypertable `flow_minute_rollups`, uncompressed for 24 hours, compressed via TimescaleDB columnar compression after 1 day (85%+ disk space reduction), dropped after 90 days by a TimescaleDB retention policy. Per-interface counters live in `flow_interface_minute_rollups` (uncompressed, 7-day retention).
  3. *Tier 3 (Hourly Aggregates):* TimescaleDB continuous aggregate `flow_hourly_rollups` (`materialized_only = false` for real-time tail reads), refreshed every hour, retained for 30 days; `flow_conversation_hourly_rollups` with addresses, TCP flags and ToS, retained for 90 days, which serves top talkers, conversations, anomalies and QoS over more than 2 hours; plus `flow_interface_hourly_rollups` storing hourly interface byte/packet sums and busiest-minute peaks (`peak_in_minute_bytes`, `peak_out_minute_bytes`), retained for 365 days.
  4. *Tier 4 (Daily Aggregates):* TimescaleDB continuous aggregate `flow_daily_rollups` (`materialized_only = false`, built directly from `flow_minute_rollups`), refreshed daily, retained for 365 days, behind the API's fleet-wide `1y` window.

### 9a. SNMP Poller (`ephemres-snmpd`)
* **Autonomous Poller Daemon:** `ephemres-snmpd` runs alongside `ephemres-flowd` so slow or unreachable devices never delay ICMP polling or the API. BER encoding, SNMPv2c/v3, and USM security are implemented directly in Python (`monitoring/snmp/`) with no external SNMP dependencies.
* **What it reads:** interface names, speeds and up/down status, reboots, the interface counters (stored per minute in `snmp_interface_minute_rollups`, hourly in `snmp_interface_hourly_rollups`) and LLDP/CDP neighbors. Each device's capability profile is learned on first contact, not assumed from its vendor.
* **Where it shows:** interface traffic is taken from the counters for the minutes that have them and from flows otherwise; neighbors feed the map, root-cause analysis and WAN link-down alerts. Credentials are shared sets, encrypted at rest and write-only through the API.
* See the [SNMP guide](snmp-guide.md) for the survey command, settings and troubleshooting.

---

## 10. Layer 0 Core Foundation (`backend/app/core/`)

At the bedrock of Ephemres v3.3.6 is **Layer 0 (`backend/app/core/`)** — 12 primary native core engines (alongside 5 internal support modules: `annotations.py`, `background.py`, `libcrypto.py`, `pdf_fonts.py`, and `pdf_ttf.py`):

| Module | Engine Functionality | Technical Mechanics & Primitives |
| :--- | :--- | :--- |
| **`app.core.asgi`** | Native ASGI 3.0 Web Application | Replaces `fastapi` and `starlette`. Implements `EphemresApp`, regex route matching, dependency resolution (`Depends`), query/path/body extraction, CORS middleware, `SameOriginWritesMiddleware`, NUL path/query guard, and `EventSourceResponse` SSE streaming. |
| **`app.core.orm`** | Native Async Object-Relational Mapper | Replaces `sqlalchemy`. Async ORM over `asyncpg`: `DeclarativeBase`, `Column`, SQL type compilation, relationship loading, Unit-of-Work `AsyncSession`, and query compilers (`select`, `insert`, `update`, `delete`, `func`, `case`, `text`, `or_`). |
| **`app.core.schema`** | Native Type Validation & Serialization | Replaces `pydantic`. Implements `SchemaModel`, `Field`, `validator`, `field_validator`, `model_validator`, `ConfigDict`, and `to_camel` using stdlib `typing`, `inspect`, and `re`, rejecting NUL strings and integers outside signed 64-bit range. |
| **`app.core.faststore`** | In-RAM High-Performance Cache & Message Bus | Replaces `redis-server` and `redis-py`. In-RAM `/run/ephemres` (`/dev/shm` fallback) SQLite WAL engine with `RLock` isolation. Implements Key-Value with expiry, Sets, Sorted Sets (ZSET), Streams (`XADD` with `maxlen` trimming, `XREADGROUP`, `XACK`), and Pub/Sub. |
| **`app.core.migrator`** | Native Async Database Migration Engine | Replaces `alembic` and `psycopg2-binary`. Direct PostgreSQL DDL compilation executing revisions `0001` through `0028` over `asyncpg`, recording executed versions in `alembic_version`. |
| **`app.core.crypto`** | Secret Encryption Engine | Replaces `cryptography` for secrets at rest. AES-256-GCM encryption of alert-channel and SNMP credentials (`ENC:v1:` envelope) with HKDF-SHA256 key derivation and legacy-salt fallback decryption via `app.core.libcrypto` (`ctypes` binding to system OpenSSL `libcrypto`), also used by `monitoring/snmp/` for SNMPv3 AES/DES/3DES ciphers. Password hashing uses `hashlib.scrypt` (`$scrypt$n=131072,r=8,p=1$`, `hmac.compare_digest`) in `app.services.auth_service.ScryptPasswordHasher`. |
| **`app.core.restore`** | Cross-Version Database Backup Restore Engine | Schema-reconciling restore engine handling TimescaleDB chunk remapping, missing columns, and password hash upgrades across `v3.1.35s` through `v3.3.6` (`v3.1.35s`, `v3.2.0`, `v3.3.0`, `v3.3.1n`, `v3.3.2v`, `v3.3.5`, `v3.3.6`). |
| **`app.core.http_client`** | Socket-Level SSRF-Immune HTTP Client | Replaces `httpx`. `SSRFSafeHttpClient` / `SSRFSafeBackend` performing pre-connection DNS resolution, IP validation (`_validate_resolved_ip`, `validate_outbound_url_async`), NAT64/6to4/mapped-IPv6 unwrapping, TLS ≥ 1.2, and redirect/response caps. |
| **`app.core.netlink`** | Local Subnet Discovery Helper | Replaces `psutil`. Reads `/proc/net/route`, `/proc/net/if_inet6`, and `fcntl.ioctl` (`SIOCGIFADDR` / `SIOCGIFNETMASK`) across `/sys/class/net/*` (cached for 30 s) to detect directly connected local subnets for Layer-2 traceroute auto-bypass. |
| **`app.core.pdf`** | Direct PDF 1.5 Binary Emitter | Replaces `weasyprint`, `cairo`, `pango`, and `pypdf`. Emits `%PDF-1.5` streams directly with tables, embedded TrueType fonts, charts, and PNG/JPEG XObjects with no external shared libraries. |
| **`app.core.template`** | Zero-Dependency Template Compiler | Replaces `jinja2` and `markupsafe`. Supports template inheritance (`{% extends %}`, `{% block %}`), loops, conditionals, and context-aware HTML escaping using stdlib regex and AST parsing. |
| **`app.core.watchdog`** | Linux Systemd Watchdog Supervisor | `systemd` watchdog notification client using `sd_notify` over Unix domain datagram sockets (`AF_UNIX`), plus a 30 s event-loop stall monitor thread per API worker that exits stuck workers so Uvicorn restarts them. |

Two smaller stdlib helpers live outside `app.core`:
* **X.509 expiry parsing** (`monitoring/synthetic.py`, `_parse_der_cert_not_after`): a minimal ASN.1 DER reader that extracts the certificate `notAfter` date for `SSL_EXPIRY` probes when the TLS handshake is unverified. It replaces `cryptography.x509` for that one purpose and does not parse `notBefore` or Subject Alternative Names.
* **Logging** (`backend/app/logging_config.py`, `setup_logging`): stdlib `logging` with a console handler and size-bounded `RotatingFileHandler`s (10 MB × 5 per service, plus a shared `error.log`), timestamps formatted `%Y-%m-%d %H:%M:%S` in server local time.

---

## Architectural Diagram

```mermaid
flowchart TD
    subgraph UI_Layer["Frontend & UI Layer (Vue 3 / Vite)"]
        A["Dashboard View (KPI Strip & Dual View)"]
        T["Topology Canvas (Frozen Physics)"]
        REP["Reports & SLA (/reports)"]
        BW["Traffic Analytics (/bandwidth)"]
        S["Admin Settings Console (/settings)"]
    end

    subgraph SSE_Stream["Real-Time Event Streaming"]
        E_STREAM["Native SSE Stream (/api/v1/events/stream)"]
        A -.->|Subscribes| E_STREAM
        T -.->|Subscribes| E_STREAM
    end

    subgraph API_Layer["Native API Service Layer (ephemres-api)"]
        B["Native ASGI 3.0 Engine (EphemresApp)"]
        AUTH["Scrypt & Session Guard (app.services.auth_service)"]
        REPO["Repository Layer (Decoupled Queries)"]
    end

    subgraph Layer0_Core["Layer 0: Native Core Engines (backend/app/core/)"]
        CORE_ASGI["app.core.asgi (ASGI 3.0 & SSE)"]
        CORE_ORM["app.core.orm (Async ORM & Compilers)"]
        CORE_SCHEMA["app.core.schema (SchemaModel Validation)"]
        CORE_FASTSTORE["app.core.faststore (/run/ephemres SQLite WAL)"]
        CORE_MIGRATOR["app.core.migrator (Direct asyncpg DDL)"]
        CORE_CRYPTO["app.core.crypto (AES-256-GCM + HKDF)"]
        CORE_RESTORE["app.core.restore (Cross-Version Restore)"]
        CORE_HTTP["app.core.http_client (SSRF-Immune Sockets)"]
        CORE_NETLINK["app.core.netlink (/proc & ioctl subnets)"]
        CORE_PDF["app.core.pdf (Direct PDF 1.5 Emitter)"]
        CORE_TMPL["app.core.template (Jinja2-Compatible)"]
        CORE_WD["app.core.watchdog (sd_notify & Stall Guard)"]
    end

    subgraph Storage_Drivers["Pluggable Storage Drivers"]
        MGR["StorageDriverManager"]
        PS["PostgresSessionStore / PostgresEventBroker"]
        FS["FastStoreEventBroker"]
        MGR --> PS
        MGR --> FS
    end

    subgraph Monitoring_Core["Monitoring & Diagnostic Engines (ephemres-engine)"]
        ENG["Monitoring Sweeper (5 pings @ 8s, 60s Cycle)"]
        REG["Dynamic EndpointRegistry"]
        SYN["Synthetic Probes (TCP / HTTP / SSL, not yet scheduled)"]
        TR["High-Fidelity Traceroute & L2 Auto-Bypass"]
        RCA["RCA Topology & Inference Engine"]
    end

    subgraph Flow_Ingestion["Flow & SNMP Telemetry Ingestion (ephemres-flowd & ephemres-snmpd)"]
        FLOWD["Flow Collector Daemon (UDP 2055 / 4739 / 6343)"]
        CORR["Dual-Role O(1) Correlator"]
        AGG["In-Memory 1-Minute Aggregator"]
        SNMPD["SNMP Poller Daemon (Outbound UDP 161)"]
        FLOWD --> CORR
        CORR --> AGG
    end

    subgraph Database_Layer["PostgreSQL & TimescaleDB"]
        DB[("PostgreSQL 14+ with TimescaleDB")]
        HT[("Hypertables (Metrics & Flow/SNMP Rollups)")]
        CAG[("Continuous Aggregates (Hourly & Daily)")]
        DB --> HT
        DB --> CAG
    end

    E_STREAM --> B
    B --> AUTH
    B --> REPO
    REPO --> CORE_ORM
    CORE_ORM --> DB
    B --> MGR

    ENG --> REG
    ENG -.->|not yet wired| SYN
    ENG -.->|Triggers on Drop| TR
    TR -.->|Informs| RCA
    ENG --> REPO
    ENG --> MGR

    CORR --> DB
    AGG --> MGR
    AGG --> DB
    SNMPD --> DB
    SNMPD --> MGR
```

---

## Alert Dispatcher Subsystem Diagram

```mermaid
flowchart TD
    subgraph Engine_Sweep["ephemres-engine (Strict 60s Sweeper Budget)"]
        PROBE["ICMP Probes"]
        TRANS["State Classifier"]
        BROKER_PUB["EventBroker.publish()"]
        PROBE --> TRANS --> BROKER_PUB
    end

    BROKER_PUB -->|Inter-Process Channel| BROKER_SUB

    subgraph API_Process["ephemres-api (Decoupled Async Background Task)"]
        BROKER_SUB["TelemetryRelay Listener"]
        ASYNC_Q["asyncio.Queue (alert_queue)"]
        DISPATCHER["AlertDispatcher Worker"]
        
        BROKER_SUB -->|"Enqueue in <0.1ms"| ASYNC_Q
        ASYNC_Q -->|Worker Dequeue| DISPATCHER

        subgraph Pipeline["Multi-Layer Alert Processing Pipeline"]
            MASTER{"alerting_enabled?"}
            SCOPE{"Target Scope & Severity Match?"}
            RCA_SUPP{"Upstream RCA Active?"}
            FLAP_SUPP{"Flapping (>=4 in 10m) / 5m Rate Limit?"}
            SSRF_CRYPTO["AES-256-GCM Decrypt (app.core.crypto)"]
            FORMATTER["Polyglot Formatters (Teams / Discord / Slack / SMTP)"]
            DISPATCH_CALL["SSRF-Safe HTTP Client (app.core.http_client)"]

            DISPATCHER --> MASTER
            MASTER -->|Yes| SCOPE
            SCOPE -->|Match| RCA_SUPP
            RCA_SUPP -->|No Gateway Incident| FLAP_SUPP
            FLAP_SUPP -->|Clear| SSRF_CRYPTO
            SSRF_CRYPTO --> FORMATTER
            FORMATTER --> DISPATCH_CALL
        end

        AUDIT[("alert_delivery_logs")]
        DISPATCH_CALL -->|Result / Latency / Status| AUDIT
        RCA_SUPP -.->|Suppressed Log| AUDIT
        FLAP_SUPP -.->|Suppressed Log| AUDIT
    end

    subgraph External_Destinations["Outbound Alert Destinations"]
        TEAMS["Microsoft Teams (Adaptive Card / HTML)"]
        DISCORD["Discord (Rich Embeds)"]
        SLACK["Slack (Block Kit)"]
        EMAIL["Corporate SMTP Relay (TLS 1.2+)"]
        WEBHOOK["Generic HTTPS Webhook"]

        DISPATCH_CALL --> TEAMS
        DISPATCH_CALL --> DISCORD
        DISPATCH_CALL --> SLACK
        DISPATCH_CALL --> EMAIL
        DISPATCH_CALL --> WEBHOOK
    end
```

---

## Network Flow Telemetry Ingestion Pipeline Diagram

```mermaid
flowchart TD
    subgraph Network_Exporters["Network Infrastructure (Routers, Switches & Firewalls)"]
        R1["Cisco / Juniper / Mikrotik / Arista / pfSense / Linux"]
        R1 -->|"NetFlow v5/v9 (UDP 2055)"| UDP_2055["UDP Port 2055"]
        R1 -->|"IPFIX (UDP 4739)"| UDP_4739["UDP Port 4739"]
        R1 -->|"sFlow v5 (UDP 6343)"| UDP_6343["UDP Port 6343"]
    end

    subgraph Ingestion_Daemon["Autonomous Daemon: ephemres-flowd"]
        SO_RCV["4MB Kernel Socket Buffer (SO_RCVBUF)"]
        UDP_2055 --> SO_RCV
        UDP_4739 --> SO_RCV
        UDP_6343 --> SO_RCV

        EXP_MAP["Admit Exporter Gate (Primary IP + flow_exporter_ips)"]
        UNMATCHED["FastStore: flow:unmatched:* (15m keys, 24h zset)"]
        SO_RCV --> EXP_MAP
        EXP_MAP -.->|"Unknown Sender (Dropped)"| UNMATCHED

        DECODER["Binary Parsers (struct.unpack_from & sFlow v5)"]
        EXP_MAP -->|"Known Exporter"| DECODER

        subgraph Parser_Internals["Decoder, Template Engine & Port Normalizer"]
            TMPL_CACHE["Template Cache (1,800s TTL)"]
            RING_BUF["Orphan Data Set Ring Buffer (100 FlowSets, 10s TTL)"]
            NORM["Ephemeral Port Normalizer (1024–65535 to single bucket)"]
            DECODER --> TMPL_CACHE
            DECODER --> RING_BUF
            DECODER --> NORM
        end

        PART_MAP["Traffic Participant Correlator (Monitored Endpoints)"]
        ACC["In-Memory Accumulator (cap: buffer_memory_limit_mb)"]
        NORM --> PART_MAP --> ACC
    end

    subgraph Storage_Tiers["Hierarchical Storage Lifecycle"]
        ACC -->|Flush every 10s| TIER2["Tier 2: flow_minute_rollups (90d) & flow_interface_minute_rollups (7d)"]
        TIER2 -.->|After 1 Day| TIER2_COMP["TimescaleDB Columnar Compression (85%+ Savings)"]
        
        TIER2 -->|Continuous Aggregate| TIER3["Tier 3: flow_hourly_rollups, flow_conversation_hourly_rollups & flow_interface_hourly_rollups"]
        TIER2 -->|Continuous Aggregate| TIER4["Tier 4: flow_daily_rollups (365d Retention)"]
    end

    subgraph UI_API["Operator Presentation Layer"]
        API["Native Bandwidth Router (/api/v1/bandwidth/*)"]
        TIER2 -->|Traffic Series, App Mix & Conversations| API
        TIER3 -->|Multi-Day Trends & Interface Peaks| API
        TIER4 -->|Annual Capacity Planning| API
        UNMATCHED -.->|Discovery Banner| API

        DASH["Traffic Analytics (/bandwidth)"]
        EP_TAB["Endpoint Detail (Bandwidth & Flow Telemetry Tab)"]
        API --> DASH
        API --> EP_TAB
    end
```
