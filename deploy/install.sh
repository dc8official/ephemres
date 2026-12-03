#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# Ephemres Network Monitoring Platform - Production Installer
# Supports: Debian 12+, Ubuntu 22.04+
# Usage: sudo bash deploy/install.sh [--dry-run]
# ============================================================

DRY_RUN=false
if [[ "${1:-}" == "--dry-run" ]]; then
    DRY_RUN=true
    echo "DRY RUN MODE: No changes will be made."
fi

DB_PASS=""
SECRET_KEY=""
DOMAIN_NAME=""

# Self-locate project root from script location
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
# The release being installed, from backend/app/version.py (v3.3.6 and later).
RELEASE_VERSION="$(sed -n 's/^VERSION = "\([0-9.]*\)".*/\1/p' "$PROJECT_ROOT/backend/app/version.py" 2>/dev/null | head -n1)"

# Installation target directory
INSTALL_DIR="/opt/ephemres"
VENV_DIR="/opt/ephemres/venv"
CONFIG_DIR="/etc/ephemres"
LOG_DIR="/var/log/ephemres"
BACKUP_DIR="/var/backups/ephemres"
ENV_FILE="$CONFIG_DIR/ephemres.env"
CONFIG_FILE="$CONFIG_DIR/config.toml"

# ============================================================
print_header() {
    echo ""
    echo "========================================================"
    echo "  $1"
    echo "========================================================"
}

run() {
    # Executes a command or prints it in dry-run mode
    local description="$1"
    shift
    if [ "$DRY_RUN" = true ]; then
        echo "[DRY RUN] $description"
        echo "          Command: $*"
    else
        echo "--> $description"
        "$@"
    fi
}

# Installing needs root; a dry run doesn't.
check_root() {
    if [ "$EUID" -ne 0 ] && [ "$DRY_RUN" = false ]; then
        echo "Error: This script must be run as root."
        echo "Usage: sudo bash deploy/install.sh"
        exit 1
    fi
}

# ============================================================
print_header "Step 1: Checking root privileges"
check_root

# ============================================================
print_header "Step 2: Installing prerequisite tools"

PREREQS="curl wget gnupg lsb-release ca-certificates apt-transport-https"
if [ "$DRY_RUN" = false ]; then
    apt-get update -qq
    apt-get install -y $PREREQS
else
    echo "[DRY RUN] Would install prerequisites: $PREREQS"
fi

# ============================================================
print_header "Step 3: Adding required APT repositories"

# NodeSource Node.js 20
if [ ! -f "/etc/apt/sources.list.d/nodesource.list" ]; then
    run "Adding NodeSource Node.js 20 repository" \
        bash -c "curl -fsSL https://deb.nodesource.com/setup_20.x | bash -"
else
    echo "NodeSource repository already configured."
fi

# PostgreSQL PGDG
if [ ! -f "/etc/apt/sources.list.d/pgdg.list" ]; then
    if [ "$DRY_RUN" = false ]; then
        echo "--> Adding PostgreSQL PGDG repository"
        curl -fsSL https://www.postgresql.org/media/keys/ACCC4CF8.asc \
            | gpg --dearmor \
            -o /usr/share/keyrings/postgresql-keyring.gpg
        echo "deb [signed-by=/usr/share/keyrings/postgresql-keyring.gpg] \
https://apt.postgresql.org/pub/repos/apt \
$(lsb_release -cs)-pgdg main" \
            | tee /etc/apt/sources.list.d/pgdg.list
    else
        echo "[DRY RUN] Would add PostgreSQL PGDG repository"
    fi
else
    echo "PostgreSQL PGDG repository already configured."
fi

# TimescaleDB
if [ ! -f "/etc/apt/sources.list.d/timescaledb.list" ]; then
    if [ "$DRY_RUN" = false ]; then
        echo "--> Adding TimescaleDB repository"
        wget -qO - \
            https://packagecloud.io/timescale/timescaledb/gpgkey \
            | gpg --dearmor \
            -o /usr/share/keyrings/timescaledb-keyring.gpg

        OS_ID=$(lsb_release -is | tr '[:upper:]' '[:lower:]')
        OS_CODENAME=$(lsb_release -cs)

        if [ "$OS_ID" = "debian" ]; then
            REPO_PATH="debian"
        else
            REPO_PATH="ubuntu"
        fi

        echo "deb [signed-by=/usr/share/keyrings/timescaledb-keyring.gpg] \
https://packagecloud.io/timescale/timescaledb/${REPO_PATH}/ \
${OS_CODENAME} main" \
            | tee /etc/apt/sources.list.d/timescaledb.list
    else
        echo "[DRY RUN] Would add TimescaleDB repository"
    fi
