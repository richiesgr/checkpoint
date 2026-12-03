# Event forwarding: macOS and Linux
Bash version of the setup and run instructions. Design, versions, CLI arguments, exit codes and configuration are in [README.md](README.md), whose command examples use Windows PowerShell.
Tested on macOS (Intel) with Python 3.13.9, PySpark 4.3.0, JDK 21 and Colima.

## Setup on macOS or Linux (bash)
```bash
# 1. Check the JDK (17, 21 or 25)
java -version
# 2. Create the venv from a Python 3.13.9 interpreter (no conda activation needed, only its python is called).
#    Example: a conda env named "spark" holding Python 3.13.9; any 3.13.9 interpreter works.
/opt/miniconda3/envs/spark/bin/python -m venv .venv
.venv/bin/python --version      # must print: Python 3.13.9
# 3. Install the pinned dependencies
.venv/bin/python -m pip install -r requirements-dev.txt
# 4. Tests (no Docker needed)
.venv/bin/python -m pytest
```
Kafka runs through Docker with the Compose v2 plugin (`docker compose version` must work). Docker Desktop and Colima both work; with Colima the plugin is installed separately. `HADOOP_HOME` and winutils are not needed on macOS or Linux.

## Tests
```bash
.venv/bin/python -m pytest                    # everything that needs no Docker (kafka marker skipped by default)
.venv/bin/python -m pytest --durations=10     # with timings
docker compose up -d && scripts/create-topics.sh
.venv/bin/python -m pytest -m kafka           # Kafka tests (broker must be running)
tests/end_to_end/run-end-to-end.sh            # end-to-end run; starts the broker if needed
tests/end_to_end/run-end-to-end.sh --generate-only
```
Run folders of the end-to-end test are in `$TMPDIR/e2e-<run_id>` (on macOS under `/var/folders/.../T/`; the run id is in the test log), or under `$E2E_RUN_ROOT`. List delivered files: `find "$TMPDIR/e2e-<run_id>/out" -name '*.jsonl'`. Delete a run folder with `rm -rf`.
All Kafka tests share the topics `delivery.file` and `delivery.file.dlq`, and the sink worker reads from `earliest`. Messages left by an earlier run for other destinations are dead-lettered as `isolation_violation` by a later run with a different config. This is expected. For a clean count, run `docker compose down && docker compose up -d && scripts/create-topics.sh` first (this erases the broker data).

## Run the pipeline locally with Kafka
```bash
docker compose up -d && docker compose ps
scripts/create-topics.sh
.venv/bin/python -m event_forwarding.processing.cli_spark \
    --config sample/config.yaml --landing-zone sample --checkpoint checkpoints/processing
.venv/bin/python -m event_forwarding.file_sink.cli_file_sink_worker \
    --config sample/config.yaml --checkpoint checkpoints/sink --processing-checkpoint checkpoints/processing
scripts/inspect-topic.sh delivery.file
scripts/inspect-topic.sh delivery.file.dlq 5 5000
find output audit rejected -type f
docker compose down
```
CLI arguments, exit codes and logging are the same on every platform. See the main [README.md](README.md) (sections "Run the pipeline locally with Kafka" and "Configuration and shaping limit").

