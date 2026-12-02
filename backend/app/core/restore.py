"""Ephemres Network Monitoring Platform: Cross-Version Database Backup Restore Engine.

Restores PostgreSQL and TimescaleDB database dumps created by pg_dump across
different platform generations (v3.1.35s, v3.2.0, v3.3.0, v3.3.1n, v3.3.2v+).

Key Capabilities:
1. TimescaleDB Chunk Remapping:
   Resolves COPY _timescaledb_internal._hyper_* chunk blocks into target public
   hypertables (endpoint_events, flow_minute_rollups, flow_interface_minute_rollups)
   via the dumped _timescaledb_catalog, CREATE TABLE ... INHERITS introspection and column
   signature heuristics. Compressed chunks (compress_hyper_*) are expanded by the target's own
   TimescaleDB (2.25+ compressed_data_to_array); continuous aggregate chunks are skipped.
2. Dynamic Schema Reconciliation:
   Introspects target information_schema.columns to gracefully handle schema drift;
   new columns (flow_exporter_ips, flow_interface_aliases, device_role) automatically
   receive schema default values, while removed legacy columns are ignored.
3. Password Hashing Upgrade:
   Legacy $argon2id$ hashes can't be checked without the old library, so they can't be
   converted. Each such account gets a temporary scrypt password, written to a root-only
   (0600) report file, and must change it at its next sign-in (must_change_password = TRUE).
4. Alert Secret Re-encryption:
   Re-encrypts alert channel credentials (ENC:v1:...) using current and old secret keys
   across both current and legacy HKDF salts.
5. High-Throughput Streaming & Memory Bounding:
   Streams massive time-series hypertable blocks in batches of 1,000 rows with constant
   memory utilization.
"""

from __future__ import annotations

import argparse
import asyncio
import base64
from datetime import datetime, timezone
import gzip
import json
import logging
import os
from pathlib import Path
import re
import secrets
import sys
from typing import Any, Dict, Generator, Iterable, List, Optional, Set, Tuple
import uuid

from app.config import settings
from app.services.auth_service import hash_password
from app.core.crypto import (
    _SALT,
    _INFO,
    _LEGACY_SALT,
    _LEGACY_INFO,
    _derive_key,
    _aes256_gcm_decrypt,
    DecryptionError,
    encrypt_secret,
    decrypt_secret,
)

logger = logging.getLogger("ephemres.restore")
logging.basicConfig(level=logging.INFO, format="%(asctime)s [%(levelname)s] %(message)s")

COPY_HEADER_RE = re.compile(
    r"^COPY\s+([\"\w]+)\.([\"\w]+)\s*\((.*?)\)\s+FROM\s+stdin;?",
    re.IGNORECASE,
)
CREATE_TABLE_INTERNAL_RE = re.compile(
    r"^CREATE\s+TABLE\s+(?:IF\s+NOT\s+EXISTS\s+)?_timescaledb_internal\.([\"\w]+)",
    re.IGNORECASE,
)
INHERITS_RE = re.compile(
    r"INHERITS\s*\(\s*(?:public\.)?([\"\w]+)\s*\)",
    re.IGNORECASE,
)
INTERNAL_INHERITS_RE = re.compile(
    r"INHERITS\s*\(\s*_timescaledb_internal\.([\"\w]+)\s*\)",
    re.IGNORECASE,
)
CREATE_TABLE_RE = re.compile(
    r"^CREATE\s+(?:UNLOGGED\s+)?TABLE\s+(?:IF\s+NOT\s+EXISTS\s+)?([\"\w]+)\.([\"\w]+)\s*\(",
    re.IGNORECASE,
)
# One column line inside a pg_dump CREATE TABLE body: "    name type [DEFAULT ...] [NOT NULL],"
DDL_COLUMN_RE = re.compile(
    r"^\s+(\"[^\"]+\"|\w+)\s+(.+?)(?:\s+(?:DEFAULT|NOT\s+NULL|NULL|COLLATE|GENERATED|CONSTRAINT|CHECK)\b.*?)?,?\s*$",
    re.IGNORECASE,
)
# Compressed chunks are named compress_hyper_<compressed hypertable id>_<chunk id>_chunk
COMPRESSED_CHUNK_RE = re.compile(r"^compress_hyper_(\d+)_\d+_chunk$")
# Type names are spliced into the decompression SQL, so only plain (optionally qualified) names pass
SQL_TYPE_RE = re.compile(
    r"^(?:[A-Za-z_]\w*\.)?[A-Za-z_][\w ]*(?:\(\s*\d+(?:\s*,\s*\d+)?\s*\))?(?:\[\])*$"
)
COMPRESSED_DATA_TYPE = "_timescaledb_internal.compressed_data"
# Algorithm byte TimescaleDB writes for a column that is NULL throughout a compressed batch
COMPRESSION_ALGORITHM_NULL = 6
DECOMPRESS_FN = "_timescaledb_functions.compressed_data_to_array"

AGGREGATE_REFRESH_ATTEMPTS = 20
AGGREGATE_REFRESH_RETRY_SECONDS = 15.0

HYPERTABLE_NAMES = {
    "endpoint_events",
    "endpoint_probe_samples",
    "flow_minute_rollups",
    "flow_hourly_rollups",
    "flow_daily_rollups",
    "flow_interface_minute_rollups",
    # Migration 0027 (v3.3.6): interface traffic from SNMP counters.
    "snmp_interface_minute_rollups",
    "monitoring_service_events",
}

CONFIG_TABLE_ORDER = [
    "roles",
    "users",
    "app_settings",
    "system_settings",
    "endpoint_groups",
    # Migration 0026 (v3.3.6): SNMP credential sets, before the endpoints that point at them.
    "snmp_credentials",
    "endpoints",
    "alert_channels",
    "alert_rules",
    "alert_delivery_logs",
    "audit_logs",
    "endpoint_baseline_routes",
    "endpoint_diagnostic_traces",
    "endpoint_rca_incidents",
    "flow_path_observations",
    "flow_route_changes",
    "endpoint_route_changes",
    "user_sessions",
]


def _unescape_pg_copy_field(val: str) -> Optional[str]:
    """Unescapes PostgreSQL COPY text format escape sequences."""
    if val == r"\N":
        return None
    if "\\" not in val:
        return val

    res: List[str] = []
    i = 0
    n = len(val)
    while i < n:
        if val[i] == "\\" and i + 1 < n:
            c = val[i + 1]
            if c == "n":
                res.append("\n")
            elif c == "r":
                res.append("\r")
            elif c == "t":
                res.append("\t")
            elif c == "b":
                res.append("\b")
            elif c == "f":
                res.append("\f")
            elif c == "v":
                res.append("\v")
            elif c == "\\":
                res.append("\\")
            else:
                res.append(c)
            i += 2
        else:
            res.append(val[i])
            i += 1
    return "".join(res)


def _open_dump_file(sql_path: Path | str) -> Any:
    """Opens a .sql or .sql.gz dump file for reading."""
    p_str = str(sql_path)
    if p_str.endswith(".gz"):
        return gzip.open(sql_path, "rt", encoding="utf-8", errors="replace")
    return open(sql_path, "r", encoding="utf-8", errors="replace")


# pg_dump writes this trailer only after the last table has been dumped
DUMP_COMPLETE_MARKER = "-- PostgreSQL database dump complete"


class IncompleteBackupError(RuntimeError):
    """The dump ends without pg_dump's completion trailer, so its later tables are missing."""


def backup_dump_is_complete(sql_path: Path | str) -> bool:
    """True when the dump ends with pg_dump's completion trailer.

    A dump cut short (pg_dump error, killed connection, full disk) loses the public tables first,
    because pg_dump writes them after the TimescaleDB chunk data.
    """
    tail = b""
    try:
        if str(sql_path).endswith(".gz"):
            with gzip.open(sql_path, "rb") as f:
                while chunk := f.read(1 << 20):
                    tail = (tail + chunk)[-8192:]
        else:
            with open(sql_path, "rb") as f:
                f.seek(0, os.SEEK_END)
                f.seek(max(0, f.tell() - 8192))
                tail = f.read()
    except (OSError, EOFError):
        return False
    return DUMP_COMPLETE_MARKER.encode() in tail


# Env files of earlier installs that may still hold the key the backup's secrets were encrypted
# with. The running install's own /etc/ephemres/ephemres.env is not one: restore already tries it.
LEGACY_KEY_FILES = (
    Path("/etc/netmon/netmon.env.bak"),
    Path("/etc/netmon/netmon.env"),
    Path("/etc/ephemres/ephemres.env.bak"),
)
SECRET_KEY_LINE_RE = re.compile(r"^(?:EPHEMRES_|NETMON_)?SECRET_KEY=(.*)$")


def _read_secret_key(path: Path) -> Optional[str]:
    """First non-empty [EPHEMRES_|NETMON_]SECRET_KEY value in an env-style file, unquoted."""
    try:
        lines = path.read_text(encoding="utf-8").splitlines()
    except (OSError, UnicodeDecodeError):
        return None
    for line in lines:
        m = SECRET_KEY_LINE_RE.match(line.strip())
        if m:
            key = m.group(1).strip().strip("'\"")
            if key:
                return key
    return None


