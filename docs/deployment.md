# Ephemres Deployment & Operations Guide — Version 3.3.6

This guide details the procedures for installing, maintaining, and upgrading the Ephemres Network Monitoring Platform v3.3.6 on a production Linux server under the **Vertical Integration Architecture**.

---

## 1. System Requirements

- **OS:** Ubuntu 22.04 / 24.04 LTS or Debian 12+ (x86_64). The installer uses `apt`; RHEL-family distributions are not supported by `install.sh`.
- **Hardware (Minimum for Production):** 2 vCPUs, 2 GB RAM, 10–25 GB SSD (edge); 4+ vCPUs, 8 GB RAM, 50 GB+ NVMe (large scale).
- **Core Dependencies:**
  - **PostgreSQL with TimescaleDB 2**: the installer provisions PostgreSQL 16 and TimescaleDB from the official PGDG and Timescale repositories; manual installs need PostgreSQL 14+.
  - **Python 3.11+**: Ubuntu 24.04 (3.12) and Debian 12 (3.11) meet this out of the box; on Ubuntu 22.04 (3.10) install `python3.11` and `python3.11-venv` before running the installer.
  - **Node.js 20 & npm** (installed by `install.sh` from NodeSource; manual builds need Node.js 18+ for Vite 6)
  - **Nginx** (reverse proxy & TLS termination)
  - **Linux `/run/ephemres` (or `/dev/shm`)** (in-RAM shared memory for FastStore SQLite WAL)
- **Zero External Daemons:** `redis-server` is **NOT** required. FastStore runs in-memory in `/run/ephemres` (falling back to `/dev/shm`).
- **Zero Heavy C-Libraries:** `libpango-1.0-0`, `libcairo2`, and `pypdf` are **NOT** required. PDF reports are emitted directly by `app.core.pdf`.
- **Time Synchronization & Timezone:** Accurate system clock via NTP (`systemd-timesyncd` or `chrony`) and server timezone configured to match the operational region. Critical for TimescaleDB telemetry partitioning, RTT graph rendering, flow rollup boundaries, and SLA calculations.
- **Network Permissions:** `ephemres-engine` and `ephemres-api` receive `CAP_NET_RAW` via systemd `AmbientCapabilities` (raw ICMP sweeps and on-demand diagnostics). `ephemres-flowd` receives `CAP_NET_BIND_SERVICE` and `CAP_NET_RAW`, listening on UDP 2055 (NetFlow), UDP 4739 (IPFIX), and UDP 6343 (sFlow v5). `ephemres-snmpd` requires no Linux capabilities (`CapabilityBoundingSet=`, `NoNewPrivileges=yes`) and sends from ephemeral UDP ports to port 161 on polled devices.

---

## 2. Initial Installation

### Pre-Installation: System Timezone & Clock Synchronization

> [!IMPORTANT]
> Ephemres relies on strict time-window boundaries for calculating uptime percentages, transition logs, RTT telemetry graphs, and flow rollups. Ensure the server's timezone matches your operations region and NTP time sync is active before launching Ephemres services:
>
> ```bash
> # 1. Set regional timezone (e.g., Europe/London, America/New_York, UTC, Africa/Lagos)
> sudo timedatectl set-timezone <Your/Region_Timezone>
>
> # 2. Enable NTP time synchronization
> sudo timedatectl set-ntp on
>
> # 3. Confirm active timezone and NTP synchronization status
> timedatectl status
> ```

### Automated Installation

The initial installation is fully automated via `install.sh`:

```bash
sudo -i
git clone -b v3.3.6 https://github.com/dc8official/ephemres.git /opt/ephemres
cd /opt/ephemres/deploy
./install.sh
```

