# Ephemres Database & TimescaleDB Architecture — Version 3.3.6

This document details the PostgreSQL 14+ schema design, TimescaleDB hypertable partitioning, continuous aggregates, columnar compression policies, and 4-tier lifecycle in Ephemres v3.3.6.

---

## 1. Relational Schema Architecture

```mermaid
erDiagram
    endpoints ||--o{ endpoint_events : "records state periods (Hypertable)"
    endpoints ||--o{ endpoint_probe_samples : "records per-cycle RTT/loss (Hypertable)"
    endpoints ||--o{ endpoint_baseline_routes : "stores current and normal traceroute"
    endpoints ||--o{ endpoint_route_changes : "logs route changes and flapping"
    endpoints ||--o{ endpoint_diagnostic_traces : "stores ephemeral JSONB traces"
    endpoints ||--o{ endpoint_rca_incidents : "tracks root cause outages"
    endpoints ||--o{ flow_minute_rollups : "attributes traffic (Hypertable)"
    endpoints ||--o{ flow_interface_minute_rollups : "attributes interface traffic (Hypertable)"
    endpoints ||--o{ flow_path_observations : "tracks flow forwarding paths"
    endpoints ||--o{ flow_route_changes : "records dominant path changes"
    endpoints ||--o{ traffic_alert_state : "tracks open WAN traffic alerts"
    snmp_credentials ||--o{ endpoints : "authenticates SNMP polling"
    endpoints ||--o| snmp_device_state : "stores poller profile and counters"
    endpoints ||--o{ snmp_interfaces : "stores polled interface inventory"
    endpoints ||--o{ snmp_interface_events : "records link and reboot events"
    endpoints ||--o{ snmp_interface_minute_rollups : "records SNMP traffic (Hypertable)"
    endpoints ||--o{ snmp_neighbours : "tracks LLDP/CDP neighbors"
    alert_channels ||--o{ alert_delivery_logs : "records dispatch audit"
    users ||--o{ user_sessions : "maintains active sessions"
    users ||--o{ ended_sessions : "remembers why sessions ended"
    users ||--o{ audit_logs : "records admin actions"
    roles ||--o{ users : "assigns role"
```

Standalone operational tables: `app_settings` (global runtime settings), `auth_login_failures` (per-`IP:username` brute-force lockout counters), `monitoring_service_events` (engine downtime `SERVICE_RESTART` and `DATABASE_DISCONNECT` neutralization spans).

---

## 2. Table Specifications