def discover_old_secret_key(
    backup_path: Path | str,
    legacy_files: Iterable[Path] = LEGACY_KEY_FILES,
) -> Tuple[Optional[str], Optional[str]]:
    """Finds the key that encrypted the backup's alert channel secrets.

    Prefers <backup>.key, which uninstall.sh and upgrade.sh save next to every backup, then the
    env files of earlier installs. Returns (key, source path) or (None, None).
    """
    for path in (Path(f"{backup_path}.key"), *legacy_files):
        if path.is_file():
            key = _read_secret_key(path)
            if key:
                return key, str(path)
    return None, None


VALID_DEVICE_ROLES = {"ACTIVE_HOST", "FLOW_EXPORTER", "HYBRID_GATEWAY", "L2_SWITCH"}
LEGACY_ROLE_MAP = {
    "STANDARD": "ACTIVE_HOST",
    "ENDPOINT": "ACTIVE_HOST",
    "EDGE_ROUTER": "HYBRID_GATEWAY",
    "GATEWAY": "HYBRID_GATEWAY",
    "ROOT_GATEWAY": "HYBRID_GATEWAY",
    "AGGREGATION": "HYBRID_GATEWAY",
    "CORE_SWITCH": "L2_SWITCH",
    "SWITCH": "L2_SWITCH",
    "ACCESS": "L2_SWITCH",
    "FLOW_EXPORTER": "FLOW_EXPORTER",
}


def _normalize_device_role(raw_role: Optional[str]) -> str:
    """Maps legacy v3.1.35s / v3.3.0 / v3.3.1n device_role strings to ck_endpoints_device_role."""
    if not raw_role:
        return "ACTIVE_HOST"
    role_upper = str(raw_role).strip().upper()
    if role_upper in VALID_DEVICE_ROLES:
        return role_upper
    return LEGACY_ROLE_MAP.get(role_upper, "ACTIVE_HOST")


def _get_default_v332_schema() -> Dict[str, Dict[str, str]]:
    """Returns canonical v3.3.2v+ public table schema matching migrations 0001-0012."""
    return {
        "roles": {
            "id": "uuid",
            "role_name": "varchar",
            "description": "text",
            "created_at": "timestamptz",
        },
        "users": {
            "id": "uuid",
            "username": "varchar",
            "password_hash": "text",
            "role_id": "uuid",
            "is_active": "bool",
            "must_change_password": "bool",
            "last_login": "timestamptz",
            "created_at": "timestamptz",
            "updated_at": "timestamptz",
            # Migration 0022 (v3.3.6). Older backups lack them; see "2. Restore users".
            "session_idle_minutes": "int4",
            "max_sessions": "int4",
        },
        "app_settings": {
            "id": "uuid",
            "setting_key": "varchar",
            "setting_value": "text",
            "updated_at": "timestamptz",
        },
        "system_settings": {
            "id": "uuid",
            "setting_key": "varchar",
            "setting_value": "text",
            "updated_at": "timestamptz",
        },
        "endpoint_groups": {
            "id": "uuid",
            "name": "varchar",
            "description": "text",
            "created_at": "timestamptz",
        },
        "endpoints": {
            "id": "uuid",
            "ip_address": "inet",
            "hostname": "varchar",
            "device_type": "varchar",
            "location": "varchar",
            # Migration 0023 (v3.3.6); older backups have neither, and both are optional.
            "site": "varchar",
            "tags": "_text",
            "description": "text",
            "monitoring_enabled": "bool",
            "endpoint_status": "varchar",
            "allow_incident_trace": "bool",
            "allow_topology_discovery": "bool",
            "manual_parent_id": "uuid",
            "enable_rca": "bool",
            "enable_scheduled_discovery": "bool",
            "is_l2_segment": "bool",
            "flow_exporter_ips": "_inet",
            "flow_interface_aliases": "jsonb",
            # Migration 0026 (v3.3.6): the endpoint's SNMP credential set; cleared below when
            # the set did not come back.
            "snmp_credential_id": "uuid",
            "device_role": "varchar",
            "created_by": "uuid",
            "created_at": "timestamptz",
            "updated_at": "timestamptz",
            "deleted_at": "timestamptz",
        },
        # Migration 0026 (v3.3.6): shared SNMP credential sets; `secrets` is ENC:v1: JSON.
        "snmp_credentials": {
            "id": "uuid",
            "name": "varchar",
            "version": "varchar",
            "username": "varchar",
            "auth_protocol": "varchar",
            "priv_protocol": "varchar",
            "priv_same": "bool",
            "context": "varchar",
            "port": "int4",
            "timeout_ms": "int4",
            "retries": "int4",
            "secrets": "text",
            "created_at": "timestamptz",
            "updated_at": "timestamptz",
        },
        "endpoint_baseline_routes": {
            "endpoint_id": "uuid",
            "updated_at": "timestamptz",
            "total_hops": "int4",
            "hops": "jsonb",
            # Migration 0024 (v3.3.6). The hold-down state (pending, recent changes, flapping) is
            # transient and not restored; an older backup's rows get normal = current below.
            "current_since": "timestamptz",
            "normal_hops": "jsonb",
            "normal_since": "timestamptz",
            "normal_pinned": "bool",
        },
        "endpoint_diagnostic_traces": {
            "id": "uuid",
            "endpoint_id": "uuid",
            "timestamp": "timestamptz",
            "trigger_reason": "varchar",
            "trace_data": "jsonb",
        },
        "endpoint_rca_incidents": {
            "id": "uuid",
            "endpoint_id": "uuid",
            "incident_timestamp": "timestamptz",
            "status_at_execution": "varchar",
            "failed_hop_number": "int4",
            "failed_hop_ip": "varchar",
            "last_known_good_hop_ip": "varchar",
            "rca_summary": "text",
            "baseline_snapshot": "jsonb",
            "failure_trace_snapshot": "jsonb",
            "is_resolved": "bool",
            "flow_evidence": "jsonb",
        },
        "flow_path_observations": {
            "exporter_id": "uuid",
            "endpoint_id": "uuid",
            "direction": "varchar",
            "in_if": "int4",
            "out_if": "int4",
            "next_hop": "inet",
            "first_seen": "timestamptz",
            "last_seen": "timestamptz",
            "bytes": "int8",
            "flow_count": "int8",
        },
        "flow_route_changes": {
            "id": "uuid",
            "detected_at": "timestamptz",
            "exporter_id": "uuid",
            "endpoint_id": "uuid",
            "direction": "varchar",
            "old_out_if": "int4",
            "old_next_hop": "inet",
            "new_out_if": "int4",
            "new_next_hop": "inet",
        },
        # Migration 0024 (v3.3.6): normal / current route changes per endpoint.
        "endpoint_route_changes": {
            "id": "uuid",
            "endpoint_id": "uuid",
            "changed_at": "timestamptz",
            "kind": "varchar",
            "trigger": "varchar",
            "from_hops": "jsonb",
            "to_hops": "jsonb",
            "first_diff_hop": "int4",
            "detail": "text",
        },
        "alert_channels": {
            "id": "uuid",
            "name": "varchar",
            "channel_type": "varchar",
            "is_enabled": "bool",
            "config": "text",
            "endpoint_ids": "jsonb",
            "subnet_filters": "jsonb",
            "severity_filters": "jsonb",
            "created_at": "timestamptz",
            "updated_at": "timestamptz",
        },
        "alert_rules": {
            "id": "uuid",
            "name": "varchar",
            "endpoint_id": "uuid",
            "rule_type": "varchar",
            "threshold": "float8",
            "is_enabled": "bool",
            "created_at": "timestamptz",
        },
        "alert_delivery_logs": {
            "id": "uuid",
            "channel_id": "uuid",
            "channel_name": "varchar",
            "endpoint_id": "uuid",
            "endpoint_name": "varchar",
            "event_type": "varchar",
            "status": "varchar",
            "status_code": "int4",
            "retry_count": "int4",
            "response_message": "text",
            "delivered_at": "timestamptz",
        },
        "audit_logs": {
            "id": "uuid",
            "user_id": "uuid",
            "action": "varchar",
            "target_type": "varchar",
            "target_id": "uuid",
            "details": "jsonb",
            "created_at": "timestamptz",
        },
        "user_sessions": {
            "id": "uuid",
            "user_id": "uuid",
            "jti": "varchar",
            "created_at": "timestamptz",
            "expires_at": "timestamptz",
            "last_activity_at": "timestamptz",
            "client_ip": "varchar",
            "user_agent": "varchar",
        },
        "endpoint_events": {
            "id": "uuid",
            "endpoint_id": "uuid",
            "operational_state": "varchar",
            "detailed_state": "varchar",
            "success_count": "int2",
            "failed_count": "int2",
            "health_score": "numeric",
            "avg_rtt_ms": "numeric",
            "is_split_event": "bool",
            "start_time": "timestamptz",
            "end_time": "timestamptz",
            "duration_seconds": "int8",
            "monitoring_cycle_count": "int4",
            "created_at": "timestamptz",
        },
        "endpoint_probe_samples": {
            "endpoint_id": "uuid",
            "sampled_at": "timestamptz",
            "sent": "int2",
            "received": "int2",
            "rtt_min_ms": "float4",
            "rtt_avg_ms": "float4",
            "rtt_max_ms": "float4",
            "jitter_ms": "float4",
        },
        "flow_minute_rollups": {
            "bucket": "timestamptz",
            "exporter_id": "uuid",
            "src_endpoint_id": "uuid",
            "dst_endpoint_id": "uuid",
            "src_ip": "inet",
            "dst_ip": "inet",
            "protocol": "int2",
            "dst_port": "int4",
            "bytes": "int8",
            "packets": "int8",
            "flow_count": "int4",
            "tcp_flags": "int2",
            "tos": "int2",
        },
        "flow_interface_minute_rollups": {
            "bucket": "timestamptz",
            "exporter_id": "uuid",
            "interface_idx": "int4",
            "in_bytes": "int8",
            "out_bytes": "int8",
            "in_packets": "int8",
            "out_packets": "int8",
            "flow_count": "int4",
        },
        # Migration 0027 (v3.3.6): same shape plus errors and discards, from SNMP counters.
        "snmp_interface_minute_rollups": {
            "bucket": "timestamptz",
            "exporter_id": "uuid",
            "interface_idx": "int4",
            "in_bytes": "int8",
            "out_bytes": "int8",
            "in_packets": "int8",
            "out_packets": "int8",
            "in_errors": "int8",
            "out_errors": "int8",
            "in_discards": "int8",
            "out_discards": "int8",
        },
    }