**What the installer executes:**
1. Adds the NodeSource (Node.js 20), PGDG, and Timescale apt repositories, then installs `postgresql-16`, `timescaledb-2-postgresql-16`, `python3-venv`, `python3-pip`, `nginx`, `certbot`, `traceroute`, `libcap2-bin`, and `nodejs`.
2. Creates dedicated system user `ephemres` and minimal virtual environment at `/opt/ephemres/venv` (installing only the 6 pinned, hash-checked packages from `backend/requirements.lock`: `uvicorn`, `httptools`, `uvloop`, `asyncpg`, `click`, `h11`).
3. Compiles the Vue 3 production bundle (`npm run build`).
4. Generates `/etc/ephemres/ephemres.env`, `/etc/ephemres/config.toml` with v3.3.6 defaults, `/etc/sudoers.d/ephemres`, `/etc/logrotate.d/ephemres`, `/etc/sysctl.d/90-ephemres.conf` (`net.core.rmem_max=8388608`), and a self-signed TLS certificate carrying `subjectAltName` entries for the configured domain, host addresses, and FQDN.
5. Tunes TimescaleDB (`timescaledb-tune`), configures `timescaledb.telemetry_level = off` and `timescaledb.max_tuples_decompressed_per_dml_transaction = 0` on the `netmon` database, and runs native async database migrations (`python3 -m app.core.migrator upgrade head`, revisions `0001`–`0028`).
6. Seeds the initial `admin` account with a randomly generated 20-character password (`must_change_password = TRUE`, displayed once at the end of installation and never written to disk).
7. Sets `cap_net_raw+ep` on the `traceroute` binary. The daemons receive `CAP_NET_RAW` from `AmbientCapabilities` in their systemd units; no capability is placed on the Python interpreter.
8. Enables and starts systemd units (`ephemres-api`, `ephemres-engine`, `ephemres-snmpd`, `ephemres-flowd` when enabled, `nginx`).

---

## 3. Upgrading to Version 3.3.6 (Zero Historical Data Loss)

### From v3.3.5, v3.3.2v or v3.3.0: run v3.3.6's own script

The `upgrade.sh` already installed by those releases can't do this upgrade properly: it fetches
its own release again unless told otherwise, and it never installs what v3.3.6 adds (the
`ephemres-snmpd` service). Fetch v3.3.6 and run its script instead:

```bash
git clone --depth 1 --branch v3.3.6 https://github.com/dc8official/ephemres.git ~/ephemres-v3.3.6
sudo bash ~/ephemres-v3.3.6/deploy/upgrade.sh
```

Clone it into a directory that allows running programs (your home directory is fine). The
upgrade builds the frontend there, and a `/tmp` mounted `noexec` would stop that build.

### From v3.3.6 on

```bash
sudo EPHEMRES_BRANCH=v3.3.7 bash /opt/ephemres/deploy/upgrade.sh   # name the release you want
```

`upgrade.sh` fetches the code itself.
- **From a git checkout,** it pulls that checkout: the branch is `EPHEMRES_BRANCH`, else the
  checkout's own branch.
- **From a copy without `.git`** (such as `/opt/ephemres`), it clones the branch from GitHub into
  `/var/lib/ephemres`: `EPHEMRES_BRANCH`, else the script's own release. Set
  `EPHEMRES_UPGRADE_STAGE_ROOT` to use another directory. It never stages in `/tmp`.
- **When the fetched release's `upgrade.sh` differs from the one running,** it hands over to it,
  so each release's own upgrade steps always run.
- **It refuses to install an older release than the one installed** (set
  `EPHEMRES_ALLOW_DOWNGRADE=1` to do it anyway). It also refuses releases older than v3.3.6.

### Automated Upgrade Lifecycle Steps:
1. **Before anything stops**, nothing on the server changes while it prepares. If any of this
   fails, the upgrade ends with the running version untouched:
   - it fetches the release (above);
   - it builds that release's frontend;
   - it downloads that release's Python packages and checks their hashes.
2. **Pre-Upgrade Database Backup**:
   - It stops the services, records which ones were running, and writes a timestamped SQL backup
     to `/var/backups/ephemres/ephemres_backup_<TIMESTAMP>.sql`.
   - If the backup fails, the upgrade ends and the services are started again.
3. **Network Capabilities**:
   - Sets `cap_net_raw+ep` on `traceroute`.
   - Removes the host-wide `cap_net_raw` file capability that earlier releases placed on the
     system Python interpreter. Other file capabilities are left untouched.
   - The refreshed unit files grant `CAP_NET_RAW` to the daemons.
