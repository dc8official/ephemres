# Ephemres Developer & Contributor Guide — Version 3.3.6

This guide details how to set up a local development environment for the Ephemres Network Monitoring Platform v3.3.6 and outlines coding standards for the **Vertical Integration Architecture**.

---

## 1. Architectural Philosophy

Ephemres v3.3.6 operates on a strict **zero-dependency runtime foundation**. Aside from the ASGI server (`uvicorn`) and asynchronous PostgreSQL driver (`asyncpg`), all backend infrastructure is implemented using the Python Standard Library and native Linux system primitives located in `backend/app/core/`.

> [!IMPORTANT]
> **No External Runtime Dependencies:** Pull Requests introducing external runtime frameworks, third-party ORMs, or validation libraries will be rejected. All HTTP routing, ORM compilation, schema validation, caching, cryptography, HTTP requests, PDF generation, and templating must leverage the 12 Layer 0 engines in `backend/app/core/`.

---

## 2. Project Structure

```
ephemres/
├── backend/
│   ├── app/
│   │   ├── core/           # Layer 0: 12 Pure-Stdlib Infrastructure Engines
│   │   │   ├── asgi.py         # Native ASGI 3.0 router, dependency injection, SSE
│   │   │   ├── orm.py          # Native Async ORM compiled directly over asyncpg
│   │   │   ├── schema.py       # Pure-stdlib SchemaModel validation & serialization
│   │   │   ├── faststore.py    # In-RAM /run/ephemres (/dev/shm) SQLite WAL cache, pub/sub & streams
│   │   │   ├── migrator.py     # Native async migration engine (0001-0028)
│   │   │   ├── crypto.py       # Scrypt key derivation & AES-256-GCM encryption
│   │   │   │                   # (shared OpenSSL ctypes binding in libcrypto.py)
│   │   │   ├── restore.py      # Cross-version database backup restoration engine
│   │   │   ├── http_client.py  # Asynchronous socket HTTP client with SSRF defense
│   │   │   ├── netlink.py      # Linux kernel RTNETLINK & /proc stat readers
│   │   │   ├── pdf.py          # Direct binary PDF 1.4 vector emitter
│   │   │   ├── template.py     # Jinja2-compatible AST template compiler
│   │   │   └── watchdog.py     # Systemd sd_notify watchdog supervisor
│   │   ├── models/         # Declarative database models (app.core.orm)
│   │   ├── schemas/        # API request & response schemas (app.core.schema)
│   │   ├── repositories/   # Data access repositories
│   │   ├── routers/        # HTTP & SSE endpoints (app.core.asgi)
│   │   ├── services/       # Domain business logic & alert dispatchers
│   │   ├── logging_config.py # Console + rotating file logging (setup_logging)
│   │   └── main.py         # EphemresApp initialization & lifecycle
│   ├── migrations/         # Migration versions (0001-0028)
│   ├── requirements.txt    # Runtime dependencies (uvicorn, httptools, uvloop, asyncpg)
│   └── requirements.lock   # The same, with every package pinned and hashed (servers install this)
├── frontend/               # Vue 3 (Composition API), Vite, PrimeVue Aura, native fetch
├── monitoring/             # Monitoring sweeper, synthetic probes, flow daemon (flow/), SNMP poller (snmp/)
├── deploy/                 # Systemd units, install.sh, upgrade.sh, restore.sh, nginx config
├── devtools/differential/  # Dev-only: the core checked against real Pydantic and SQLAlchemy
└── tests/                  # Pytest unit & integration test suite
```

---

## 3. Local Environment Setup

### Prerequisites
1. **Python 3.11+** (`app.config` uses the stdlib `tomllib` module)
2. **PostgreSQL 14+ with TimescaleDB**
3. **Node.js 18+ and npm**
4. **Linux with `/dev/shm`** (or any POSIX OS; FastStore gracefully falls back to system temporary directories if `/dev/shm` is unavailable)

### 3.1 Database Setup
Connect to your local PostgreSQL instance and initialize the database:
```sql
CREATE DATABASE netmon;
\c netmon
CREATE EXTENSION IF NOT EXISTS timescaledb;
```

