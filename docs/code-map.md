# Code map: modules, data flow and Kafka topics

This document shows how the Python modules in `event_forwarding/` call each other. It has two graphs.

- **Graph 1** covers the processing job (stage 1: landing zone to Kafka).
- **Graph 2** covers the Kafka topics and the File_Sink_Worker (stage 2: Kafka to files).

The two stages share only Kafka and the configuration. No module of one stage calls a module of the other, except for the shared helpers listed in "Shared modules".

Legend: solid arrows are built and tested. Dashed arrows and grey boxes are designed only (see `docs/design.md`).

## Shared modules

| Module | Role | Used by |
|---|---|---|
| `config_model.py` | Loads and validates the YAML or JSON config. Classes `Config`, `KafkaSettings`, `Destination`, `Rule`, `ConfigError`. Builds `rules_df` and `destination_owner_df` (small DataFrames used in broadcast joins). `destination_output_dir` derives the output path. | both CLIs, `pipeline`, `isolation_guard`, `sink_transform`, `file_sink_write` |
| `audit_spark.py` | `build_audit_rows` creates audit rows (ids, decision, reason, never the payload). | `pipeline`, `isolation_guard` path, `sink_transform`, `file_sink_write`, `audit_worker` |
| `spark_session.py` | `build_spark` creates the session with the Kafka connector package and pins the Python interpreter. | both CLIs |
| `kafka_util.py` | `require_broker` checks that the broker is reachable before Spark starts. | both CLIs |
| `log_util.py` | Logging, staging directory cleanup, reading summary counters. | both CLIs, `pipeline`, `file_sink_write` |

## Graph 1: processing job (landing zone to Kafka)

Entry point: `python -m event_forwarding.cli_spark`.

```mermaid
flowchart TD
    LZ[/"Landing zone<br/>*.jsonl, all tenants, all products"/]
    CFG[/"config.yaml"/]

    subgraph CLI["cli_spark.py"]
        MAIN["main()<br/>parse args, exit codes"]
    end

    subgraph SHARED["Shared helpers"]
        CM["config_model.py<br/>load_config, Config<br/>build_rules_df<br/>build_destination_owner_df"]
        SS["spark_session.py<br/>build_spark"]
        KU["kafka_util.py<br/>require_broker"]
        LU["log_util.py"]
    end

    subgraph PIPE["pipeline.py"]
        RUN["run_processing()<br/>readStream text + foreachBatch<br/>trigger availableNow"]
        PB["process_batch()"]
        BPR["build_publish_ready()"]
        PARSE["parse_events()<br/>valid / rejected"]
        ROUTE["route_events()<br/>default deny, exact match<br/>fan-out per rule"]
        SHAPE["shape_events()<br/>include list + constants"]
        KBS["kafka_batch_sink()<br/>df.write.format kafka"]
    end

    ES["envelope_schema.py<br/>fields, reason codes"]
    IG["isolation_guard.py<br/>apply_isolation_guard<br/>LAYER 1: owner + rule anti-join"]
    KP["kafka_publish.py<br/>add_publish_columns<br/>topic_for_kind<br/>key = tenant|destination"]
    AS["audit_spark.py<br/>build_audit_rows<br/>write_processing_audit"]
    SSUM["summary_spark.py<br/>build_run_summary<br/>write_run_summary"]

    KAFKA[("Kafka<br/>delivery.file<br/>see graph 2")]
    REJ[/"rejected/<br/>JSON Lines"/]
    AUD[/"audit/processing/"/]
    SUM[/"audit/run_summary/"/]

    MAIN --> CM
    MAIN --> KU
    MAIN --> SS
    MAIN --> LU
    MAIN --> RUN
    CFG --> CM
    LZ --> RUN
    RUN --> PB
    PB --> BPR
    BPR --> PARSE
    PARSE --> ES
    BPR --> ROUTE
    BPR --> SHAPE
    BPR --> IG
    BPR --> KP
    BPR -. "rules_df, owner_df" .-> CM
    ROUTE -- "routed rows" --> SHAPE
    SHAPE -- "shaped rows" --> IG
    IG -- "guarded rows" --> KP
    PB -- "topic, key, value" --> KBS
    KBS --> KAFKA
    PB -- "rejected rows" --> REJ
    ROUTE -- "dropped rows" --> AS
    IG -- "isolation_violation rows" --> AS
    PARSE -- "rejected rows" --> AS
    PB --> AS --> AUD
    PB --> SSUM --> SUM
```