4. **Smart Config Migration**: patches `/etc/ephemres/config.toml` with current defaults:
   - 5 pings at 8 s, a 2-session limit, FastStore in-RAM storage;
   - appends a `[flow]` section if none exists (existing `[flow]` sections are left intact; omitted keys such as `sflow_port`, `route_change_minutes`, and `route_ecmp_share` fall back to built-in defaults).
5. **Code & Dependency Sync**:
   - Copies the release into `/opt/ephemres`.
   - Installs the pinned packages in `backend/requirements.lock` from the files downloaded in
     step 1: `uvicorn`, `httptools`, `uvloop`, `asyncpg`, and uvicorn's `click` and `h11`. It
     goes online only if a package has to be built for this platform.
   - Removes the unused packages older releases installed with `uvicorn[standard]`.
6. **Native Async Migrations & Default Credential Check**: runs `python3 -m app.core.migrator upgrade head` (preserving all historical TimescaleDB hypertable data), then runs `python3 -m app.seed_admin --rotate-default`: if `admin` still holds the legacy installer default password, it rotates it to a random temporary password written to root-only `/opt/ephemres/admin_password_reset.txt` (with `must_change_password = TRUE`) and strips `DEFAULT_ADMIN_PASSWORD` from `.env` files.
7. **Unit Refresh & Daemon Restart**:
   - Refreshes all four systemd unit files, reloads `systemd`, and enables `ephemres-api`, `ephemres-engine`, and `ephemres-snmpd` at boot (`ephemres-flowd` is enabled only when flow ingestion is active).
   - Restarts `ephemres-api`, `ephemres-engine`, `ephemres-snmpd` and `nginx`.
   - If flow ingestion is on, starts `ephemres-flowd` and opens UDP 2055, 4739 and 6343 in UFW.
8. **Health Verification**: checks that the API answers `/api/v1/health`.

**If the upgrade fails after the services stopped**, recovery depends on how far the run progressed:
- **Before the new code was copied in:** it starts the stopped services again, on the old version.
- **After the database migrations:** it starts the new services.
- **In between** (new code, database not migrated): it leaves the services stopped and says
  so, naming the pre-upgrade backup. Neither version can run against that database.

### After Upgrading to v3.3.6: the Content-Security-Policy Header
New installs send a `Content-Security-Policy` header with the page (see [Security §9.E](security.md)). `upgrade.sh` automatically inserts `add_header Content-Security-Policy` from `deploy/nginx.conf.template` into `/etc/nginx/sites-available/ephemres` when it matches the shipped layout (saving a backup at `ephemres.pre-csp`, running `nginx -t`, and restoring on failure). Hand-edited sites, sites with a custom CSP, and kept legacy `netmon` sites are left alone with a notice — check and add the header by hand on those servers:

```bash
curl -skI https://monitor.yourdomain.com/ | grep -i content-security-policy     # prints nothing when it is missing
grep -n "Content-Security-Policy" /opt/ephemres/deploy/nginx.conf.template      # the line to copy
sudo nano /etc/nginx/sites-available/ephemres     # paste it into the "location /" block, beside the other add_header lines
                                                  # (the site is still named "netmon" where an edited v3.2.0/v3.3.0 site was kept)
sudo nginx -t && sudo systemctl reload nginx
```

Nothing else in v3.3.6 needs a change on a server reached through nginx under one address. If your front end is served from a different address than the API (unusual), list that address in `[api] allowed_origins`: since v3.3.6 the API refuses changes sent from a page at any other address ([Security §6.A](security.md)).

### After Upgrading from v3.2.0 / v3.3.0 (netmon layout)
The upgrade keeps the old install so you can roll back: `/opt/netmon`, `/etc/netmon` (with a second copy of the database password and secret key), the disabled `netmon-*` units, their sudo rule and logrotate file, `/var/log/netmon`, the `netmon` user, and `redis-server`, which keeps running although v3.3.6 never uses it. Once the upgraded server has proved itself, remove them with the optional cleanup script. It lists what it would remove and changes nothing until you add `--apply`:

```bash
sudo /opt/ephemres/deploy/cleanup-netmon.sh
sudo /opt/ephemres/deploy/cleanup-netmon.sh --apply
```

