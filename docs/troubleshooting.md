# Ephemres Troubleshooting & Disaster Recovery Guide — Version 3.3.6

This guide provides systematic diagnostic steps, platform logging architecture specifications, log triage procedures, and solutions for operational issues encountered when running Ephemres in production.

---

## 1. Platform Logging Architecture & Log Triage Guide

Ephemres incorporates a dual-logging architecture: all standard console output is captured by `systemd-journald`, while automated auto-rotating file handlers mirror structured logs directly to `/var/log/ephemres/` with strict storage quotas (logging to console only if `/var/log/ephemres` is not writable).

### A. The 7 Core Log Streams

| Log Stream | Destination / Location | Description & Contents | Default Retention / Rotation |
| :--- | :--- | :--- | :--- |
| **API Server Daemon** | `journalctl -u ephemres-api`<br>`/var/log/ephemres/ephemres-api.log` | Native ASGI REST request logs, authentication events, session validation, route handling, settings updates, and background workers. | 10 MB per file, 5 rotated backups (max 60 MB total). |
| **Monitoring Engine** | `journalctl -u ephemres-engine`<br>`/var/log/ephemres/ephemres-engine.log` | 60-second ICMP sweep cycles (5 pings @ 8.0s), route traceroutes, RCA analysis, gap detection, and state transitions. | 10 MB per file, 5 rotated backups (max 60 MB total). |
| **Flow Collector Daemon** *(v3.2.0+)* | `journalctl -u ephemres-flowd`<br>`/var/log/ephemres/ephemres-flowd.log` | Passive NetFlow v5/v9, IPFIX, and sFlow v5 UDP packet decoding, template caching, and in-memory aggregation to TimescaleDB. | 10 MB per file, 5 rotated backups (max 60 MB total). |
| **SNMP Poller Daemon** *(v3.3.6+)* | `journalctl -u ephemres-snmpd`<br>`/var/log/ephemres/ephemres-snmpd.log` | SNMPv2c/v3 interface status, counters, LLDP/CDP neighbors, reboot clocks, and per-device quirk profiling. | 10 MB per file, 5 rotated backups (max 60 MB total). |
| **Platform Error Aggregator** | `/var/log/ephemres/error.log` | Unified platform-wide sink capturing all `ERROR` and `CRITICAL` log records across all Ephemres Python components. | 10 MB per file, 3 rotated backups (max 40 MB total). |
| **Reverse Proxy (Nginx)** | `/var/log/nginx/access.log`<br>`/var/log/nginx/error.log` | Inbound client HTTP requests, TLS termination, SSE long-polling connection lifecycle, and upstream proxy dispatch. | Managed by system `logrotate` (daily / weekly compression). |
| **Database & Cache Services** | `journalctl -u postgresql`<br>`/run/ephemres/ephemres_faststore_*.sqlite3` (`/dev/shm` fallback) | PostgreSQL query execution, TimescaleDB hypertable compression jobs, connection pool metrics, and FastStore In-RAM IPC WAL engine state. | Managed by PostgreSQL engine and FastStore RAM lifecycle. |

> [!NOTE]
> **Total Log Footprint Ceiling**: Application file logging in `/var/log/ephemres/` is bounded to a maximum ceiling of **~280 MB** across all services combined (4 service logs × 60 MB + 40 MB error log), preventing disk exhaustion on lean edge or VPS instances.

---

### B. Fast Diagnostic Command Playbook

#### 1. Live Multi-Service Streaming
Stream multiple platform daemons concurrently in a single terminal window:
```bash
# Concurrently follow API and Engine daemons in real-time
sudo journalctl -u ephemres-api -u ephemres-engine -f

# Include Flow Collector and SNMP Poller daemons (v3.3.6+)
sudo journalctl -u ephemres-api -u ephemres-engine -u ephemres-flowd -u ephemres-snmpd -f
```

#### 2. Filtering by Severity Level
Filter out routine informational sweeps and isolate warnings, errors, and fatal exceptions:
```bash
# Display only ERROR, CRITICAL, and ALERT records for ephemres-api
sudo journalctl -u ephemres-api -p err..emerg --no-pager

# Display only ERROR and CRITICAL records for ephemres-engine
sudo journalctl -u ephemres-engine -p err..emerg --no-pager

# Inspect the unified platform error file in real-time
tail -n 100 -f /var/log/ephemres/error.log
```