async def get_target_table_columns(conn: Any) -> Dict[str, Dict[str, str]]:
    """Introspects target database schema from information_schema.columns.

    Returns: {table_name: {column_name: udt_name}}
    """
    query = """
        SELECT table_name, column_name, data_type, udt_name
        FROM information_schema.columns
        WHERE table_schema = 'public'
    """
    rows: List[Any] = []
    try:
        if hasattr(conn, "fetch"):
            rows = await conn.fetch(query)
        elif hasattr(conn, "execute"):
            res = await conn.execute(query)
            if hasattr(res, "fetchall"):
                rows = res.fetchall()
            elif isinstance(res, list):
                rows = res
    except Exception as exc:
        logger.debug("Information schema introspection fallback: %s", exc)

    target_schema: Dict[str, Dict[str, str]] = {}
    for r in rows:
        if isinstance(r, dict):
            t_name = r.get("table_name")
            c_name = r.get("column_name")
            udt = r.get("udt_name") or r.get("data_type") or "varchar"
        elif hasattr(r, "__getitem__"):
            t_name = r["table_name"]
            c_name = r["column_name"]
            udt = r["udt_name"] if "udt_name" in r else r["data_type"]
        else:
            t_name = getattr(r, "table_name", None)
            c_name = getattr(r, "column_name", None)
            udt = getattr(r, "udt_name", getattr(r, "data_type", "varchar"))

        if t_name and c_name:
            if t_name not in target_schema:
                target_schema[t_name] = {}
            target_schema[t_name][c_name] = str(udt).lower()

    if not target_schema:
        target_schema = _get_default_v332_schema()

    return target_schema


def _try_decrypt_with_key(ciphertext: str, key_str: str) -> Optional[str]:
    """Attempts AES-256-GCM decryption using specified key string with both salts."""
    if not ciphertext or not ciphertext.startswith("ENC:v1:"):
        return None
    parts = ciphertext.split(":")
    if len(parts) != 4:
        return None

    try:
        nonce = base64.b64decode(parts[2], validate=True)
        raw_ct = base64.b64decode(parts[3], validate=True)
    except Exception:
        return None

    for salt, info in [(_SALT, _INFO), (_LEGACY_SALT, _LEGACY_INFO)]:
        try:
            key = _derive_key(key_str, salt=salt, info=info)
            decrypted = _aes256_gcm_decrypt(key, nonce, raw_ct, None)
            return decrypted.decode("utf-8")
        except Exception:
            continue
    return None


def re_encrypt_alert_channel_config(
    raw_config: str,
    old_secret_key: Optional[str] = None,
) -> Tuple[str, bool]:
    """Attempts to decrypt raw_config with current secret_key (and fallback keys).

    If that fails, tries old_secret_key. If successful, re-encrypts with current key.
    Returns (new_config, is_valid).
    """
    if not raw_config or not raw_config.startswith("ENC:v1:"):
        return raw_config, True

    # 1. Attempt decryption using current settings key / fallback keys
    try:
        decrypted = decrypt_secret(raw_config)
        # Already decryptable with current key
        return raw_config, True
    except DecryptionError:
        pass

    # 2. Attempt decryption using old_secret_key if provided
    if old_secret_key:
        decrypted = _try_decrypt_with_key(raw_config, old_secret_key)
        if decrypted is not None:
            new_enc = encrypt_secret(decrypted)
            return new_enc, True

    # 3. Decryption failed
    return raw_config, False


def _prepare_column_val(val: Optional[str], udt: str) -> Any:
    """Prepares and casts string values from pg_dump into native Python types for asyncpg."""
    if val is None:
        return None

    u = udt.lower()
    if u in ("bool", "boolean"):
        if isinstance(val, bool):
            return val
        return str(val).lower() in ("t", "true", "1", "yes")

    if u in ("int2", "int4", "int8", "smallint", "integer", "bigint"):
        try:
            return int(val)
        except (ValueError, TypeError):
            return val

    if u in ("float4", "float8", "numeric"):
        try:
            return float(val)
        except (ValueError, TypeError):
            return val

    if u in ("json", "jsonb"):
        if isinstance(val, (dict, list)):
            return json.dumps(val)
        return str(val)

    if u.startswith("_"):
        # Array type: recurse on the element UDT so e.g. _timestamptz yields datetime elements
        # rather than raw strings (which asyncpg rejects with DataError).
        elem_udt = u[1:]
        if isinstance(val, (list, tuple)):
            return [_prepare_column_val(item, elem_udt) for item in val]
        if isinstance(val, str):
            if val in ("{}", ""):
                return []
            if val.startswith("{") and val.endswith("}"):
                items = [item.strip('"') for item in val[1:-1].split(",") if item.strip()]
                return [_prepare_column_val(item, elem_udt) for item in items]
            return [_prepare_column_val(val, elem_udt)]
        return [_prepare_column_val(val, elem_udt)]

    if "timestamp" in u:
        if isinstance(val, datetime):
            return val
        try:
            dt = datetime.fromisoformat(str(val))
            if dt.tzinfo is None:
                dt = dt.replace(tzinfo=timezone.utc)
            return dt
        except Exception:
            return val

    if u == "uuid":
        if isinstance(val, uuid.UUID):
            return val
        try:
            return uuid.UUID(str(val))
        except Exception:
            return val

    return val


async def _fetch_all(conn: Any, sql: str, *args: Any) -> List[Dict[str, Any]]:
    """Helper to execute query and return list of dictionaries."""
    rows: List[Any] = []
    if hasattr(conn, "fetch"):
        rows = await conn.fetch(sql, *args)
    elif hasattr(conn, "execute"):
        res = await conn.execute(sql, *args)
        if hasattr(res, "fetchall"):
            rows = res.fetchall()
        elif isinstance(res, list):
            rows = res

    results: List[Dict[str, Any]] = []
    for r in rows:
        if isinstance(r, dict):
            results.append(r)
        elif hasattr(r, "__getitem__"):
            results.append(dict(r))
        else:
            results.append(r.__dict__)
    return results


async def _execute_sql(conn: Any, sql: str, *args: Any) -> Any:
    """Helper to execute non-returning SQL. Returns the driver's status (asyncpg: e.g. "UPDATE 1")."""
    if hasattr(conn, "execute"):
        return await conn.execute(sql, *args)
    return None


def _status_rowcount(status: Any) -> Optional[int]:
    """Row count from an asyncpg command status such as "UPDATE 3"; None if not reported."""
    if isinstance(status, str):
        tail = status.rsplit(" ", 1)[-1]
        if tail.isdigit():
            return int(tail)
    return None


async def _execute_batch(conn: Any, sql: str, args_list: List[List[Any]]) -> None:
    """Helper to execute a batch of parameter rows."""
    if not args_list:
        return
    if hasattr(conn, "executemany"):
        await conn.executemany(sql, args_list)
    elif hasattr(conn, "execute"):
        for args in args_list:
            await conn.execute(sql, *args)


async def _refresh_aggregate_waiting_for_job(conn: Any, view_literal: str) -> None:
    """Refreshes one aggregate over its whole history. Its policy job may be running right now
    (TimescaleDB refuses a concurrent refresh), and skipping it would leave restored history out."""
    for attempt in range(AGGREGATE_REFRESH_ATTEMPTS):
        try:
            await _execute_sql(conn, f"CALL refresh_continuous_aggregate('{view_literal}', NULL, NULL);")
            return
        except Exception as exc:
            if "concurrent refresh" not in str(exc) or attempt == AGGREGATE_REFRESH_ATTEMPTS - 1:
                raise
            await asyncio.sleep(AGGREGATE_REFRESH_RETRY_SECONDS)


