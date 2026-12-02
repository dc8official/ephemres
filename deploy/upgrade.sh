#!/usr/bin/env bash
# ==============================================================================
# Ephemres Network Monitoring Platform - Automated Upgrade Utility
# ==============================================================================

set -euo pipefail

# Color Palette for Terminal Output
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# ==============================================================================
# 1. Parse Command-Line Options
# ==============================================================================
# The release this script belongs to; bump with backend/app/version.py.
RELEASE_VERSION="3.3.6"
# Kept for the hand-over to a fetched release's own script (see fetch_release).
ORIGINAL_ARGS=("$@")
DRY_RUN=0
if [[ "${1:-}" == "--dry-run" ]]; then
    DRY_RUN=1
    echo -e "${YELLOW}[DRY-RUN MODE] Simulating upgrade operations without making mutations.${NC}"
fi

# ==============================================================================
# 2. Require Root / Administrative Privileges (bypassed in dry-run mode)
# ==============================================================================
if [[ ${EUID} -ne 0 && ${DRY_RUN} -eq 0 ]]; then
    echo -e "${RED}[ERROR] This script must be executed with root privileges (e.g., sudo ./upgrade.sh).${NC}" >&2
    exit 1
fi

echo -e "${BLUE}========================================================================${NC}"
echo -e "${BLUE}    Ephemres Network Monitoring Platform v${RELEASE_VERSION} - Upgrade Utility        ${NC}"
echo -e "${BLUE}========================================================================${NC}"

# Resolve Script and Project Root Directory
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=backup_lib.sh
source "${SCRIPT_DIR}/backup_lib.sh"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
INSTALL_DIR="/opt/ephemres"
REPO_URL="${EPHEMRES_REPO_URL:-https://github.com/dc8official/ephemres.git}"
# The branch to upgrade to: EPHEMRES_BRANCH, else the git checkout's own branch, else this
# script's release. Until v3.3.6 the last fallback was a fixed older branch, so the documented
# command (/opt/ephemres/deploy/upgrade.sh, a copy without .git) fetched that release again
# instead of the new one (upgrade test 2026-11-14, U1). To move to a later release, name it:
# sudo EPHEMRES_BRANCH=v3.3.7 bash /opt/ephemres/deploy/upgrade.sh (its own script takes over).
CURRENT_GIT_BRANCH="$(git -C "${PROJECT_ROOT}" rev-parse --abbrev-ref HEAD 2>/dev/null || echo "")"
[[ "${CURRENT_GIT_BRANCH}" == "HEAD" ]] && CURRENT_GIT_BRANCH=""  # a detached checkout names none
UPGRADE_BRANCH="${EPHEMRES_BRANCH:-${CURRENT_GIT_BRANCH:-v${RELEASE_VERSION}}}"
# This script as it was when it started: a git pull may replace the file under it.
SELF_HASH="$(sha256sum "${BASH_SOURCE[0]}" | cut -d' ' -f1)"
UPGRADE_LOG="${EPHEMRES_UPGRADE_LOG:-/var/log/ephemres/upgrade.log}"

# 3. Read Configuration Values
ENV_FILE=""
for candidate in "/etc/ephemres/ephemres.env" "${PROJECT_ROOT}/backend/.env" "${PROJECT_ROOT}/.env" "/etc/netmon/netmon.env"; do
    if [[ -f "${candidate}" ]]; then
        ENV_FILE="${candidate}"
        break
    fi
done

if [[ -n "${ENV_FILE}" ]]; then
    echo -e "${GREEN}[INFO] Loading environment configuration from ${ENV_FILE}${NC}"
    if [[ ${DRY_RUN:-0} -eq 0 ]]; then
        chmod 0600 "${ENV_FILE}"
        # The legacy /etc/netmon/netmon.env stays owned by netmon so the old install can still be
        # started for a rollback; the migrated copy in /etc/ephemres is owned by ephemres.
        if [[ "${ENV_FILE}" != "/etc/netmon/netmon.env" ]]; then
            chown ephemres:ephemres "${ENV_FILE}" 2>/dev/null || true
        fi
    fi
    # shellcheck disable=SC1090
    set -a
    source "${ENV_FILE}"
    set +a
elif [[ -f "${PROJECT_ROOT}/backend/.env" ]]; then
    echo -e "${YELLOW}[WARN] Configuration file not found in /etc/ephemres. Loading local backend/.env${NC}"
    # shellcheck disable=SC1090
    set -a
    source "${PROJECT_ROOT}/backend/.env"
    set +a
fi

# Legacy netmon layout (v3.2.0 / v3.3.0): code in /opt/netmon/noop, venv in /opt/netmon/venv,
# config and env in /etc/netmon, user netmon, units netmon-*. The ephemres units run
# /opt/ephemres/venv as user ephemres and read /etc/ephemres, so such an install is moved over
# (see migrate_legacy_config and migrate_legacy_services below).
LEGACY_NETMON=0
LEGACY_FLOWD_ENABLED=0
ADMIN_TEMP_PASSWORD=0
ADMIN_DEFAULT_ROTATED=0
AUDIT_REPAIR_AVAILABLE=0
if [[ ! -f /etc/ephemres/ephemres.env && -f /etc/netmon/netmon.env ]]; then
    LEGACY_NETMON=1
    echo -e "${YELLOW}[INFO] Legacy netmon install detected (/etc/netmon/netmon.env, no /etc/ephemres/ephemres.env): it will be migrated to the ephemres layout.${NC}"
    # v3.2/v3.3.0 install.sh enabled and started netmon-flowd unconditionally; note it before the
    # upgrade stops and disables the netmon units (see migrate_legacy_services).
    if systemctl is-enabled --quiet netmon-flowd 2>/dev/null; then
        LEGACY_FLOWD_ENABLED=1
    fi
fi

# Python 3.11 is the floor (app.config imports the stdlib tomllib module), but v3.2/v3.3.0
# installed on Python 3.10 too (Ubuntu 22.04). Check before the backup, so such a server is left
# exactly as it was instead of failing in step 6 with its services stopped.
python_is_311() {
    "$1" -c 'import sys; sys.exit(sys.version_info < (3, 11))' 2>/dev/null
}
UPGRADE_PYTHON=""
if [[ ${LEGACY_NETMON} -eq 0 && -x /opt/ephemres/venv/bin/python3 && -x /opt/ephemres/venv/bin/pip ]] \
    && python_is_311 /opt/ephemres/venv/bin/python3; then
    UPGRADE_PYTHON="/opt/ephemres/venv/bin/python3"
else
    for ver in 3.14 3.13 3.12 3.11; do
        if command -v "python${ver}" &>/dev/null && "python${ver}" -c 'import venv, ensurepip' 2>/dev/null; then
            UPGRADE_PYTHON="python${ver}"
            break
        fi
    done
fi
if [[ -z "${UPGRADE_PYTHON}" ]]; then
    echo -e "${RED}[ERROR] Ephemres v${RELEASE_VERSION} needs Python 3.11 or newer with its venv module, and this server has none.${NC}" >&2
    echo -e "${RED}        Install it and run the upgrade again, e.g.: sudo apt-get install python3.11 python3.11-venv${NC}" >&2
    echo -e "${RED}        Nothing was changed: services are still running the current version.${NC}" >&2
    exit 1
fi

DB_NAME="${EPHEMRES_DB_NAME:-${NETMON_DB_NAME:-${POSTGRES_DB:-netmon}}}"
DB_USER="${EPHEMRES_DB_USER:-${NETMON_DB_USER:-${POSTGRES_USER:-netmon_user}}}"
DB_PASS="${EPHEMRES_DB_PASSWORD:-${NETMON_DB_PASSWORD:-${POSTGRES_PASSWORD:-}}}"
DB_HOST="${EPHEMRES_DB_HOST:-${NETMON_DB_HOST:-${POSTGRES_HOST:-127.0.0.1}}}"
DB_PORT="${EPHEMRES_DB_PORT:-${NETMON_DB_PORT:-${POSTGRES_PORT:-5432}}}"

if [[ -z "${DB_PASS}" && ${DRY_RUN} -eq 0 ]]; then
    echo -e "${RED}[ERROR] Database password is unset. Please configure EPHEMRES_DB_PASSWORD in the environment or configuration file.${NC}" >&2
    exit 1
fi

# ==============================================================================
# Before anything stops: services back up on failure, the release, its frontend and packages
# ==============================================================================
# Units this upgrade stopped, so a failure can bring them back (U3). Until v3.3.6 the services
# were stopped before the backup and the download, and any later failure left monitoring and
# alerting down until someone noticed (upgrade test 2026-11-14).
PAUSED_UNITS=()
CODE_SYNCED=0        # step 5 has replaced the code in ${INSTALL_DIR}
DB_MIGRATED=0        # step 6 has run the migrations to the end
UPGRADE_FINISHED=0
STAGE_DIR=""         # a clone this script made, removed on exit
PACKAGE_DIR=""       # Python packages downloaded before the stop, removed on exit

