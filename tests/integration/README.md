# TimescaleDB integration tests

Tests in this directory are marked `timescale`. They run the real migrations against a
throwaway TimescaleDB and call the API routers with real SQL, so they catch what the
mock-based unit tests cannot: query semantics, continuous-aggregate behavior and the exact
numbers the dashboards show.

Without `EPHEMRES_TEST_TIMESCALE_DSN` they are skipped, so the default suite is unchanged.

```bash
eval "$(tests/integration/timescale.sh start)"
.venv/bin/python -m pytest -m timescale
tests/integration/timescale.sh stop
```

`EPHEMRES_TEST_TIMESCALE_DSN` must point at a server where the user can create databases
(the default container uses the `postgres` superuser). Each test session creates its own
`ephemres_it_<random>` database, migrates it to head and drops it afterwards. Never point it at
a database you care about.

## Characterization tests

`test_flow_dashboard_characterization.py` pins what the flow endpoints return for a small
hand-computed dataset. Assertions marked `CHANGED IN <version>` record deliberate behavioral
changes introduced in that release (such as reporting transit traffic independently instead of
splitting 50/50, real-time hourly aggregate reads, and deduplicated conversation counting in
`v3.3.5`/`v3.3.6`). Assertions marked `CHARACTERIZATION` pin baseline behavior. When a change
alters one of these behaviors, update the matching assertion in the same commit and document why.