async def _refresh_continuous_aggregates(conn: Any, source_tables: Set[str]) -> List[str]:
    """Rematerializes the continuous aggregates built on the restored hypertables.

    Their refresh policies only look back a limited time (29 to 60 days, node baselines 28), so
    older restored history would never reach them otherwise. An aggregate built on another
    aggregate is refreshed after the one it reads from. Returns the refreshed view names.
    """
    try:
        aggregates = await _fetch_all(
            conn,
            "SELECT view_schema, view_name, hypertable_schema, hypertable_name, "
            "materialization_hypertable_schema, materialization_hypertable_name "
            "FROM timescaledb_information.continuous_aggregates;",
        )
    except Exception as exc:
        logger.debug("Continuous aggregate lookup failed: %s", exc)
        return []

    sources = {("public", t) for t in source_tables}
    pending = list(aggregates)
    refreshed: List[str] = []
    progressed = True
    while progressed:
        progressed = False
        for agg in list(pending):
            if (agg["hypertable_schema"], agg["hypertable_name"]) not in sources:
                continue
            pending.remove(agg)
            progressed = True
            view = ".".join('"' + str(agg[k]).replace('"', '""') + '"' for k in ("view_schema", "view_name"))
            view_literal = view.replace("'", "''")
            logger.info("Refreshing continuous aggregate %s over the restored history...", view)
            try:
                await _refresh_aggregate_waiting_for_job(conn, view_literal)
            except Exception as exc:
                logger.warning("Could not refresh continuous aggregate %s: %s", view, exc)
                continue
            refreshed.append(str(agg["view_name"]))
            sources.add((agg["materialization_hypertable_schema"], agg["materialization_hypertable_name"]))
    return refreshed


async def _compressed_decoding_available(conn: Any) -> bool:
    """True when the target's TimescaleDB (2.25+) can decode compressed column values."""
    try:
        rows = await _fetch_all(
            conn,
            "SELECT 1 AS ok FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace "
            "WHERE n.nspname = '_timescaledb_functions' AND p.proname = 'compressed_data_to_array' LIMIT 1;",
        )
    except Exception as exc:
        logger.debug("Compressed chunk decoding probe failed: %s", exc)
        return False
    return bool(rows)


def _is_all_null_column(value: Optional[str]) -> bool:
    """True for a SQL NULL or a compressed value using TimescaleDB's NULL algorithm.

    compressed_data_to_array() cannot decode the NULL algorithm, so such columns are left NULL.
    """
    if value is None:
        return True
    try:
        return base64.b64decode(value[:4])[:1] == bytes([COMPRESSION_ALGORITHM_NULL])
    except ValueError:
        return False


async def _decompress_chunk_row(
    conn: Any,
    row: Dict[str, Optional[str]],
    compressed: Dict[str, Optional[str]],
    wanted_cols: List[str],
    target_cols: Dict[str, str],
) -> List[Dict[str, Optional[str]]]:
    """Expands one compressed-chunk row (a batch of up to 1,000 tuples) into plain text rows.

    Segmentby columns hold plain values that repeat on every tuple. Compressed columns are decoded
    on the target by TimescaleDB itself, using the column's type from the backup DDL: array and
    dictionary blobs only decode as their original element type (varchar is not text).
    """
    plain = {c: v for c, v in row.items() if c not in compressed and not c.startswith("_ts_meta")}
    decode = [c for c in wanted_cols if c in compressed and not _is_all_null_column(row.get(c))]
    if not decode:
        count = row.get("_ts_meta_count") or ""
        return [dict(plain) for _ in range(int(count) if count.isdigit() else 0)]

    exprs: List[str] = []
    for i, col in enumerate(decode):
        col_type = compressed[col]
        if not col_type or not SQL_TYPE_RE.match(col_type):
            col_type = target_cols.get(col) or "text"
            if not SQL_TYPE_RE.match(col_type):
                col_type = "text"
        exprs.append(f"unnest({DECOMPRESS_FN}(${i + 1}::{COMPRESSED_DATA_TYPE}, NULL::{col_type}))")
    aliases = ", ".join(f"c{i}" for i in range(len(decode)))
    selects = ", ".join(f"c{i}::text AS c{i}" for i in range(len(decode)))
    sql = f"SELECT {selects} FROM ROWS FROM ({', '.join(exprs)}) AS u({aliases});"

    tuples: List[Dict[str, Optional[str]]] = []
    for rec in await _fetch_all(conn, sql, *[row[c] for c in decode]):
        tup = dict(plain)
        for i, col in enumerate(decode):
            tup[col] = rec.get(f"c{i}")
        tuples.append(tup)
    return tuples


def _classify_internal_table(
    table: str,
    hypertables: Dict[str, Tuple[str, str]],
    compressed_owner: Dict[str, str],
) -> Tuple[bool, Optional[Tuple[str, str]]]:
    """Resolves an _timescaledb_internal table to its owning hypertable via the dumped catalog.

    Returns (is_compressed_chunk, (schema, table) of the owning hypertable or None if unknown).
    """
    m = COMPRESSED_CHUNK_RE.match(table)
    if m:
        owner_id = compressed_owner.get(m.group(1))
        return True, hypertables.get(owner_id) if owner_id else None
    m = re.match(r"^_hyper_(\d+)_\d+_chunk$", table)
    if m:
        return False, hypertables.get(m.group(1))
    return False, None