else
    echo "TimescaleDB repository already configured."
fi

if [ "$DRY_RUN" = false ]; then
    apt-get update -qq
fi

# ============================================================
print_header "Step 4: Installing system packages"

PACKAGES="postgresql-16 postgresql-client-16 \
timescaledb-2-postgresql-16 timescaledb-tools \
python3-venv python3-pip traceroute iputils-tracepath iputils-ping libcap2-bin rsync git sudo \
nodejs nginx certbot python3-certbot-nginx"

MISSING=""
for pkg in $PACKAGES; do
    if ! dpkg -l "$pkg" 2>/dev/null | grep -q "^ii"; then
        MISSING="$MISSING $pkg"
    fi
done

if [ -n "$MISSING" ]; then
    run "Installing packages: $MISSING" apt-get install -y $MISSING
else
    echo "All required packages already installed."
fi

# Enable unprivileged ICMP / raw socket capabilities for traceroute if available
TRACEROUTE_PATH=$(command -v traceroute || true)
if [ -n "$TRACEROUTE_PATH" ]; then
    TRACEROUTE_BIN="$(readlink -f "$TRACEROUTE_PATH" 2>/dev/null || echo "$TRACEROUTE_PATH")"
    if [ -f "$TRACEROUTE_BIN" ] && command -v setcap &>/dev/null; then
        run "Setting network capabilities for traceroute ($TRACEROUTE_BIN)" setcap cap_net_raw+ep "$TRACEROUTE_BIN" || true
    fi
fi

# ============================================================
print_header "Step 5: Detecting Python version"

PYTHON_BIN=""
# Python 3.11 is the floor: app.config imports the stdlib tomllib module.
for ver in 3.14 3.13 3.12 3.11; do
    if command -v "python$ver" &>/dev/null; then
        PYTHON_BIN="python$ver"
        break
    fi
done

if [ -z "$PYTHON_BIN" ]; then
    echo "Error: Python 3.11 or higher not found."
    echo "Install python3.11, python3.12, python3.13, or python3.14 before running this script."
    exit 1
fi

echo "Using $PYTHON_BIN ($($PYTHON_BIN --version))"

# ============================================================
print_header "Step 6: Creating system user and directories"

if id "ephemres" &>/dev/null; then
    echo "User 'ephemres' already exists."
else
    run "Creating system user 'ephemres'" \
        useradd -r -s /usr/sbin/nologin ephemres
fi

for dir in /opt/ephemres "$CONFIG_DIR" "$LOG_DIR" "$BACKUP_DIR" /run/ephemres; do
    if [ ! -d "$dir" ]; then
        run "Creating directory $dir" mkdir -p "$dir"
        run "Setting ownership: $dir" chown ephemres:ephemres "$dir"
    else
        echo "Directory $dir already exists."
    fi
done

# ============================================================
print_header "Step 7: Copying project files"

# The re-install sync uses --delete, so runtime state that only exists in $INSTALL_DIR (the venv,
# .env files, the password reset report) must be excluded. Patterns are anchored to the transfer
# root: unanchored names also match deep inside the venv and leave half-deleted directories behind.
RSYNC_EXCLUDES=(
    --exclude='/.git'
    --exclude='/frontend/node_modules'
    --exclude='/venv'
    --exclude='/.venv'
    --exclude='/backend/venv'
    --exclude='/tests'
    --exclude='/pytest.ini'
    --exclude='/scratch'
    --exclude='/.env'
    --exclude='/backend/.env'
    --exclude='/legacy_password_resets.txt'
    --exclude='/admin_password_reset.txt'
    --exclude='/certs'
)

