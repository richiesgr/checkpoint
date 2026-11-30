# Event Forwarding: Design

## Architecture

A Spark job reads the landing zone, keeps only the events a tenant chose to forward, shapes them and publishes them to Kafka. One delivery component per destination kind reads Kafka and writes to the customer's system. Spark does the bulk filtering and file writing; Kafka-native consumers do the per-request delivery to endpoints we don't control.

```mermaid
flowchart LR
    LZ[Landing zone<br/>all products, all tenants] --> SP[Processing job<br/>Spark]
    CS[Config service<br/>+ portal] -.-> SP
    CF[Config file] --> SP
    SP --> KF[(delivery.file)]
    SP -.-> KH[(delivery.http.*)]
    SP -.-> KS[(delivery.syslog.*)]
    KF --> FW[File sink<br/>Spark] --> FD[(Customer bucket)]
    KH -.-> HW[HTTP delivery<br/>Kafka Connect] -.-> HD[Customer URL]
    KS -.-> SW[Syslog delivery<br/>Kafka consumer] -.-> SD[Customer syslog]
    FW --> DLQ[(DLQ and retry topics)]
    SP --> AU[(Audit)]
    FW --> AU
```

Solid lines are built; dotted lines are designed only.

| Component | Technology | Spark? | Why | Status |
|---|---|---|---|---|
| Processing job: parse, route, shape, Isolation_Guard, publish | Spark Structured Streaming, file source + checkpoint (Auto Loader on Databricks) | Yes | 2 to 6 TB/day of JSON to filter and reshape: stateless, columnar, embarrassingly parallel | Built |
| Delivery buffer | Kafka, topics per destination kind and size tier | No | Decouples a slow customer from processing; retention gives replay | Built (`delivery.file`, `.dlq`) |
| File sink (JSONL, Parquet) | Spark Structured Streaming reading Kafka | Yes | Batch writes to object storage we control; Parquet is columnar | Built (JSONL) |
| HTTP delivery | Kafka Connect: HTTP sink connector for dedicated topics, custom `SinkTask` for the shared topic | **No** | One request per batch to 15,000 endpoints with their own timeouts, rate limits and failures. Spark fails a whole micro-batch for one bad endpoint and has no per-destination backoff or circuit breaker | Designed |
| Syslog delivery | Long-running Kafka consumer (Confluent Parallel Consumer) | **No** | Persistent TLS connections per host and out-of-order, per-destination processing with safe offset commits | Designed |
| Config service and portal | Service + Postgres, versioned snapshots to a compacted topic | No | Transactional, low-volume, user-facing | Designed (built: file read at start) |
| Audit | JSON Lines (built); Delta table partitioned by date and tenant (designed) | Yes | Billions of rows a day need a big-data table | Built (minimal) |

**Processing.** One micro-batch: parse lines (malformed or missing `tenant_id` go to `rejected/` with a reason), join with the broadcast rules table on exact `(tenant_id, product, schema)`, keep the included `data` fields, add constant fields, run the Isolation_Guard, publish with key `<tenant_id>|<destination_id>`. The event path never collects rows to the driver and uses no pandas or Python UDFs; a static AST test enforces this. The build runs `availableNow`; production triggers every 60 s.

**HTTP (designed).** Batches of records per destination POSTed as NDJSON over HTTPS. Connect timeout 5 s, total 30 s. 2xx is delivered; 408, 429, 5xx and connection errors go to retry topics; other 4xx go to the DLQ. Cross-host redirects are not followed. Common HTTP sink connectors take one URL per connector, which fits dedicated topics (dozens of connectors) but not the long tail, so the shared topic uses a small custom `SinkTask` that routes by destination.

**Syslog (designed).** RFC 5424 messages over TLS (RFC 5425) with octet-counting framing. APP-NAME is `product`, MSGID is `schema`, STRUCTURED-DATA holds `tenant_id` and `event_id`, MSG is the JSON payload. Messages over 8 KB are dead-lettered.

**Topics.** A topic per tenant and destination would be 75,000+ topics, which breaks broker metadata and operations. Topics are therefore shared per destination kind, with tenant and destination in the key and value, and split by size tier (see Operating it). The key keeps each destination on one partition, so its records stay ordered and batch together.

## Data isolation

Forwarding to the wrong tenant, or forwarding a product the tenant didn't choose, is the worst failure. Default deny and config validation come first, then three independent checks at different points in the flow.

**Default deny and config validation.** Rules match exactly on `(tenant_id, product, schema)`, case-sensitive, no wildcards. An event with no enabled rule is dropped, so e5 (identity) and e4 (no tenant) never leave. The loader rejects any rule whose destination belongs to another tenant, any path outside the output root, calculated fields and literal secrets.

