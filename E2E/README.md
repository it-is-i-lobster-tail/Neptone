# Live release checks

Use a trusted, clean NeptoneD checkout at `NEPTONED_DIR`. Both repositories should be at the intended commits with identical copies of the OpenAPI contract. The scheduled workflow expects a self-hosted Mac with Xcode 27, Docker, Go, the simulator runtimes and the real corpus in `FIXTURE_CACHE`. Only run trusted code on this machine.

1. Run `Transport/run-integration.sh` to exercise the Go bridge, live API and sign-in UI. Set `NEPTONE_SIMULATOR` to a dedicated simulator. The server uses temporary state and credentials.
2. Run `E2E/run.sh` for the paired device journeys. The runner creates a fresh Compose project, uses loopback ports 58443 through 58447 and removes its volumes on exit. The default simulators are dedicated to Neptone E2E. This runner needs exclusive use of its build directory and ports. Set `E2E_IMAGE_SUFFIX` to a lowercase alphanumeric identifier to keep image tags separate from another run.
3. Inspect `E2E/results/<run>/revisions.txt`, `summary.txt` and `tls-evidence.jsonl`. A dirty checkout or reused image is unsuitable for release evidence. Keep raw logs, enrollment material and simulator screenshots private. The workflow uploads the three limited reports only.

The simulator journeys default to SQLite. To run against PostgreSQL 18, set `E2E_STORAGE=postgresql` or select `postgresql` in the manual workflow. Use a backend checkout with the PostgreSQL image and system fixture. The runner creates an isolated database without published ports, verifies live TLS 1.3 client-certificate sessions and records the storage choice and API image. The separate transport integration step still uses SQLite. For example, run both device roles through handoff and restart with

```sh
E2E_STORAGE=postgresql ONLY=E05_TwoDevices,E10_ServerRestart E2E/run.sh
```

For local debugging, `KEEP=1` leaves the test project running. Use the project ID printed by the runner to clean up. A run with `ONLY` covers the selected scenario classes. It does not qualify the complete set of journeys.