if [ ! -d "$INSTALL_DIR" ]; then
    run "Creating project directory $INSTALL_DIR" \
        mkdir -p "$INSTALL_DIR"
    run "Copying project files to $INSTALL_DIR" \
        rsync -a \
        "${RSYNC_EXCLUDES[@]}" \
        "$PROJECT_ROOT/" "$INSTALL_DIR/"
    run "Setting project ownership" \
        chown -R ephemres:ephemres "$INSTALL_DIR"
else
    echo "Project files already exist at $INSTALL_DIR."
    echo "Updating project files..."
    run "Syncing project files" \
        rsync -a --delete \
        "${RSYNC_EXCLUDES[@]}" \
        "$PROJECT_ROOT/" "$INSTALL_DIR/"
    run "Setting project ownership" \
        chown -R ephemres:ephemres "$INSTALL_DIR"
fi

# Purge any stale bytecode from previous runs to ensure clean imports
find "$INSTALL_DIR" -type d -name "__pycache__" -exec rm -rf {} + 2>/dev/null || true

run "Marking install directory as git safe directory" \
    git config --global --add safe.directory "$INSTALL_DIR"

# ============================================================
print_header "Step 8: Creating Python virtual environment"

# A venv missing its interpreter or pip (emptied by an older --delete sync) is rebuilt, not reused.
if [ ! -x "$VENV_DIR/bin/python3" ] || [ ! -x "$VENV_DIR/bin/pip" ]; then
    run "Creating virtual environment with $PYTHON_BIN" \
        $PYTHON_BIN -m venv --clear "$VENV_DIR"
    run "Setting venv ownership" \
        chown -R ephemres:ephemres "$VENV_DIR"
fi

run "Upgrading pip to latest version" \
    sudo -H -u ephemres "$VENV_DIR/bin/pip" install \
    --timeout 120 \
    --upgrade pip

# requirements.lock pins every package with its file hashes, so each server gets the same
# verified files; pip refuses any download whose hash doesn't match (scale and core review M5).
run "Installing Python dependencies" \
    sudo -H -u ephemres "$VENV_DIR/bin/pip" install \
    --timeout 120 \
    --retries 5 \
    --require-hashes \
    -r "$INSTALL_DIR/backend/requirements.lock"

# No file capability on the Python interpreter: the venv python3 resolves to the system-wide
# interpreter, so setcap there would grant CAP_NET_RAW to every Python process on the host.
# The systemd units grant CAP_NET_RAW to the Ephemres daemons via AmbientCapabilities instead.

# ============================================================
print_header "Step 9: Building Vue frontend"

# Ensure vite executable exists; reinstall if missing or corrupt
if [ ! -x "$INSTALL_DIR/frontend/node_modules/.bin/vite" ]; then
    run "Installing frontend npm dependencies (including devDependencies)" \
        bash -c "cd $INSTALL_DIR/frontend && npm install --include=dev --no-update-notifier"
fi

# Build frontend production bundle
if [ "$DRY_RUN" = false ]; then
    echo "--> Building Vue frontend for production"
    if ! (cd "$INSTALL_DIR/frontend" && npm run build); then
        if [ -f "$INSTALL_DIR/frontend/dist/index.html" ]; then
            echo "--> [WARN] npm run build failed, but pre-built dist/index.html is present. Proceeding with existing bundle."
        else
            echo "Error: Failed to build Vue frontend and no pre-built assets found in $INSTALL_DIR/frontend/dist." >&2
            exit 1
        fi
    fi
else
    echo "[DRY RUN] Would build Vue frontend for production (npm run build)"
fi

run "Setting frontend ownership" \
    chown -R ephemres:ephemres "$INSTALL_DIR/frontend/dist"

# ============================================================
print_header "Step 10: Configuration"

if [ -f "$ENV_FILE" ]; then
    echo "Environment file already exists at $ENV_FILE."
    echo "Skipping configuration prompts."
    source "$ENV_FILE"
    if [ "$DRY_RUN" = false ]; then
        chmod 0600 "$ENV_FILE"
        chown ephemres:ephemres "$ENV_FILE" 2>/dev/null || true
    fi
