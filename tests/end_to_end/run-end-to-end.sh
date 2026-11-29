#!/usr/bin/env bash
# Runs the end-to-end test against the local Kafka broker (bash equivalent of run-end-to-end.ps1).
# Usage: tests/end_to_end/run-end-to-end.sh [--generate-only]
# Run folder: $TMPDIR/e2e-<run_id> (or $E2E_RUN_ROOT). The broker is left running.
set -euo pipefail
cd "$(dirname "$0")/../.."
PY=.venv/bin/python
[ -x "$PY" ] || { echo "venv not found at $PY. See README.md." >&2; exit 1; }
if [ "${1:-}" = "--generate-only" ]; then exec "$PY" -m tests.end_to_end.generator; fi
broker_ok() {
  docker compose exec -T kafka /opt/kafka/bin/kafka-broker-api-versions.sh --bootstrap-server localhost:9092 >/dev/null 2>&1
}
if ! broker_ok; then
  echo "Kafka broker not reachable, starting it with docker compose up -d"
  docker compose up -d
  for _ in $(seq 30); do broker_ok && break; sleep 2; done
  broker_ok || { echo "Kafka broker did not become ready within 60 seconds." >&2; exit 1; }
fi
echo "Kafka broker is ready"
scripts/create-topics.sh >/dev/null
exec "$PY" -m pytest tests/end_to_end -m kafka --durations=5