### `endpoints`
Stores network monitoring targets, IP addresses, operational flags, and multi-IP flow exporter mappings.
* `id` (`UUID`, Primary Key)
* `hostname` (`VARCHAR(255)`, Not Null)
* `ip_address` (`INET`, Unique, Not Null)
* `device_type` (`VARCHAR(100)`, Not Null: `ROUTER`, `SWITCH`, `SERVER`, `GATEWAY`, `ENDPOINT`, etc.)
* `device_role` (`VARCHAR(30)`, Default: `'ACTIVE_HOST'`, Not Null) — Monitoring/flow role, enforced by check constraint `ck_endpoints_device_role`: `ACTIVE_HOST` (ICMP-monitored host), `FLOW_EXPORTER` (passive flow exporter, not pinged), `HYBRID_GATEWAY` (monitored and exporting flows), `L2_SWITCH`. Cross-version restores map legacy names (`STANDARD`, `ROOT_GATEWAY`, `AGGREGATION`, `EDGE_ROUTER`, `CORE_SWITCH`, `ACCESS`, …) onto these four.
* `site` (`VARCHAR(255)`, Nullable; Migration `0023`) — Site, e.g. "Abuja". Free text, matched ignoring case (index on `lower(site)`).
* `location` (`VARCHAR(255)`, Nullable) — Location within the site, e.g. "Building A" (index on `lower(location)` from `0023`; legacy installs preserve prior location text here).
* `tags` (`TEXT[]`, Default: `'{}'`, Not Null; Migration `0023`) — Lower-case labels, at most 20, without commas, quotes, backslashes or braces (so the array's text form survives a backup). GIN index `ix_endpoints_tags` serves "has any of these tags" (`&&`). The shared filter (`services/endpoint_filter.py`) reads all three.
* `description` (`TEXT`, Nullable)
* `monitoring_enabled` (`BOOLEAN`, Default: `true`, Not Null)
* `endpoint_status` (`VARCHAR(20)`, Not Null; ORM default `'ACTIVE'`; enforced by `ck_endpoints_status`: `'ACTIVE'`, `'DISABLED'`, `'DELETED'`)
* `allow_incident_trace` (`BOOLEAN`, Default: `true`, Not Null)
* `allow_topology_discovery` (`BOOLEAN`, Default: `true`, Not Null)
* `enable_rca` (`BOOLEAN`, Default: `true`, Not Null)
* `enable_scheduled_discovery` (`BOOLEAN`, Default: `true`, Not Null)
* `is_l2_segment` (`BOOLEAN`, Default: `false`, Not Null)
* `manual_parent_id` (`UUID`, Foreign Key to `endpoints.id` `ON DELETE SET NULL`, Nullable)
* `snmp_credential_id` (`UUID`, Foreign Key to `snmp_credentials.id` `ON DELETE SET NULL`, Nullable, Indexed; Migration `0026`)
* `created_by` (`UUID`, Foreign Key to `users.id`, Nullable)
* `created_at` / `updated_at` (`TIMESTAMPTZ`, Default: `now()`, Not Null) and `deleted_at` (`TIMESTAMPTZ`, Nullable; soft delete)
* `flow_exporter_ips` (`INET[]`, Default: `'{}'::inet[]`, Not Null) — Secondary exporter IP addresses aliased to this endpoint. Indexed via GIN index `idx_endpoints_flow_exporter_ips` for high-speed array containment queries (`flow_exporter_ips @> ARRAY['192.168.1.1'::inet]`).
* `flow_interface_aliases` (`JSONB`, Default: `'{}'::jsonb`, Not Null) — Key-value dictionary mapping SNMP interface indexes (`ifIndex`) to human-readable labels, provisioned speeds (optional/`null` when unset), and link roles (`"wan"` or `"lan"`, default `"lan"`), e.g. `{"1": {"name": "WAN-Fiber", "speed_mbps": 1000, "role": "wan"}}`.

### `endpoint_probe_samples` (TimescaleDB Hypertable — Migration `0015`)
Stores per-cycle ICMP sweep metrics (one row per monitored endpoint per 60-second sweep cycle).
* `endpoint_id` (`UUID`, Primary Key, Foreign Key to `endpoints.id` `ON DELETE CASCADE`, Not Null)
* `sampled_at` (`TIMESTAMPTZ`, Primary Key, Partition Key, Not Null)
* `sent` (`SMALLINT`, Not Null) — Probes transmitted in the sweep cycle.
* `received` (`SMALLINT`, Not Null) — Replies received in the sweep cycle.
* `rtt_min_ms` / `rtt_avg_ms` / `rtt_max_ms` (`REAL`, Nullable) — Minimum, arithmetic mean, and maximum RTT (ms) across received replies (`NULL` when `received = 0`).
* `jitter_ms` (`REAL`, Nullable) — Mean absolute consecutive RTT difference across received replies.
* *Policies*: 1-day chunk interval, columnar compression after 2 days (`compress_segmentby = 'endpoint_id'`, `compress_orderby = 'sampled_at DESC'`), 30-day retention policy. Rolled up into `endpoint_probe_hourly` (continuous aggregate with `materialized_only = false`, 365-day retention).

### `flow_path_observations` & `flow_route_changes` (Migration `0017`)
Track forwarding paths observed in NetFlow/IPFIX records to and from monitored endpoints:
* **`flow_path_observations`**:
  - `exporter_id` (`UUID`, Foreign Key to `endpoints.id` `ON DELETE CASCADE`, Not Null)
  - `endpoint_id` (`UUID`, Foreign Key to `endpoints.id` `ON DELETE CASCADE`, Not Null)
  - `direction` (`VARCHAR(4)`, Not Null: `'to'` or `'from'`)
  - `in_if` / `out_if` (`INTEGER`, Not Null) — Input and output SNMP interface indices.
  - `next_hop` (`INET`, Nullable) — Forwarding next-hop router IP (`NULL` when `0.0.0.0`/`::` or not exported).
  - `first_seen` / `last_seen` (`TIMESTAMPTZ`, Not Null)
  - `bytes` (`BIGINT`, Not Null) and `flow_count` (`BIGINT`, Not Null)
  - Indexed via unique expression index `uq_flow_path_observations` on `(exporter_id, endpoint_id, direction, in_if, out_if, COALESCE(next_hop, '0.0.0.0'::inet))` and `idx_flow_path_observations_endpoint` on `(endpoint_id, last_seen DESC)`. Pruned after 30 days of inactivity.
* **`flow_route_changes`**:
  - Records sustained dominant path shifts (`id` `UUID` Primary Key, `detected_at`, `exporter_id`, `endpoint_id`, `direction`, `old_out_if`, `old_next_hop`, `new_out_if`, `new_next_hop`). Indexed on `(endpoint_id, detected_at DESC)`; retained for 90 days.
* **`endpoint_rca_incidents.flow_evidence`** (`JSONB`, Nullable):
  - Stores flow path and route-change evidence alongside RCA incidents (`paths`, `route_changes`, `traffic_after_failure`, `summary`).

### `endpoint_events` (TimescaleDB Hypertable)
Stores state periods: one row per confirmed state, extended while the state persists (`end_time`, `duration_seconds`, `monitoring_cycle_count`) and closed when the state changes.
* `id` (`UUID`, Default: `gen_random_uuid()`, Composite Primary Key, Not Null)
* `endpoint_id` (`UUID`, Foreign Key to `endpoints.id`, Not Null)
* `operational_state` (`VARCHAR(20)`, Not Null: `UP`, `DOWN`)
* `detailed_state` (`VARCHAR(30)`, Not Null: `UP`, `UP-UNSTABLE`, `DOWN-UNSTABLE`, `DOWN`)
* `success_count` / `failed_count` (`INTEGER`, Not Null; widened from `SMALLINT` in Migration `0011`) — Replies received / probes lost over the period so far.
* `health_score` (`NUMERIC(5, 2)`, Not Null) — While the period is open, the latest cycle's (the dashboard's current value); once closed, the whole period's: `success_count / total × 100`.
* `avg_rtt_ms` (`NUMERIC(10, 2)`, Nullable) — Mean RTT of received replies: the latest cycle's while open, the period's (from `endpoint_probe_samples`) once closed. Periods closed before v3.3.5 kept their last cycle's values; see `deploy/repair-audit-history.sh`.
* `is_split_event` (`BOOLEAN`, Default: `false`, Not Null) — Row created by splitting a long-running period (e.g. at the 24-hour rollover).
* `start_time` (`TIMESTAMPTZ`, Composite Primary Key, Partition Key, Not Null)
* `state_since` (`TIMESTAMPTZ`, Nullable, Migration `0019`) — Start of the unbroken state when this row continues it after a 24-hour split or an engine restart; `NULL` when the row starts the state. "In state since" is `COALESCE(state_since, start_time)` of the latest row.
* `end_time` (`TIMESTAMPTZ`, Nullable — `NULL` while the period is open)
* `duration_seconds` (`BIGINT`, Nullable)
* `monitoring_cycle_count` (`INTEGER`, Default: `1`, Not Null) — Cycles aggregated into this period.
* `created_at` (`TIMESTAMPTZ`, Default: `now()`, Not Null)