def scan_backup_metadata_and_configs(
    backup_path: Path | str,
) -> Tuple[
    Dict[str, str],
    Dict[str, Tuple[List[str], List[Dict[str, Any]]]],
    Dict[str, Dict[str, Optional[str]]],
]:
    """Scans backup file to extract chunk inheritance DDL and all configuration tables.

    Returns: (chunk_to_parent, config_data, compressed_chunks)

    compressed_chunks maps each TimescaleDB compressed chunk to {column: original type} for its
    compressed columns; its other columns (segmentby) hold plain values. A compressed chunk whose
    layout could not be read from the DDL maps to an empty dict.
    """
    chunk_to_parent: Dict[str, str] = {}
    config_data: Dict[str, Tuple[List[str], List[Dict[str, Any]]]] = {}
    compressed_chunks: Dict[str, Dict[str, Optional[str]]] = {}

    # DDL column types per (schema, table), and internal tables inheriting another internal table
    table_columns: Dict[Tuple[str, str], Dict[str, str]] = {}
    internal_parent: Dict[str, str] = {}
    # From _timescaledb_catalog.hypertable: id -> (schema, table), compressed hypertable id -> owner id
    hypertables: Dict[str, Tuple[str, str]] = {}
    compressed_owner: Dict[str, str] = {}

    current_chunk: Optional[str] = None
    ddl_table: Optional[Tuple[str, str]] = None
    in_catalog_hypertables = False
    catalog_cols: List[str] = []
    in_copy = False
    copy_table: Optional[str] = None
    copy_cols: List[str] = []
    copy_rows: List[Dict[str, Any]] = []

    with _open_dump_file(backup_path) as f:
        for line in f:
            line_str = line

            if in_catalog_hypertables:
                stripped = line_str.rstrip("\r\n")
                if stripped == r"\.":
                    in_catalog_hypertables = False
                else:
                    ht = dict(zip(catalog_cols, stripped.split("\t")))
                    ht_id = ht.get("id")
                    if ht_id:
                        hypertables[ht_id] = (ht.get("schema_name", ""), ht.get("table_name", ""))
                        compressed_id = ht.get("compressed_hypertable_id")
                        if compressed_id and compressed_id != r"\N":
                            compressed_owner[compressed_id] = ht_id
                continue

            if not in_copy:
                # Record column types of every CREATE TABLE body (pg_dump closes it with a ")" line)
                if ddl_table is not None:
                    if line_str.startswith(")"):
                        ddl_table = None
                    else:
                        col_m = DDL_COLUMN_RE.match(line_str)
                        if col_m and col_m.group(1).upper() != "CONSTRAINT":
                            table_columns[ddl_table][col_m.group(1).strip('"')] = col_m.group(2).strip()
                table_m = CREATE_TABLE_RE.match(line_str)
                if table_m:
                    ddl_table = (table_m.group(1).strip('"'), table_m.group(2).strip('"'))
                    table_columns[ddl_table] = {}

                # Detect CREATE TABLE _timescaledb_internal.<chunk>
                chunk_m = CREATE_TABLE_INTERNAL_RE.match(line_str)
                if chunk_m:
                    current_chunk = chunk_m.group(1).strip('"')

                if current_chunk:
                    internal_m = INTERNAL_INHERITS_RE.search(line_str)
                    inherits_m = INHERITS_RE.search(line_str)
                    if internal_m:
                        internal_parent[current_chunk] = internal_m.group(1).strip('"')
                        current_chunk = None
                    elif inherits_m:
                        parent = inherits_m.group(1).strip('"')
                        chunk_to_parent[current_chunk] = parent
                        current_chunk = None
                    elif ";" in line_str:
                        current_chunk = None

                # Detect COPY header
                copy_m = COPY_HEADER_RE.match(line_str)
                if copy_m:
                    schema = copy_m.group(1).strip('"')
                    raw_table = copy_m.group(2).strip('"')
                    cols = [c.strip().strip('"') for c in copy_m.group(3).split(",") if c.strip()]

                    if schema == "_timescaledb_catalog" and raw_table == "hypertable":
                        in_catalog_hypertables = True
                        catalog_cols = cols
                        continue

                    if schema == "_timescaledb_internal":
                        is_compressed, owner = _classify_internal_table(raw_table, hypertables, compressed_owner)
                        is_compressed = is_compressed or "_ts_meta_count" in cols
                        # Compression bookkeeping columns never exist on the user-facing hypertable
                        data_cols = [c for c in cols if not c.startswith("_ts_meta")]
                        parent = chunk_to_parent.get(raw_table)
                        if owner is not None:
                            # The catalog is authoritative; chunks of internal hypertables (continuous
                            # aggregate materializations) are not user data and stay unmapped.
                            parent = owner[1] if owner[0] == "public" else None
                        elif not parent and (is_compressed or raw_table not in internal_parent):
                            # Without a catalog, a chunk inheriting an internal table is a
                            # materialization chunk unless it is compressed; guess the rest by columns.
                            if (
                                ("operational_state" in data_cols and "start_time" in data_cols)
                                or ("detailed_state" in data_cols and "endpoint_id" in data_cols)
                                or "event_timestamp" in data_cols
                            ):
                                parent = "endpoint_events"
                            elif (
                                "sampled_at" in data_cols
                                and "sent" in data_cols
                                and "received" in data_cols
                            ):
                                parent = "endpoint_probe_samples"
                            elif "in_errors" in data_cols or "in_discards" in data_cols:
                                # Before the flow interface test: the SNMP table has the same
                                # columns plus these (migration 0027).
                                parent = "snmp_interface_minute_rollups"
                            elif (
                                "interface_idx" in data_cols
                                or ("in_bytes" in data_cols and "out_bytes" in data_cols)
                                or "input_snmp" in data_cols
                                or "output_snmp" in data_cols
                            ):
                                parent = "flow_interface_minute_rollups"
                            elif (
                                ("src_ip" in data_cols and "dst_ip" in data_cols)
                                or ("bytes" in data_cols and "packets" in data_cols)
                                or ("byte_count" in data_cols and "flow_count" in data_cols)
                            ):
                                parent = "flow_minute_rollups"
                        if parent:
                            chunk_to_parent[raw_table] = parent
                        else:
                            chunk_to_parent.pop(raw_table, None)
                        if parent and is_compressed:
                            ddl = table_columns.get((schema, raw_table)) or {}
                            if not ddl and raw_table in internal_parent:
                                ddl = table_columns.get((schema, internal_parent[raw_table])) or {}
                            source_types = table_columns.get(("public", parent), {})
                            compressed_chunks[raw_table] = {
                                c: source_types.get(c) for c in data_cols if ddl.get(c) == COMPRESSED_DATA_TYPE
                            }
                        effective_table = parent
                    elif schema == "public":
                        if raw_table == "system_settings":
                            effective_table = "app_settings"
                        elif raw_table == "alert_logs":
                            effective_table = "alert_delivery_logs"
                        else:
                            effective_table = raw_table
                    else:
                        effective_table = None

                    if effective_table and effective_table not in HYPERTABLE_NAMES and effective_table != "alembic_version":
                        in_copy = True
                        copy_table = effective_table
                        copy_cols = cols
                        copy_rows = []
                    else:
                        in_copy = False
                        copy_table = None
            else:
                # Inside config COPY block
                stripped = line_str.rstrip("\r\n")
                if stripped == r"\.":
                    if copy_table and copy_cols:
                        if copy_table in config_data:
                            # Append rows to existing table buffer
                            existing_cols, existing_rows = config_data[copy_table]
                            existing_rows.extend(copy_rows)
                        else:
                            config_data[copy_table] = (copy_cols, copy_rows)
                    in_copy = False
                    copy_table = None
                    copy_cols = []
                    copy_rows = []
                else:
                    parts = stripped.split("\t")
                    if len(parts) == len(copy_cols):
                        row = {col: _unescape_pg_copy_field(p) for col, p in zip(copy_cols, parts)}
                        copy_rows.append(row)

    return chunk_to_parent, config_data, compressed_chunks


DEFAULT_RESET_REPORT = "/opt/ephemres/legacy_password_resets.txt"


def default_reset_report_path() -> str:
    return os.environ.get("EPHEMRES_RESET_REPORT", DEFAULT_RESET_REPORT)