1. **Isolation_Guard** (`isolation_guard.py`, Spark, before publish). Keeps a record only if its tenant owns the destination and an enabled rule for that tenant, product and schema references it. Anything else is audited as `isolation_violation`, never published, and the run exits non-zero.
2. **Sink_Isolation_Check** (`sink_transform.py`, in every delivery component). The consumer does not trust Kafka. It re-checks each message against its own copy of the config: the destination exists, the tenant owns it, and the key equals `<tenant_id>|<destination_id>`. Failures go unchanged to the DLQ.
3. **Path derivation** (`file_sink_write.py`). Output paths come only from the configured owner and destination id, never from message content.

**Residual risks, stated.** Checks 2 and 3 are independent in code but read the same config, so the config is the trust root: the portal authorizes every write per tenant, changes are versioned and audited, and each audit record carries the config version. The pipeline trusts the `tenant_id` set by the producing product; that is the upstream contract, backed by authenticated writers per product. For HTTP, destinations are verified with a challenge request before activation, and private, loopback and metadata IP ranges are blocked after DNS resolution (SSRF).

**Tests.** Property tests generate random multi-tenant configs and events and assert that the Isolation_Guard never publishes a record to a destination its tenant doesn't own (check 1), that tampered keys and values reach only the DLQ (check 2), that paths stay inside their tenant's directory (check 3), and that invalid configs are rejected. Acceptance tests run e1 to e5 with and without Kafka, and an end-to-end test runs 10 tenants and 1,170 events and checks exact counts per directory. Each property example runs a Spark job, so CI uses few examples; next step is to extract the predicates as pure functions and run thousands of examples without Spark.

**Audit.** Spark and the sink write one record per decision with `event_id`, tenant, product, schema, decision, reason and destination, never the payload, so one event can be traced end to end. An `isolation_violation` pages on-call immediately.

**For a security reviewer.** Read the three predicates (`isolation_guard.py`, `sink_transform.py`, `file_sink_write.py`), run the isolation and acceptance tests, publish a tampered message and find it in the DLQ and the audit, and confirm no other tenant's directory changed.

## Operating it

Delivery is at-least-once. The Kafka sink can republish a batch after a crash, and file names are deterministic per offset range so a replay overwrites the same file. Customers deduplicate on `event_id`.

**Noisy neighbors.** Two things can hurt tenants who share resources: a tenant with huge volume (the top 10 make about 60% of traffic) and a destination that is slow or down. Kafka itself gives no fairness between keys: a consumer reads a partition in order and commits one offset per partition. Fairness has to be built.

| Option | Decision |
|---|---|
| Topic per tenant | Rejected: 75,000+ topics |
| Several Kafka clusters by tenant (cells) | Later: limits blast radius, but a dead endpoint still blocks its neighbours inside a cell; one cluster handles 3x |
| **Topics by size tier** | **Chosen for volume.** Each top tenant (above about 1% of volume, 20 to 50 tenants) gets its own topic per destination kind and its own consumer; everyone else shares one. The processing job picks the topic from a tier field in the config. A very large destination is spread over N sub-keys (`tenant|dest|0..N`), ordered per sub-key only |
| **Per-destination control in the shared consumer** | **Chosen for slow destinations.** See below |

On the shared topic, the HTTP and syslog consumers do not process strictly in order:

- Records go into a bounded queue per destination (for example 8 requests in flight). Other destinations keep flowing.
- Each destination has a token-bucket rate limit and honours `Retry-After`.
- After N failures a destination's circuit breaker opens. Its new records are written to `retry.1m`, then `retry.10m`, then `retry.1h`, and count as handled, so the partition's offset advances. After 24 hours they go to the DLQ and the tenant sees it in the portal.
- Offsets are committed only up to the oldest record not yet delivered or moved. A stuck record waits at most the 30 s timeout. A crash can redeliver, never lose.
- If queues are still full (a healthy but slow destination), the consumer pauses the partition and alerts. That is why big tenants need their own topic.

The Spark file sink writes to storage we control, so slow customers don't apply; `maxOffsetsPerTrigger` caps micro-batch size so a burst can't produce a 10-minute batch. A failed write for one destination is cleaned up and dead-lettered while the others continue (built).