#### 3. Time-Bounded Forensic Windows
Isolate log records during a specific outage or incident window:
```bash
# Inspect logs from the last 2 hours
sudo journalctl -u ephemres-engine --since "2 hours ago"

# Inspect logs during an exact incident window
sudo journalctl -u ephemres-api --since "2026-09-17 14:00:00" --until "2026-09-17 14:30:00"
```

#### 4. Reverse Proxy & Upstream Tracing
```bash
# Check if Nginx is returning 502 Bad Gateway or 504 Gateway Timeout
# (the API also answers 504 itself when a query hits its 10 s limit: "Try a shorter time window")
sudo tail -n 50 -f /var/log/nginx/error.log

# Track HTTP status codes returned to client browsers
sudo tail -n 100 /var/log/nginx/access.log | awk '{print $7, $9}'
```

---

### C. Symptom-to-Log Triage Decision Matrix

| Observable Symptom | Primary Log Target | High-Signal Search Term / Pattern | Immediate Triage Action |
| :--- | :--- | :--- | :--- |
| **Daemon in crash loop on boot** (`status=1/FAILURE`) | `journalctl -u ephemres-engine -n 100` | `asyncpg.exceptions`, `InternalServerError`, `max_tuples_decompressed` | Check TimescaleDB chunk pruning (Section 2.H). |
| **User repeatedly kicked to login page** | `/var/log/ephemres/ephemres-api.log`<br>`journalctl -u ephemres-api` | `401 AUTH REJECTED` | Check multi-worker session store sync or session eviction (Section 2.I). |
| **Browser shows "Unable to connect" / HTTP 502** | `/var/log/nginx/error.log`<br>`journalctl -u ephemres-api` | `connect() failed (111: Connection refused)`, `Uvicorn running` | Verify Uvicorn socket listening on `127.0.0.1:8000` (Section 2.E). |
| **Probe sweeps failing with permission errors** | `journalctl -u ephemres-engine` | `Privileged raw socket ping failed`, `CAP_NET_RAW missing` | Check the unit's `AmbientCapabilities` (Section 2.A). |
| **Services fail to start: `Insecure configuration`** or systemd `Failed to load environment files` | `journalctl -u ephemres-api` | `the JWT signing key is the default development secret`, `shorter than 32 characters`, `ephemres.env: No such file` | `/etc/ephemres/ephemres.env` is missing, unreadable by `ephemres`, or lacks `EPHEMRES_SECRET_KEY`. Restore it from the backup's `.key` file (keep the same key, or saved alert channel secrets cannot be decrypted), `chmod 600`, `chown ephemres:ephemres`. |
| **Account locked / HTTP 403 on login** | `/var/log/ephemres/ephemres-api.log` | `403 AUTH REJECTED` (on `/api/v1/auth/login`) | Wait 15 minutes for the lockout to expire, or reset `admin` with `reset-admin-password.sh` (Sections 2.B and 2.C). |
| **Saving or signing in fails with HTTP 403 "came from another site's page"** | `/var/log/ephemres/ephemres-api.log` | `Refused POST`, `sent from` | The page was opened under an address the API does not count as its own (Section 2.M). |
| **Traffic page: "Could not load ..." or "The server is busy with other Traffic queries"** | `/var/log/ephemres/ephemres-api.log` | `Query timed out on`, `504 SERVER ERROR`, `503 SERVER ERROR` | Pick a shorter window, close extra Traffic tabs (Section 2.N). |
| **A router's traffic missing, or flow records dropped** | `journalctl -u ephemres-flowd` | `left out`, `refused`, `clock of flow exporter` | See [Flow guide §7](netflow-guide.md): a wrong router clock, or an export with impossible values. |
| **SNMP polling shows `No reply`, `Credentials refused`, or stops updating** | `journalctl -u ephemres-snmpd`<br>`/var/log/ephemres/ephemres-snmpd.log` | `snmpd: scheduler error`, `no reply`, `Credentials refused` | Verify SNMP is enabled, check UDP 161 ACLs/credentials, and test with `monitoring.snmp.survey` (Section 2.Q & [SNMP Guide §5](snmp-guide.md#5-when-it-does-not-answer)). |
| **API answers 400 "NUL character" or 422 "64-bit integer"** | browser or script output | `%00`, `Input should be a 64-bit integer` | The request itself is wrong (a `%00` in the address, a page number beyond 2,000,000,000). Fix the client. |
| **Live SSE cards not updating / split-brain** | `/var/log/ephemres/ephemres-api.log` | `TelemetryRelay: subscription to`, `FastStoreEventBroker.publish error` | Verify PostgreSQL `LISTEN` or FastStore in-memory IPC state (`/run/ephemres`) (Section 2.K). |
| **Historical charts or SLA blank** | `timedatectl status` (host clock check) | Out-of-sync NTP (`System clock synchronized: no`) or wrong timezone | Synchronize NTP clock and timezone (Section 2.G). |

---

## 2. Common Issues & Solutions

### A. ICMP Polling Fails with "Operation Not Permitted" / Raw Socket Permission Denied
* **Cause**: The Ephemres daemons get raw-socket access (`CAP_NET_RAW`) from `AmbientCapabilities=CAP_NET_RAW` in their systemd units, not from a file capability on Python. A locally modified, outdated, or overridden unit file without that line (or running the engine by hand outside systemd) leaves the process without the capability. The engine then falls back to unprivileged ICMP datagram sockets or the system `ping`, and traceroutes fall back to the `traceroute` binary.
* **Fix**:
  ```bash
  # Confirm the running unit grants CAP_NET_RAW (expect: AmbientCapabilities=cap_net_raw)
  systemctl show ephemres-engine -p AmbientCapabilities
  systemctl show ephemres-api -p AmbientCapabilities

  # If missing, reinstall the shipped unit files (for the capability-using services, or all four units) and restart
  sudo cp /opt/ephemres/deploy/ephemres-{api,engine,flowd,snmpd}.service /etc/systemd/system/
  sudo systemctl daemon-reload
  sudo systemctl restart ephemres-api ephemres-engine

  # The traceroute fallback keeps its own file capability
  sudo setcap cap_net_raw+ep "$(readlink -f "$(command -v traceroute)")"
  getcap "$(readlink -f "$(command -v traceroute)")"
  ```
  Do not `setcap` the Python interpreter: the venv `python3` resolves to the system-wide interpreter, so the capability would apply to every Python process on the host.

### B. User Account Temporarily Locked Out (HTTP 403)
* **Cause**: Repeated failed logins for one username from one client IP (5 by default; set **Lockout Threshold** under **Admin Settings → Users & access → Sign-in protection**) trigger a 15-minute lockout scoped to that `IP:username` pair. The failure counter resets after 30 minutes without further failures.
* **Fix**:
  - Wait 15 minutes for the lockout to expire, or log in from a different client IP. Lockouts are shared by all API workers and survive service restarts; to lift one early: `sudo -u postgres psql -d netmon -c "DELETE FROM auth_login_failures WHERE lock_key LIKE '%:admin'"`.
  - HTTP 429 instead of 403 comes from the Nginx sign-in rate limit (10 a minute per address): wait a minute.
  - If the locked account is `admin` and the password is unknown, reset it from the server CLI (see §2C).

### C. Forgot Admin Password / Out-of-Band Recovery
`reset-admin-password.sh` always resets the built-in **`admin`** account; it takes the new password as its only (optional) argument. Do not pass a username: it would become the password.
* **Fix**:
  ```bash
  # Set a specific password
  sudo /opt/ephemres/deploy/reset-admin-password.sh '<new_password>'

  # Or run without arguments and press Enter at the prompt to auto-generate a random password
  sudo /opt/ephemres/deploy/reset-admin-password.sh
  ```
  The `admin` account must change the password at the next login. To reset any other user, sign in as an administrator and use **Admin Settings → Users & access → Reset Password**.

### D. TimescaleDB Chunk Compression Verification
* **Check Compression Status**:
  ```bash
  sudo -u postgres psql -d netmon -c "
    SELECT hypertable_name, total_chunks, number_compressed_chunks 
    FROM timescaledb_information.hypertable_compression_stats;
  "
  ```
* **Manually Trigger Compression on Older Chunks**:
  ```bash
  sudo -u postgres psql -d netmon -c "
    SELECT compress_chunk(c) 
    FROM show_chunks('endpoint_events', older_than => INTERVAL '7 days') c;
  "
  ```

### E. Frontend Shows "Unable to connect to Ephemres Server" (HTTP 502 / Connection Refused)
* **Diagnosis**:
  1. Check if the Uvicorn Native ASGI daemon is running locally:
     ```bash
     curl -I http://127.0.0.1:8000/api/v1/health
     ```
  2. Check Nginx reverse proxy configuration and error logs:
     ```bash
     sudo nginx -t
     sudo tail -n 50 /var/log/nginx/error.log
     ```
  3. Restart API service and Nginx:
     ```bash
     sudo systemctl restart ephemres-api nginx
     ```

### F. Diagnostic Traceroutes Failing or Taking Too Long
* **Cause**: The target network or endpoint is dropping UDP/ICMP probe packets, or local firewall blocks outbound traceroutes.
* **Diagnosis**:
  ```bash
  # Test traceroute manually from server CLI
  traceroute -n -w 2 -m 15 <target_ip>
  ```
* **Note**: In Ephemres, traceroute timeouts are handled gracefully and anonymous hops (`* * *`) are rendered safely without crashing topology calculations.

### G. Endpoint Telemetry, RTT Trends, or Transition Logs Appear Blank
* **Symptoms**:
  - Dashboard endpoint cards display live operational status and latency.
  - Clicking into **Endpoint Detail View** shows:
    - Blank state transition logs (*"No state transitions recorded in this period"*).
    - Blank RTT latency trend chart (*"No RTT data available for this period"*).
    - Missing state timeline history.
* **Cause**:
  - **Host Timezone Misconfiguration or Clock Skew**: The server's timezone or system clock is out of sync with the operational region or client browser. Because telemetry queries query events within strict time boundaries (`start_time <= end_dt`), a server clock lagging behind real time or configured with an incorrect timezone offset causes newly recorded events to fall outside the query window.
* **Fix**:
  1. Inspect the server's current time, timezone, and NTP synchronization:
     ```bash
     timedatectl status
     ```
  2. Set the correct regional timezone (e.g., `Europe/London`, `America/New_York`, `UTC`, `Africa/Lagos`):
     ```bash
     sudo timedatectl set-timezone <Your/Region_Timezone>
     ```
  3. Ensure Network Time Protocol (NTP) synchronization is enabled:
     ```bash
     sudo timedatectl set-ntp on
     ```
  4. Confirm that the system clock is synchronized:
     ```bash
     timedatectl
     ```
  5. Restart the monitoring daemons so queries and event logging immediately align with the synchronized clock:
     ```bash
     sudo systemctl restart ephemres-engine ephemres-api
     ```

### H. Engine Startup Crash: TimescaleDB Tuple Decompression Limit Exceeded (`max_tuples_decompressed_per_dml_transaction`)
* **Symptoms**:
  - `systemctl status ephemres-engine` shows repeated crash loops with exit status `1/FAILURE` upon daemon restart.
  - `journalctl -u ephemres-engine` displays:
    ```text
    asyncpg.exceptions.InternalServerError: current limit: 100000, tuples decompressed: 317367
    HINT: Consider increasing timescaledb.max_tuples_decompressed_per_dml_transaction or setting it to 0.
    [SQL: UPDATE endpoint_events SET end_time = ... WHERE end_time IS NULL]
    ```
* **Cause**:
  - `endpoint_events` is a TimescaleDB hypertable with an automated chunk compression policy for records older than 7 days.
  - When the engine restarts after an outage or extended operations where unclosed historical events accumulated in compressed chunks, updating rows without bounding the query forces TimescaleDB to decompress all historical chunks across database history.
  - TimescaleDB's default safety limit (`max_tuples_decompressed_per_dml_transaction = 100000`) halts the update with an `InternalServerError` unless disabled. Note that `install.sh`, `upgrade.sh`, and `resolve_startup_state()` configure this setting automatically in `v3.3.6`, so manual remediation is mainly needed on custom PostgreSQL setups or restricted database roles.
* **Fix**:
  1. Configure the decompression limit threshold to 0 (unlimited) at the database level:
     ```bash
     sudo -u postgres psql -d netmon -c "ALTER DATABASE netmon SET timescaledb.max_tuples_decompressed_per_dml_transaction = 0;"
     ```
  2. Sanitize legacy historical unclosed events trapped in compressed chunks:
     ```bash
     sudo -u postgres psql -d netmon -c "
     DO \$\$
     BEGIN
         IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'timescaledb') THEN
             PERFORM set_config('timescaledb.max_tuples_decompressed_per_dml_transaction', '0', false);
         END IF;
         UPDATE endpoint_events
         SET end_time = start_time,
             duration_seconds = 0
         WHERE end_time IS NULL
           AND start_time < NOW() - INTERVAL '7 days';
     END \$\$;"
     ```
  3. Restart the monitoring engine:
     ```bash
     sudo systemctl restart ephemres-engine
     ```

### I. Admin Repeatedly Logged Out After Switching Storage Driver (Multi-Worker Session Store Desynchronization)
* **Symptoms**:
  - The administrator toggles **Performance Mode** (FastStore In-RAM IPC) in the Admin Settings console.
  - The administrator is immediately logged out back to the login page.
  - Upon logging back in, navigating to the **Admin Settings** tab immediately kicks the administrator back to `/login` on every attempt.
  - The issue persists until the API daemon is restarted.
* **Cause**:
  - In production, `ephemres-api` operates under Uvicorn with multiple worker processes (`--workers 2`).
  - Worker processes have isolated memory spaces. In legacy releases prior to v3.3.5, updating `performance_mode` via `PATCH /api/v1/settings` re-initialized the storage driver only in the worker process that handled the HTTP request.
  - The other worker remained connected to PostgreSQL, creating an in-memory split-brain state where Worker 1 validated sessions against FastStore while Worker 2 validated sessions against PostgreSQL.
  - Navigating to Admin Settings triggers concurrent HTTP requests. Any request routed to the desynchronized worker returned `HTTP 401 Unauthorized`, causing the frontend router interceptor to clear credentials and redirect to `/login`.
* **Fix**:
  1. **Immediate Service Realignment**:
     Restart the API daemon to synchronize all Uvicorn worker processes from the persisted database settings:
     ```bash
     sudo systemctl restart ephemres-api
     ```
  2. **Permanent Resolution**:
     Ephemres stores all sessions and sign-in lockouts in PostgreSQL (`user_sessions`, `auth_login_failures`) across all workers, and broadcasts `performance_mode` updates via PostgreSQL `LISTEN`/`NOTIFY` (`SYSTEM_SETTINGS_SYNC`), eliminating worker split-brain states automatically without service restarts.

### J. PostgreSQL Connections: Busy Pool or Too Many Clients
Each Ephemres process keeps a pool of database connections: every API worker 10 (set in
`ephemres-api.service`), the engine and flowd `database.pool_size + database.max_overflow`
(20 by default) plus one each, and `ephemres-snmpd` 5 (`EPHEMRES_PROCESS=snmpd`) plus one (6).
On top of its pool an API worker holds up to five connections that listen for live events, and the
one worker that sends alerts two more (with Performance Mode on it is one per worker, but a worker
goes back to five whenever FastStore is unreachable, so the startup check counts five). With the
default 2 workers that is at most 80 connections, against PostgreSQL's default `max_connections = 100`
(3 reserved for superusers).

* **Symptoms**:
  - At API startup the log warns `Database connection budget exceeded: ...`, naming the numbers.
    Startup continues, but under load the last connections to open fail.
  - `ephemres-api` or `ephemres-engine` logs display:
    ```text
    asyncpg.exceptions.TooManyConnectionsError: sorry, too many clients already
    ```
  - Requests answer **503** with `Retry-After` ("Ephemres can't reach its database right now"),
    and `/api/v1/health/readiness` (or `/health/readiness` when probing `127.0.0.1:8000` directly) answers 503 with `"database": {"status": "busy"}`. Every pooled
    connection stayed in use for `database.pool_timeout` seconds (5): usually a long lock or a
    slow query is holding them.
* **Cause**:
  - **Too many clients:** the pools together exceed `max_connections`, typically after raising
    `EPHEMRES_API_WORKERS` (three workers fit the default 100 with the engine's, flowd's, and
    snmpd's pools, at 95 connections; a fourth does not, at 110).
  - **Busy pool:** the pool is full of connections waiting on something else.
* **Fix**:
  1. See who holds connections and what they wait on:
     ```bash
     sudo -u postgres psql -c "SELECT usename, application_name, state, wait_event_type, count(*) FROM pg_stat_activity GROUP BY 1, 2, 3, 4 ORDER BY 5 DESC;"
     ```
  2. For a busy pool, find what blocks the waiting sessions (`SELECT pid, pg_blocking_pids(pid), query FROM pg_stat_activity WHERE cardinality(pg_blocking_pids(pid)) > 0;`) and end that session or let it finish.
  3. For too many clients, either lower the pools or raise `max_connections`. The API's worker
     count and pool are set in its unit; change them with an override, which upgrades keep:
     ```bash
     sudo systemctl edit ephemres-api
     # add:  [Service]
     #       Environment=EPHEMRES_API_WORKERS=3
     #       Environment=EPHEMRES_API_DB_POOL=8
     ```
     The engine's and flowd's pools are `pool_size` and `max_overflow` under `[database]` in
     `/etc/ephemres/config.toml`. To raise the limit instead, edit
     `/etc/postgresql/<version>/main/postgresql.conf`:
     ```text
     max_connections = 150
     ```
     `max_connections` only changes when PostgreSQL restarts (a reload is not enough):
     ```bash
     sudo systemctl restart postgresql
     sudo systemctl restart ephemres-api ephemres-engine ephemres-snmpd
     # If flow ingestion is enabled:
     sudo systemctl is-enabled ephemres-flowd &>/dev/null && sudo systemctl restart ephemres-flowd || true
     ```
     The API logs `Database connection budget: up to N of M connections (this worker's pool: P).`
     once the numbers fit. If `P` is not the `EPHEMRES_API_DB_POOL` you set, the line before it
     says why the setting was not used.

### K. FastStore Inspection & Diagnostics (`/run/ephemres`)
* **Symptoms**:
  - Unregistered flow exporter banner not updating, or real-time event broadcasts stalling when Performance Mode is active.
* **Files**: FastStore keeps its SQLite file in `/run/ephemres` (`/dev/shm` when that is missing): `ephemres_faststore_u<uid>_db0.sqlite3`, shared by every service for events and exporter discovery. Sessions and sign-in lockouts are stored in PostgreSQL in both modes, so a reboot signs nobody out. Flows pass directly from the collector to the aggregator in memory rather than through FastStore; for flow loss see `journalctl -u ephemres-flowd | grep "last minute"` ([NetFlow guide §7](netflow-guide.md)).
* **Diagnosis**:
  1. Inspect the files' existence, permissions, and size:
     ```bash
     sudo ls -lh /run/ephemres/ephemres_faststore*
     ```
  2. Query FastStore internal tables using the standard `sqlite3` CLI:
     ```bash
     SHARED_DB=$(sudo ls /run/ephemres/ephemres_faststore_*_db0.sqlite3 2>/dev/null | head -n 1)
     sudo sqlite3 "${SHARED_DB}" "SELECT k FROM kv_store LIMIT 20;"
     ```
  3. A process that finds a FastStore file corrupt recreates it only when no other process has it open; otherwise it stops with
     `FastStore database ... is corrupt ... but other processes still use it`. A locked file is never recreated: it is waited for.
     To recreate the files by hand, stop every service first:
     ```bash
     sudo systemctl stop ephemres-api ephemres-engine ephemres-flowd ephemres-snmpd
     sudo rm -f /run/ephemres/ephemres_faststore* /dev/shm/ephemres_faststore*
     sudo systemctl start ephemres-api ephemres-engine ephemres-flowd ephemres-snmpd
     ```

### L. Audit log health and latency from before v3.3.5
* **What you see**: in an endpoint's audit log (state transition history), some older periods show a health or average latency that doesn't fit the period. For example, an UP period of several hours that ended in an outage shows **0 % health** and no latency, or a DOWN period shows a latency.
* **Why**: before v3.3.5, a period kept the figures of its **last minute** when it ended, not of the whole period. The last minute of an UP period that ends in an outage is the first failed one. v3.3.5 records the whole period's figures, so this only affects periods that ended before the upgrade. Uptime %, incidents and durations were always right; only the health and latency columns of those periods are affected.
* **Do you need to fix it?** No. Nothing else depends on these figures. Correct them if you or your customers read the audit log of the weeks or months before the upgrade, for example in reports or when investigating past incidents.
* **What can be corrected**:
  - **Health:** corrected exactly for the whole history, because every version recorded how many probes were answered in each period.
  - **Average latency:** corrected only for periods whose per-minute probe history still exists. That history started with v3.3.5 and is kept for 30 days, so periods from before the upgrade keep the latency they show now.
* **How**:
  1. **Check first.** This writes nothing: it only tells you how many periods would change, how far back they go, and how many are in compressed storage.
     ```bash
     sudo /opt/ephemres/deploy/repair-audit-history.sh
     ```
  2. **Correct them**, if you decide to:
     ```bash
     sudo /opt/ephemres/deploy/repair-audit-history.sh --apply
     ```
     The services can keep running. Work is done in 30-day steps, each saved as it finishes, so if it is interrupted, run the same command again and it carries on. Periods that are already right are never rewritten.
  3. **Optionally, correct only recent history:** for example `--since 2026-01-01`, together with `--apply` or on its own.
* **What it costs**: on a server with a long history, most of the affected periods are in compressed storage (older than 7 days). Correcting them makes the database decompress and rewrite that part of the history. It takes longer and temporarily uses extra disk space; the next compression job compresses it again. The check in step 1 tells you how many periods are affected, so you can choose a quiet time, or use `--since` to limit the work. Take a backup first if you want to be able to go back (see section 3).
* **The upgrade tells you**: when an upgrade to v3.3.5 or later finds such periods, its last lines say so with the command for step 1. If it says nothing, there is nothing to correct.

### M. Changes Refused with HTTP 403: "came from another site's page" (v3.3.6)
Since v3.3.6 the API refuses a change (`POST`, `PUT`, `PATCH`, `DELETE`) that a browser sends from a page whose address is not the API's own. This stops another website from acting on a signed-in user's session.

* **Symptoms**: signing in or saving anything fails; the API log has
  `Refused POST /api/v1/auth/login sent from https://other.example (Host: monitor.example). If that is this server's own page, add it to api.allowed_origins.`
* **Causes and fixes**:
  1. **The front end is served from another address than the API** (a separate host, or a reverse proxy in front that rewrites the `Host` header). Either make the proxy pass the original host (`proxy_set_header Host $host;`, as the shipped nginx site does), or add the page's address to `[api] allowed_origins` in `/etc/ephemres/config.toml` (scheme, host and port exactly as in the browser's address bar) and restart `ephemres-api`.
  2. **A development setup** where the dev server rewrites the host. The shipped `frontend/vite.config.js` passes it on (`changeOrigin: false`); a custom proxy has to do the same.
  3. **The log names a site you do not know.** Then the refusal did its job: a page on that site tried to change something with a signed-in user's session. Nothing was changed.
* Scripts are not affected: a request without an `Origin` header passes.

### N. Traffic Page: Figures Could Not Be Loaded, or "The Server Is Busy" (v3.3.6)
The Traffic page loads each of its parts on its own and names the ones that failed.

* **"the server took too long to answer for this period"** (HTTP 504): one query passed the 10-second limit. Pick a shorter window, or narrow the page with the filter or the device picker. On a large network the 7-day conversations view is the heaviest.
* **"The server is busy with other Traffic queries"** (HTTP 503 after a 20-second wait): the heavy Traffic views take turns on the database, a quarter of each API worker's connection pool at a time (2 per worker with the service's default `EPHEMRES_API_DB_POOL=10`), so the dashboard and alerts keep their connections. Close Traffic tabs that sit on a long window; each asks again every minute.
* If either persists on short windows, check the database (Section 2.J) and what flowd stores per minute ([Flow guide §7](netflow-guide.md)): very many distinct conversations per minute make every Traffic query slower.

### O. Database outages
What each service does while PostgreSQL is unavailable, without anyone restarting it:

* **API:** requests that need the database answer `503` with `Retry-After`, and the UI shows a notice. Nobody is signed out; sessions are valid again as soon as the database returns. `/api/v1/health/liveness` stays `200` and `/api/v1/health/readiness` answers `503` (the same endpoints at `/health/liveness` and `/health/readiness` apply when querying `127.0.0.1:8000` directly). Listeners for live events and alerts reconnect by themselves. The alert leader steps down if its database connection dies and takes part in the next election.
* **Engine:** keeps probing. Each endpoint holds up to 240 cycles (4 hours) in memory and writes them with their real times when the database returns, so history and availability come out as if it had never left. Past that, the oldest are dropped and recorded as a `DATABASE_DISCONNECT` monitoring gap.
* **Alerts:** a state change still in effect when the database returns alerts then. One that started and ended during the outage is recorded in history without an alert.
* **flowd:** keeps collecting and holds flows in memory up to `flow.buffer_memory_limit_mb`, then writes the backlog.
* **snmpd:** stays running (`Wants=postgresql.service`), logs `snmpd: scheduler error`, and retries every second. Once PostgreSQL returns, counter deltas spanning more than 3 poll intervals are discarded so multi-interval outages do not produce inflated traffic spikes.
* **Service restarts:** an engine that restarts during an outage loses what it was holding. The stop is recorded as a monitoring gap.

`systemctl stop postgresql` does not stop the Ephemres services; they wait and retry.

### P. Stuck API workers
A worker whose event loop stops running for 30 s exits and uvicorn starts a replacement. The service itself does not restart, and the other worker keeps answering meanwhile. The cause is a bug: something blocking the event loop. To find it, read the stacks the worker printed as it exited:

```bash
journalctl -u ephemres-api | grep -A25 "Event loop stuck"
```

Each thread's stack follows. The stuck one is the thread whose frames run through `asyncio/runners.py`: the line above them is where the event loop was blocked. If the stuck worker was sending alerts, the other worker takes over within a few seconds, but a state change in the 30 s it was stuck does not alert. The dashboard and history still show it. If both workers are stuck, both are replaced and requests fail for those 30 s.

### Q. SNMP Polling Issues (`ephemres-snmpd`)
* **Symptoms**:
  - Endpoint SNMP panel reports **No reply**, **Credentials refused**, or **Error**, or stops updating interface counters and LLDP/CDP neighbors.
* **Diagnosis & Fix**:
  1. Confirm global SNMP polling is enabled under **Settings → Data collection → SNMP polling** and that the endpoint has an SNMP credential set assigned.
  2. Inspect live poller logs and recent errors:
     ```bash
     sudo systemctl status ephemres-snmpd
     sudo journalctl -u ephemres-snmpd -n 100 -f
     ```
  3. Run a standalone read-only SNMP survey from the Ephemres server as user `ephemres` (which uses the same source IP and firewall/ACL path as `ephemres-snmpd`):
     ```bash
     sudo -u ephemres env PYTHONPATH=/opt/ephemres/backend:/opt/ephemres \
         /opt/ephemres/venv/bin/python -m monitoring.snmp.survey <device_ip> --version 3 --user <user> --auth sha --priv aes
     ```
  4. Verify UDP port `161` reachability and device ACLs / allow lists (e.g., Cisco ACLs, Meraki WAN appliance services, Sophos Device Access zones). For full error message meanings (including AES-192/256 key-stretching mismatches and silent v3 rejections), see [SNMP Guide §5](snmp-guide.md#5-when-it-does-not-answer).

---

## 3. Database Disaster Recovery

For complete details on cross-version restorations (including TimescaleDB internal chunk remapping, schema drift reconciliation, and `$argon2id$` to `$scrypt$` credential migrations), refer to the comprehensive [Disaster Recovery Runbook](../deploy/RESTORE.md).

### Creating an Immediate Manual Backup
```bash
sudo mkdir -p /var/backups/ephemres
# Runs as the local postgres superuser (peer authentication), so no password is needed or exposed
sudo -u postgres pg_dump -d netmon -F p | sudo tee /var/backups/ephemres/manual_backup_$(date +%Y%m%d_%H%M%S).sql > /dev/null
```

### Restoring from a Backup File (Automated Cross-Version Engine)
```bash
# Execute the automated cross-version restoration utility (prompts for the new admin password)
sudo bash /opt/ephemres/deploy/restore.sh \
  --backup-file /var/backups/ephemres/<backup_file_name>.sql
```

### Emergency Platform Verification Checklist
Following any restoration or major incident, verify platform health across all layers:
```bash
# 1. Daemon service health
sudo systemctl status ephemres-api ephemres-engine ephemres-flowd ephemres-snmpd nginx

# 2. REST API & schema version response
curl -s http://127.0.0.1:8000/api/v1/health | jq .
curl -s http://127.0.0.1:8000/api/v1/version | jq .

# 3. Raw socket capability check (units grant CAP_NET_RAW; traceroute keeps a file capability)
systemctl show ephemres-engine ephemres-api -p AmbientCapabilities
getcap "$(readlink -f "$(command -v traceroute)")"

# 4. FastStore IPC shared memory check
ls -l /run/ephemres/ephemres_faststore* /dev/shm/ephemres_faststore*
```
