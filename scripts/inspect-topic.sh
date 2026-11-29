#!/usr/bin/env bash
# Prints topic records with key, headers, partition and offset (bash equivalent of inspect-topic.ps1).
# Usage: scripts/inspect-topic.sh <topic> [max=20] [timeout_ms=10000] [--from-end]
# The consumer logs a TimeoutException when it stops; that is normal.
set -uo pipefail
cd "$(dirname "$0")/.."
TOPIC="${1:?usage: inspect-topic.sh <topic> [max] [timeout_ms] [--from-end]}"
MAX="${2:-20}"
TIMEOUT="${3:-10000}"
START=(--from-beginning)
[ "${4:-}" = "--from-end" ] && START=()
docker compose exec -T kafka /opt/kafka/bin/kafka-console-consumer.sh \
  --bootstrap-server localhost:9092 --topic "$TOPIC" ${START[@]+"${START[@]}"} \
  --max-messages "$MAX" --timeout-ms "$TIMEOUT" \
  --property print.key=true --property print.headers=true \
  --property print.partition=true --property print.offset=true
rc=$?
[ "$rc" -gt 1 ] && { echo "Console consumer failed (exit $rc)" >&2; exit "$rc"; }
exit 0