It refuses to run while `ephemres-api` or `ephemres-engine` is down, while a `netmon-*` unit is enabled, when `/etc/ephemres/ephemres.env` lacks its own secret key or database password, when `/etc/ephemres/config.toml` is missing (the app would be reading `/etc/netmon/config.toml`), or when an Ephemres unit, env or config file or an enabled nginx site still refers to `/opt/netmon`, `/etc/netmon` or `/var/log/netmon`. It never touches the database (`netmon` / `netmon_user` stay in use), keeps the nginx site that is live, and keeps Redis while any client is connected to it (a client that connects only now and then can't be seen, so check for one first). Kept backups are handed to root before the `netmon` user is deleted. `--remove-backups` also deletes `/var/backups/netmon`; `--purge-packages` also purges `redis-server` and the PDF libraries v3.3.0 needed, each only when apt would remove nothing else with it. Afterwards, a rollback to v3.3.0 means a fresh v3.3.0 install restored from the pre-upgrade backup.

---

## 4. Disaster Recovery & Backup Restoration (Same-Version or Cross-Version `v3.1.35s` / `v3.2.0` / `v3.3.0` / `v3.3.1n` / `v3.3.2v` / `v3.3.5` → `v3.3.6`)

Ephemres includes an automated schema-reconciling restore engine (`deploy/restore.sh` / `python3 -m app.core.restore`) that safely migrates backups from `v3.1.35s` (end of support), `v3.2.0`, `v3.3.0` (LTS), `v3.3.1n`, `v3.3.2v`, `v3.3.5`, or `v3.3.6`:

```bash
# Interactive restore (prompts for a new admin password; leave blank to keep the one in the backup)
sudo bash /opt/ephemres/deploy/restore.sh /var/backups/ephemres/ephemres_backup_YYYYMMDD.sql.gz

# Non-interactive restore via environment variable (avoids exposing password in ps/argv)
sudo bash -c 'EPHEMRES_RESTORE_ADMIN_PASSWORD="NewSecureAdminPassword123!" \
  /opt/ephemres/deploy/restore.sh /var/backups/ephemres/ephemres_backup_YYYYMMDD.sql.gz'

# Or via --admin-password CLI flag (note: visible to local users in the process list while running)
sudo bash /opt/ephemres/deploy/restore.sh /var/backups/ephemres/ephemres_backup_YYYYMMDD.sql.gz \
  --admin-password 'NewSecureAdminPassword123!'
```

See [`deploy/RESTORE.md`](../deploy/RESTORE.md) for full details on cross-version column reconciliation, TimescaleDB chunk remapping, and `SECRET_KEY` migration.

---

## 5. Storage Driver & Flow Configuration

Ephemres configuration is declared in `/etc/ephemres/config.toml`:

> [!NOTE]
> The default database name `netmon` and role `netmon_user` predate the Ephemres rename and are kept deliberately, so upgrades and cross-version restores keep working against existing databases. Likewise, the FastStore section is still named `[redis]` (`[faststore]` is also accepted), and its `host`/`port` keys are ignored because FastStore is an in-process store.

```toml
[database]
host = "localhost"
port = 5432
name = "netmon"
user = "netmon_user"

[monitoring]
interval_seconds = 60
ping_count = 5
ping_interval_seconds = 8
state_confirmation_cycles = 3
retention_days = 730

[api]
host = "127.0.0.1"
port = 8000
allowed_origins = ["https://monitor.yourdomain.com"]

[security]
session_timeout_minutes = 120       # v3.3.6+: only seeds viewer timeouts at the upgrade; set per account in the UI
max_active_sessions_per_user = 2    # v3.3.6+: the session limit new accounts start with
hsts_enabled = true

[redis]
# FastStore shared-memory configuration (in-RAM /run/ephemres or /dev/shm)
host = "127.0.0.1"
port = 6379
db = 0
enabled = true
performance_mode = false

[flow]
enabled = false
netflow_port = 2055
ipfix_port = 4739
sflow_port = 6343
sampling_multiplier = 1
buffer_memory_limit_mb = 512
route_change_minutes = 3
route_ecmp_share = 0.2

[logging]
level = "INFO"
log_dir = "/var/log/ephemres"
```

> [!NOTE]
> **`[api] allowed_origins`** lists the addresses a front end may be served from when it is not the API's own address. It sets the CORS headers and decides which pages may send changes: a `POST`, `PUT`, `PATCH` or `DELETE` from a page at another address answers `403`. A page served by the same nginx site as the API always passes, whatever this list holds, so the placeholder value is harmless on a standard install.
>
> **`[flow] sampling_multiplier`** accepts 1 to 1,000,000; the service refuses to start with a larger value. It applies to exporters that sample without reporting their rate.

> [!NOTE]
> **Performance Mode Toggling**:
> **Performance Mode** (switching between Standard PostgreSQL Mode and FastStore in-memory event routing) is managed live from the **Admin Settings UI → Data collection** tab (`PATCH /api/v1/settings`), which instantly synchronizes across all worker processes via PostgreSQL `LISTEN`/`NOTIFY`.

---

## 6. Service Management & Logging

**`ephemres-snmpd`** is installed, enabled and started by `install.sh` and `upgrade.sh`, and stays running: it polls nothing until SNMP is switched on in Settings, so the web UI needs no sudo rule for it. If it fails to start during an upgrade, the upgrade warns and carries on (the other services do not depend on it). It runs as `ephemres` with no capabilities and a database pool of 5, which the API's startup connection-budget check counts. `ephemres-api.service` sets `PYTHONPATH=/opt/ephemres/backend:/opt/ephemres` so the Settings SNMP **Test** button can invoke the survey module.

```bash
# Check service status across all daemons
sudo systemctl status ephemres-api ephemres-engine ephemres-flowd ephemres-snmpd nginx

# Live stream API server logs
sudo journalctl -u ephemres-api -f

# Live stream monitoring engine logs
sudo journalctl -u ephemres-engine -f

# Live stream flow collector logs
sudo journalctl -u ephemres-flowd -f

# Live stream SNMP poller logs (v3.3.6)
sudo journalctl -u ephemres-snmpd -f

# View rotating log files
tail -f /var/log/ephemres/ephemres-api.log
tail -f /var/log/ephemres/ephemres-engine.log
tail -f /var/log/ephemres/ephemres-flowd.log
tail -f /var/log/ephemres/ephemres-snmpd.log
tail -f /var/log/ephemres/error.log
```

---

## 7. Firewall Rules (Egress Alerts & Ingress Flow Telemetry)

### Ingress Firewall Policies (Passive Telemetry Collection)
Routers and firewalls must be permitted to stream flow datagrams to the Ephemres collector host:

| Flow Protocol | Protocol & Port | Source | Purpose |
| :--- | :--- | :--- | :--- |
| **NetFlow v5 / v9** | UDP 2055 | Exporter Routers / Switches | Raw NetFlow datagram collection |
| **IPFIX** | UDP 4739 | Exporter Routers / Firewalls | Raw IPFIX datagram collection |
| **sFlow v5** | UDP 6343 | Exporter Switches / Routers | Sampled packet headers, scaled by each sample's rate |

```bash
# Example UFW commands to allow flow ingestion from your management subnet:
sudo ufw allow proto udp from 10.0.0.0/16 to any port 2055 comment 'Ephemres NetFlow v5/v9 Ingestion'
sudo ufw allow proto udp from 10.0.0.0/16 to any port 4739 comment 'Ephemres IPFIX Ingestion'
sudo ufw allow proto udp from 10.0.0.0/16 to any port 6343 comment 'Ephemres sFlow Ingestion'
```

### Egress Firewall Policies (Enterprise Alerting)
Ephemres dispatches outbound incident notifications directly to external endpoints:

| Destination Service | Protocol & Ports | Purpose |
| :--- | :--- | :--- |
| **Microsoft Teams Workflows** | TCP 443 (HTTPS) | Webhook incident payload dispatch (`*.office.com`, `*.microsoft.com`) |
| **Discord Webhooks** | TCP 443 (HTTPS) | Rich embed alerts (`discord.com`, `discordapp.com`) |
| **Slack Webhooks** | TCP 443 (HTTPS) | Block Kit notifications (`hooks.slack.com`) |
| **Corporate SMTP Relays** | TCP 587 (STARTTLS), TCP 465 (SMTPS), or TCP 25 | Outbound alert emails to corporate exchange / cloud mail gateways |
| **External NTP Servers** | UDP 123 | Continuous system clock synchronization |
| **Polled devices (SNMP)** | UDP 161 to each device, replies back | `ephemres-snmpd` polling and the Settings **Test** button. Devices must allow the server's address (ACLs, Meraki MX allow list, Sophos device access); see [SNMP Guide](snmp-guide.md) |

---

## 8. Database Migration Execution Procedure

If executing migrations manually outside of `upgrade.sh`:

```bash
cd /opt/ephemres/backend

# Activate python virtual environment and set path
source /opt/ephemres/venv/bin/activate
export PYTHONPATH=/opt/ephemres:/opt/ephemres/backend

# Inspect pending migrations
python3 -m app.core.migrator current
python3 -m app.core.migrator heads

# Apply pending migrations
python3 -m app.core.migrator upgrade head

# Verify table and hypertable creation in PostgreSQL
sudo -u postgres psql -d netmon -c "\dt flow*"
sudo -u postgres psql -d netmon -c "SELECT hypertable_name FROM timescaledb_information.hypertables;"
```

---

## 9. Upgrading from ≤ v3.3.1 (Legacy Password Hashes)

In `v3.3.2v`, external dependency `argon2-cffi` is eliminated in favor of Python's standard library OpenSSL `hashlib.scrypt` password hashing.

Because legacy `$argon2id$` hashes cannot be validated without external C libraries, upgrading from `v3.3.1n` or earlier requires resetting legacy password hashes to secure temporary scrypt passwords:

1. When running `deploy/upgrade.sh`, the utility automatically executes:
   ```bash
   python3 -m app.reset_legacy_passwords
   ```
2. Any user account possessing a legacy non-scrypt password hash is assigned a random temporary password, converted to an `$scrypt$` hash, and flagged with `must_change_password = TRUE`.
3. The generated credentials are saved with root-only read permissions (`0o600`) to:
   ```
   /opt/ephemres/legacy_password_resets.txt
   ```
   (Format: `username<TAB>temporary_password`).
4. Administrators must securely distribute these temporary credentials to affected users and delete `/opt/ephemres/legacy_password_resets.txt`.
5. Upon first login with their temporary password, users are required to set a new password.

---

## 10. Ongoing Maintenance & Decommissioning

### Updating Provider IP Ranges (`update-provider-ranges.sh`)
The Traffic page resolves external public IP addresses against published address tables for Microsoft 365 & Teams, Google, AWS & CloudFront, Cloudflare, and Zoom (`backend/app/data/provider_ranges.json`). To refresh those ranges between releases:

```bash
# Preview changes without modifying the live table
sudo /opt/ephemres/deploy/update-provider-ranges.sh --check

# Update backend/app/data/provider_ranges.json in place (API reloads within 5 minutes, no restart needed)
sudo /opt/ephemres/deploy/update-provider-ranges.sh
```

Options:
- `--check`: downloads and reports diff counts without writing changes.
- `--from-dir DIR`: reads pre-downloaded provider lists (`microsoft.json`, `google.json`, `amazon.json`, `cloudflare-v4.txt`, `cloudflare-v6.txt`, `zoom.txt`) for air-gapped servers without Internet access.
- `--output FILE`: writes the generated JSON table to a custom path instead of `backend/app/data/provider_ranges.json`.

If any upstream fetch fails, the existing table is left untouched.

### Uninstalling / Decommissioning (`uninstall.sh`)
To stop and remove Ephemres systemd services, sudoers/sysctl rules, and Nginx site routing:

```bash
sudo /opt/ephemres/deploy/uninstall.sh [--purge-data] [--yes] [--force-purge]
```

- **Safety Backup:** Before removing services, `uninstall.sh` dumps a timestamped backup to `/var/backups/ephemres/ephemres_decommission_backup_<TIMESTAMP>.sql` alongside its `<backup>.key` secret-encryption key.
- **`--purge-data` (`--purge`, `-p`):** Drops the `netmon` PostgreSQL database and `netmon_user` role and deletes `/opt/ephemres`, `/etc/ephemres`, `/run/ephemres`, and `/var/log/ephemres` (refuses to purge if the safety backup failed unless `--force-purge` is also specified).
- **`--yes` (`-y`):** Skips interactive confirmation prompts.