### Reading graph 1

1. `cli_spark.main` loads the config (`config_model.load_config`), checks the broker, builds the Spark session and calls `pipeline.run_processing`.
2. `run_processing` reads the landing zone as text with a checkpoint and `trigger(availableNow=True)`. Each micro-batch runs `process_batch`.
3. `build_publish_ready` chains the stages. Every stage is a DataFrame function, with no `collect()` and no Python UDF.

   | Step | Function | What it does | Side outputs |
   |---|---|---|---|
   | 1 | `parse_events` | Splits valid and rejected lines. Reasons: `malformed_json`, `missing_envelope_field`, `invalid_data`, `invalid_tenant_id`. | rejected rows |
   | 2 | `route_events` | Broadcast join with enabled rules on `(tenant_id, product, schema)`. One row per matching rule and destination. Only kind `file` is built. | audit: `no_matching_rule`, `destination_kind_not_built` |
   | 3 | `shape_events` | Keeps the include-list fields and adds constants. Constants override data fields. | none |
   | 4 | `apply_isolation_guard` | **Isolation layer 1.** The destination must exist, its owner must equal the event's tenant, and an enabled rule for that exact tenant, product, schema and destination must exist. | audit: `isolation_violation` (exit code 1) |
   | 5 | `add_publish_columns` | Builds `topic` (from destination kind), `key` (`<tenant_id>\|<destination_id>`, tenant lower-cased) and `value` (JSON with the six message fields). | none |

4. `kafka_batch_sink` writes `topic, key, value` with the Spark Kafka sink. A retried batch can republish, so delivery is at-least-once.
5. After the sink call, `process_batch` writes the rejected rows, the processing audit and a summary part. After the drain, the parts are summed into the Run_Summary.

## Graph 2: Kafka topics and the File_Sink_Worker

Entry point: `python -m event_forwarding.cli_file_sink_worker`.

### 2a. Kafka topic layout

Topics are shared by destination kind. Tenant, product and destination go in the key and value, never in a topic name (75,000+ topics would break the broker).

```mermaid
flowchart LR
    SP["Processing job<br/>kafka_publish.TOPIC_BY_KIND"]

    subgraph BUILT["BUILT (local docker compose, scripts/create-topics.sh)"]
        DF[("delivery.file<br/>3 partitions<br/>key tenant|destination")]
        DLQ[("delivery.file.dlq<br/>1 partition<br/>header: reason")]
    end

    subgraph DESIGNED["DESIGNED ONLY (docs/design.md)"]
        DH[("delivery.http")]
        DS[("delivery.syslog")]
        R1[("retry.1m")]
        R2[("retry.10m")]
        R3[("retry.1h")]
        DLQ2[("DLQ per kind<br/>after 24 h")]
        DT[("dedicated topic<br/>for top tenants")]
    end

    FW["File_Sink_Worker<br/>(Spark, graph 2b)"]
    HW["HTTP consumer<br/>Kafka Connect / SinkTask"]
    SW["Syslog consumer<br/>Parallel Consumer"]

    SP -- "kind = file" --> DF
    SP -.-> DH
    SP -.-> DS
    SP -.-> DT

    DF --> FW
    FW -- "malformed_message<br/>isolation_violation<br/>write_failed" --> DLQ

    DH -.-> HW
    DS -.-> SW
    HW -. "408, 429, 5xx, timeout<br/>or breaker open" .-> R1
    R1 -. "still failing" .-> R2
    R2 -. "still failing" .-> R3
    R3 -. "after 24 h" .-> DLQ2
    HW -. "other 4xx, bad message" .-> DLQ2
    SW -. "failure" .-> R1
    SW -. "message over 8 KB" .-> DLQ2
```