| Failure | Handling |
|---|---|
| Malformed event or missing tenant | Rejected output with a reason; never blocks a batch (built) |
| Bad Kafka message | DLQ with reason header and original key and value (built) |
| Config error | Built: whole config rejected at start with every error listed. Production: validated per tenant at save time; at load, only that tenant's rules are quarantined, so one tenant can't stop 15,000 |
| Config change | Built: applies on restart. Production: workers reload a versioned snapshot between batches. In-flight messages are delivered under the consumer's current config; a removed destination dead-letters them |
| Payload schema change | A missing included field is omitted; alert on jumps in rejected or empty payloads per product and schema |
| Backlog or bad deploy | 7-day retention on `delivery.*`. Replay with a new checkpoint and explicit `startingOffsets`; republish from the DLQ after a fix; re-forward older days with a Spark batch job over the landing zone |
| Monitoring | Built: per-tenant summaries and audit. Designed: per-tenant latency (event time to acknowledgement), lag per topic, DLQ rate, breaker state; alert when a shared topic's p99 passes 3 minutes |

## Scale and cost

Assumptions: about 1 KB per event; a tenant forwards about 20% of its landed volume (2 to 5 of 10 to 30 products).

| | Today | 3x |
|---|---|---|
| Landing zone read | 2 TB/day, 23 MB/s average, about 40 MB/s at peak | 6 TB/day, about 120 MB/s at peak |
| Forwarded to Kafka (x1.5 for several destinations) | about 12 MB/s at peak | about 36 MB/s at peak |
| Largest single tenant (say 15% of forwarded) | about 2 MB/s | about 6 MB/s |

Kafka load is small because only forwarded data enters it; by this estimate a 3-broker cluster with about 50 partitions per shared topic covers 3x. The processing job is the big consumer of compute, since it parses everything to keep a fifth of it; it scales horizontally.

**What breaks first.** (1) Delivery throughput of the largest destinations: one key sits on one partition, read by one consumer, sending to one endpoint. At 3x a big tenant's HTTP endpoint or a single consumer thread can't keep up. Fix: dedicated topics, sub-keys, more consumers. (2) The built file sink loops over every configured destination and launches one Spark write each; at 15,000 tenants that is tens of thousands of writes per batch. Fix: one `partitionBy(tenant_id, destination_id)` write per batch, then a commit step that maps only configured paths. (3) Small files: most tenants send under 1 GB/day, so a file per minute per destination is tiny. Fix: roll files by size or 5 minutes, whichever first, within the latency budget.

**Cost drivers, ranked.** (1) Spark compute to read and parse all landed data. Partition the landing zone by product and date and prune products nobody forwards; this is the largest saving. (2) Egress to customers, proportional to forwarded volume x destinations. (3) Kafka brokers and 7-day retention, modest at these rates. (4) Storage writes and small files. (5) Audit: write one row per forwarded, rejected or violating event, and counts only for default-deny drops.

**Latency budget (5 minutes).** Landing trigger 60 s + processing 60 s + Kafka 5 s + delivery batch 60 s + write or send 30 s is about 3.5 minutes. Records in retry topics are outside the budget by definition and are visible as such per tenant.

## Scope

**Built.** Config load and validation; default-deny exact routing; include fields and constant fields; Spark processing with checkpoint, Isolation_Guard and Kafka publish; Spark file sink with Sink_Isolation_Check, deterministic JSONL files, atomic rename and DLQ; minimal audit and summaries; local Kafka; tests at every isolation layer, acceptance and end to end.

**Deviation from the acceptance scenario.** e3 should reach tenant B's HTTP or syslog destination. HTTP delivery is not built, so the sample config delivers e3 to tenant B's file destination; the HTTP destination is in the config, commented out. The isolation checks are the same for every destination kind, so the HTTP consumer reuses Sink_Isolation_Check unchanged.

**Cut, and how I would build it.**

| Cut | How | Spark? |
|---|---|---|
| HTTP delivery | Kafka Connect as above; Sink_Isolation_Check in the `SinkTask` (or an SMT for off-the-shelf connectors) | No |
| Syslog delivery | Kafka consumer service as above | No |
| Parquet | Same Spark file sink, partitioned write | Yes |
| Calculated fields | Whitelisted expression grammar validated on save, compiled to native Spark `Column` expressions; no `eval`, no UDF | Yes, inside processing |
| Config service, portal, live reload | Service + Postgres; versioned snapshot topic read between batches | No |
| Retry topics, replay tool | In the delivery consumers; a small CLI republishes a DLQ range | No (backfill: Spark batch) |
| Per-tenant monitoring | Lag exporter and consumer metrics to Prometheus; daily per-tenant report on the audit table | No (report: Spark) |
| Kafka ACLs, secrets | One principal per component; credentials in a vault, referenced by id | No |

**Why these cuts.** About 5 hours: I built isolation and one destination fully end to end rather than three destinations partly. Calculated fields need a safe expression language, which is risk I didn't want in a short build.

**Next week.** HTTP delivery with retries and circuit breakers, then syslog; size tiers and per-tenant lag monitoring; the partitioned file write; the config service with reload.
