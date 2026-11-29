#!/usr/bin/env bash
# Creates the built Kafka topics on the local docker compose broker (bash equivalent of create-topics.ps1).
#   delivery.file      PARTITIONS (default 3)
#   delivery.file.dlq  DLQ_PARTITIONS (default 1)
# Usage: scripts/create-topics.sh [partitions] [dlq_partitions]
# Safe to run again (--if-not-exists). Requires the broker from `docker compose up -d`.
set -euo pipefail
cd "$(dirname "$0")/.."
PARTITIONS="${1:-3}"
DLQ_PARTITIONS="${2:-1}"
BOOTSTRAP=localhost:9092
KT=/opt/kafka/bin/kafka-topics.sh
create() {
  docker compose exec -T kafka "$KT" --bootstrap-server "$BOOTSTRAP" \
    --create --if-not-exists --topic "$1" --partitions "$2" --replication-factor 1
}
create delivery.file "$PARTITIONS"
create delivery.file.dlq "$DLQ_PARTITIONS"
docker compose exec -T kafka "$KT" --bootstrap-server "$BOOTSTRAP" --describe