### 3.2 Backend Setup
1. **Virtual Environment & Dependencies** (from the repository root):
   ```bash
   python3 -m venv .venv
   source .venv/bin/activate
   pip install --upgrade pip
   pip install --require-hashes -r backend/requirements.lock
   pip install -r backend/requirements-dev.txt
   cd backend
   ```
   `requirements.lock` is what the servers install: the runtime packages (`uvicorn`, `httptools`, `uvloop`, `asyncpg`, and uvicorn's `click` and `h11`) pinned with their hashes. Installing it first means the tests run on the same files; a test fails when an installed version differs from the lock. `requirements-dev.txt` then adds the test tools (`pytest`, `anyio`). Regenerate the lock after changing `requirements.txt` (the command is in that file). Keep the environment limited to these: a stray legacy package (e.g. `fastapi`, `sqlalchemy`) would let an accidental import pass locally and fail in production.

2. **Environment Configuration:**
   Copy `.env.example` to `.env` and configure your credentials:
   ```bash
   cp .env.example .env
   # Ensure EPHEMRES_DB_PASSWORD and database host/port match your PostgreSQL instance
   ```

3. **Run Native Database Migrations:**
   Apply database schema revisions directly using the native async migrator:
   ```bash
   PYTHONPATH=. python3 -m app.core.migrator upgrade head
   ```

4. **Seed Default Admin User:**
   ```bash
   PYTHONPATH=. python3 -m app.seed_admin
   ```

5. **Start Development Server:**
   ```bash
   uvicorn app.main:app --reload --host 127.0.0.1 --port 8000
   ```

### 3.3 In-RAM FastStore Cache
FastStore requires **zero external daemons**. You do not need to install, start, or configure `redis-server`. FastStore automatically creates and manages its in-RAM SQLite WAL database in `/run/ephemres/ephemres_faststore_u<UID>_db0.sqlite3` (falling back to `/dev/shm`) with sub-microsecond access times.

### 3.4 Frontend Setup (Vue 3 / Vite)
1. **Install Dependencies:**
   ```bash
   cd frontend
   npm install
   ```

2. **Start Vite Dev Server:**
   ```bash
   npm run dev
   ```
   The frontend will be available at `http://localhost:5173`. Vite proxies `/api` calls directly to `http://localhost:8000`.

   The proxy passes the page's own `Host` on (`changeOrigin: false` in `frontend/vite.config.js`), as nginx does on a server. Keep it that way: since v3.3.6 the API refuses a `POST`, `PUT`, `PATCH` or `DELETE` whose `Origin` host is not the host the request was sent to (`cross_origin_write` in `app.core.asgi`), and with a rewritten host every change from the dev server, sign-in included, answers `403`. A development checkout reads `deploy/config.template.toml`, whose `allowed_origins` holds only a placeholder, so nothing else lets the dev server through. A front end you serve from some other address needs that address in `[api] allowed_origins`.

---

## 4. Coding Patterns & Core Idioms

### 4.1 Schema Definition (`app.core.schema`)
Use `SchemaModel` instead of Pydantic `BaseModel`:
```python
from app.core.schema import SchemaModel, Field, field_validator, ConfigDict, to_camel

class EndpointCreate(SchemaModel):
    model_config = ConfigDict(alias_generator=to_camel, populate_by_name=True)
    
    hostname: str = Field(..., min_length=1, max_length=255)
    ip_address: str
    device_type: str = Field(default="ENDPOINT")
    device_role: str = Field(default="ACTIVE_HOST")

    @field_validator("hostname")
    def validate_hostname(cls, v: str) -> str:
        return v.strip()
```

### 4.2 Data Models & Queries (`app.core.orm`)
Use `DeclarativeBase` (or `app.database.Base`) and `app.core.orm` query builders:
```python
from app.core.orm import Boolean, DateTime, INET, Integer, Mapped, String, mapped_column, select
from app.database import Base

class Endpoint(Base):
    __tablename__ = "endpoints"

    id: Mapped[int] = mapped_column(Integer, primary_key=True)
    hostname: Mapped[str] = mapped_column(String(255), nullable=False)
    ip_address: Mapped[str] = mapped_column(INET, unique=True, nullable=False)
    device_role: Mapped[str] = mapped_column(String(30), default="ACTIVE_HOST")
    monitoring_enabled: Mapped[bool] = mapped_column(Boolean, default=True)

# Querying via AsyncSession:
stmt = select(Endpoint).where(Endpoint.monitoring_enabled == True).order_by(Endpoint.hostname)
result = await session.execute(stmt)
endpoints = result.scalars().all()
```

### 4.3 HTTP Routes & Dependency Injection (`app.core.asgi`)
Use `APIRouter` and `Depends`:
```python
from app.core.asgi import APIRouter, Depends, HTTPException, status
from app.core.orm import AsyncSession
from app.database import get_db

router = APIRouter(prefix="/endpoints", tags=["endpoints"])

@router.get("/")
async def list_endpoints(db: AsyncSession = Depends(get_db)):
    result = await db.execute(select(Endpoint))
    return result.scalars().all()
```

What the framework checks for every route, so a route does not have to (v3.3.6):
* **NUL characters and wide integers.** A `%00` in the path or query string answers `400` before routing; a NUL in any body string, or an integer outside 64 bits on any field, is a `422`. PostgreSQL holds neither. A route that reads `request.query_params` itself (the shared filter does) is covered by the first rule.
* **Bounds are still yours to declare.** Give every integer parameter that reaches SQL an upper bound (`Query(default=1, ge=1, le=2_000_000_000)`): a value inside 64 bits can still overflow once it is multiplied or bound to an `integer` column.
* **Heavy read routes take a slot.** A route that aggregates a whole window of flow rows declares `dependencies=_HEAVY` (`routers/bandwidth.py`): at most a quarter of the worker's database pool runs such routes at once, and one that waits 20 s answers `503`. Add it to any new route of that weight.
* **Writes come from the server's own page.** See section 3.4. Tests using `TestClient` send no `Origin` and pass; a test of the rule sends one.

### 4.4 In-RAM Caching & Messaging (`app.core.faststore`)
Use `FastStoreClient` (an in-process SQLite store with a Redis-style API; `host`/`port` arguments are accepted for compatibility and ignored, and `db` selects the shared-memory database file):
```python
from app.core.faststore import FastStoreClient

store = FastStoreClient(db=0, decode_responses=True)
await store.set("my_key", "value", ex=300)
val = await store.get("my_key")

# Pub/Sub Messaging
await store.publish("events_channel", json_payload)
```

### 4.5 SSRF-Immune HTTP Client (`app.core.http_client`)
All outbound webhooks and HTTP calls must use the SSRF-safe client from `create_ssrf_safe_client()`. It resolves and validates the destination IP at connection time and refuses redirects:
```python
from app.core.http_client import create_ssrf_safe_client

async with create_ssrf_safe_client(timeout=5.0) as client:
    response = await client.post("https://hooks.example.com/...", json={"status": "alert"})
    status_code = response.status_code
```

---

## 5. Verification & Testing

Always verify that all tests pass before opening a Pull Request:
```bash
# Run the unit & integration test suite from the repository root
.venv/bin/python -m pytest
```
All tests must pass with 0 failures. `pytest.ini` sets `pythonpath = .` and `testpaths = tests`; `tests/backend/test_no_removed_deps.py` fails if any source or test file imports a removed framework.

The installer picks the newest Python it finds (3.14 first), so run the suite on that version as
well as on the one you develop with before a release. Python 3.14 evaluates annotations lazily,
and a difference there once left models without fields while every test passed on 3.12.

A test that seeds rows "N minutes ago" and then reads a window counted from the request's own
clock must leave room for the minute to change in between: put the rows at least two minutes
inside the window, not on its oldest minute (`_erp_flows` in
`tests/integration/test_traffic_counts_and_names.py` says why).

When you change the validator (`app.core.schema`) or the ORM (`app.core.orm`), also run the
differential suite in [`devtools/differential`](../devtools/differential/README.md). It sends the
same input through the core and through real Pydantic and SQLAlchemy and fails on any difference
that isn't listed with its reason. Those libraries live in their own venv (`.venv-diff`) and never
reach the servers; the README explains the setup.