### `flow_minute_rollups` (TimescaleDB Hypertable)
Stores 1-minute aggregated passive flow metrics ingested via NetFlow v5, NetFlow v9, IPFIX and (v3.3.6) sFlow v5.
* `bucket` (`TIMESTAMPTZ`, Primary Key, Partition Key, Not Null) — 1-minute time boundary: the minute the flow started. Since v3.3.6 it is never more than a day in the past or in the future when written: flowd corrects a wrong exporter clock against the arrival time, and dates an impossible start at arrival (sFlow samples are always dated at arrival).
* `exporter_id` (`UUID`, Primary Key, Not Null) — Associated endpoint UUID (`00000000-0000-0000-0000-000000000000` for unmapped/orphan flows).
* `src_endpoint_id` (`UUID`, Nullable) — UUID of the source endpoint if matched in inventory.
* `dst_endpoint_id` (`UUID`, Nullable) — UUID of the destination endpoint if matched in inventory.
* `src_ip` (`INET`, Primary Key, Not Null) — Flow source IP address.
* `dst_ip` (`INET`, Primary Key, Not Null) — Flow destination IP address.
* `protocol` (`SMALLINT`, Primary Key, Not Null) — IANA IP protocol number (e.g. 6 = TCP, 17 = UDP, 1 = ICMP).
* `dst_port` (`INTEGER`, Primary Key, Not Null) — Destination port normalized to prevent unbounded index cardinality.
* `bytes` (`BIGINT`, Default: 0, Not Null) — Total bytes transferred in the 1-minute window. flowd leaves out a record claiming more than 2^50 bytes or packets (v3.3.6), so a sum stays inside the column.
* `packets` (`BIGINT`, Default: 0, Not Null) — Total packets transferred.
* `flow_count` (`INTEGER`, Default: 1, Not Null) — Number of discrete flow records aggregated into this rollup.
* `tcp_flags` (`SMALLINT`, Default: 0, Not Null) — Bitwise OR of the TCP flags seen across the aggregated flows (migration `0013`).
* `tos` (`SMALLINT`, Default: 0, Not Null) — Highest IP ToS/DSCP byte seen (migration `0013`). Both `tcp_flags` and `tos` exist only on `flow_minute_rollups` and `flow_conversation_hourly_rollups` (`flow_hourly_rollups` and `flow_daily_rollups` are continuous aggregates on TimescaleDB and SQL views on plain PostgreSQL, so migration `0013`'s `ALTER TABLE` blocks on them are no-ops).
* *Indexes*:
  - `idx_flow_minute_src_dst_endpoint` (`bucket`, `src_endpoint_id`, `dst_endpoint_id`)
  - `idx_flow_minute_exporter_bucket` (`exporter_id`, `bucket`)

### `flow_interface_minute_rollups` (TimescaleDB Hypertable)
Stores 1-minute directional ingress and egress interface-level traffic metrics indexed by SNMP interface index (`ifIndex`).
* `bucket` (`TIMESTAMPTZ`, Primary Key, Partition Key, Not Null) — 1-minute time bucket boundary (UTC).
* `exporter_id` (`UUID`, Primary Key, Not Null) — Associated exporter endpoint UUID.
* `interface_idx` (`INTEGER`, Primary Key, Not Null) — SNMP interface index (`ifIndex`).
* `in_bytes` (`BIGINT`, Default: 0, Not Null) — Directional ingress byte counter.
* `in_packets` (`BIGINT`, Default: 0, Not Null) — Directional ingress packet counter.
* `out_bytes` (`BIGINT`, Default: 0, Not Null) — Directional egress byte counter.
* `out_packets` (`BIGINT`, Default: 0, Not Null) — Directional egress packet counter.
* `flow_count` (`INTEGER`, Default: 0, Not Null) — Number of discrete flow records evaluated for this interface.
* *Constraints, Indexes & Policies*:
  - Primary key: `(bucket, exporter_id, interface_idx)`
  - Check constraints: `ck_flow_if_idx_positive` (`interface_idx > 0`), `ck_flow_if_in_bytes_pos` (`in_bytes >= 0`), `ck_flow_if_out_bytes_pos` (`out_bytes >= 0`)
  - Indexes: `idx_flow_if_rollups_exp_bucket` (`exporter_id`, `bucket`), `idx_flow_if_rollups_exp_if_bucket` (`exporter_id`, `interface_idx`, `bucket DESC`)
  - Daily chunk interval with 7-day retention policy (migration `0012`).
  - No columnar compression policy is configured on this table.

### `alert_channels`
Stores notification destinations and credentials with AES-256-GCM encryption.
* `id` (`UUID`, Primary Key)
* `name` (`VARCHAR(100)`, Not Null)
* `channel_type` (`VARCHAR(50)`: `TEAMS`, `DISCORD`, `SLACK`, `EMAIL_SMTP`, `GENERIC_WEBHOOK`)
* `is_enabled` (`BOOLEAN`, Default: `true`, Not Null)
* `config` (`TEXT`, Not Null) — AES-256-GCM encrypted JSON payload containing webhook URLs, SMTP passwords, tokens, etc.
* `endpoint_ids` (`JSONB`, Default: `'[]'::jsonb`, Not Null) — Target endpoint UUID filtering (empty list indicates all fleet endpoints).
* `subnet_filters` (`JSONB`, Default: `'[]'::jsonb`, Not Null) — Subnet CIDR filtering (e.g. `["10.0.0.0/24"]`).
* `severity_filters` (`JSONB`, Default: `'["DOWN", "RECOVERED"]'::jsonb`, Not Null) — Severity states triggering alert dispatch.
* `created_at` (`TIMESTAMPTZ`, Default: `now()`, Not Null)
* `updated_at` (`TIMESTAMPTZ`, Default: `now()`, Not Null)

### `alert_delivery_logs`
Audit log of all outbound dispatch attempts.
* `id` (`UUID`, Primary Key)
* `channel_id` (`UUID`, Foreign Key to `alert_channels.id` `ON DELETE CASCADE`, Not Null, Indexed)
* `channel_name` (`VARCHAR(100)`, Not Null) — Snapshot of the channel name at dispatch time.
* `endpoint_id` (`UUID`, Nullable, Indexed) and `endpoint_name` (`VARCHAR(100)`, Not Null)
* `event_type` (`VARCHAR(50)`, Not Null)
* `status` (`VARCHAR(20)`, Not Null: `DELIVERED`, `FAILED`, `THROTTLED`)
* `status_code` (`INTEGER`, Nullable) — HTTP status (or SMTP outcome) returned by the destination.
* `retry_count` (`INTEGER`, Default: 0, Not Null)
* `response_message` (`TEXT`, Nullable) — Truncated response body or error detail.
* `delivered_at` (`TIMESTAMPTZ`, Default: `now()`, Not Null, Indexed) — Dispatch time (UTC). Delivery latency is not stored.

### `endpoint_baseline_routes` — current and normal path (Migration `0024`, v3.3.6)
One row per endpoint (`endpoint_id` primary key). `hops` / `total_hops` / `updated_at` keep their columns and now mean the **current** path and when it was last traced; `services/route_paths.py` owns all of them.
* `current_since` (`TIMESTAMPTZ`, Not Null) — When the current path was confirmed.
* `normal_hops` (`JSONB`), `normal_since` (`TIMESTAMPTZ`), `normal_pinned` (`BOOLEAN`, Default `false`) — The normal path. The current path is promoted to `normal_hops` after holding for 24 hours unless `normal_pinned` is `true`. Backfilled from the current path on upgrade and on restore of an older backup.
* `pending_hops` (`JSONB`), `pending_at` (`TIMESTAMPTZ`) — A different path seen once, waiting for a second trace at least 2 minutes later.
* `recent_changes` (`TIMESTAMPTZ[]`), `flapping_since`, `last_logged_at` (`TIMESTAMPTZ`) — Changes in the last hour (4 or more: flapping) and the 15-minute log limit. Transient: not restored.

### `endpoint_route_changes` (Migration `0024`)
The route-change log: `id` (`UUID`), `endpoint_id` (FK `endpoints.id` `ON DELETE CASCADE`), `changed_at` (`TIMESTAMPTZ`), `kind` (`path_changed`, `back_to_normal`, `became_normal`, `made_normal`, `pinned`, `unpinned`, `flapping`), `trigger` (`added`, `manual`, `scheduled`, `recovery`, `route_hint`, `transit`, `ttl`, `confirm`), `from_hops` / `to_hops` (`JSONB`), `first_diff_hop` (`INTEGER`), `detail` (`TEXT`). Index on `(endpoint_id, changed_at DESC)`. Pruned after 90 days; backed up and restored.

### SNMP poller tables (Migration `0026`)
Written by `ephemres-snmpd` (`monitoring/snmp/poller.py`), read by `/api/v1/snmp/*` and `services/snmp_inventory.py`.
- **`snmp_credentials`.** Shared credential sets. Backed up and restored, with secrets
  re-encrypted like alert channels; a set whose secrets cannot be decrypted is restored empty.
  - `id` (`UUID`), `name` (`VARCHAR(64)`, unique).
  - `version` (`'2c'` / `'3'`), `username`, `auth_protocol`, `priv_protocol`, `priv_same` (one
    password for both), `context`.
  - `port` (1–65535), `timeout_ms` (500–10000), `retries` (0–3).
  - `secrets` (`TEXT`, ENC:v1: JSON of `community` / `auth_password` / `priv_password`).
  - `created_at`, `updated_at`.
- **`endpoints.snmp_credential_id`** (`UUID`, FK `ON DELETE SET NULL`, indexed). The set an
  endpoint is polled with; NULL means no SNMP. Backed up.
- **`snmp_device_state`.** One row per polled endpoint (`endpoint_id` `UUID`, Primary Key, Foreign Key to `endpoints.id` `ON DELETE CASCADE`). Transient: re-learned after a restore.
  - `status` (`pending`, `ok`, `partial`, `no_reply`, `auth_failed`, `error`), `last_error`.
  - `last_poll_at`, `last_ok_at`, `last_probe_at`, `probe_requested_at`, `last_reboot_at`,
    `inventory_at`, `updated_at` (`TIMESTAMPTZ`).
  - The clocks used to spot a reboot (`sys_uptime`, `engine_boots`, `if_table_last_change`).
  - `profile` (`JSONB`, the device profile from `monitoring/snmp/profile.py`).
- **`snmp_interfaces`.** The device's interfaces, primary key `(endpoint_id, if_index)`.
  Transient. Typed names and speeds in `flow_interface_aliases` win over these.
  - `if_name`, `if_descr`, `if_alias`, `if_type`, `speed_mbps`, `mac`.
  - `admin_status`, `oper_status`, `last_change`, `hc_counters`, `updated_at` (`TIMESTAMPTZ`).
- **`snmp_interface_events`.** `id` (`BIGSERIAL`, Primary Key), `endpoint_id` (`UUID`, Foreign Key to `endpoints.id` `ON DELETE CASCADE`), `if_index` (`INTEGER`), `if_name` (`VARCHAR(255)`), `at` (`TIMESTAMPTZ`), `kind` (`VARCHAR(16)`: `up`, `down`, `added`, `removed`, `renumbered`, `reboot`), `detail` (`TEXT`), `handled_at` (`TIMESTAMPTZ`). Indexed on `(endpoint_id, at DESC)`; kept 90 days. Transient.

### `snmp_interface_minute_rollups` and `snmp_interface_hourly_rollups` (Migration `0027`, v3.3.6)
Interface traffic from SNMP counters, written by ephemres-snmpd and read together with the flow
interface tables through `services/interface_traffic.py` (an SNMP row wins for its minute).
- **`snmp_interface_minute_rollups`.** TimescaleDB hypertable with 1-day chunks, kept 7 days,
  no foreign keys (like the flow tables). Backed up and restored as a hypertable.
  - Primary key `(bucket, exporter_id, interface_idx)`: `bucket` (`TIMESTAMPTZ`), `exporter_id`
    (the polled endpoint), `interface_idx` (its ifIndex).
  - `in_bytes`, `out_bytes`, `in_packets`, `out_packets`, `in_errors`, `out_errors`,
    `in_discards`, `out_discards` (`BIGINT`).
  - Rows exist only for minutes with something in them.
  - Built from counter deltas, which are dropped across a reset (`ifCounterDiscontinuityTime`,
    64-bit counter going back, reboot), after a gap of more than three poll intervals, or
    above 1.5× the link speed.
  - A delta is shared across the minutes it spans.
- **`snmp_interface_hourly_rollups`.** Real-time continuous aggregate (a plain view without
  TimescaleDB). Kept 365 days, refreshed hourly over the last 6 days.
  - The same sums per hour, plus `peak_in_minute_bytes`, `peak_out_minute_bytes` and
    `minutes_with_data`.
- **`snmp_device_state.counters`** (`JSONB`). Each interface's last reading `[wall time, sysUpTime,
  discontinuity, 64-bit, values]`, so a restart of snmpd carries on with deltas.

### `snmp_neighbours` and Device Inventory Columns (Migration `0028`, v3.3.6)
- **`snmp_neighbours`.** LLDP / LLDP-V2 / CDP neighbors per polled endpoint. Transient:
  re-read with each inventory, and rows not reported again are deleted.
  - `endpoint_id` (FK cascade), `nkey` (identifies a neighbor across reads; unique with the
    endpoint), `protocol`.
  - `local_if_index`, `local_port`.
  - `remote_name`, `remote_chassis`, `remote_port`, `remote_port_desc`, `remote_platform`,
    `remote_addresses` (`TEXT[]`).
  - `matched_endpoint_id` (FK `SET NULL`, indexed) and `matched_by` (`address`, `mac`, `name`).
  - `first_seen`, `last_seen`.
  - The map (`services/topology.py`) places endpoints from the matched pairs.
- **`snmp_device_state.addresses`** (`TEXT[]`) and **`sys_name`.** The device's IPv4
  addresses (ipAddrTable) and sysName, used for matching and by the transit re-trace.
- **`snmp_interface_events.handled_at`.** Set when the alert leader has acted on an up/down
  event (alert, re-trace). Claimed with `FOR UPDATE SKIP LOCKED`; partial index on unhandled
  up/down events.

### `traffic_alert_state` (Migration `0025`)
Whether a traffic alert is open on a WAN link (`services/traffic_alerts.py`), so a change of alert-dispatcher leader neither repeats nor loses one.
* `exporter_id` (`UUID`, FK `endpoints.id` `ON DELETE CASCADE`), `interface_idx` (`INTEGER`), `kind` (`VARCHAR(12)`, `CHECK`: `high_in`, `high_out`, `silent`) — Primary key together.
* `active` (`BOOLEAN`, Default `false`), `since` (`TIMESTAMPTZ`) — Open, and the first minute of the spell.
* `peak_pct` (`REAL`) — Highest utilisation in the spell, for the back-to-normal message.
* `updated_at` (`TIMESTAMPTZ`, Default `now()`).
* Included in raw `pg_dump` files, but skipped by `app.core.restore` (transient runtime state is not restored).
* The settings are `app_settings` keys (`traffic_alerts_enabled`, `traffic_alert_threshold_pct`, `traffic_alert_minutes`); a link's own rule is the `alert` entry in its `endpoints.flow_interface_aliases` value.

### `roles` & `users`
Role-based access accounts and per-account session governance (`services/session_policy.py`):
* **`roles`**: `id` (`UUID`, PK), `role_name` (`VARCHAR(30)`, Unique: `'ADMIN'`, `'VIEWER'`), `description` (`TEXT`), `created_at` (`TIMESTAMPTZ`).
* **`users`**: `id` (`UUID`, PK), `username` (`VARCHAR(50)`, Unique, Not Null), `password_hash` (`TEXT`, `$scrypt$...`, Not Null), `role_id` (`UUID`, FK `roles.id`), `is_active` (`BOOLEAN`, Default `true`), `must_change_password` (`BOOLEAN`, Default `true`), `last_login` (`TIMESTAMPTZ`), `created_at` (`TIMESTAMPTZ`), `updated_at` (`TIMESTAMPTZ`), plus v3.3.6 session columns:
  * `session_idle_minutes` (`INTEGER`, Default: 30, Not Null, `CHECK 15–240`) — Minutes without interaction before the account's sessions end. The API allows 15, 30 or 60 for `ADMIN` and 30, 60, 120 or 240 for `VIEWER`. Restoring an older backup assigns each account its role's default (`ADMIN` 30, `VIEWER` 120).
  * `max_sessions` (`INTEGER`, Default: 2, Not Null, `CHECK 1–10`) — Concurrent sessions allowed. New accounts default to `[security] max_active_sessions_per_user`.

### `user_sessions`, `ended_sessions` & `auth_login_failures`
* **`user_sessions`**: One row per signed-in session; every API worker checks it on every request.
  * `id` (`UUID`, Primary Key), `user_id` (`UUID`, Foreign Key to `users.id` `ON DELETE CASCADE`, Indexed), `jti` (`VARCHAR(64)`, Unique) — the token's id.
  * `created_at` (`TIMESTAMPTZ`, Not Null) — Sign-in time; an admin session ends 12 hours after it.
  * `last_activity_at` (`TIMESTAMPTZ`, Default: `now()`, Not Null; Migration `0022`) — Last real interaction (`POST /auth/activity`). Ordinary requests and the live-event stream do not move it.
  * `expires_at` (`TIMESTAMPTZ`, Not Null, Indexed) — Absolute end: sign-in plus 12 hours for admin, plus 7 days for viewers (a backstop so abandoned rows are cleaned up).
  * `client_ip` (`VARCHAR(45)`, Nullable) and `user_agent` (`VARCHAR(255)`, Nullable; Migration `0022`) — Where the session signed in from, shown in the Users tab's session list. Display only.
  * Included in raw `pg_dump` files, but skipped by `app.core.restore` (transient runtime state is not restored). Timed-out rows are deleted at each sign-in, and each deletion is recorded in `ended_sessions`.
* **`ended_sessions`** (Migration `0022`): Why a session ended, so the browser that held it can be told (`X-Session-End-Reason` on its next `401`).
  * `jti` (`VARCHAR(64)`, Primary Key) — The ended session's token id.
  * `user_id` (`UUID`, Foreign Key to `users.id` `ON DELETE CASCADE`, Not Null)
  * `reason` (`VARCHAR(32)`, Not Null): `idle_timeout`, `absolute_timeout`, `signed_in_elsewhere`, `signed_out`, `password_changed`, `ended_by_admin`.
  * `idle_minutes` (`INTEGER`, Nullable) — The timeout that applied, for `idle_timeout`.
  * `ended_at` (`TIMESTAMPTZ`, Default: `now()`, Not Null, Indexed) — Rows older than 8 days are deleted at each sign-in, by which time the token they explain has expired.
  * Included in raw `pg_dump` files, but skipped by `app.core.restore`.
* **`auth_login_failures`** (Migration `0020`): Failed sign-in lockout counters shared across API workers.
  * `lock_key` (`TEXT`, Primary Key: `"<client_ip>:<username>"`), `fail_count` (`INTEGER`, Default `0`, Not Null), `last_failure_at` (`TIMESTAMPTZ`, Not Null, Indexed via `ix_auth_login_failures_last_failure_at`), `locked_until` (`TIMESTAMPTZ`, Nullable).
  * Included in raw `pg_dump` files, but skipped by `app.core.restore`.

### `app_settings`, `monitoring_service_events`, `audit_logs`, `endpoint_diagnostic_traces` & `endpoint_rca_incidents`
* **`app_settings`**: Global key-value configuration store (`id` `UUID` PK, `setting_key` `VARCHAR(100)` Unique, `setting_value` `TEXT`, `updated_at` `TIMESTAMPTZ`).
* **`monitoring_service_events`** (Hypertable): Records monitoring blackout neutralization spans (`id` `UUID`, `event_type` `VARCHAR(50)` with `ck_monitoring_events_type` IN `'SERVICE_RESTART'`, `'DATABASE_DISCONNECT'`, `'SERVER_REBOOT'`, `'MONITORING_UNAVAILABLE'`, `description` `TEXT`, `start_time` `TIMESTAMPTZ`, `end_time` `TIMESTAMPTZ`, `duration_seconds` `BIGINT`, `created_at` `TIMESTAMPTZ`).
* **`audit_logs`**: Administrative action ledger (`id` `UUID` PK, `user_id` `UUID` FK `users.id`, `action` `VARCHAR(100)`, `target_type` `VARCHAR(50)`, `target_id` `UUID`, `details` `JSONB`, `created_at` `TIMESTAMPTZ`).
* **`endpoint_diagnostic_traces`** (Migration `0003`): Historical traceroute snapshots (`id` `UUID` PK, `endpoint_id` `UUID` FK `endpoints.id` `ON DELETE CASCADE`, `timestamp` `TIMESTAMPTZ`, `trigger_reason` `VARCHAR(50)`, `trace_data` `JSONB`). Indexed on `(endpoint_id, timestamp)`.
* **`endpoint_rca_incidents`** (Migration `0004`, `flow_evidence` in `0017`): Root-cause analysis ledger (`id` `UUID` PK, `endpoint_id` `UUID` FK `endpoints.id` `ON DELETE CASCADE`, `incident_timestamp` `TIMESTAMPTZ`, `status_at_execution` `VARCHAR(16)`, `failed_hop_number` `INTEGER`, `failed_hop_ip` `VARCHAR(45)`, `last_known_good_hop_ip` `VARCHAR(45)`, `rca_summary` `TEXT`, `baseline_snapshot` `JSONB`, `failure_trace_snapshot` `JSONB`, `flow_evidence` `JSONB`, `is_resolved` `BOOLEAN`). Indexed on `(endpoint_id)`.

---

## 3. 4-Tier Hierarchical Storage Lifecycle

To deliver real-time sub-second forensic drill-down while keeping long-term disk growth bounded, flow telemetry is stored across 4 tiered stages:

| Tier | Storage Engine | Retention | Granularity | Compression / Aggregation | Use Case |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Tier 1** | flowd's in-memory accumulator | 10 Seconds (longer only while the database is unreachable, up to `flow.buffer_memory_limit_mb`) | 1 Minute | Summed per exporter, conversation and minute before each write | Absorbs bursts between database writes; not queryable. |
| **Tier 2** | TimescaleDB Hypertables (`flow_minute_rollups`, `flow_interface_minute_rollups`, `snmp_interface_minute_rollups`) | `flow_minute_rollups`: 90 Days; `flow_interface_minute_rollups` & `snmp_interface_minute_rollups`: 7 Days | 1 Minute | `flow_minute_rollups`: native columnar compression after 1 day (85%+ disk savings). Interface minute tables: uncompressed | Short-term forensic queries, detailed talker attribution, SNMP/flow interface throughput. |
| **Tier 3** | TimescaleDB Continuous Aggregates (`flow_hourly_rollups`, `flow_conversation_hourly_rollups`, `flow_interface_hourly_rollups`, `snmp_interface_hourly_rollups`, `endpoint_probe_hourly`) | `flow_hourly_rollups`: 30 Days; `flow_conversation_hourly_rollups`: 90 Days; `flow_interface_hourly_rollups`, `snmp_interface_hourly_rollups` & `endpoint_probe_hourly`: 365 Days | 1 Hour | Materialized Views with `materialized_only = false` and auto-refresh policies | Weekly / monthly capacity trends, 30-day interface p95/peak utilization, and long-term probe RTT/loss trends. |
| **Tier 4** | TimescaleDB Continuous Aggregate (`flow_daily_rollups`) | 365 Days | 1 Day | Materialized View (`materialized_only = false`) with auto-refresh policy (`start_offset: 60d`, `end_offset: 1d`) | Annual capacity planning, ISP billing auditing, executive reporting. |

### A. What each flow table keeps

Each tier above the minute table drops detail to stay small, which limits what it can answer:

| Table | Kept | Addresses (src/dst IP) | Endpoints (src/dst) | Router, protocol, port | QoS, TCP flags | Busiest minute |
| :--- | :--- | :---: | :---: | :---: | :---: | :---: |
| `flow_minute_rollups` | 90 days | Yes | Yes | Yes | Yes | n/a |
| `flow_hourly_rollups` | 30 days | No | Yes | Yes | No | No |
| `flow_conversation_hourly_rollups` | 90 days | Yes | Yes | Yes | Yes | No |
| `flow_daily_rollups` | 365 days | No | No | Yes | No | No |
| `flow_interface_minute_rollups` | 7 days | Per interface: in/out bytes, packets, flows | | | | n/a |
| `flow_interface_hourly_rollups` | 365 days | Per interface: in/out bytes, packets, flows | | | | Yes |

So the daily tier cannot split traffic into ingress/egress (it knows no endpoints) and is only used for the API's fleet-wide `1y`; only `flow_conversation_hourly_rollups` can name addresses above the minute table. `flow_hourly_rollups` is kept shorter than the minute table it is built from: its windows end at 30 days, and nothing longer reads it.

### B. Which table each view reads

The window picked in the UI decides the table. The UI only offers windows the tables cover: up to 30 days on the Traffic page and up to 7 days on an endpoint's Bandwidth & Flow tab. The API also accepts `1y`; see the note below the tables.

**Traffic page** (`/bandwidth`, v3.3.6). "Interface tables" means the SNMP-else-flow pair read through `services/interface_traffic.py`: `snmp_interface_*` where an interface has a row for that bucket, `flow_interface_*` otherwise. "Counted once" means the conversation tiers below, each conversation once per bucket at the largest report among the routers in scope.

| View | 1h | 6h | 24h, 7d | 30d |
| :--- | :--- | :--- | :--- | :--- |
| Now: each WAN link's rates, status line | Last 5 minutes of the interface minute tables, whatever the window | same | same | same |
| Now: usual range and today's peak | Interface hourly tables, the 28 days before this hour (busiest minute: `peak_*_minute_bytes`) | same | same | same |
| Now: link state; down times in charts and Interfaces | `snmp_device_state`, `snmp_interfaces`, `snmp_interface_events` | same | same | same |
| Per-link charts | Interface minute tables | Interface minute tables | Interface hourly tables (with each hour's busiest minute) | same |
| Combined chart, WAN edge | Interface minute tables | Interface minute tables | Interface hourly tables | same |
| Combined chart, All flows (four directions) | `flow_minute_rollups`, counted once | same | `flow_conversation_hourly_rollups`, counted once | same |
| Applications, QoS classes, traffic zones, top talkers, conversations, security tiles and table | `flow_minute_rollups`, counted once | `flow_conversation_hourly_rollups` for whole hours, `flow_minute_rollups` for the partial first hour, counted once | same | same |
| Interfaces (now, average, p95, busiest minute) | Interface minute tables | Interface minute tables | Interface minute tables (switches to interface hourly tables if estimated minute rows exceed 500,000) | Interface hourly tables (p95 over hourly averages) |

The overview's own figures (five minutes: directions, flows, packet size, anomalies) read the last 5 minutes of `flow_minute_rollups`, counted once. Conversation rows name the routers that saw them and their first and last seen time from the same tiers (to the hour beyond 2 hours); nothing new is stored for this, and busiest-minute columns (`peak_in_minute_bytes`, `peak_out_minute_bytes`) come from the hourly interface aggregates (`0016`, `0027`).

**Endpoint detail, Bandwidth & Flow Telemetry tab:**

| View | 1h, 6h | 24h, 7d |
| :--- | :--- | :--- |
| As participant: chart, applications | `flow_minute_rollups` | `flow_hourly_rollups` |
| As participant: zones | `flow_minute_rollups` | `flow_conversation_hourly_rollups` |
| As participant: QoS | `flow_minute_rollups` | `flow_conversation_hourly_rollups` |
| As exporter: chart | Interface minute tables (`snmp_interface_minute_rollups` else `flow_interface_minute_rollups`) | Interface hourly tables (`snmp_interface_hourly_rollups` else `flow_interface_hourly_rollups`) |
| Conversations (either perspective) | `flow_minute_rollups` (6h: as 24h) | `flow_conversation_hourly_rollups` for whole hours, `flow_minute_rollups` for the partial first hour |

**PDF bandwidth report** (24 hours, 7 days, 30 days or a custom range):

| Section | Range within the last 7 days | Range reaching further back |
| :--- | :--- | :--- |
| Routers, interfaces, network edge (WAN) | `interface_traffic` (`snmp_interface_minute_rollups` where polled, else `flow_interface_minute_rollups`) | `interface_traffic` (`snmp_interface_hourly_rollups` where polled, else `flow_interface_hourly_rollups`; an hour straddling the start or end counts whole) |
| Top conversations, QoS, anomalies, traffic zones | Over 2 hours: `flow_conversation_hourly_rollups` (an hour straddling the start or end counts whole) | same: covers 90 days, so a longer custom range shows only its last 90 days |

Per-endpoint views and, since v3.3.6, every Traffic page figure built from conversations (and the PDF's) count each conversation once per bucket when several routers export it (the largest report). Interface figures are per interface, so they are not merged; the WAN links' totals count each packet once at the network edge.

**API-only `1y` window:** only what the tables cover is answered. The fleet chart and applications read `flow_daily_rollups` (a full year), and interface views read the hourly interface tables (`snmp_interface_hourly_rollups` where polled, else `flow_interface_hourly_rollups` — a full year). QoS and zones in that response cover the last 90 days and say so (`qos_window_start`, `zones_window_start`). Top talkers, conversations and one endpoint's chart or applications answer `400` naming the longest window, because their tables keep 90 and 30 days.

**PDF ranges past retention:** custom ranges can span 730 days. The report states what they leave out in a note: flow detail (conversations, QoS, anomalies, zones) covers the last 90 days, router and interface totals the last 365.

---

## 4. TimescaleDB Columnar Compression & Retention Policies

### A. Telemetry Events Compression & Retention
```sql
ALTER TABLE endpoint_events SET (
    timescaledb.compress,
    timescaledb.compress_segmentby = 'endpoint_id',
    timescaledb.compress_orderby = 'start_time DESC'
);