else
    if [ "$DRY_RUN" = false ]; then
        echo ""
        echo "Configuring Ephemres Platform..."
        echo "These will be stored in $ENV_FILE"
        echo ""

        # Auto-generate DB password
        DB_PASS=$(openssl rand -base64 18 | tr -dc 'a-zA-Z0-9' | head -c 16)
        echo "Database password auto-generated."

        SECRET_KEY=$(openssl rand -hex 32)
        echo "Secret key auto-generated."

        # Auto-detect IP address
        PRIMARY_IP=$(hostname -I | awk '{print $1}' 2>/dev/null || ip route get 1 2>/dev/null | awk '{print $NF;exit}' || echo "localhost")
        echo "Detected primary IP address: $PRIMARY_IP"
        DOMAIN_NAME=$PRIMARY_IP
        echo "Server domain/IP configured to: $DOMAIN_NAME"

        cat > "$ENV_FILE" <<EOF
EPHEMRES_DB_PASSWORD=$DB_PASS
NETMON_DB_PASSWORD=$DB_PASS
EPHEMRES_SECRET_KEY=$SECRET_KEY
NETMON_SECRET_KEY=$SECRET_KEY
DOMAIN_NAME=$DOMAIN_NAME
EOF
        chmod 0600 "$ENV_FILE"
        chown ephemres:ephemres "$ENV_FILE" 2>/dev/null || true
        # Keep backend/.env in sync for convenience
        cp "$ENV_FILE" "$INSTALL_DIR/backend/.env"
        chmod 0600 "$INSTALL_DIR/backend/.env"
        chown ephemres:ephemres "$INSTALL_DIR/backend/.env"
        echo "Environment file created at $ENV_FILE"
    else
        DB_PASS="dryrun_password"
        SECRET_KEY="dryrun_secret"
        DOMAIN_NAME="monitor.example.com"
        echo "[DRY RUN] Would auto-generate DB password and secret key, and auto-detect IP address"
    fi
fi

# Read values for subsequent steps
if [ "$DRY_RUN" = false ]; then
    DB_PASS=$(grep -E '^(EPHEMRES|NETMON)_DB_PASSWORD' "$ENV_FILE" | head -n1 | cut -d'=' -f2-)
    SECRET_KEY=$(grep -E '^(EPHEMRES|NETMON)_SECRET_KEY' "$ENV_FILE" | head -n1 | cut -d'=' -f2-)
    DOMAIN_NAME=$(grep DOMAIN_NAME "$ENV_FILE" | cut -d'=' -f2-)
    # Earlier installers kept the initial admin password (usually "admin") in the env files.
    # It is never read again: drop it so it does not sit on disk.
    for f in "$ENV_FILE" "$INSTALL_DIR/backend/.env"; do
        [ -f "$f" ] && sed -i '/^DEFAULT_ADMIN_PASSWORD=/d' "$f"
    done
else
    DB_PASS="dryrun_password"
    SECRET_KEY="dryrun_secret"
    DOMAIN_NAME="monitor.example.com"
fi

# Random initial admin password, shown once at the end of the install and stored nowhere but
# as a scrypt hash. The account must change it at first sign-in (the API enforces this).
ADMIN_PASS=$(openssl rand -base64 24 | tr -dc 'A-Za-z0-9' | head -c 20)
ADMIN_PASS_SET=false

# ============================================================
print_header "Step 11: Creating configuration file"

if [ ! -f "$CONFIG_FILE" ]; then
    run "Copying config template" \
        cp "$INSTALL_DIR/deploy/config.template.toml" "$CONFIG_FILE"
    run "Setting config ownership" \
        chown root:ephemres "$CONFIG_FILE"
    run "Setting config permissions" \
        chmod 640 "$CONFIG_FILE"
    echo "Config file created at $CONFIG_FILE"
    echo "Review and edit $CONFIG_FILE if needed."
else
    echo "Config file already exists at $CONFIG_FILE"
fi

# ============================================================
print_header "Step 12: Setting up PostgreSQL"