pause_services() {
    local unit
    for unit in ephemres-engine ephemres-api ephemres-flowd ephemres-snmpd netmon-engine netmon-api netmon-flowd; do
        if systemctl is-active --quiet "${unit}" 2>/dev/null; then
            PAUSED_UNITS+=("${unit}")
            systemctl stop "${unit}" || true
        fi
    done
}

on_exit() {
    local rc=$?
    [[ -n "${STAGE_DIR}" && -d "${STAGE_DIR}" ]] && rm -rf "${STAGE_DIR}"
    [[ -n "${PACKAGE_DIR}" && -d "${PACKAGE_DIR}" ]] && rm -rf "${PACKAGE_DIR}"
    [[ ${rc} -eq 0 || ${UPGRADE_FINISHED} -eq 1 || ${#PAUSED_UNITS[@]} -eq 0 ]] && return
    if [[ ${CODE_SYNCED} -eq 0 ]]; then
        # Nothing in ${INSTALL_DIR} or the database changed: the old version comes back as it was.
        echo -e "${YELLOW}[INFO] Upgrade stopped before changing the installed code: restarting ${PAUSED_UNITS[*]}...${NC}" >&2
        systemctl start "${PAUSED_UNITS[@]}" || true
    elif [[ ${DB_MIGRATED} -eq 1 ]]; then
        # New code and a migrated database: start the new units, whatever step 7 got to.
        echo -e "${YELLOW}[INFO] Starting the upgraded services after the failure above...${NC}" >&2
        systemctl daemon-reload || true
        systemctl start ephemres-api ephemres-engine || true
        systemctl start ephemres-snmpd 2>/dev/null || true
        systemctl is-enabled ephemres-flowd &>/dev/null && systemctl start ephemres-flowd 2>/dev/null || true
    else
        # New code over a database that was not (fully) migrated: neither version can run it.
        echo -e "${RED}[ERROR] The new code is in ${INSTALL_DIR} but the database was not migrated, so the services stay stopped.${NC}" >&2
        echo -e "${RED}        Fix the error above and run the upgrade again, or restore ${BACKUP_FILE:-the pre-upgrade backup}.${NC}" >&2
    fi
}
trap on_exit EXIT

# Version of a code tree from backend/app/version.py; trees from before v3.3.6 have none, and
# print nothing (not an error: with pipefail a missing file would stop the upgrade of every
# v3.3.5 server).
tree_version() {
    [[ -f "$1/backend/app/version.py" ]] || return 0
    sed -n 's/^VERSION = "\([0-9.]*\)".*/\1/p' "$1/backend/app/version.py" 2>/dev/null | head -n1
}

# fetch_release: puts the release in SOURCE_DIR (a git checkout is pulled; a copy without .git
# clones it from GitHub into /var/lib/ephemres, not /tmp, which hardened servers mount noexec,
# U4), refuses a downgrade, and hands over to the release's own upgrade.sh when it differs from
# this one: until v3.3.6 the installed script carried on alone, so an older script missed the
# new release's steps (v3.3.5's never installed ephemres-snmpd, U2). One function, so bash has
# read all of it before git can replace this file.
fetch_release() {
    echo -e "\n${BLUE}--- Before Stopping Anything: Fetching ${UPGRADE_BRANCH} ---${NC}"
    if command -v apt-get &>/dev/null; then
        local pkg missing=""
        for pkg in git traceroute libcap2-bin rsync; do
            dpkg -l "${pkg}" 2>/dev/null | grep -q "^ii" || missing="${missing} ${pkg}"
        done
        if [[ -n "${missing}" ]]; then
            echo -e "${GREEN}[INFO] Installing missing system packages:${missing}...${NC}"
            apt-get update -qq && apt-get install -y ${missing} || true
        fi
    fi

    if [[ -n "${EPHEMRES_UPGRADE_SOURCE:-}" ]]; then
        # Handed over by an older upgrade.sh, which fetched this release already.
        SOURCE_DIR="${EPHEMRES_UPGRADE_SOURCE}"
        STAGE_DIR="${EPHEMRES_UPGRADE_STAGE_DIR:-}"
        echo -e "${GREEN}[INFO] Continuing the upgrade with this release's own script (${SOURCE_DIR}).${NC}"
    elif [[ -d "${PROJECT_ROOT}/.git" ]]; then
        echo -e "${GREEN}[INFO] Detected Git repository at ${PROJECT_ROOT}. Pulling ${UPGRADE_BRANCH}...${NC}"
        git config --global --add safe.directory "${PROJECT_ROOT}" 2>/dev/null || true
        git -C "${PROJECT_ROOT}" fetch --all --tags --prune || true
        if ! git -C "${PROJECT_ROOT}" checkout "${UPGRADE_BRANCH}"; then
            echo -e "${RED}[ERROR] Branch ${UPGRADE_BRANCH} is not in ${PROJECT_ROOT}. Nothing was changed.${NC}" >&2
            exit 1
        fi
        git -C "${PROJECT_ROOT}" pull origin "${UPGRADE_BRANCH}" \
            || echo -e "${YELLOW}[WARN] git pull failed (offline?); upgrading to the files already checked out.${NC}"
        SOURCE_DIR="${PROJECT_ROOT}"
    else
        local stage_root="${EPHEMRES_UPGRADE_STAGE_ROOT:-/var/lib/ephemres}"
        mkdir -p "${stage_root}"
        STAGE_DIR="${stage_root}/upgrade-stage-$$"
        rm -rf "${STAGE_DIR}"
        echo -e "${GREEN}[INFO] Downloading ${UPGRADE_BRANCH} from ${REPO_URL} into ${STAGE_DIR}...${NC}"
        if ! git clone --quiet --depth 1 --branch "${UPGRADE_BRANCH}" "${REPO_URL}" "${STAGE_DIR}"; then
            echo -e "${RED}[ERROR] Could not download ${UPGRADE_BRANCH} from ${REPO_URL}. Nothing was changed.${NC}" >&2
            exit 1
        fi
        SOURCE_DIR="${STAGE_DIR}"
    fi

    local target installed
    target="$(tree_version "${SOURCE_DIR}")"
    installed="$(tree_version "${INSTALL_DIR}")"
    if [[ -z "${target}" ]]; then
        echo -e "${RED}[ERROR] ${UPGRADE_BRANCH} has no backend/app/version.py: it is older than v3.3.6, and this script does not install older releases. Nothing was changed.${NC}" >&2
        exit 1
    fi
    if [[ -n "${installed}" && "$(printf '%s\n%s\n' "${target}" "${installed}" | sort -V | head -n1)" != "${installed}" \
          && "${EPHEMRES_ALLOW_DOWNGRADE:-0}" != "1" ]]; then
        echo -e "${RED}[ERROR] ${UPGRADE_BRANCH} holds v${target}, which is older than the installed v${installed}. Nothing was changed.${NC}" >&2
        echo -e "${RED}        Name the release to upgrade to, e.g. sudo EPHEMRES_BRANCH=v${installed} bash $0${NC}" >&2
        exit 1
    fi
    echo -e "${GREEN}[INFO] Upgrading v${installed:-3.3.5 or older} to v${target}.${NC}"

    if [[ -z "${EPHEMRES_UPGRADE_SOURCE:-}" && -f "${SOURCE_DIR}/deploy/upgrade.sh" ]] \
          && [[ "$(sha256sum "${SOURCE_DIR}/deploy/upgrade.sh" | cut -d' ' -f1)" != "${SELF_HASH}" ]]; then
        echo -e "${GREEN}[INFO] Handing over to v${target}'s own upgrade script.${NC}"
        trap - EXIT  # the clone is the new script's now; nothing is stopped yet
        exec env EPHEMRES_UPGRADE_SOURCE="${SOURCE_DIR}" EPHEMRES_UPGRADE_STAGE_DIR="${STAGE_DIR}" \
            EPHEMRES_BRANCH="${UPGRADE_BRANCH}" bash "${SOURCE_DIR}/deploy/upgrade.sh" "${ORIGINAL_ARGS[@]}"
    fi
}

SOURCE_DIR="${PROJECT_ROOT}"
if [[ ${DRY_RUN} -eq 0 ]]; then
    fetch_release
else
    echo -e "[DRY-RUN] Would fetch ${UPGRADE_BRANCH} (git pull of ${PROJECT_ROOT}, or a clone of ${REPO_URL} into /var/lib/ephemres) and hand over to its upgrade.sh if it differs"
fi

# Pre-Flight: the release's frontend is built before anything stops, so a failed build leaves
# the running version alone.
echo -e "\n${BLUE}--- Pre-Flight: Verifying & Compiling Frontend Production Bundle ---${NC}"
FRONTEND_DIR="${SOURCE_DIR}/frontend"
if [[ ${DRY_RUN} -eq 0 && -d "${FRONTEND_DIR}" && -f "${FRONTEND_DIR}/package.json" ]]; then
    if command -v npm &>/dev/null; then
        echo -e "${GREEN}[INFO] Building Vue 3 frontend bundle in pre-flight (${FRONTEND_DIR})...${NC}"
        if (cd "${FRONTEND_DIR}" && npm install --no-update-notifier && npm run build); then
            echo -e "${GREEN}[SUCCESS] Pre-flight frontend build completed successfully.${NC}"
        elif [[ -f "${FRONTEND_DIR}/dist/index.html" ]]; then
            echo -e "${YELLOW}[WARN] npm build failed or air-gapped network detected. Existing frontend/dist/index.html found; proceeding with pre-built assets.${NC}"
        else
            echo -e "${RED}[ERROR] Frontend build failed and no pre-built frontend/dist/index.html found. Aborting upgrade before stopping services.${NC}" >&2
            exit 1
        fi
    elif [[ -f "${FRONTEND_DIR}/dist/index.html" ]]; then
        echo -e "${GREEN}[INFO] npm command not found; air-gapped environment detected. Using existing pre-built frontend/dist/index.html.${NC}"
    else
        echo -e "${RED}[ERROR] npm command not found and no pre-built frontend/dist/index.html exists. Cannot proceed.${NC}" >&2
        exit 1
    fi
else
    echo -e "[DRY-RUN] Pre-flight frontend build check passed."
fi

# The release's Python packages, downloaded and hash-checked before anything stops; step 6 then
# installs them without the network. A netmon (v3.2 / v3.3.0) server has no venv of the new
# layout yet and its system Python usually no pip, so a throwaway venv (inside PACKAGE_DIR,
# removed on exit) provides one; the v3.3.0 -> v3.3.6 test skipped the download for that reason.
# If even that can't run, step 6 downloads them as before.
if [[ ${DRY_RUN} -eq 0 && -f "${SOURCE_DIR}/backend/requirements.lock" ]]; then
    mkdir -p "${EPHEMRES_UPGRADE_STAGE_ROOT:-/var/lib/ephemres}"
    PACKAGE_DIR="$(mktemp -d -p "${EPHEMRES_UPGRADE_STAGE_ROOT:-/var/lib/ephemres}" packages.XXXXXX 2>/dev/null || true)"
    PACKAGE_PIP=()
    if [[ -n "${PACKAGE_DIR}" ]]; then
        if "${UPGRADE_PYTHON}" -m pip --version &>/dev/null; then
            PACKAGE_PIP=("${UPGRADE_PYTHON}" -m pip)
        elif "${UPGRADE_PYTHON}" -m venv "${PACKAGE_DIR}/.pip-venv" &>/dev/null; then
            PACKAGE_PIP=("${PACKAGE_DIR}/.pip-venv/bin/python" -m pip)
        fi
    fi
    if [[ ${#PACKAGE_PIP[@]} -gt 0 ]]; then
        echo -e "${GREEN}[INFO] Downloading the release's Python packages before stopping services...${NC}"
        if ! "${PACKAGE_PIP[@]}" download --quiet --require-hashes --no-deps \
                -r "${SOURCE_DIR}/backend/requirements.lock" -d "${PACKAGE_DIR}"; then
            echo -e "${RED}[ERROR] Could not download the Python packages. Nothing was changed.${NC}" >&2
            exit 1
        fi
    else
        [[ -n "${PACKAGE_DIR}" ]] && rm -rf "${PACKAGE_DIR}"
        PACKAGE_DIR=""
        echo -e "${YELLOW}[WARN] No pip to download the Python packages with now; step 6 downloads them, after the services stop.${NC}"
    fi
fi

# 3. Pre-Upgrade Database Backup
BACKUP_DIR="/var/backups/ephemres"
TIMESTAMP=$(date +%Y%m%d_%H%M%S)
BACKUP_FILE="${BACKUP_DIR}/ephemres_backup_${TIMESTAMP}.sql"

echo -e "\n${BLUE}--- Step 1/7: Executing Pre-Upgrade Database Backup ---${NC}"
if [[ ${DRY_RUN} -eq 0 ]]; then
    if ! command -v pg_dump &> /dev/null; then
        echo -e "${RED}[ERROR] pg_dump command not found. Please install postgresql-client.${NC}" >&2
        exit 1
    fi

    # Stop the services before the backup to release database connection slots. pause_services
    # records them, so a failure from here on starts them again (on_exit).
    echo -e "${GREEN}[INFO] Pausing background services to release database connection slots...${NC}"
    pause_services

    mkdir -p "${BACKUP_DIR}"
    chown root:postgres "${BACKUP_DIR}" 2>/dev/null || true
    chmod 775 "${BACKUP_DIR}"
    echo -e "${GREEN}[INFO] Creating timestamped database dump at ${BACKUP_FILE}...${NC}"
    
    # backup_create falls back to the postgres superuser, which still connects through the
    # reserved superuser slots when the application user's connection slots are exhausted.
    if backup_create "${BACKUP_FILE}" "${DB_NAME}" "${DB_USER}" "${DB_PASS}" "${DB_HOST}" "${DB_PORT}"; then
        echo -e "${GREEN}[SUCCESS] Pre-upgrade backup successfully saved to ${BACKUP_FILE}${NC}"
        if backup_save_key "${BACKUP_FILE}" "${INSTALL_DIR}" "${INSTALL_DIR}/venv/bin/python3"; then
            echo -e "${GREEN}[INFO] Encryption key saved to ${BACKUP_FILE}.key${NC}"
        else
            echo -e "${YELLOW}[WARN] Could not determine SECRET_KEY; no key file was saved next to the backup.${NC}"
        fi
    else
        echo -e "${RED}[ERROR] Database backup failed. Aborting upgrade to preserve data safety.${NC}" >&2
        echo -e "${YELLOW}[HINT] If PostgreSQL connection slots are exhausted, stop background services first: 'systemctl stop ephemres-engine ephemres-api ephemres-flowd ephemres-snmpd' or 'systemctl restart postgresql'.${NC}" >&2
        exit 1
    fi
else
    echo -e "[DRY-RUN] Would generate SQL dump to ${BACKUP_FILE}"
fi

# 3b. Legacy netmon install: user, directories, env file and config for the ephemres units.
# Runs after the backup so nothing changes before a verified dump exists. The /etc/netmon files
# are copied, never moved; together with the pre-upgrade backup they allow a rollback.
migrate_legacy_config() {
    echo -e "\n${BLUE}--- Migrating legacy netmon configuration to /etc/ephemres ---${NC}"
    if ! id ephemres &>/dev/null; then
        useradd -r -s /usr/sbin/nologin ephemres
    fi
    local dir
    for dir in /etc/ephemres /var/log/ephemres /var/backups/ephemres /run/ephemres; do
        mkdir -p "${dir}"
        chown ephemres:ephemres "${dir}"
    done

    # NETMON_* keys are written again as EPHEMRES_* with the same values (as install.sh writes
    # both), so the database password and the key that encrypts alert channel secrets carry over.
    # A NETMON_CONFIG_PATH would point the ephemres units back at /etc/netmon, which user ephemres
    # cannot read; the config now lives in /etc/ephemres/config.toml, so that key is dropped.
    local new_env="/etc/ephemres/ephemres.env"
    {
        echo "# Migrated from /etc/netmon/netmon.env by upgrade.sh on $(date -u +%Y-%m-%dT%H:%M:%SZ)"
        awk '/^NETMON_CONFIG_PATH=/ { next }
             /^NETMON_[A-Za-z0-9_]+=/ { key = $0; sub(/=.*/, "", key); sub(/^NETMON_/, "EPHEMRES_", key);
                                        print key substr($0, index($0, "=")) }
             { print }' /etc/netmon/netmon.env
    } > "${new_env}.tmp"
    chmod 0600 "${new_env}.tmp"
    chown ephemres:ephemres "${new_env}.tmp"
    mv -f "${new_env}.tmp" "${new_env}"
    echo -e "${GREEN}[INFO] Created ${new_env} from /etc/netmon/netmon.env.${NC}"

    if [[ -f /etc/netmon/config.toml && ! -f /etc/ephemres/config.toml ]]; then
        sed 's#^log_dir = "/var/log/netmon"#log_dir = "/var/log/ephemres"#' /etc/netmon/config.toml > /etc/ephemres/config.toml
        chown root:ephemres /etc/ephemres/config.toml
        chmod 640 /etc/ephemres/config.toml
        echo -e "${GREEN}[INFO] Copied /etc/netmon/config.toml to /etc/ephemres/config.toml (log_dir -> /var/log/ephemres).${NC}"
    fi
}

if [[ ${LEGACY_NETMON} -eq 1 ]]; then
    if [[ ${DRY_RUN} -eq 0 ]]; then
        migrate_legacy_config
    else
        echo -e "[DRY-RUN] Would create user ephemres, /etc/ephemres/ephemres.env (from /etc/netmon/netmon.env) and /etc/ephemres/config.toml (from /etc/netmon/config.toml)"
    fi
fi

# 4. Smart Config Migration (In-Place Upgrade)
CONFIG_FILE=""
for cfg_candidate in "/etc/ephemres/config.toml" "/etc/netmon/config.toml"; do
    if [[ -f "${cfg_candidate}" ]]; then
        CONFIG_FILE="${cfg_candidate}"
        break
    fi
done

echo -e "\n${BLUE}--- Step 2/7: Migrating System Configuration Defaults ---${NC}"
if [[ ${DRY_RUN} -eq 0 && -n "${CONFIG_FILE}" && -f "${CONFIG_FILE}" ]]; then
    echo -e "${GREEN}[INFO] Verifying configuration settings in ${CONFIG_FILE}...${NC}"
    
    # Update ping timing budget to 5 pings @ 8.0s
    if grep -q "ping_count = 10" "${CONFIG_FILE}"; then
        sed -i 's/ping_count = 10/ping_count = 5/' "${CONFIG_FILE}"
        echo -e "${GREEN}[INFO] Updated ping_count to 5 probes.${NC}"
    fi
    if grep -q "ping_interval_seconds = 6" "${CONFIG_FILE}"; then
        sed -i 's/ping_interval_seconds = 6/ping_interval_seconds = 8/' "${CONFIG_FILE}"
        echo -e "${GREEN}[INFO] Updated ping_interval_seconds to 8s.${NC}"
    fi

    # Update session_timeout_minutes to 120 if currently 30
    if grep -q "session_timeout_minutes = 30" "${CONFIG_FILE}"; then
        sed -i 's/session_timeout_minutes = 30/session_timeout_minutes = 120/' "${CONFIG_FILE}"
        echo -e "${GREEN}[INFO] Updated session_timeout_minutes to 120 (2 hours).${NC}"
    fi

    # Add max_active_sessions_per_user if missing
    if ! grep -q "max_active_sessions_per_user" "${CONFIG_FILE}"; then
        sed -i '/\[security\]/a max_active_sessions_per_user = 2' "${CONFIG_FILE}"
        echo -e "${GREEN}[INFO] Added max_active_sessions_per_user = 2 to [security].${NC}"
    fi

    # Add [faststore] section if missing
    if ! grep -q "\[faststore\]" "${CONFIG_FILE}" && ! grep -q "\[redis\]" "${CONFIG_FILE}"; then
        cat << 'EOF' >> "${CONFIG_FILE}"

[faststore]
host = "127.0.0.1"
port = 6379
db = 0
enabled = true
performance_mode = false
EOF
        echo -e "${GREEN}[INFO] Appended [faststore] storage driver section to ${CONFIG_FILE}.${NC}"
    fi

    # Add [flow] section if missing (Network Flow Telemetry)
    if ! grep -q "\[flow\]" "${CONFIG_FILE}"; then
        cat << 'EOF' >> "${CONFIG_FILE}"

[flow]
enabled = false
netflow_port = 2055
ipfix_port = 4739
sflow_port = 6343
sampling_multiplier = 1
buffer_memory_limit_mb = 512
EOF
        echo -e "${GREEN}[INFO] Appended [flow] network telemetry section to ${CONFIG_FILE}.${NC}"
    fi
fi

# 5. Service Pause
echo -e "\n${BLUE}--- Step 3/7: Gracefully Pausing Platform Background Daemons ---${NC}"
if [[ ${DRY_RUN} -eq 0 ]]; then
    # Normally stopped for the backup already; a unit restarted since is stopped and recorded too.
    pause_services
    echo -e "${GREEN}[INFO] Platform services are stopped${PAUSED_UNITS[*]:+ (${PAUSED_UNITS[*]})}.${NC}"
else
    echo -e "[DRY-RUN] Would run: systemctl stop ephemres-engine ephemres-api ephemres-flowd ephemres-snmpd"
fi

# 6. Release already fetched and built (before anything stopped); system capabilities
echo -e "\n${BLUE}--- Step 4/7: Release ${UPGRADE_BRANCH} from ${SOURCE_DIR} & System Capabilities ---${NC}"
if [[ ${DRY_RUN} -eq 0 ]]; then
    # Ensure system user ephemres exists
    if ! id "ephemres" &>/dev/null; then
        useradd -r -s /usr/sbin/nologin ephemres || true
    fi

    # Set network capabilities for raw ICMP traceroute
    TRACEROUTE_PATH=$(command -v traceroute || true)
    if [[ -n "${TRACEROUTE_PATH}" ]]; then
        TRACEROUTE_BIN="$(readlink -f "${TRACEROUTE_PATH}" 2>/dev/null || echo "${TRACEROUTE_PATH}")"
        if [[ -f "${TRACEROUTE_BIN}" ]] && command -v setcap &>/dev/null; then
            setcap cap_net_raw+ep "${TRACEROUTE_BIN}" || true
        fi
    fi
else
    echo -e "[DRY-RUN] Would ensure the ephemres user and traceroute's raw-socket capability"
fi

# 7. Synchronize Production Files to Target Directory
echo -e "\n${BLUE}--- Step 5/7: Synchronizing Codebase & Enforcing Production Structure ---${NC}"
if [[ ${DRY_RUN} -eq 0 ]]; then
    mkdir -p "${INSTALL_DIR}" /run/ephemres /var/log/ephemres
    chown -R ephemres:ephemres /run/ephemres /var/log/ephemres 2>/dev/null || true
    if [[ "${SOURCE_DIR}" != "${INSTALL_DIR}" ]]; then
        echo -e "${GREEN}[INFO] Syncing repository files from ${SOURCE_DIR} to ${INSTALL_DIR}...${NC}"
        # Mark before rsync runs so a partial transfer does not restart old services on mixed code.
        CODE_SYNCED=1
        # --delete removes anything the source lacks, so runtime state that only exists in
        # ${INSTALL_DIR} (the venv, .env files, the password reset report) must be excluded.
        # Patterns are anchored to the transfer root: unanchored names also match deep inside
        # the venv and leave half-deleted directories behind.
        rsync -a --delete \
            --exclude='/.git' \
            --exclude='/frontend/node_modules' \
            --exclude='/venv' \
            --exclude='/.venv' \
            --exclude='/backend/venv' \
            --exclude='/backend/.env' \
            --exclude='/.env' \
            --exclude='/legacy_password_resets.txt' \
            --exclude='/admin_password_reset.txt' \
            --exclude='/tests' \
            --exclude='/pytest.ini' \
            --exclude='/scratch' \
            --exclude='/certs' \
            "${SOURCE_DIR}/" "${INSTALL_DIR}/"
        chown -R ephemres:ephemres "${INSTALL_DIR}"
    else
        CODE_SYNCED=1
    fi
else
    echo -e "[DRY-RUN] Would rsync codebase to ${INSTALL_DIR} and set ownership to ephemres:ephemres"
fi

# 8. Dependency Installation & Database Migrations
echo -e "\n${BLUE}--- Step 6/7: Upgrading Python Dependencies & Database Migrations ---${NC}"
if [[ ${DRY_RUN} -eq 0 ]]; then
    # Determine Python virtual environment path
    VENV_PATH=""
    if [[ ${LEGACY_NETMON} -eq 1 ]]; then
        # The ephemres units start /opt/ephemres/venv; the old /opt/netmon/venv stays for a rollback.
        VENV_PATH="/opt/ephemres/venv"
    elif [[ -d "/opt/ephemres/venv" ]]; then
        VENV_PATH="/opt/ephemres/venv"
    elif [[ -d "/opt/netmon/venv" ]]; then
        VENV_PATH="/opt/netmon/venv"
    elif [[ -d "${INSTALL_DIR}/backend/venv" ]]; then
        VENV_PATH="${INSTALL_DIR}/backend/venv"
    elif [[ -d "${PROJECT_ROOT}/.venv" ]]; then
        VENV_PATH="${PROJECT_ROOT}/.venv"
    fi

    # Upgrades before v3.3.2v synced with --delete and emptied /opt/ephemres/venv, leaving a
    # directory without bin/python3 or bin/pip. Rebuild it instead of failing with services stopped.
    # A venv built on Python 3.10 (allowed before v3.3.2v) is rebuilt with the pre-flight's 3.11+.
    if [[ "${VENV_PATH}" == "/opt/ephemres/venv" ]] \
        && { [[ ! -x "${VENV_PATH}/bin/python3" || ! -x "${VENV_PATH}/bin/pip" ]] || ! python_is_311 "${VENV_PATH}/bin/python3"; }; then
        VENV_PYTHON="${UPGRADE_PYTHON}"
        if [[ ${LEGACY_NETMON} -eq 1 ]]; then
            echo -e "${GREEN}[INFO] Creating ${VENV_PATH} with ${VENV_PYTHON} for the ephemres units...${NC}"
        else
            echo -e "${YELLOW}[WARN] ${VENV_PATH} is incomplete or older than Python 3.11; rebuilding it with ${VENV_PYTHON}...${NC}"
        fi
        "${VENV_PYTHON}" -m venv --clear "${VENV_PATH}"
        chown -R ephemres:ephemres "${VENV_PATH}"
    fi

    if [[ -n "${VENV_PATH}" && -f "${INSTALL_DIR}/backend/requirements.lock" ]]; then
        echo -e "${GREEN}[INFO] Upgrading Python dependencies in ${VENV_PATH}...${NC}"
        "${VENV_PATH}/bin/pip" install --upgrade pip
        # Every package pinned with its file hashes (scale and core review M5); pip moves each one
        # to the locked version, up or down, and refuses a file whose hash doesn't match.
        # Downloaded and hash-checked before the services stopped, so normally no network is
        # needed now. A package with no wheel for this platform needs its build tools from the
        # network, so if the offline install fails it is tried online (as before v3.3.6).
        if [[ -z "${PACKAGE_DIR}" ]] || ! "${VENV_PATH}/bin/pip" install --require-hashes --no-index \
                --find-links "${PACKAGE_DIR}" -r "${INSTALL_DIR}/backend/requirements.lock"; then
            "${VENV_PATH}/bin/pip" install --require-hashes -r "${INSTALL_DIR}/backend/requirements.lock"
        fi

        # Releases up to 3.3.5 installed uvicorn[standard], which added packages Ephemres never
        # used (WebSockets, --reload, --env-file and YAML log support, and what those needed).
        # The venv belongs to Ephemres alone, so remove them; pip skips any that aren't there.
        "${VENV_PATH}/bin/pip" uninstall --yes --quiet \
            websockets watchfiles python-dotenv PyYAML anyio idna sniffio typing_extensions 2>/dev/null || true

        # Earlier releases ran `setcap cap_net_raw+ep` on the resolved venv interpreter, which is the
        # system-wide Python. The units now grant CAP_NET_RAW via AmbientCapabilities, so remove that
        # host-wide file capability, but only if it is exactly the one the installer set.
        PY3_REAL="$(readlink -f "${VENV_PATH}/bin/python3" 2>/dev/null || true)"
        if [[ -n "${PY3_REAL}" ]] && [[ -f "${PY3_REAL}" ]] && command -v getcap &>/dev/null && command -v setcap &>/dev/null; then
            PY3_CAPS="$(getcap "${PY3_REAL}" 2>/dev/null | awk '{print $NF}')"
            # libcap >= 2.48 prints "cap_net_raw=ep"; older versions print "= cap_net_raw+ep".
            if [[ "${PY3_CAPS}" == "cap_net_raw=ep" || "${PY3_CAPS}" == "cap_net_raw+ep" ]]; then
                echo -e "${GREEN}[INFO] Removing legacy host-wide cap_net_raw file capability from ${PY3_REAL}...${NC}"
                setcap -r "${PY3_REAL}" || true
            elif [[ -n "${PY3_CAPS}" ]]; then
                echo -e "${YELLOW}[WARN] ${PY3_REAL} has file capabilities (${PY3_CAPS}) not set by Ephemres; leaving them unchanged.${NC}"
            fi
        fi
    else
        echo -e "${YELLOW}[WARN] Virtual environment not found at /opt/ephemres/venv. Skipping pip upgrade.${NC}"
    fi

    # Database Schema Migrations
    cd "${INSTALL_DIR}/backend"
    PYTHON_BIN=""
    if [[ -n "${VENV_PATH:-}" && -f "${VENV_PATH}/bin/python3" ]]; then
        PYTHON_BIN="${VENV_PATH}/bin/python3"
    elif [[ -f "/opt/ephemres/venv/bin/python3" ]]; then
        PYTHON_BIN="/opt/ephemres/venv/bin/python3"
    elif [[ -f "/opt/netmon/venv/bin/python3" ]]; then
        PYTHON_BIN="/opt/netmon/venv/bin/python3"
    elif [[ -f "${PROJECT_ROOT}/.venv/bin/python3" ]]; then
        PYTHON_BIN="${PROJECT_ROOT}/.venv/bin/python3"
    fi

    MIGRATOR_CMD=()
    if [[ -n "${PYTHON_BIN}" && -x "${PYTHON_BIN}" ]]; then
        MIGRATOR_CMD=("${PYTHON_BIN}" "-m" "app.core.migrator")
    fi

    if [[ -d "${INSTALL_DIR}/backend/migrations" && ${#MIGRATOR_CMD[@]} -gt 0 ]]; then
        echo -e "${GREEN}[INFO] Running native schema migration (app.core.migrator upgrade head)...${NC}"
        export EPHEMRES_DB_PASSWORD="${DB_PASS}"
        export NETMON_DB_PASSWORD="${DB_PASS}"
        PYTHONPATH="${INSTALL_DIR}:${INSTALL_DIR}/backend" "${MIGRATOR_CMD[@]}" upgrade head
        DB_MIGRATED=1
        
        if [[ -n "${PYTHON_BIN}" && -f "${PYTHON_BIN}" ]]; then
            # --if-missing: an existing admin keeps its password. The install-time
            # DEFAULT_ADMIN_PASSWORD (often "admin" on v3.2/v3.3.0) must not replace it.
            echo -e "${GREEN}[INFO] Verifying default admin account seeding...${NC}"
            if ! PYTHONPATH="${INSTALL_DIR}:${INSTALL_DIR}/backend" "${PYTHON_BIN}" -m app.seed_admin --if-missing; then
                echo -e "${RED}[ERROR] Default admin seeding failed.${NC}" >&2
                exit 1
            fi

            # A legacy (argon2) admin gets its random temporary password here, so a failure
            # would leave nobody able to sign in.
            echo -e "${GREEN}[INFO] Checking and resetting legacy password hashes...${NC}"
            RESET_REPORT="/opt/ephemres/legacy_password_resets.txt"
            RESET_REPORT_BEFORE=$(stat -c %Y "${RESET_REPORT}" 2>/dev/null || echo 0)
            if ! EPHEMRES_RESET_REPORT="${RESET_REPORT}" PYTHONPATH="${INSTALL_DIR}:${INSTALL_DIR}/backend" "${PYTHON_BIN}" -m app.reset_legacy_passwords; then
                echo -e "${RED}[ERROR] Resetting legacy password hashes failed: accounts with argon2 hashes cannot sign in.${NC}" >&2
                exit 1
            fi
            # A report left by an earlier upgrade is not news: only announce one written now.
            if [[ -s "${RESET_REPORT}" && $(stat -c %Y "${RESET_REPORT}") != "${RESET_REPORT_BEFORE}" ]]; then
                if grep -q $'^admin\t' "${RESET_REPORT}"; then
                    ADMIN_TEMP_PASSWORD=1
                fi
                RESET_COUNT=$(wc -l < "${RESET_REPORT}")
                echo -e "${YELLOW}========================================================================${NC}"
                echo -e "${YELLOW}[NOTICE] ${RESET_COUNT} users had legacy password hashes and were assigned temporary passwords.${NC}"
                echo -e "${YELLOW}See ${RESET_REPORT} (root-only). Distribute and delete it.${NC}"
                echo -e "${YELLOW}========================================================================${NC}"
            fi

            # Installers up to v3.3.5 seeded admin/admin. If nobody ever changed it, replace it
            # with a random temporary password in a root-only file (the env files' old
            # DEFAULT_ADMIN_PASSWORD, sourced above, is tried as well), then drop that variable.
            echo -e "${GREEN}[INFO] Checking for an installer-default admin password...${NC}"
            ADMIN_RESET_REPORT="/opt/ephemres/admin_password_reset.txt"
            ADMIN_RESET_BEFORE=$(stat -c %Y "${ADMIN_RESET_REPORT}" 2>/dev/null || echo 0)
            if ! EPHEMRES_ADMIN_RESET_REPORT="${ADMIN_RESET_REPORT}" PYTHONPATH="${INSTALL_DIR}:${INSTALL_DIR}/backend" "${PYTHON_BIN}" -m app.seed_admin --rotate-default; then
                echo -e "${RED}[ERROR] Checking the admin password failed.${NC}" >&2
                exit 1
            fi
            if [[ -s "${ADMIN_RESET_REPORT}" && $(stat -c %Y "${ADMIN_RESET_REPORT}") != "${ADMIN_RESET_BEFORE}" ]]; then
                ADMIN_DEFAULT_ROTATED=1
            fi
            for f in /etc/ephemres/ephemres.env "${INSTALL_DIR}/backend/.env" "${INSTALL_DIR}/.env"; do
                [[ -f "${f}" ]] && sed -i '/^DEFAULT_ADMIN_PASSWORD=/d' "${f}"
            done

            # Periods closed before v3.3.5 kept their last minute's health and latency. The
            # correction is optional and can take long on a big history: only point it out.
            if PYTHONPATH="${INSTALL_DIR}:${INSTALL_DIR}/backend" "${PYTHON_BIN}" -m monitoring.repair_event_stats --needed; then
                AUDIT_REPAIR_AVAILABLE=1
            fi
        fi

        # TimescaleDB Hypertable Decompression Safety & Legacy Row Sanitization
        echo -e "${GREEN}[INFO] Applying TimescaleDB hypertable decompression safety configuration...${NC}"
        if command -v psql &>/dev/null; then
            mkdir -p "$(dirname "${UPGRADE_LOG}")" || true
            PGPASSWORD="${DB_PASS}" psql -h "${DB_HOST}" -p "${DB_PORT}" -U "${DB_USER}" -d "${DB_NAME}" -v ON_ERROR_STOP=0 -c "
            DO \$\$
            BEGIN
                IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'timescaledb') THEN
                    PERFORM set_config('timescaledb.max_tuples_decompressed_per_dml_transaction', '0', false);
                END IF;
                UPDATE endpoint_events
                SET end_time = start_time + INTERVAL '60 seconds',
                    duration_seconds = 60
                WHERE end_time IS NULL
                  AND start_time < NOW() - INTERVAL '7 days';

                -- Drop legacy cycle count check constraints to allow continuous state monitoring
                ALTER TABLE endpoint_events DROP CONSTRAINT IF EXISTS ck_events_success_count;
                ALTER TABLE endpoint_events DROP CONSTRAINT IF EXISTS ck_events_failed_count;
            END \$\$;" 2>>"${UPGRADE_LOG}" || true

            PGPASSWORD="${DB_PASS}" psql -h "${DB_HOST}" -p "${DB_PORT}" -U "${DB_USER}" -d "${DB_NAME}" -c \
                "ALTER DATABASE \"${DB_NAME}\" SET timescaledb.max_tuples_decompressed_per_dml_transaction = 0;" 2>>"${UPGRADE_LOG}" || true

            # Turn off TimescaleDB's daily telemetry report to Timescale on servers installed before
            # install.sh did it (scale and core review M6). telemetry_level is a user-level setting,
            # so the database owner may set it, and the job runs in this database and reads it.
            echo -e "${GREEN}[INFO] Turning off TimescaleDB telemetry...${NC}"
            PGPASSWORD="${DB_PASS}" psql -h "${DB_HOST}" -p "${DB_PORT}" -U "${DB_USER}" -d "${DB_NAME}" -c \
                "ALTER DATABASE \"${DB_NAME}\" SET timescaledb.telemetry_level = off;" 2>>"${UPGRADE_LOG}" \
                || echo -e "${YELLOW}[WARN] Could not turn off TimescaleDB telemetry; see ${UPGRADE_LOG}.${NC}"
        fi
    fi
else
    echo -e "[DRY-RUN] Would upgrade pip dependencies, compile Vue 3 assets, execute app.core.migrator upgrade head, and apply TimescaleDB decompression tuning"
fi

# upgrade_failed <reason>: the database is already migrated at this point, so say exactly that,
# where the backup is, and how to look at the services, then stop with a non-zero exit.
upgrade_failed() {
    echo -e "${RED}========================================================================${NC}" >&2
    echo -e "${RED}[ERROR] UPGRADE INCOMPLETE: $1${NC}" >&2
    echo -e "${RED}The database schema is already upgraded. Pre-upgrade backup: ${BACKUP_FILE}${NC}" >&2
    echo -e "${YELLOW}Inspect: systemctl status ephemres-api ephemres-engine; journalctl -u ephemres-api -u ephemres-engine -n 50${NC}" >&2
    echo -e "${RED}========================================================================${NC}" >&2
    exit 1
}

# verify_services_running [extra units...]: ephemres-api, ephemres-engine and any extra units
# must be active and the API must answer /api/v1/health within about 60 seconds.
verify_services_running() {
    local attempt unit health_ok=0
    for attempt in $(seq 1 30); do
        sleep 2
        if systemctl is-active --quiet ephemres-api && systemctl is-active --quiet ephemres-engine; then
            if ! command -v curl &>/dev/null; then
                health_ok=1
                break
            fi
            if curl -fsS --max-time 3 http://127.0.0.1:8000/api/v1/health >/dev/null 2>&1; then
                health_ok=1
                break
            fi
        fi
    done
    for unit in ephemres-api ephemres-engine "$@"; do
        if ! systemctl is-active --quiet "${unit}"; then
            upgrade_failed "${unit} is not running after the restart."
        fi
    done
    if [[ ${health_ok} -ne 1 ]]; then
        upgrade_failed "ephemres-api is running but http://127.0.0.1:8000/api/v1/health did not answer."
    fi
}

# migrate_legacy_services: retire the netmon-* units (stopped and disabled; the files stay so a
# rollback with the pre-upgrade backup is possible) and point the existing netmon nginx site at /opt/ephemres. The site keeps its own
# certificates and any local edits; only the /opt/netmon/noop paths change.
# The netmon nginx site lacks the ephemres template's gzip, asset caching and http2. A site the
# installer generated and nobody edited (certbot's "managed by Certbot" lines aside) is replaced
# by a new ephemres site from the template that keeps its server_name and certificates. An
# edited site is only pointed at /opt/ephemres, so local changes are never lost.
nginx_site_body() {
    # Directives without comments, blank lines, certbot's lines and the per-server values.
    grep -v "managed by Certbot" "$1" | sed -e 's/#.*$//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' \
        | grep -vE '^$|^(server_name|ssl_certificate|ssl_certificate_key)[[:space:]]'
}

# Prints the nginx template with this server's names and certificate paths filled in.
render_nginx_site() {
    # render_nginx_site TEMPLATE SERVER_NAMES CERTIFICATE KEY
    awk -v names="$2" -v cert="$3" -v key="$4" '
        /^[[:space:]]*server_name YOUR_DOMAIN;/ { sub(/YOUR_DOMAIN/, names) }
        /^[[:space:]]*ssl_certificate[[:space:]]/ { sub(/ssl_certificate[[:space:]]+[^;]+/, "ssl_certificate     " cert) }
        /^[[:space:]]*ssl_certificate_key[[:space:]]/ { sub(/ssl_certificate_key[[:space:]]+[^;]+/, "ssl_certificate_key " key) }
        { print }' "$1"
}

# A v3.2.0/v3.3.0 nginx site still points at /opt/netmon/noop. If it is the old template
# unchanged (apart from names, certificates and certbot's lines), it is replaced by the current
# template with the same names and certificates. If an admin edited it, only the path is
# changed, so their edits survive. Either way nginx -t must pass, or the old site is put back
# and the upgrade stops.
migrate_legacy_nginx_site() {
    local site="/etc/nginx/sites-available/netmon"
    local old_template="/opt/netmon/noop/deploy/nginx.conf.template"
    local new_site="/etc/nginx/sites-available/ephemres"
    [[ -f "${site}" ]] && grep -q "/opt/netmon/noop" "${site}" || return 0

    if [[ -f "${old_template}" && ! -e "${new_site}" ]] \
        && diff -q <(nginx_site_body "${site}") <(nginx_site_body "${old_template}") >/dev/null; then
        local names cert key
        names=$(awk '/^[[:space:]]*server[[:space:]]*\{/ { name = ""; ssl = 0 }
                     /^[[:space:]]*listen[[:space:]].*443/ { ssl = 1 }
                     /^[[:space:]]*server_name[[:space:]]/ { name = $0; sub(/^[[:space:]]*server_name[[:space:]]+/, "", name); sub(/[[:space:]]*;.*$/, "", name) }
                     /^\}/ { if (ssl && name != "") { print name; exit } }' "${site}")
        cert=$(awk '$1 == "ssl_certificate" { v = $2; sub(/;$/, "", v); print v; exit }' "${site}")
        key=$(awk '$1 == "ssl_certificate_key" { v = $2; sub(/;$/, "", v); print v; exit }' "${site}")
        if [[ -n "${names}" && -n "${cert}" && -n "${key}" ]]; then
            render_nginx_site "${INSTALL_DIR}/deploy/nginx.conf.template" "${names}" "${cert}" "${key}" > "${new_site}"
            ln -sf "${new_site}" /etc/nginx/sites-enabled/ephemres
            rm -f /etc/nginx/sites-enabled/netmon
            if command -v nginx &>/dev/null && ! nginx -t 2>>"${UPGRADE_LOG}"; then
                rm -f /etc/nginx/sites-enabled/ephemres "${new_site}"
                ln -sf "${site}" /etc/nginx/sites-enabled/netmon
                upgrade_failed "nginx rejected the new ephemres site for ${names} (the netmon site is enabled again; see ${UPGRADE_LOG})."
            fi
            echo -e "${GREEN}[INFO] Replaced nginx site netmon with ${new_site} from the ephemres template (server_name ${names}, certificates kept; ${site} is kept, unlinked).${NC}"
            return 0
        fi
    fi

    cp -p "${site}" "${site}.pre-ephemres"
    sed -i 's#/opt/netmon/noop#/opt/ephemres#g' "${site}"
    if command -v nginx &>/dev/null && ! nginx -t 2>>"${UPGRADE_LOG}"; then
        cp -p "${site}.pre-ephemres" "${site}"
        upgrade_failed "nginx rejected ${site} after pointing it at /opt/ephemres (restored the original; see ${UPGRADE_LOG})."
    fi
    echo -e "${GREEN}[INFO] Pointed nginx site ${site} at /opt/ephemres (original saved as ${site}.pre-ephemres).${NC}"
    echo -e "${YELLOW}[WARN] ${site} was edited after install, so it was kept: it lacks the gzip, asset caching and http2${NC}"
    echo -e "${YELLOW}       of ${INSTALL_DIR}/deploy/nginx.conf.template. Merge them in by hand when convenient.${NC}"
}

# Stops and disables the old netmon-* units, moves their nginx site over (see above), and keeps
# flow collection on when the old server was receiving flows.
migrate_legacy_services() {
    echo -e "${GREEN}[INFO] Disabling legacy netmon-api, netmon-engine and netmon-flowd units...${NC}"
    systemctl stop netmon-api netmon-engine netmon-flowd 2>/dev/null || true
    systemctl disable netmon-api netmon-engine netmon-flowd 2>/dev/null || true

    migrate_legacy_nginx_site

    # v3.2/v3.3.0 collected flows whenever netmon-flowd was enabled; v3.3.5 starts ephemres-flowd
    # only when flow ingestion is switched on. A server that was receiving flows keeps collecting
    # them. Performance mode is left as it is: flowd doesn't depend on it (it used to be switched
    # on here too, because of a Settings check left over from when flows went through FastStore).
    if [[ ${LEGACY_FLOWD_ENABLED} -eq 1 ]]; then
        local recent_flows
        recent_flows=$(PGPASSWORD="${DB_PASS}" psql -h "${DB_HOST}" -p "${DB_PORT}" -U "${DB_USER}" -d "${DB_NAME}" -tAc \
            "SELECT EXISTS (SELECT 1 FROM flow_minute_rollups WHERE bucket > now() - INTERVAL '7 days')
                 OR EXISTS (SELECT 1 FROM flow_interface_minute_rollups WHERE bucket > now() - INTERVAL '7 days');" \
            2>>"${UPGRADE_LOG}" || true)
        if [[ "${recent_flows}" == "t" ]]; then
            if PGPASSWORD="${DB_PASS}" psql -h "${DB_HOST}" -p "${DB_PORT}" -U "${DB_USER}" -d "${DB_NAME}" -v ON_ERROR_STOP=1 -qc \
                "INSERT INTO app_settings (setting_key, setting_value) VALUES ('flow_ingestion_enabled', 'true')
                 ON CONFLICT (setting_key) DO UPDATE SET setting_value = EXCLUDED.setting_value, updated_at = now();" \
                >/dev/null 2>>"${UPGRADE_LOG}"; then
                echo -e "${GREEN}[INFO] netmon-flowd was receiving flows: flow ingestion stays on under ephemres-flowd.${NC}"
            else
                echo -e "${YELLOW}[WARN] netmon-flowd was receiving flows, but flow ingestion could not be switched on (see ${UPGRADE_LOG}). Enable Flow Ingestion in Settings to resume collection.${NC}"
            fi
        else
            echo -e "${YELLOW}[INFO] netmon-flowd was enabled but received no flows in the last 7 days: flow ingestion stays off (enable it in Settings when needed).${NC}"
        fi
    fi

    # install.sh keeps a copy in backend/.env (rsync never touches it); keep a migrated install
    # identical so tools run by hand from /opt/ephemres/backend see the same settings.
    if [[ ! -f "${INSTALL_DIR}/backend/.env" ]]; then
        cp /etc/ephemres/ephemres.env "${INSTALL_DIR}/backend/.env"
        chmod 0600 "${INSTALL_DIR}/backend/.env"
        chown ephemres:ephemres "${INSTALL_DIR}/backend/.env"
    fi

    if [[ -f "${INSTALL_DIR}/deploy/logrotate.conf" && ! -f /etc/logrotate.d/ephemres && -d /etc/logrotate.d ]]; then
        cp "${INSTALL_DIR}/deploy/logrotate.conf" /etc/logrotate.d/ephemres
    fi
}

# Adds the template's Content-Security-Policy (v3.3.6) to an existing ephemres nginx site.
# install.sh writes the site only once, so a server installed before v3.3.6 never got the header
# (found in the GNS3 LNMP II lab upgrade, 2026-11-17). The line is copied from the template, so
# the policy is written in one place only. It goes into the page's `location / { }` block,
# after the Referrer-Policy header the installer always wrote there. A site without that line
# was edited by hand: it is left alone and the admin is told what to add. A header the site
# already has (an admin's own policy) is kept. nginx -t must pass, or the site is put back; a
# missing header is not worth failing an upgrade over, so that only warns.
ensure_nginx_csp() {
    local site="/etc/nginx/sites-available/ephemres"
    local csp_line
    [[ -f "${site}" ]] || return 0
    grep -q "Content-Security-Policy" "${site}" && return 0
    csp_line=$(grep -m1 "add_header Content-Security-Policy" "${INSTALL_DIR}/deploy/nginx.conf.template" | sed 's/^[[:space:]]*//')
    [[ -n "${csp_line}" ]] || return 0

    local updated
    updated=$(mktemp)
    # in_page: inside `location / {`; added: the line went in once (later blocks are untouched).
    # awk is the if's condition because of set -e: its "not added" exit must not end the upgrade.
    if ! awk -v csp="${csp_line}" '
        /^[[:space:]]*location[[:space:]]+\/[[:space:]]*\{/ { in_page = 1 }
        { print }
        in_page && !added && /add_header[[:space:]]+Referrer-Policy/ {
            match($0, /^[[:space:]]*/); print substr($0, 1, RLENGTH) csp; added = 1
        }
        in_page && /^[[:space:]]*\}/ { in_page = 0 }
        END { exit added ? 0 : 1 }' "${site}" > "${updated}"; then
        rm -f "${updated}"
        echo -e "${YELLOW}[NOTICE] ${site} has no Content-Security-Policy and was edited by hand, so it was left as it is.${NC}"
        echo -e "${YELLOW}         Add the add_header Content-Security-Policy line from ${INSTALL_DIR}/deploy/nginx.conf.template to its location / block.${NC}"
        return 0
    fi

    cp -p "${site}" "${site}.pre-csp"
    cat "${updated}" > "${site}"   # keeps the file's owner and mode
    rm -f "${updated}"
    if command -v nginx &>/dev/null && ! nginx -t 2>>"${UPGRADE_LOG}"; then
        cp -p "${site}.pre-csp" "${site}"
        echo -e "${YELLOW}[WARN] nginx rejected ${site} with the Content-Security-Policy added; the site was put back as it was (see ${UPGRADE_LOG}).${NC}"
        return 0
    fi
    echo -e "${GREEN}[INFO] Added the Content-Security-Policy header to ${site} (previous version kept as ${site}.pre-csp).${NC}"
}

# 9. Service Unit Refresh, Auto-Start Enablement & Restart
echo -e "\n${BLUE}--- Step 7/7: Refreshing Systemd Units, Enabling Auto-Start & Starting Services ---${NC}"
if [[ ${DRY_RUN} -eq 0 ]]; then
    # Refresh systemd unit files if available in deploy/
    for svc in ephemres-api ephemres-engine ephemres-flowd ephemres-snmpd; do
        if [[ -f "${INSTALL_DIR}/deploy/${svc}.service" ]]; then
            cp "${INSTALL_DIR}/deploy/${svc}.service" /etc/systemd/system/
        elif [[ -f "${PROJECT_ROOT}/deploy/${svc}.service" ]]; then
            cp "${PROJECT_ROOT}/deploy/${svc}.service" /etc/systemd/system/
        fi
    done

    # The units now require /etc/ephemres/ephemres.env: a missing key file must stop the
    # daemons rather than let them start with the public development key. An install that
    # only kept the backend/.env copy gets the file put back where the units read it (a netmon
    # layout gets it from migrate_legacy_services below).
    if [[ ${LEGACY_NETMON} -ne 1 && ! -f /etc/ephemres/ephemres.env ]]; then
        if [[ -n "${ENV_FILE}" && -f "${ENV_FILE}" ]]; then
            mkdir -p /etc/ephemres
            install -m 0600 -o ephemres -g ephemres "${ENV_FILE}" /etc/ephemres/ephemres.env
            echo -e "${GREEN}[INFO] Copied ${ENV_FILE} to /etc/ephemres/ephemres.env (the services now require it).${NC}"
        else
            upgrade_failed "No environment file with EPHEMRES_SECRET_KEY was found; the services require /etc/ephemres/ephemres.env."
        fi
    fi

    # Ensure runtime and log directories exist before daemon activation
    mkdir -p /run/ephemres /var/log/ephemres
    chown -R ephemres:ephemres /run/ephemres /var/log/ephemres 2>/dev/null || true

    # Grant ephemres user sudo privilege to start/stop ephemres-flowd dynamically from web UI
    if [[ -d "/etc/sudoers.d" ]]; then
        cat << 'EOF' > /etc/sudoers.d/ephemres
ephemres ALL=(ALL) NOPASSWD: /usr/bin/systemctl start ephemres-flowd, /usr/bin/systemctl stop ephemres-flowd, /usr/bin/systemctl restart ephemres-flowd, /usr/bin/systemctl is-active ephemres-flowd, /usr/bin/systemctl enable ephemres-flowd, /usr/bin/systemctl disable ephemres-flowd
EOF
        chmod 0440 /etc/sudoers.d/ephemres
    fi

    if [[ ${LEGACY_NETMON} -eq 1 ]]; then
        migrate_legacy_services
    fi

    # The ICMP and flow sockets ask for 4 MB receive buffers; the stock cap of 208 KB makes
    # the kernel drop ping replies and flow packets under load. Only ever raise the cap.
    SYSCTL_DST="/etc/sysctl.d/90-ephemres.conf"
    SYSCTL_WANT=8388608
    SYSCTL_HAVE=$(sysctl -n net.core.rmem_max 2>/dev/null || echo 0)
    if [[ -f "${INSTALL_DIR}/deploy/sysctl-ephemres.conf" && -d /etc/sysctl.d ]] \
        && { [[ "${SYSCTL_HAVE}" -lt "${SYSCTL_WANT}" ]] || [[ -f "${SYSCTL_DST}" ]]; }; then
        cp "${INSTALL_DIR}/deploy/sysctl-ephemres.conf" "${SYSCTL_DST}"
        if [[ "${SYSCTL_HAVE}" -lt "${SYSCTL_WANT}" ]]; then
            echo -e "${GREEN}[INFO] Raising net.core.rmem_max from ${SYSCTL_HAVE} to ${SYSCTL_WANT}...${NC}"
            sysctl -q -p "${SYSCTL_DST}" || echo -e "${YELLOW}[WARN] Could not apply ${SYSCTL_DST} now; it applies at the next boot.${NC}"
        fi
    fi

    echo -e "${GREEN}[INFO] Reloading systemd daemons and enabling auto-start on boot...${NC}"
    systemctl daemon-reload
    systemctl enable ephemres-api ephemres-engine || true
    if ! systemctl restart ephemres-api ephemres-engine; then
        upgrade_failed "systemctl could not start ephemres-api / ephemres-engine."
    fi
    ensure_nginx_csp
    systemctl restart nginx || true

    # SNMP poller (v3.3.6): always running, idle until SNMP is switched on in Settings. New and
    # not needed by the rest, so a failure to start is reported but does not fail the upgrade.
    systemctl enable ephemres-snmpd || true
    if ! systemctl restart ephemres-snmpd || { sleep 3; ! systemctl is-active --quiet ephemres-snmpd; }; then
        echo -e "${YELLOW}[WARN] ephemres-snmpd did not start; SNMP polling is unavailable until it does (journalctl -u ephemres-snmpd).${NC}"
    fi

    # Network Flow Telemetry Ingestion
    FLOW_ENABLED=false
    if [[ -n "${DB_PASS:-}" ]]; then
        DB_FLOW_VAL=$(PGPASSWORD="${DB_PASS}" psql -h "${DB_HOST}" -p "${DB_PORT}" -U "${DB_USER}" -d "${DB_NAME}" -tAc "SELECT setting_value FROM app_settings WHERE setting_key = 'flow_ingestion_enabled';" 2>/dev/null || echo "")
        if [[ "${DB_FLOW_VAL}" == "true" ]]; then
            FLOW_ENABLED=true
        fi
    fi
    if [[ "${FLOW_ENABLED}" == "false" ]] && grep -A 5 "\[flow\]" "${CONFIG_FILE}" 2>/dev/null | grep -q "enabled = true"; then
        FLOW_ENABLED=true
    fi

    if [[ "${FLOW_ENABLED}" == "true" ]]; then
        echo -e "${GREEN}[INFO] Flow telemetry ingestion is enabled. Starting ephemres-flowd...${NC}"
        systemctl enable ephemres-flowd || true
        systemctl restart ephemres-flowd || true

        # Manage firewall if ufw is active
        if command -v ufw &>/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; then
            echo -e "${GREEN}[INFO] Configuring firewall rules for NetFlow (UDP 2055), IPFIX (UDP 4739) and sFlow (UDP 6343)...${NC}"
            ufw allow 2055/udp comment 'Ephemres NetFlow v5/v9 Telemetry' || true
            ufw allow 4739/udp comment 'Ephemres IPFIX Telemetry' || true
            ufw allow 6343/udp comment 'Ephemres sFlow Telemetry' || true
        fi
    else
        echo -e "${YELLOW}[INFO] Flow telemetry is disabled in settings. ephemres-flowd service installed and ready for UI activation.${NC}"
    fi

    if [[ "${FLOW_ENABLED}" == "true" ]]; then
        verify_services_running ephemres-flowd
    else
        verify_services_running
    fi
    echo -e "${GREEN}[SUCCESS] Primary platform services (ephemres-api, ephemres-engine) are active, enabled on boot, and the API answers its health check.${NC}"
    UPGRADE_FINISHED=1
else
    echo -e "[DRY-RUN] Would run: systemctl enable & restart ephemres-api ephemres-engine ephemres-snmpd (and ephemres-flowd if enabled)"
    echo -e "[DRY-RUN] Would add the template's Content-Security-Policy to /etc/nginx/sites-available/ephemres if it has none, then restart nginx"
fi

# A dry run changed nothing, so it must not end with the success banner and a backup path that
# was never written (found in the GNS3 LNMP II lab, 2026-11-17).
if [[ ${DRY_RUN} -eq 1 ]]; then
    UPGRADE_FINISHED=1
    echo -e "\n${YELLOW}========================================================================${NC}"
    echo -e "${YELLOW}   [DRY RUN COMPLETE] Nothing was changed. Run without --dry-run to upgrade to v${RELEASE_VERSION}.${NC}"
    echo -e "${YELLOW}========================================================================${NC}"
    exit 0
fi

echo -e "\n${GREEN}========================================================================${NC}"
UPGRADE_FINISHED=1
echo -e "${GREEN}   [UPGRADE COMPLETE] Ephemres v${RELEASE_VERSION} Platform upgraded successfully!     ${NC}"
echo -e "${GREEN}   Pre-Upgrade Database Backup Saved At: ${BACKUP_FILE}${NC}"
echo -e "${GREEN}========================================================================${NC}"
if [[ ${LEGACY_NETMON} -eq 1 ]]; then
    echo -e "${YELLOW}[NOTICE] This install was migrated from the netmon layout. The old /opt/netmon, /etc/netmon,${NC}"
    echo -e "${YELLOW}         netmon-* units (now disabled) and nginx site netmon were kept: with the pre-upgrade backup${NC}"
    echo -e "${YELLOW}         above they allow a rollback (the database itself is migrated).${NC}"
    # v3.2/v3.3.0 installed and enabled redis-server; nothing here stops it, and v3.3.5 never uses it.
    if systemctl is-active --quiet redis-server 2>/dev/null; then
        echo -e "${YELLOW}         redis-server, which the old install needed, is still running unused.${NC}"
    fi
    echo -e "${YELLOW}         Once you are satisfied, list what can go, then remove it with --apply:${NC}"
    echo -e "${YELLOW}           sudo ${INSTALL_DIR}/deploy/cleanup-netmon.sh${NC}"
    echo -e "${YELLOW}[NOTICE] Passwords from v3.2/v3.3.0 cannot be carried over: users were given temporary passwords${NC}"
    echo -e "${YELLOW}         listed in /opt/ephemres/legacy_password_resets.txt.${NC}"
fi
if [[ ${ADMIN_TEMP_PASSWORD} -eq 1 ]]; then
    echo -e "${YELLOW}[NOTICE] Sign in as 'admin' with the random temporary password from the root-only report:${NC}"
    echo -e "${YELLOW}           sudo grep '^admin' /opt/ephemres/legacy_password_resets.txt${NC}"
    echo -e "${YELLOW}         You must choose a new password at that first login.${NC}"
fi
if [[ ${ADMIN_DEFAULT_ROTATED} -eq 1 ]]; then
    echo -e "${YELLOW}[NOTICE] 'admin' still had the installer's default password, so it was replaced. Sign in with${NC}"
    echo -e "${YELLOW}         the temporary password from the root-only file, then delete the file:${NC}"
    echo -e "${YELLOW}           sudo cat /opt/ephemres/admin_password_reset.txt${NC}"
    echo -e "${YELLOW}         You must choose a new password at that first sign-in.${NC}"
fi
if [[ ${AUDIT_REPAIR_AVAILABLE} -eq 1 ]]; then
    echo -e "${YELLOW}[OPTIONAL] The audit log has periods recorded before v3.3.5 whose health and latency show${NC}"
    echo -e "${YELLOW}           only their last minute. To see what a correction would change (nothing is written):${NC}"
    echo -e "${YELLOW}             sudo /opt/ephemres/deploy/repair-audit-history.sh${NC}"
    echo -e "${YELLOW}           Details: /opt/ephemres/docs/troubleshooting.md, \"Audit log health and latency from before v3.3.5\".${NC}"
fi