SELECT add_compression_policy('endpoint_events', INTERVAL '7 days', if_not_exists => true);
SELECT add_retention_policy('endpoint_events', INTERVAL '730 days', if_not_exists => true);
```
Migration `0010` installs the 730-day retention policy. At startup, `ephemres-engine` aligns it with `[monitoring] retention_days` in `/etc/ephemres/config.toml` (default `730`, allowed range 30–3650), replacing the policy only when the value differs.

> [!WARNING]
> Lowering `retention_days` makes TimescaleDB drop `endpoint_events` chunks older than the new window at the next policy run. Those SLA and state-transition records cannot be recovered without a backup.

### B. Flow Minute Rollups Compression & Retention
`flow_minute_rollups` is chunked in 1-day intervals. After 1 day, chunks are converted to TimescaleDB's hybrid columnar format, yielding over **85% disk space savings**:
```sql
-- Convert to hypertable with 1-day chunk interval
SELECT create_hypertable(
    'flow_minute_rollups',
    'bucket',
    chunk_time_interval => INTERVAL '1 day',
    if_not_exists => TRUE
);

-- Columnar compression segmenting by exporter, protocol, and port
ALTER TABLE flow_minute_rollups SET (
    timescaledb.compress,
    timescaledb.compress_segmentby = 'exporter_id, protocol, dst_port',
    timescaledb.compress_orderby = 'bucket DESC'
);