if [ "$DRY_RUN" = false ]; then
    # Tune TimescaleDB
    if command -v timescaledb-tune &>/dev/null; then
        echo "--> Tuning PostgreSQL for TimescaleDB"
        timescaledb-tune --quiet --yes
        systemctl restart postgresql
    fi

    # Create database user
    DB_PASS_ESCAPED=$(echo "$DB_PASS" | sed "s/'/''/g")
    if ! sudo -u postgres psql -tAc \
        "SELECT 1 FROM pg_roles WHERE rolname='netmon_user'" \
        | grep -q 1; then
        echo "--> Creating PostgreSQL user 'netmon_user'"
        sudo -u postgres psql -c \
            "CREATE USER netmon_user WITH PASSWORD '$DB_PASS_ESCAPED';"
    else
        echo "PostgreSQL user 'netmon_user' already exists."
        # Update password in case it changed
        sudo -u postgres psql -c \
            "ALTER USER netmon_user WITH PASSWORD '$DB_PASS_ESCAPED';"
    fi

    # Create database
    if ! sudo -u postgres psql -tAc \
        "SELECT 1 FROM pg_database WHERE datname='netmon'" \
        | grep -q 1; then
        echo "--> Creating database 'netmon'"
        sudo -u postgres psql -c \
            "CREATE DATABASE netmon OWNER netmon_user;"
    else
        echo "Database 'netmon' already exists."
    fi

    # Enable TimescaleDB extension
    echo "--> Enabling TimescaleDB extension"
    sudo -u postgres psql -d netmon -c \
        "CREATE EXTENSION IF NOT EXISTS timescaledb;"
    echo "--> Configuring TimescaleDB decompression safety threshold"
    sudo -u postgres psql -d netmon -c \
        "ALTER DATABASE netmon SET timescaledb.max_tuples_decompressed_per_dml_transaction = 0;" 2>/dev/null || true
    # TimescaleDB's daily telemetry job reports the PostgreSQL and TimescaleDB versions and usage
    # to Timescale unless told not to. A monitoring server shouldn't phone home by default (scale
    # and core review M6). The job runs inside this database, so a database setting is enough.
    echo "--> Turning off TimescaleDB telemetry"
    sudo -u postgres psql -d netmon -c \
        "ALTER DATABASE netmon SET timescaledb.telemetry_level = off;"
else
    echo "[DRY RUN] Would create PostgreSQL user, database, and TimescaleDB extension"
fi

# ============================================================
print_header "Step 13: Running database migrations"

# Purge any stale python bytecode in backend before executing migrations
find "$INSTALL_DIR/backend" -type d -name "__pycache__" -exec rm -rf {} + 2>/dev/null || true

run "Running native database migrations" \
    sudo -H -u ephemres bash -c "
        export EPHEMRES_DB_PASSWORD='$DB_PASS' &&
        export NETMON_DB_PASSWORD='$DB_PASS' &&
        export EPHEMRES_SECRET_KEY='$SECRET_KEY' &&
        export NETMON_SECRET_KEY='$SECRET_KEY' &&
        export PYTHONPATH='$INSTALL_DIR/backend:$INSTALL_DIR' &&
        cd '$INSTALL_DIR/backend' &&
        "$VENV_DIR/bin/python3" -m app.core.migrator upgrade head
    "

# ============================================================
print_header "Step 14: Creating default admin user"

if [ "$DRY_RUN" = false ]; then
    # seed_admin creates 'admin', resets it while it still awaits its first password change
    # (a re-run before anyone signed in), and otherwise leaves it alone and says so.
    echo "--> Seeding default admin user"
    SEED_OUTPUT=$(sudo -u ephemres \
            EPHEMRES_DB_PASSWORD="$DB_PASS" \
            NETMON_DB_PASSWORD="$DB_PASS" \
            EPHEMRES_SECRET_KEY="$SECRET_KEY" \
            NETMON_SECRET_KEY="$SECRET_KEY" \
            DEFAULT_ADMIN_PASSWORD="$ADMIN_PASS" \
            PYTHONPATH="$INSTALL_DIR/backend:$INSTALL_DIR" \
            "$VENV_DIR/bin/python3" -m app.seed_admin 2>&1) || { echo "$SEED_OUTPUT"; echo "Error: admin seeding failed."; exit 1; }
    echo "$SEED_OUTPUT"
    if ! echo "$SEED_OUTPUT" | grep -q "already exists"; then
        ADMIN_PASS_SET=true
    fi
else
    echo "[DRY RUN] Would create the admin user with a random initial password"
fi

# ============================================================
print_header "Step 15: Installing systemd services"

for service in ephemres-engine ephemres-api ephemres-flowd ephemres-snmpd; do
    src="$INSTALL_DIR/deploy/${service}.service"
    dst="/etc/systemd/system/${service}.service"
    if [ ! -f "$dst" ] || ! diff -q "$src" "$dst" > /dev/null 2>&1; then
        run "Installing $service" cp "$src" "$dst"
    else
        echo "$service already up to date."
    fi