def write_password_reset_report(report_path: str, resets: List[Tuple[str, str]]) -> str:
    """Writes `username<TAB>temporary_password` lines to a root-only (0600) file and returns its path.

    If report_path cannot be written, falls back to a new 0600 file in the system temp directory
    rather than losing the credentials or printing them to logs.
    """
    lines = "".join(f"{username}\t{temp_password}\n" for username, temp_password in resets)
    try:
        dir_path = os.path.dirname(report_path)
        if dir_path:
            os.makedirs(dir_path, exist_ok=True)
        fd = os.open(report_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    except OSError as exc:
        import tempfile

        fd, report_path = tempfile.mkstemp(prefix="ephemres_password_resets_", suffix=".txt")
        logger.warning("Could not write password reset report (%s); using %s instead.", exc, report_path)
    try:
        os.chmod(report_path, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(lines)
    except Exception:
        try:
            os.close(fd)
        except OSError:
            pass
        raise
    return report_path


async def reconcile_and_restore_database(
    conn: Any,
    backup_path: Path | str,
    admin_password: Optional[str] = None,
    old_secret_key: Optional[str] = None,
    skip_telemetry: bool = False,
    dry_run: bool = False,
    reset_report_path: Optional[str] = None,
    allow_incomplete: bool = False,
) -> Dict[str, Any]:
    """Core execution engine for cross-version database restoration.

    admin_password: when given, always becomes the `admin` password (must change at first login).
    When omitted, a backed-up $scrypt$ admin hash is kept as-is, and a legacy admin hash is
    replaced by a random temporary password recorded in the password reset report.
    allow_incomplete: restore what a dump without pg_dump's completion trailer still holds,
    instead of refusing it before anything is written.
    """
    logger.info("Starting Ephemres database restoration from %s...", backup_path)
    if not backup_dump_is_complete(backup_path):
        if not allow_incomplete:
            raise IncompleteBackupError(
                f"{backup_path} ends without pg_dump's completion trailer: the dump was cut short and "
                "its later tables (users, endpoints, settings) are missing. Nothing was restored. "
                "Use another backup, or pass --allow-incomplete to restore what it holds."
            )
        logger.warning("Backup is incomplete (no pg_dump completion trailer); restoring what it holds.")
    target_schema = await get_target_table_columns(conn)

    chunk_to_parent, config_data, compressed_chunks = scan_backup_metadata_and_configs(backup_path)
    logger.info(
        "Backup parsed: %d internal chunks mapped (%d compressed), %d config tables extracted.",
        len(chunk_to_parent),
        len(compressed_chunks),
        len(config_data),
    )

    summary: Dict[str, Any] = {
        "dry_run": dry_run,
        "tables_restored": [],
        "user_count": 0,
        "endpoint_count": 0,
        "telemetry_rows_restored": 0,
        "legacy_hashes_upgraded": 0,
        "channels_re_encrypted": 0,
        "channels_disabled": 0,
        "temporary_password_users": 0,
        "password_reset_report": None,
        "admin_password_applied": False,
        "admin_temporary_password": False,
        "compressed_rows_skipped": 0,
        "aggregates_refreshed": [],
    }

    if dry_run:
        logger.info("[DRY RUN] Simulating restoration without committing database changes.")
        for t in CONFIG_TABLE_ORDER:
            if t == "user_sessions":
                continue
            if t in config_data:
                cols, rows = config_data[t]
                target_cols = target_schema.get(t, {})
                usable = [c for c in cols if c in target_cols]
                logger.info("[DRY RUN] Table '%s': %d dump rows, %d/%d usable columns.", t, len(rows), len(usable), len(target_cols))
                summary["tables_restored"].append(t)
                if t == "users":
                    summary["user_count"] = len(rows)
                elif t == "endpoints":
                    summary["endpoint_count"] = len(rows)
        return summary

    # Ensure TimescaleDB decompression limit is relaxed before inserting into hypertables
    try:
        await _execute_sql(conn, "SET timescaledb.max_tuples_decompressed_per_dml_transaction = 0;")
    except Exception:
        pass

    role_id_map: Dict[str, str] = {}
    user_id_map: Dict[str, str] = {}
    valid_endpoint_ids: Set[str] = set()
    valid_channel_ids: Set[str] = set()

    # Query pre-existing endpoints and alert_channels in target database
    existing_eps = await _fetch_all(conn, "SELECT id FROM endpoints;")
    valid_endpoint_ids.update(str(r["id"]) for r in existing_eps)
    try:
        existing_chs = await _fetch_all(conn, "SELECT id FROM alert_channels;")
        valid_channel_ids.update(str(r["id"]) for r in existing_chs)
    except Exception:
        pass

    # 1. Restore roles
    if "roles" in config_data and "roles" in target_schema:
        cols, rows = config_data["roles"]
        target_cols = target_schema["roles"]
        usable = [c for c in cols if c in target_cols]

        existing_roles = await _fetch_all(conn, "SELECT id, role_name FROM roles;")
        target_role_map = {str(r["role_name"]).upper(): str(r["id"]) for r in existing_roles}

        for row in rows:
            r_name = str(row.get("role_name", "")).upper()
            dump_id = str(row.get("id"))
            if r_name in target_role_map:
                role_id_map[dump_id] = target_role_map[r_name]
            else:
                # Insert custom role
                role_id_map[dump_id] = dump_id
                col_names = ", ".join(f'"{c}"' for c in usable)
                placeholders = ", ".join(f"${i+1}" for i in range(len(usable)))
                vals = [_prepare_column_val(row.get(c), target_cols.get(c, "varchar")) for c in usable]
                sql = f'INSERT INTO "roles" ({col_names}) VALUES ({placeholders}) ON CONFLICT ("id") DO NOTHING;'
                await _execute_sql(conn, sql, *vals)
        summary["tables_restored"].append("roles")

    # 2. Restore users
    if "users" in config_data and "users" in target_schema:
        cols, rows = config_data["users"]
        target_cols = target_schema["users"]
        usable = [c for c in cols if c in target_cols]

        existing_users = await _fetch_all(conn, "SELECT id, username FROM users;")
        target_user_map = {str(r["username"]): str(r["id"]) for r in existing_users}
        temporary_passwords: List[Tuple[str, str]] = []

        # A backup from before v3.3.6 has no per-account session columns. Left out, every
        # restored account would get the column default (30 minutes), which cuts a viewer's
        # previous 2 hours to 30; fill in each role's default and the configured session limit
        # instead. Only for new rows' sake: an account that already exists on this server
        # keeps its own values, because these columns are not in the dump's update set then.
        fill_session_idle = "session_idle_minutes" not in cols and "session_idle_minutes" in target_cols
        fill_max_sessions = "max_sessions" not in cols and "max_sessions" in target_cols
        role_names_by_id: Dict[str, str] = {}
        if fill_session_idle:
            for r in await _fetch_all(conn, "SELECT id, role_name FROM roles;"):
                role_names_by_id[str(r["id"])] = str(r["role_name"]).upper()
            usable.append("session_idle_minutes")
        if fill_max_sessions:
            usable.append("max_sessions")
        from app.services import session_policy

        for row in rows:
            uname = str(row.get("username", ""))
            dump_id = str(row.get("id"))
            pwd = str(row.get("password_hash") or "")

            if uname in target_user_map:
                user_id_map[dump_id] = target_user_map[uname]
            else:
                user_id_map[dump_id] = dump_id

            # Remap role_id
            if row.get("role_id") and str(row["role_id"]) in role_id_map:
                row["role_id"] = role_id_map[str(row["role_id"])]

            if fill_session_idle:
                role_name = role_names_by_id.get(str(row.get("role_id") or ""), "VIEWER")
                row["session_idle_minutes"] = str(session_policy.default_idle_minutes(role_name))
            if fill_max_sessions:
                row["max_sessions"] = str(session_policy.default_max_sessions())

            if not pwd.startswith("$scrypt$"):
                summary["legacy_hashes_upgraded"] += 1

            if uname == "admin" and admin_password:
                # Operator-supplied admin password always wins, whatever hash the backup holds.
                row["password_hash"] = hash_password(admin_password)
                row["must_change_password"] = True
                summary["admin_password_applied"] = True
                logger.info("[restore] Set admin password to the supplied value with must_change_password=True.")
            elif not pwd.startswith("$scrypt$"):
                # Legacy ($argon2id$ etc.) hashes cannot be verified: issue a recorded temporary password.
                rand_pass = secrets.token_urlsafe(24)
                row["password_hash"] = hash_password(rand_pass)
                row["must_change_password"] = True
                temporary_passwords.append((uname, rand_pass))
                if uname == "admin":
                    summary["admin_temporary_password"] = True

            col_names = ", ".join(f'"{c}"' for c in usable)
            placeholders = ", ".join(f"${i+1}" for i in range(len(usable)))
            vals = [_prepare_column_val(row.get(c), target_cols.get(c, "varchar")) for c in usable]

            filled = {"session_idle_minutes"} if fill_session_idle else set()
            if fill_max_sessions:
                filled.add("max_sessions")
            update_cols = [
                c for c in usable if c not in ("id", "username", "created_at", "updated_at") and c not in filled
            ]
            set_parts = [f'"{c}" = EXCLUDED."{c}"' for c in update_cols]
            if "updated_at" in target_cols:
                set_parts.append('"updated_at" = NOW()')
            if set_parts:
                set_clause = ", ".join(set_parts)
                sql = f'INSERT INTO "users" ({col_names}) VALUES ({placeholders}) ON CONFLICT ("username") DO UPDATE SET {set_clause};'
            else:
                sql = f'INSERT INTO "users" ({col_names}) VALUES ({placeholders}) ON CONFLICT ("username") DO NOTHING;'
            await _execute_sql(conn, sql, *vals)

        summary["user_count"] = len(rows)
        summary["tables_restored"].append("users")

        if admin_password and not summary["admin_password_applied"]:
            # Backup had no admin row: apply the supplied password to the target's existing admin.
            status = await _execute_sql(
                conn,
                'UPDATE "users" SET "password_hash" = $1, "must_change_password" = TRUE WHERE "username" = \'admin\';',
                hash_password(admin_password),
            )
            if _status_rowcount(status) == 0:
                logger.warning("[restore] --admin-password not applied: no 'admin' user in the backup or the target database.")
            else:
                summary["admin_password_applied"] = True

        if temporary_passwords:
            summary["temporary_password_users"] = len(temporary_passwords)
            summary["password_reset_report"] = write_password_reset_report(
                reset_report_path or default_reset_report_path(), temporary_passwords
            )

    # 3. Restore app_settings / system_settings
    settings_table = "app_settings" if "app_settings" in target_schema else "system_settings"
    if ("app_settings" in config_data or "system_settings" in config_data) and settings_table in target_schema:
        source_key = "app_settings" if "app_settings" in config_data else "system_settings"
        cols, rows = config_data[source_key]
        target_cols = target_schema[settings_table]

        if "setting_key" in target_cols and "setting_key" in cols:
            usable = [c for c in cols if c in target_cols]
            col_names = ", ".join(f'"{c}"' for c in usable)
            placeholders = ", ".join(f"${i+1}" for i in range(len(usable)))
            for row in rows:
                vals = [_prepare_column_val(row.get(c), target_cols.get(c, "varchar")) for c in usable]
                sql = f'INSERT INTO "{settings_table}" ({col_names}) VALUES ({placeholders}) ON CONFLICT ("setting_key") DO UPDATE SET setting_value = EXCLUDED.setting_value, updated_at = NOW();'
                await _execute_sql(conn, sql, *vals)
        summary["tables_restored"].append(settings_table)

    # 4. Restore endpoint_groups
    if "endpoint_groups" in config_data and "endpoint_groups" in target_schema:
        cols, rows = config_data["endpoint_groups"]
        target_cols = target_schema["endpoint_groups"]
        usable = [c for c in cols if c in target_cols]
        col_names = ", ".join(f'"{c}"' for c in usable)
        placeholders = ", ".join(f"${i+1}" for i in range(len(usable)))
        for row in rows:
            vals = [_prepare_column_val(row.get(c), target_cols.get(c, "varchar")) for c in usable]
            sql = f'INSERT INTO "endpoint_groups" ({col_names}) VALUES ({placeholders}) ON CONFLICT ("id") DO NOTHING;'
            await _execute_sql(conn, sql, *vals)
        summary["tables_restored"].append("endpoint_groups")

    # 4b. Restore SNMP credential sets (migration 0026). Their secrets are encrypted with the
    # backup server's key like alert channels', so they are re-encrypted the same way; a set
    # whose secrets cannot be read is still restored (its endpoints keep pointing at it) but
    # with empty secrets, so it fails visibly in the SNMP status until an admin re-enters them.
    valid_snmp_credential_ids: Set[str] = set()
    if "snmp_credentials" in config_data and "snmp_credentials" in target_schema:
        cols, rows = config_data["snmp_credentials"]
        target_cols = target_schema["snmp_credentials"]
        usable = [c for c in cols if c in target_cols]
        col_names = ", ".join(f'"{c}"' for c in usable)
        placeholders = ", ".join(f"${i+1}" for i in range(len(usable)))
        update_cols = [c for c in usable if c not in ("id", "created_at")]
        set_clause = ", ".join(f'"{c}" = EXCLUDED."{c}"' for c in update_cols)
        for row in rows:
            row = dict(row)
            raw = str(row.get("secrets") or "")
            new_secrets, is_valid = re_encrypt_alert_channel_config(raw, old_secret_key)
            if not is_valid:
                new_secrets = ""
                summary["snmp_credentials_cleared"] = summary.get("snmp_credentials_cleared", 0) + 1
                logger.warning("[restore] SNMP credential set '%s': secrets could not be decrypted; re-enter them in Settings.", row.get("name"))
            elif new_secrets != raw:
                summary["channels_re_encrypted"] += 1
            row["secrets"] = new_secrets
            vals = [_prepare_column_val(row.get(c), target_cols.get(c, "varchar")) for c in usable]
            # Names are unique: a set with the same name but another id (made on the target
            # before the restore) is replaced by the backup's, which its endpoints point at.
            await _execute_sql(conn, 'DELETE FROM "snmp_credentials" WHERE "name" = $1 AND "id" <> $2;',
                               _prepare_column_val(row.get("name"), "varchar"), _prepare_column_val(row.get("id"), "uuid"))
            sql = (f'INSERT INTO "snmp_credentials" ({col_names}) VALUES ({placeholders}) ON CONFLICT ("id") DO UPDATE SET {set_clause};'
                   if set_clause else
                   f'INSERT INTO "snmp_credentials" ({col_names}) VALUES ({placeholders}) ON CONFLICT ("id") DO NOTHING;')
            await _execute_sql(conn, sql, *vals)
            valid_snmp_credential_ids.add(str(row.get("id")))
        summary["tables_restored"].append("snmp_credentials")

    # 5. Restore endpoints (Two-pass for self-referential manual_parent_id FK safety)
    if "endpoints" in config_data and "endpoints" in target_schema:
        cols, rows = config_data["endpoints"]
        target_cols = target_schema["endpoints"]
        usable = [c for c in cols if c in target_cols]
        col_names = ", ".join(f'"{c}"' for c in usable)
        placeholders = ", ".join(f"${i+1}" for i in range(len(usable)))

        update_cols = [c for c in usable if c not in ("id", "created_at")]
        set_clause = ", ".join(f'"{c}" = EXCLUDED."{c}"' for c in update_cols)

        deferred_parents: List[Tuple[Any, Any]] = []

        for row in rows:
            ep_id = str(row.get("id"))
            valid_endpoint_ids.add(ep_id)

            if row.get("created_by") and str(row["created_by"]) in user_id_map:
                row["created_by"] = user_id_map[str(row["created_by"])]

            if "device_role" in usable:
                row["device_role"] = _normalize_device_role(row.get("device_role"))

            if "snmp_credential_id" in usable and row.get("snmp_credential_id") \
                    and str(row["snmp_credential_id"]) not in valid_snmp_credential_ids:
                row = dict(row)
                row["snmp_credential_id"] = None

            parent_id = row.get("manual_parent_id")
            if "manual_parent_id" in usable and parent_id and str(parent_id) not in valid_endpoint_ids:
                # Defer setting manual_parent_id until all endpoints exist
                deferred_parents.append((ep_id, str(parent_id)))
                row = dict(row)
                row["manual_parent_id"] = None

            vals = [_prepare_column_val(row.get(c), target_cols.get(c, "varchar")) for c in usable]
            if set_clause:
                sql = f'INSERT INTO "endpoints" ({col_names}) VALUES ({placeholders}) ON CONFLICT ("id") DO UPDATE SET {set_clause};'
            else:
                sql = f'INSERT INTO "endpoints" ({col_names}) VALUES ({placeholders}) ON CONFLICT ("id") DO NOTHING;'
            await _execute_sql(conn, sql, *vals)

        # Second pass: link deferred manual_parent_id references if parent exists
        for ep_id_str, parent_id_str in deferred_parents:
            if parent_id_str in valid_endpoint_ids:
                await _execute_sql(
                    conn,
                    'UPDATE "endpoints" SET "manual_parent_id" = $1 WHERE "id" = $2;',
                    _prepare_column_val(parent_id_str, "uuid"),
                    _prepare_column_val(ep_id_str, "uuid"),
                )

        summary["endpoint_count"] = len(rows)
        summary["tables_restored"].append("endpoints")

    # 6. Restore alert_channels
    if "alert_channels" in config_data and "alert_channels" in target_schema:
        cols, rows = config_data["alert_channels"]
        target_cols = target_schema["alert_channels"]
        usable = [c for c in cols if c in target_cols]
        col_names = ", ".join(f'"{c}"' for c in usable)
        placeholders = ", ".join(f"${i+1}" for i in range(len(usable)))

        update_cols = [c for c in usable if c not in ("id", "created_at")]
        set_clause = ", ".join(f'"{c}" = EXCLUDED."{c}"' for c in update_cols)

        for row in rows:
            ch_id = str(row.get("id"))
            valid_channel_ids.add(ch_id)

            raw_cfg = str(row.get("config") or "")
            new_cfg, is_valid = re_encrypt_alert_channel_config(raw_cfg, old_secret_key)
            row["config"] = new_cfg
            if not is_valid:
                row["is_enabled"] = False
                summary["channels_disabled"] += 1
                logger.warning("[restore] Alert channel '%s' secret could not be decrypted. Disabled channel for operator safety.", row.get("name"))
            else:
                if new_cfg != raw_cfg:
                    summary["channels_re_encrypted"] += 1

            vals = [_prepare_column_val(row.get(c), target_cols.get(c, "varchar")) for c in usable]
            if set_clause:
                sql = f'INSERT INTO "alert_channels" ({col_names}) VALUES ({placeholders}) ON CONFLICT ("id") DO UPDATE SET {set_clause};'
            else:
                sql = f'INSERT INTO "alert_channels" ({col_names}) VALUES ({placeholders}) ON CONFLICT ("id") DO NOTHING;'
            await _execute_sql(conn, sql, *vals)
        summary["tables_restored"].append("alert_channels")

    # 7. Restore remaining non-hypertable config tables (skipping ephemeral user_sessions)
    _transient_cols = {
        "endpoint_baseline_routes": {"pending_hops", "pending_at", "recent_changes", "flapping_since", "last_logged_at"},
    }
    for t in ["alert_rules", "alert_delivery_logs", "audit_logs", "endpoint_baseline_routes", "endpoint_diagnostic_traces", "endpoint_rca_incidents", "flow_path_observations", "flow_route_changes", "endpoint_route_changes"]:
        if t in config_data and t in target_schema:
            cols, rows = config_data[t]
            target_cols = target_schema[t]
            skip_cols = _transient_cols.get(t, set())
            usable = [c for c in cols if c in target_cols and c not in skip_cols]
            if not usable:
                continue
            col_names = ", ".join(f'"{c}"' for c in usable)
            placeholders = ", ".join(f"${i+1}" for i in range(len(usable)))
            sql = f'INSERT INTO "{t}" ({col_names}) VALUES ({placeholders}) ON CONFLICT DO NOTHING;'

            batch: List[List[Any]] = []
            for row in rows:
                if "endpoint_id" in row and row["endpoint_id"] and str(row["endpoint_id"]) not in valid_endpoint_ids:
                    continue
                if "exporter_id" in row and row["exporter_id"] and str(row["exporter_id"]) not in valid_endpoint_ids:
                    continue
                if "channel_id" in row and row["channel_id"] and valid_channel_ids and str(row["channel_id"]) not in valid_channel_ids:
                    continue
                if "user_id" in row and row["user_id"]:
                    if str(row["user_id"]) in user_id_map:
                        row["user_id"] = user_id_map[str(row["user_id"])]

                vals = [_prepare_column_val(row.get(c), target_cols.get(c, "varchar")) for c in usable]
                batch.append(vals)
                if len(batch) >= 1000:
                    await _execute_batch(conn, sql, batch)
                    batch.clear()
            if batch:
                await _execute_batch(conn, sql, batch)
                batch.clear()
            summary["tables_restored"].append(t)

    # A backup from before v3.3.6 has no normal path: every restored path starts as both
    # current and normal (as migration 0024 did for the live data).
    if "endpoint_baseline_routes" in target_schema and "normal_hops" in target_schema["endpoint_baseline_routes"]:
        await _execute_sql(
            conn,
            "UPDATE endpoint_baseline_routes SET normal_hops = hops, normal_since = COALESCE(normal_since, updated_at) "
            "WHERE normal_hops IS NULL;",
        )

    # 8. Stream Hypertables in Batches of 1,000 (Pass 2)
    if not skip_telemetry:
        logger.info("Streaming hypertable time-series blocks into PostgreSQL...")
        in_hyper = False
        current_target_table: Optional[str] = None
        current_cols: List[str] = []
        usable_cols: List[str] = []
        insert_sql: str = ""
        batch_rows: List[List[Any]] = []
        restored_hyper_tables: Set[str] = set()
        # Compressed chunk layout of the block being streamed (None for plain row blocks)
        current_compressed: Optional[Dict[str, Optional[str]]] = None
        can_decompress = bool(compressed_chunks) and await _compressed_decoding_available(conn)
        if compressed_chunks and not can_decompress:
            logger.warning(
                "Backup holds %d compressed TimescaleDB chunks, but the target's TimescaleDB cannot decode "
                "them (needs 2.25+: ALTER EXTENSION timescaledb UPDATE). Their rows will be skipped.",
                len(compressed_chunks),
            )

        with _open_dump_file(backup_path) as f:
            for line in f:
                if not in_hyper:
                    copy_m = COPY_HEADER_RE.match(line)
                    if copy_m:
                        schema = copy_m.group(1).strip('"')
                        tbl = copy_m.group(2).strip('"')
                        raw_cols = [c.strip().strip('"') for c in copy_m.group(3).split(",") if c.strip()]

                        if schema == "_timescaledb_internal":
                            mapped = chunk_to_parent.get(tbl)
                        elif schema == "public" and tbl in HYPERTABLE_NAMES:
                            mapped = tbl
                        else:
                            mapped = None

                        if mapped and mapped in target_schema:
                            target_cols = target_schema[mapped]
                            usable_cols = [c for c in raw_cols if c in target_cols]
                            if usable_cols:
                                in_hyper = True
                                current_target_table = mapped
                                current_cols = raw_cols
                                current_compressed = compressed_chunks.get(tbl) if schema == "_timescaledb_internal" else None
                                col_names = ", ".join(f'"{c}"' for c in usable_cols)
                                placeholders = ", ".join(f"${i+1}" for i in range(len(usable_cols)))
                                insert_sql = f'INSERT INTO "{mapped}" ({col_names}) VALUES ({placeholders}) ON CONFLICT DO NOTHING;'
                                batch_rows.clear()
                else:
                    stripped = line.rstrip("\r\n")
                    if stripped == r"\.":
                        if batch_rows and current_target_table:
                            await _execute_batch(conn, insert_sql, batch_rows)
                            summary["telemetry_rows_restored"] += len(batch_rows)
                            restored_hyper_tables.add(current_target_table)
                            batch_rows.clear()
                        in_hyper = False
                        current_target_table = None
                    else:
                        parts = stripped.split("\t")
                        if len(parts) == len(current_cols) and current_target_table:
                            row_dict = {c: _unescape_pg_copy_field(p) for c, p in zip(current_cols, parts)}
                            if current_compressed is None:
                                tuples = [row_dict]
                            elif can_decompress and current_compressed:
                                tuples = await _decompress_chunk_row(
                                    conn, row_dict, current_compressed, usable_cols, target_schema[current_target_table]
                                )
                            else:
                                count = row_dict.get("_ts_meta_count") or ""
                                summary["compressed_rows_skipped"] += int(count) if count.isdigit() else 0
                                continue

                            t_cols = target_schema[current_target_table]
                            for row_dict in tuples:
                                # Filter FK-constrained endpoint_events and endpoint_probe_samples by valid_endpoint_ids
                                if current_target_table in ("endpoint_events", "endpoint_probe_samples"):
                                    ep_id = row_dict.get("endpoint_id")
                                    if ep_id and str(ep_id) not in valid_endpoint_ids:
                                        continue
                                elif current_target_table == "flow_minute_rollups":
                                    for fk_col in ("src_endpoint_id", "dst_endpoint_id"):
                                        if row_dict.get(fk_col) and str(row_dict[fk_col]) not in valid_endpoint_ids:
                                            row_dict[fk_col] = None

                                vals = [_prepare_column_val(row_dict.get(c), t_cols.get(c, "varchar")) for c in usable_cols]
                                batch_rows.append(vals)

                                if len(batch_rows) >= 1000:
                                    await _execute_batch(conn, insert_sql, batch_rows)
                                    summary["telemetry_rows_restored"] += len(batch_rows)
                                    restored_hyper_tables.add(current_target_table)
                                    batch_rows.clear()

        for ht in sorted(restored_hyper_tables):
            if ht not in summary["tables_restored"]:
                summary["tables_restored"].append(ht)

        if restored_hyper_tables:
            summary["aggregates_refreshed"] = await _refresh_continuous_aggregates(conn, restored_hyper_tables)

    logger.info("Restoration finished successfully: %s", summary)
    return summary


def main() -> None:
    """CLI Entrypoint for python3 -m app.core.restore."""
    parser = argparse.ArgumentParser(
        description="Ephemres Cross-Version Database Backup Restore Engine",
    )
    parser.add_argument(
        "--backup-file",
        required=True,
        help="Path to .sql or .sql.gz backup dump file",
    )
    parser.add_argument(
        "--admin-password",
        default=None,
        help="New password for the admin account (must be changed at first login). "
        "Prefer the EPHEMRES_RESTORE_ADMIN_PASSWORD environment variable, which other users "
        "cannot read from the process list. If neither is set, a backed-up $scrypt$ admin "
        "password is kept and a legacy admin hash gets a random temporary password in the reset report.",
    )
    parser.add_argument(
        "--old-secret-key",
        default=None,
        help="Previous SECRET_KEY for re-encrypting alert channel configurations",
    )
    parser.add_argument(
        "--skip-telemetry",
        action="store_true",
        help="Skip restoring hypertable time-series chunks for fast config-only restore",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Validate backup and target schema compatibility without committing",
    )
    parser.add_argument(
        "--allow-incomplete",
        action="store_true",
        help="Restore a dump that lacks pg_dump's completion trailer (it was cut short)",
    )

    args = parser.parse_args()
    backup_path = Path(args.backup_file).resolve()
    if not backup_path.is_file():
        logger.error("Backup file not found: %s", backup_path)
        sys.exit(1)

    old_secret = args.old_secret_key or os.environ.get("OLD_SECRET_KEY")
    if old_secret:
        logger.info("Using the previous SECRET_KEY supplied for this restore.")
    else:
        old_secret, key_source = discover_old_secret_key(backup_path)
        if old_secret:
            logger.info("Using the previous SECRET_KEY from %s.", key_source)
        else:
            logger.warning(
                "No previous SECRET_KEY found (no %s.key next to the backup). Alert channels whose "
                "secrets were encrypted with another key will be restored disabled.",
                backup_path,
            )

    async def _run() -> None:
        from app.core.migrator import get_db_connection
        conn = await get_db_connection()
        try:
            summary = await reconcile_and_restore_database(
                conn=conn,
                backup_path=backup_path,
                admin_password=args.admin_password or os.environ.get("EPHEMRES_RESTORE_ADMIN_PASSWORD") or None,
                old_secret_key=old_secret,
                skip_telemetry=args.skip_telemetry,
                dry_run=args.dry_run,
                allow_incomplete=args.allow_incomplete,
            )
            print("\n" + "=" * 60)
            print(" Ephemres Database Restoration Summary Report")
            print("=" * 60)
            print(f" Mode:               {'DRY RUN (no changes committed)' if summary['dry_run'] else 'LIVE EXECUTION'}")
            print(f" Tables Restored:    {len(summary['tables_restored'])} tables")
            print(f" Users Restored:     {summary['user_count']}")
            print(f" Endpoints Restored: {summary['endpoint_count']}")
            print(f" Telemetry Rows:     {summary['telemetry_rows_restored']}")
            if summary["aggregates_refreshed"]:
                print(f" Aggregates Rebuilt: {', '.join(summary['aggregates_refreshed'])}")
            if summary["compressed_rows_skipped"] > 0:
                print(f" Rows Skipped:       {summary['compressed_rows_skipped']} in compressed chunks (TimescaleDB 2.25+ needed)")
            print(f" Hashes Upgraded:    {summary['legacy_hashes_upgraded']} legacy hashes -> $scrypt$")
            print(f" Secrets Re-enc:     {summary['channels_re_encrypted']} channel secrets")
            if summary['channels_disabled'] > 0:
                print(f" Channels Disabled:  {summary['channels_disabled']} (undecryptable secrets)")
            if summary.get('snmp_credentials_cleared', 0) > 0:
                print(f" SNMP Creds Cleared: {summary['snmp_credentials_cleared']} (undecryptable secrets)")
            if summary['password_reset_report']:
                print(f" Temp Passwords:     {summary['temporary_password_users']} non-admin users -> {summary['password_reset_report']}")
                print("                     Distribute these securely, then delete the file.")
            print("=" * 60)
            if not summary["dry_run"]:
                print(" [SUCCESS] Database restored.")
                if summary["admin_password_applied"]:
                    print("           Admin password set to the value passed with --admin-password;")
                    print("           first login requires a forced password change.")
                elif summary["admin_temporary_password"]:
                    print(f"           Admin received a temporary password: see {summary['password_reset_report']}")
                else:
                    print("           Admin password unchanged (kept from the backup).")
            print("=" * 60 + "\n")
        finally:
            await conn.close()

    try:
        asyncio.run(_run())
    except Exception as exc:
        logger.error("Restore failed: %s", exc, exc_info=exc)
        sys.exit(1)


if __name__ == "__main__":
    main()