-- Compress chunks older than 24 hours
SELECT add_compression_policy('flow_minute_rollups', INTERVAL '1 day', if_not_exists => TRUE);

-- Automatically purge raw minute rollups after 90 days (migration 0010; 0008 originally set 7 days)
SELECT add_retention_policy('flow_minute_rollups', INTERVAL '90 days', if_not_exists => TRUE);
```

---

## 5. Continuous Aggregates & Baseline Repair

### Hourly Flow Continuous Aggregate (`flow_hourly_rollups`)
Pre-aggregates 60 1-minute samples into 1-hour windows:
```sql
CREATE MATERIALIZED VIEW flow_hourly_rollups
WITH (timescaledb.continuous) AS
SELECT
    time_bucket('1 hour', bucket) AS bucket,
    exporter_id,
    src_endpoint_id,
    dst_endpoint_id,
    protocol,
    dst_port,
    SUM(bytes)::BIGINT AS bytes,
    SUM(packets)::BIGINT AS packets,
    SUM(flow_count)::INTEGER AS flow_count
FROM flow_minute_rollups
GROUP BY time_bucket('1 hour', bucket), exporter_id, src_endpoint_id, dst_endpoint_id, protocol, dst_port
WITH NO DATA;

SELECT add_continuous_aggregate_policy(
    'flow_hourly_rollups',
    start_offset => INTERVAL '29 days',  -- 3 days before migration 0018
    end_offset => INTERVAL '1 hour',
    schedule_interval => INTERVAL '1 hour',
    if_not_exists => TRUE
);