done

run "Reloading systemd daemon" systemctl daemon-reload
run "Enabling ephemres-engine" systemctl enable ephemres-engine
run "Enabling ephemres-api" systemctl enable ephemres-api
# Always on: it polls nothing until SNMP is switched on in Settings (v3.3.6).
run "Enabling ephemres-snmpd" systemctl enable ephemres-snmpd

FLOW_ENABLED=false
if grep -A 5 "\[flow\]" "$CONFIG_FILE" 2>/dev/null | grep -q "enabled = true"; then
    FLOW_ENABLED=true
fi

if [ "$FLOW_ENABLED" = true ]; then
    run "Enabling ephemres-flowd" systemctl enable ephemres-flowd
fi

# Grant ephemres user sudo privilege to start/stop ephemres-flowd dynamically from web UI
if [ "$DRY_RUN" = false ] && [ -d "/etc/sudoers.d" ]; then
    cat << 'EOF' > /etc/sudoers.d/ephemres
ephemres ALL=(ALL) NOPASSWD: /usr/bin/systemctl start ephemres-flowd, /usr/bin/systemctl stop ephemres-flowd, /usr/bin/systemctl restart ephemres-flowd, /usr/bin/systemctl is-active ephemres-flowd, /usr/bin/systemctl enable ephemres-flowd, /usr/bin/systemctl disable ephemres-flowd
EOF
    chmod 0440 /etc/sudoers.d/ephemres
fi

# ============================================================
print_header "Step 16: Configuring Nginx"

NGINX_CONF="/etc/nginx/sites-available/ephemres"

if [ "$DRY_RUN" = false ]; then
    CERT_DIR="/etc/ssl/certs"
    KEY_DIR="/etc/ssl/private"
    mkdir -p "$CERT_DIR" "$KEY_DIR"
    
    if [ ! -f "$CERT_DIR/ephemres.crt" ] || [ ! -f "$KEY_DIR/ephemres.key" ]; then
        echo "--> Generating self-signed SSL certificate for $DOMAIN_NAME"
        # Browsers ignore the CN and match the address bar only against subjectAltName, so a
        # certificate without one is refused even after an admin trusts it (GNS3 LNMP II lab,
        # 2026-11-17). The SAN lists the configured name (as an IP entry when it is an address)
        # and every address the server has, so https://<any of its IPs> works once trusted.
        SAN_LIST=""
        add_san() {
            # add_san VALUE: an IPv4/IPv6 address becomes IP:, anything else DNS:; no duplicates.
            local v="$1" entry
            [ -n "$v" ] || return 0
            if [[ "$v" =~ ^[0-9.]+$ || "$v" == *:* ]]; then entry="IP:$v"; else entry="DNS:$v"; fi
            case ",$SAN_LIST," in *",$entry,"*) return 0 ;; esac
            SAN_LIST="${SAN_LIST:+$SAN_LIST,}$entry"
        }
        add_san "$DOMAIN_NAME"
        for addr in $(hostname -I 2>/dev/null); do
            case "$addr" in fe80:*) continue ;; esac  # link-local: never in an address bar
            add_san "$addr"
        done
        add_san "$(hostname -f 2>/dev/null || hostname)"
        echo "    Certificate names: $SAN_LIST"
        openssl req -x509 -nodes -days 365 -newkey rsa:2048 \
            -keyout "$KEY_DIR/ephemres.key" \
            -out "$CERT_DIR/ephemres.crt" \
            -subj "/C=US/ST=State/L=City/O=Ephemres/CN=$DOMAIN_NAME" \
            -addext "subjectAltName=$SAN_LIST" 2>/dev/null
        chmod 600 "$KEY_DIR/ephemres.key"
        chmod 644 "$CERT_DIR/ephemres.crt"
        echo "Self-signed certificate generated successfully."
    else
        echo "SSL certificate and key already exist."
    fi
fi