| Topic | Status | Written by | Read by | Purpose |
|---|---|---|---|---|
| `delivery.file` | Built | `pipeline.kafka_batch_sink` | `cli_file_sink_worker.run_worker` | Delivery messages for file destinations. Key `<tenant_id>\|<destination_id>`, so one destination's messages stay in order on one partition. |
| `delivery.file.dlq` | Built | `file_sink_write.kafka_dlq_publisher` | operator, replay tool (designed) | Original key and value, unchanged, plus a `reason` header. |
| `delivery.http` | Designed | processing job | HTTP consumer | Messages for HTTP destinations. |
| `delivery.syslog` | Designed | processing job | Syslog consumer | Messages for syslog destinations. |
| `retry.1m`, `retry.10m`, `retry.1h` | Designed | HTTP and syslog consumers | same consumers, after the delay | Back-off levels. A record is moved here so the partition offset can advance and one slow destination does not block its neighbours. |
| DLQ per kind | Designed | consumers | operator, portal | Final stop: non-retryable errors, or 24 hours of failed retries. |
| dedicated topic per kind | Designed | processing job (tier field in config) | own consumer | The 20 to 50 largest tenants get their own topic to avoid noisy-neighbour effects. |

### Why retry topics exist only for HTTP and syslog

The file sink writes to storage we control, so a destination is not slow or down for reasons outside our control. The only failures are:

- a bad message (never succeeds, so it goes straight to the DLQ),
- an isolation violation (never succeeds, DLQ),
- a local write failure (that destination's rows go to the DLQ, other destinations continue),
- a DLQ publish failure (the whole micro-batch fails and Spark re-runs it from the checkpoint).

HTTP and syslog destinations belong to customers, so they fail often and for long periods. They need the `retry.*` ladder and a circuit breaker.

### DLQ reasons (built)

| Reason | Set in | Meaning |
|---|---|---|
| `malformed_message` | `sink_transform.sink_transform` | Value is not JSON, or a required field or the payload is null. |
| `isolation_violation` | `sink_transform.sink_transform` | Destination unknown, tenant is not the owner, or the key is not `<tenant_id>\|<destination_id>`. The worker also exits non-zero. |
| `write_failed` | `file_sink_write.process_micro_batch` | Writing or renaming files for one destination failed. All of its rows in the batch go to the DLQ. |
| `format_not_built` | `sink_transform.sink_transform` | Not dead-lettered. The row is dropped with an audit entry (for example a Parquet destination). |

### 2b. File_Sink_Worker modules

```mermaid
flowchart TD
    KIN[("delivery.file")]
    KDLQ[("delivery.file.dlq")]
    CFG[/"config.yaml"/]

    subgraph CLI["cli_file_sink_worker.py"]
        MAIN["main()"]
        RW["run_worker()<br/>readStream kafka<br/>foreachBatch + availableNow<br/>failOnDataLoss=false"]
        RA["_run_audit()"]
    end

    subgraph SHARED["Shared helpers"]
        CM["config_model.py<br/>Config, build_destination_owner_df<br/>destination_output_dir"]
        SS["spark_session.py"]
        KU["kafka_util.py"]
        LU["log_util.py"]
    end

    subgraph WRITE["file_sink_write.py"]
        PMB["process_micro_batch()"]
        WD["_write_destination()<br/>Spark text write to .tmp<br/>then os.replace to final name<br/>LAYER 3: path from config"]
        JL["_jsonl_line()"]
        KDP["kafka_dlq_publisher()<br/>adds reason header"]
    end

    ST["sink_transform.py<br/>sink_transform()<br/>LAYER 2: owner + key check<br/>deterministic file_name"]
    AS["audit_spark.py<br/>build_audit_rows"]
    AW["audit_worker.py<br/>delivered_audit_rows<br/>write_delivery_audit"]
    SW["summary_worker.py<br/>build_worker_summary<br/>write_worker_summary"]

    OUT[/"output/&lt;tenant&gt;/&lt;destination&gt;/<br/>*.jsonl"/]
    AUD[/"audit/delivery/"/]
    SUM[/"audit/worker_summary/"/]

    MAIN --> CM
    MAIN --> KU
    MAIN --> SS
    MAIN --> LU
    MAIN --> RW
    CFG --> CM
    KIN --> RW
    RW --> PMB
    PMB --> ST
    PMB -. "owner_df" .-> CM
    ST --> AS
    ST -- "deliverable_df" --> WD
    WD --> JL
    WD -- "output dir" --> CM
    WD --> OUT
    ST -- "dlq_df: malformed, isolation" --> KDP
    WD -- "on failure: rows as write_failed" --> KDP
    KDP --> KDLQ
    PMB --> AW
    AW --> AS
    AW --> AUD
    RW --> RA --> SW --> SUM
    RA -. "reads" .-> AUD
```

### Reading graph 2b

1. `run_worker` reads `delivery.file` with its own checkpoint. `startingOffsets` applies only to a new checkpoint. After that the checkpoint decides.
2. `process_micro_batch` handles one micro-batch.

   | Step | What happens |
   |---|---|
   | 1 | `sink_transform` parses each message and joins with `destination_owner_df`. It returns three DataFrames: `deliverable_df`, `dlq_df` and `audit_df`. **Isolation layer 2:** the destination exists, the tenant owns it, and the key equals `<tenant_id>\|<destination_id>`. The worker does not trust Kafka. |
   | 2 | `sink_transform` also assigns `file_name = <destination>-<topic>-<partition>-<minOffset>-<maxOffset>.jsonl`. A replay of the same offsets overwrites the same file, so file output is idempotent. |
   | 3 | For each configured destination (the only driver loop, over config and never over events), `_write_destination` writes JSONL with Spark into `.tmp`, then renames the part file. **Isolation layer 3:** the output path comes from `config_model.destination_output_dir`, never from a message column. |
   | 4 | If a destination's write fails, its staging directory is removed and its rows join the DLQ with reason `write_failed`. The other destinations continue. |
   | 5 | `publish_dlq` writes all DLQ rows to `delivery.file.dlq` in one Kafka write. If it fails, `DlqPublishError` is raised, the micro-batch fails and the checkpoint does not advance. Spark retries the batch. |
   | 6 | `audit_worker.write_delivery_audit` records delivered, dead-lettered and dropped rows. Delivery audit rows are written after the files and DLQ succeed. |

3. After the stream drains, `_run_audit` reads the audit rows written during this run, `summary_worker` builds the Worker_Summary, and the worker exits non-zero if it saw any `isolation_violation`.

## Retry and failure handling by layer

| Failure | Where it is handled | Result |
|---|---|---|
| Unreadable landing-zone file | `pipeline.find_unreadable_files` | Logged, skipped, exit code 1. |
| Broker down at start | `kafka_util.require_broker` | Startup error before Spark starts. |
| Spark crash during a processing batch | Spark checkpoint | The batch re-runs. Kafka may get duplicates (at-least-once). Customers deduplicate on `event_id`. |
| Worker crash during a sink batch | Spark checkpoint plus deterministic `file_name` | The batch re-runs and overwrites the same files. |
| Bad or tampered Kafka message | `sink_transform` | `delivery.file.dlq`, reason `malformed_message` or `isolation_violation`. |
| Disk write failure for one destination | `process_micro_batch` | That destination goes to the DLQ (`write_failed`). Others continue. |
| DLQ publish failure | `process_micro_batch` | Batch fails and is retried. |
| Customer HTTP or syslog endpoint down | Designed: consumer, `retry.1m`, `retry.10m`, `retry.1h`, then DLQ | Not built. |

## Files by role

| Stage | Modules |
|---|---|
| Stage 1, processing | `cli_spark`, `pipeline`, `envelope_schema`, `isolation_guard`, `kafka_publish`, `summary_spark` |
| Stage 2, File_Sink_Worker | `cli_file_sink_worker`, `sink_transform`, `file_sink_write`, `audit_worker`, `summary_worker` |
| Shared | `config_model`, `audit_spark`, `spark_session`, `kafka_util`, `log_util` |