SELECT add_retention_policy('flow_hourly_rollups', INTERVAL '30 days', if_not_exists => TRUE);
```

### Daily Flow Continuous Aggregate (`flow_daily_rollups`)
Rolls up traffic into daily totals by exporter, protocol, and service port:
```sql
CREATE MATERIALIZED VIEW flow_daily_rollups
WITH (timescaledb.continuous) AS
SELECT
    time_bucket('1 day', bucket) AS bucket,
    exporter_id,
    protocol,
    dst_port,
    SUM(bytes)::BIGINT AS bytes,
    SUM(packets)::BIGINT AS packets,
    SUM(flow_count)::INTEGER AS flow_count
FROM flow_minute_rollups
GROUP BY time_bucket('1 day', bucket), exporter_id, protocol, dst_port
WITH NO DATA;

SELECT add_continuous_aggregate_policy(
    'flow_daily_rollups',
    start_offset => INTERVAL '60 days',  -- 7 days before migration 0018
    end_offset => INTERVAL '1 day',
    schedule_interval => INTERVAL '1 day',
    if_not_exists => TRUE
);

SELECT add_retention_policy('flow_daily_rollups', INTERVAL '365 days', if_not_exists => TRUE);
```
Migration `0014` sets `timescaledb.materialized_only = false` on both `flow_hourly_rollups` and `flow_daily_rollups` so queries over `24h`, `7d`, and `30d` windows automatically merge the newest unmaterialized minutes from `flow_minute_rollups`.

### Hourly Interface Continuous Aggregate (`flow_interface_hourly_rollups` — Migration `0016`)
Pre-aggregates per-interface minute rollups into 1-hour windows while retaining the busiest single minute (`peak_in_minute_bytes`, `peak_out_minute_bytes`) for accurate peak utilization over 30-day windows (retained 365 days, `materialized_only = false`).

Refresh windows (Migrations `0018`, `0027`): each refresh policy materializes only the buckets inside its window and then moves the aggregate's watermark, below which the real-time view reads materialized data only. Hours the job scheduler misses for longer than the window (workers disabled, database down) would never be filled in, so the windows reach as far back as retention allows: `endpoint_probe_hourly` and `flow_hourly_rollups` 29 days, `flow_daily_rollups` 60 days, `flow_interface_hourly_rollups` and `snmp_interface_hourly_rollups` 6 days (their sources keep 7), `node_historical_baselines_cagg` 28 days. A refresh only recomputes missing or invalidated buckets, so a normal hourly run still processes about one hour of data.

### Hourly Conversation Continuous Aggregate (`flow_conversation_hourly_rollups` — Migration `0021`)
One row per hour, exporter and conversation (`src_ip`, `dst_ip`, endpoint ids, `protocol`, `dst_port`) with summed `bytes`, `packets` and `flow_count`, OR-ed `tcp_flags` and the highest `tos`. It serves every view that needs addresses or ToS over more than 2 hours without scanning raw `flow_minute_rollups`. Real-time (`materialized_only = false`), no group indexes, refreshed hourly over the last 31 days and kept 90 days. History older than 31 days at migration time is not materialized. The first refresh is scheduled right after the migration and runs in the background; until it finishes, long windows stay slow and may answer `504`.

A conversation two routers report is counted once by taking the largest report per bucket at query time. In these hourly rows that is per hour: the same as per minute when the routers report it alike, and lower when it moved between routers within the hour. Long-lived flows are bucketed at their start time, so they can reach an already materialized hour; they show up after the next hourly refresh.

### Hourly Probe Continuous Aggregate (`endpoint_probe_hourly` — Migration `0015`)
Pre-aggregates `endpoint_probe_samples` into 1-hour buckets (`bucket`, `endpoint_id`, `sample_count`, `sent`, `received`, `rtt_min_ms`, reply-weighted `rtt_avg_ms`, `rtt_max_ms`, `jitter_ms`), retained for 365 days (`materialized_only = false`).

### Historical Baseline View (`node_historical_baselines`)
TimescaleDB continuous aggregates must group by `time_bucket()` on the partition column and cannot contain non-monotonic expressions such as `EXTRACT(dow FROM start_time)`. Migration `0009` therefore builds the 168-slot (day-of-week × hour) latency profile in two layers when TimescaleDB is available:

```sql
-- 1. Continuous aggregate: hourly RTT statistics per endpoint
CREATE MATERIALIZED VIEW node_historical_baselines_cagg
WITH (timescaledb.continuous) AS
SELECT
    endpoint_id,
    time_bucket('1 hour', start_time) AS bucket,
    AVG(avg_rtt_ms)::FLOAT AS hourly_mean,
    STDDEV(avg_rtt_ms)::FLOAT AS hourly_stddev