if [ ! -f "$NGINX_CONF" ]; then
    if [ "$DRY_RUN" = false ]; then
        echo "--> Generating Nginx configuration for $DOMAIN_NAME"
        sed "s/YOUR_DOMAIN/$DOMAIN_NAME/g" \
            "$INSTALL_DIR/deploy/nginx.conf.template" \
            > "$NGINX_CONF"
        ln -sf "$NGINX_CONF" /etc/nginx/sites-enabled/ephemres
        rm -f /etc/nginx/sites-enabled/netmon
        nginx -t && systemctl reload nginx
        echo "Nginx configuration applied."
    else
        echo "[DRY RUN] Would generate Nginx config for $DOMAIN_NAME"
    fi
else
    echo "Nginx configuration already exists."
fi

# ============================================================
print_header "Step 17: Configuring logrotate and socket buffers"

LOGROTATE_DST="/etc/logrotate.d/ephemres"
if [ ! -f "$LOGROTATE_DST" ]; then
    run "Installing logrotate config" \
        cp "$INSTALL_DIR/deploy/logrotate.conf" "$LOGROTATE_DST"
else
    echo "Logrotate config already exists."
fi

# The ICMP and flow sockets ask for 4 MB receive buffers; the stock cap of 208 KB makes the
# kernel drop ping replies and flow packets under load. Only ever raise the cap.
SYSCTL_DST="/etc/sysctl.d/90-ephemres.conf"
SYSCTL_WANT=8388608
SYSCTL_HAVE=$(sysctl -n net.core.rmem_max 2>/dev/null || echo 0)
if [ "$SYSCTL_HAVE" -lt "$SYSCTL_WANT" ] || [ -f "$SYSCTL_DST" ]; then
    run "Installing socket buffer limit ($SYSCTL_DST)" \
        cp "$INSTALL_DIR/deploy/sysctl-ephemres.conf" "$SYSCTL_DST"
    if [ "$SYSCTL_HAVE" -lt "$SYSCTL_WANT" ]; then
        run "Raising net.core.rmem_max to $SYSCTL_WANT" \
            sysctl -q -p "$SYSCTL_DST" || echo "Warning: could not apply $SYSCTL_DST now; it applies at the next boot."
    fi
else
    echo "net.core.rmem_max is already $SYSCTL_HAVE; leaving it."
fi

# ============================================================
print_header "Step 18: Starting services"

run "Starting ephemres-api" systemctl start ephemres-api
run "Starting ephemres-engine" systemctl start ephemres-engine
run "Starting ephemres-snmpd" systemctl start ephemres-snmpd

if [ "$FLOW_ENABLED" = true ]; then
    run "Starting ephemres-flowd" systemctl start ephemres-flowd
else
    echo "Flow telemetry is disabled in settings. ephemres-flowd service installed and ready for UI activation."
fi

# ============================================================
print_header "Installation Complete"

if [ "$DRY_RUN" = true ]; then
    echo "DRY RUN complete. No changes were made."
else
    echo ""
    echo "Ephemres v${RELEASE_VERSION:-?} is now running."
    echo ""
    echo "  Dashboard:  https://$DOMAIN_NAME"
    echo ""
    echo "--------------------------------------------------------"
    if [ "$ADMIN_PASS_SET" = true ]; then
        echo "  INITIAL ADMIN CREDENTIALS (shown only once, not stored)"
        echo "  Username: admin"
        echo "  Password: $ADMIN_PASS"
        echo ""
        echo "  You must change this password at your first sign-in."
        echo "  Lost it? sudo bash $INSTALL_DIR/deploy/reset-admin-password.sh"
    else
        echo "  The existing 'admin' account kept its password."
    fi
    echo "--------------------------------------------------------"
    echo "  DATABASE CREDENTIALS"
    echo "  Username: netmon_user"
    echo "  Database: netmon"
    echo "  Stored in: $ENV_FILE"
    echo "--------------------------------------------------------"
    echo ""
    echo "  Service status:"
    echo "  systemctl status ephemres-api"
    echo "  systemctl status ephemres-engine"
    echo "  systemctl status ephemres-flowd"
    echo "  systemctl status ephemres-snmpd"
    echo ""
    echo "  Logs:"
    echo "  journalctl -u ephemres-api -f"
    echo "  journalctl -u ephemres-engine -f"
    echo "  journalctl -u ephemres-flowd -f"
    echo "  journalctl -u ephemres-snmpd -f"
    echo ""
fi
echo "========================================================"