FROM endpoint_events
WHERE avg_rtt_ms IS NOT NULL
GROUP BY endpoint_id, time_bucket('1 hour', start_time)
WITH NO DATA;

SELECT add_continuous_aggregate_policy(
    'node_historical_baselines_cagg',
    start_offset => INTERVAL '28 days',
    end_offset => INTERVAL '1 hour',
    schedule_interval => INTERVAL '1 hour',
    if_not_exists => TRUE
);

-- 2. Plain view folding the hourly buckets into the weekly profile read by baseline_service.py
CREATE OR REPLACE VIEW node_historical_baselines AS
SELECT
    endpoint_id,
    EXTRACT(dow FROM bucket)::INTEGER AS day_of_week,
    EXTRACT(hour FROM bucket)::INTEGER AS hour_of_day,
    AVG(hourly_mean)::FLOAT AS historical_mean,
    AVG(hourly_stddev)::FLOAT AS historical_stddev
FROM node_historical_baselines_cagg
GROUP BY endpoint_id, EXTRACT(dow FROM bucket), EXTRACT(hour FROM bucket);
```

Without TimescaleDB (or if creating the continuous aggregate fails), `node_historical_baselines` is instead a plain view computing the same columns directly from `endpoint_events`. Either way, `baseline_service.py` reads the same schema, and the engine uses `historical_mean` / `historical_stddev` for the `μ + 3σ` latency check described in [SLA Calculation Methodology](sla-calculation.md).
