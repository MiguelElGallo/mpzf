# Generating an ADSO in dbt

The unit of work is a **named ADSO**. A dbt project declares its columns and ordered business key once in `vars.mpzf_adsos`. The user supplies the name to a generator. It emits the model SQL and YAML for the object. A dbt operation provisions its physical tables, and ordinary dbt builds create the three queryable models. Rebuilding the models must preserve queued requests, active data and history.

## What dbt generates

| Layer | Contents | Owner |
| --- | --- | --- |
| Object declaration | Name, ordered primary key, column names, data types and nullability | Consumer's dbt project |
| Generated files | An inbound model, an active model, a change-log model and dbt YAML tying them to the physical tables | The `generate_adso(name)` Jinja macro |
| Warehouse storage | Three durable tables per object. A shared catalog records definitions, load requests and activation checkpoints | Package provisioning and operation macros |
| Downstream models | Reports that reference the active model, or transformations that read a bounded change-log interval | Consumer's dbt project |

The Jinja macro produces the file bundle. The small file-writing command invokes that same macro, validates the output paths and places the files under the consumer project. The split follows dbt's code-generation convention. The files need to exist before dbt parses the model graph. [dbt-codegen](https://github.com/dbt-labs/dbt-codegen) · [dbt operations](https://docs.getdbt.com/reference/commands/run-operation)

## Prepare a staging relation

The producer prepares a table or view that stays stable during the load. MPZF copies its rows to durable inbound storage. Use `stage_schema` and `stage_identifier` with the exact spelling in the catalog. `stage_database` defaults to the target database. Separate CLI calls need a relation that survives reconnecting. [DuckDB staging example](../examples/consumer/models/staging/stg_order_lines_r1.sql) · [Snowflake setup](snowflake.md)

ADSO and business column names start with a lowercase ASCII letter and contain up to 63 lowercase letters, digits or underscores in total. Staging must contain exactly the registered business columns plus two technical columns. Quote each lowercase column name on Snowflake.

| Registry type | DuckDB stage | Snowflake stage |
| --- | --- | --- |
| `text` | `VARCHAR` | `VARCHAR` |
| `int64` | `BIGINT` | `NUMBER` with scale 0 and values in the signed 64-bit range |
| `bool` | `BOOLEAN` | `BOOLEAN` |
| `decimal(p,s)` | `DECIMAL(p,s)` | `NUMBER(p,s)` with matching precision and scale |

Precision ranges from 1 through 38 and scale from 0 through the smaller of precision and 37. For example, declare `type: 'decimal(12,2)'` in YAML. Non-key columns default to required on upsert. Use `nullable: true` to make one optional.

- `_mpzf_row` has type `int64`. Supply each integer from 1 through the package row count exactly once. Preserve that order on retries. MPZF offsets each package's numbers by the accepted row count so the greatest inbound ordinal wins for each complete key.
- `_mpzf_op` has type `text`. An `upsert` supplies the full replacement row. A `delete` supplies every key field and a typed `NULL` for every non-key field. Each row needs a complete key. An active record stays in place if its key never appears in the delivery. Deleting an absent key produces zero images.

The producer supplies a 64-digit hexadecimal SHA-256 digest of its immutable payload, including row order and operations. MPZF validates the format and compares it with a saved receipt on retry. It trusts the producer's digest. For requests in `Writing`, `Loaded` or `Activated`, retrying an accepted load or package with its original digest returns the receipt even if the stage has since changed. Cancellation retires the ID. Give corrections a new request ID.

## What happens to a request

1. **Declare and generate.** Create one YAML entry per object. Generating a second name creates a separate dbt model set. The one-name provisioning command uses the same validated definition.
2. **Load.** Supply a caller-defined request ID and choose one-step or multipart ingestion. Each staged package contains the typed business fields, a stable one-based input ordinal and an operation (`upsert` or `delete`). The upstream loader supplies the immutable payload's SHA-256 digest. The one-step operation publishes all inbound rows and its completed load receipt in one transaction. Multipart ingestion publishes each package to inbound while its load remains open.
3. **Activate.** Select a request in load order for that object. The last staged row for each complete key determines its final state. Within one database transaction the package writes change images, applies the new active values, clears that request's inbound rows and stores the activation receipt. A retry of a committed request returns its receipt.
4. **Read.** Reports query active. Consumers can query change images after an exclusive lower checkpoint and through an inclusive upper checkpoint. The logical image order is request sequence, source row and image position. An object starts at sequence zero. A successful no-change activation advances its checkpoint.

For example, start with order line `(A,1)` at 100.00. Load a request with replacement amounts 115.00 and then 125.00 for the same key. Reporting still sees 100.00. Activation publishes 125.00 and writes two images, `before(100.00)` followed by `after(125.00)`. A missing input key stays active. An explicit delete records the original row and removes the key. An unchanged value produces zero images. These are native package operations and image names.

## Logical loads and the completion signal

A **logical load** is one request for one ADSO. All its physical inbound rows carry the same `_mpzf_request_id` and `_mpzf_seq`. The caller supplies a nonempty ID without a NUL character. The warehouse allocates the sequence when the request opens. `_mpzf_row` orders the records across the entire request, including repeated business keys in different packages.

| Request state | Durable evidence | Activation |
| --- | --- | --- |
| `Writing` | `mpzf_begin_load` recorded the request. Each successful append records a package, its digest and row count together with its inbound rows. | Blocked, even if some or all expected rows are visible. |
| `Loaded` | `mpzf_finish_load` matched the expected package and row counts, validated inbound, and recorded `loaded_at`. A one-step load reaches this state in one transaction. | Eligible when this is the oldest pending request for the ADSO. |
| `Activated` | The transaction committed the active changes, delta and activation receipt. `activated_at` records this transition. | A retry returns the saved activation receipt. |
| `Cancelled` (1.1) | An operator discarded the unfinished delivery. The receipt retains the original counts, cancellation reason and time. | The queue skips this sequence. The request ID stays retired. |

The shared `_mpzf_requests` table holds one row per `(object_name, request_id)`. The read-only `mpzf_request_status` operation also returns `ready_to_activate`, calculated from the pending requests for that object. The activation operation checks the same conditions under the writer lock. `loaded_at` records the successful finish operation in the warehouse transaction. Readers see it after commit. A one-step load sets `started_at` and `loaded_at` together. If a multipart producer disconnects mid-load, the request stays `Writing`. It can resume at the next package or replay the last one.

Package numbers start at one and must be consecutive. Package-local row numbers also start at one. `_mpzf_request_parts` records the request-wide offset, row count and supplied digest for each accepted package. Replaying a committed package with the same digest returns its receipt in `Writing`, `Loaded` and `Activated`. A different digest for the same package fails. A producer closes the load with its expected totals, including `0` packages and `0` rows for an empty delivery.

When migrating from 0.1 or 0.2, pause old load and activation clients before upgrading them. Version 0.1 activators recognized only `Loaded` as pending and could otherwise skip a new `Writing` request. Provisioning fills in IDs on already queued rows from the existing receipt and sequence. A write to an older object can also trigger its upgrade. The read-only status and JSON delta operations can inspect older receipts and images before migration. [Upgrade from 0.1 or 0.2](../README.md#upgrade-to-111)

SAP's ADSO write interface documents both one-step writes and a caller-managed open, send-packages, close sequence. Its NDSO administration guide describes monitoring the load and selecting a completed load for activation. The state names, expected-count checks and per-object FIFO rule above are the package's implementation. [SAP ADSO write interface](https://help.sap.com/docs/SAP_BW4HANA/107a6e8a38b74ede94c833ca3b7b6f51/8127edbcf2fa488ba04dfc1751d5261d.html) · [SAP NDSO request management](https://help.sap.com/doc/ea232fa98d6d49bbbbab616287b541a2/2.0_corr/en-US/1c6a7e4fc71c4ad4a4926733599df4c7.html)

## Check managed storage before publishing

Before loading or activating a request, MPZF checks the ownership markers and column layouts of the inbound, active and change-log tables. Provisioning also checks their primary keys. For example, a stage with `decimal(12,2)` values can still lose cents if someone changed a managed table to `decimal(12,1)`. The writer rejects that mismatch. Cancellation checks the inbound ownership marker before deleting any rows.

The writer checks for leftover rows when allocating a sequence or appending beyond the recorded row count. Multipart finish, cancellation and activation check the queued count, consecutive ordinals, exact request ID, operations and value rules inside the transaction. Activation checks the sequence against the counters and rejects existing images anywhere between the prior checkpoint (exclusive) and the request (inclusive), including cancelled sequences.

These checks catch structural damage. A valid replacement value substituted for the original can still pass. Restrict changes to the managed tables and verify the source manifest independently. If a check fails after a database restore, pause writers and recover a consistent set of tables and receipts before retrying the original request.

## Recover an interrupted load

Read `mpzf_request_status` with the original ADSO name and request ID. For a `Writing` request, compare `parts` and `input_rows` with the producer's manifest. Inspect the accepted package receipts in the target schema if the last append timed out.

```sql
select part, sha256, first_row, input_rows
from "_mpzf_request_parts"
where object_name = 'order_lines' and request_id = 'delivery_42'
order by part
```

Replay an uncertain append with its original part number and digest, or resume at the next consecutive part. Supply the producer's original totals to `mpzf_finish_load`. Using the observed partial counts could publish an incomplete delivery. Use `0` packages and `0` rows only for a genuinely empty delivery. Once `Loaded` and first in the queue, activate the original ID. For `Activated`, replaying activation returns the saved result.

Later requests for that ADSO wait in sequence. Other ADSOs have independent queues. Writers in a schema all update `_mpzf_guard`, so overlapping writes can contend. After a timeout, check the request status before retrying with the original ID. [Request operations](../macros/requests.sql) · [Transaction guard](../macros/transactions.sql)

## Cancel an unfinished delivery

Use `mpzf_cancel_load` when the original delivery cannot be completed. First upgrade the writers and provision the shared audit columns. Stop the producer for that request and confirm the status is `Writing`. Cancellation permanently removes its queued rows. [Upgrade and setup](../README.md#upgrade-to-111)

To try this after the DuckDB walkthrough, open a fresh request in `examples/consumer`. For an interrupted delivery, start with the status check and use the original request ID.

```sh
dbt run-operation mpzf.mpzf_begin_load --profiles-dir . \
  --args '{name: order_lines, request_id: delivery_43}'
dbt run-operation mpzf.mpzf_request_status --profiles-dir . \
  --args '{name: order_lines, request_id: delivery_43}'
dbt run-operation mpzf.mpzf_cancel_load --profiles-dir . \
  --args '{name: order_lines, request_id: delivery_43, reason: "Source delivery withdrawn"}'
dbt run-operation mpzf.mpzf_request_status --profiles-dir . \
  --args '{name: order_lines, request_id: delivery_43}'
```

MPZF checks the state under the writer lock. It removes that request's inbound rows and records `Cancelled`, `cancelled_at` in UTC and `cancel_reason` in the same transaction. The part receipts, input count and start time remain available for audit. The original delivery can have zero accepted parts. If finish commits first, the state is `Loaded` and cancellation fails.

Supply a nonblank reason without a NUL character. Choose a reason suitable for the shared request table and command logs. A retry must match the exact reason, including case and spaces. It returns the original cancellation time. The request ID stays retired, including for previously accepted part retries. Send any replacement as a new request.

For example, consider an active quantity of 12 at checkpoint 1, an open request at sequence 2 and a sealed correction to 31 at sequence 3. Cancelling sequence 2 keeps the active quantity at 12 and checkpoint at 1. The next eligible request is now sequence 3. Its activation writes `before 12` and `after 31` and advances the checkpoint to 3. The journal contains only the published changes.

## Consume a delta safely

Keep one cursor per consumer, environment, database, schema and ADSO. Start at sequence zero. The first successful activation of each request advances the object's checkpoint, including empty requests and unchanged data. Replaying a committed activation returns the original receipt.

Process images in `(_mpzf_seq, _mpzf_row, _mpzf_part)` order. For an update, position `0` holds the previous value and position `1` the replacement. A `new` or `delete` uses only position `0`. Values retain their stored signs. Deleting an active key preserves its previous business values in history, so include the journal in your access and retention policy.

For a fixed interval and a terminal cursor in 1.1, use the [checkpointed export](#export-a-fixed-interval-with-a-checkpoint). For the original `mpzf_delta_sql` interface, first read the committed upper bound in the ADSO's database and schema. Stop if the query returns no ready object or a value below your saved cursor.

```sql
select checkpoint
from "_mpzf_objects"
where object_name = 'order_lines' and state = 'Ready'
```

If the saved cursor is 1 and the query returns 2, the following dbt model reads the interval `(1, 2]`.

```sql
{{ mpzf.mpzf_delta_sql('order_lines', after_seq=1, through_seq=2) }}
```

`through_seq` is a SQL filter. Supplying a future upper bound and saving it as progress can skip changes when that sequence eventually activates. Save only the observed committed bound after the destination has accepted the whole interval. Commit the cursor with the changes or deduplicate retries by object and image identity. Save a newer checkpoint even if the interval produced zero images. The highest image sequence can lag the checkpoint. For a live view, omit `through_seq` so each query reads the current committed bound.

For small CLI exports, `mpzf_delta` checks both bounds against the committed checkpoint. With `--log-format text --log-level info`, parse the JSON after each `MPZF_RESULT ` marker. Require a successful exit and the terminal `checkpoint` record before saving progress. Equal bounds return just the checkpoint. Use a parser that preserves 64-bit integers for `seq`, `row` and `int64` fields. Decimals arrive as strings. The log includes complete business values, so restrict access to CLI output and dbt logs. For activation times use the change-log view or the SQL macro. [CLI example](../examples/consumer/README.md#read-the-change-log) · [Delta macros](../macros/delta.sql)

## Export a fixed interval with a checkpoint

Save this model as `models/order_lines_export.sql` after provisioning `order_lines`. The two bounds accept a nonnegative 64-bit sequence or a cursor such as `order_lines@1`. The lower bound defaults to zero. A missing upper bound uses the committed checkpoint when dbt renders the model for execution.

```sql
{{ config(materialized='view') }}
{{ mpzf.mpzf_export_delta_sql('order_lines', after_seq=var('orders_after', 0)) }}
```

After the two deliveries in the walkthrough, build the model from `examples/consumer` with the last cursor the destination committed. Read the stored view through a downstream `ref()` with an explicit order.

```sh
dbt build --profiles-dir . --select order_lines_export --vars '{orders_after: "order_lines@1"}'
```

```sql
select * from {{ ref('order_lines_export') }}
order by case when "_mpzf_record_type" = 'change' then 0 else 1 end,
         "_mpzf_seq", "_mpzf_row", "_mpzf_part"
```

| `_mpzf_record_type` | `_mpzf_cursor` | `_mpzf_image` | `amount` |
| --- | --- | --- | ---: |
| change | NULL | before | 100.00 |
| change | NULL | after | 125.00 |
| change | NULL | delete | 9.00 |
| checkpoint | order_lines@2 | NULL | NULL |

Change rows carry the original business types, image identity and activation time. The final row carries the validated upper cursor and typed nulls in the change fields. An empty interval returns that one row. MPZF rejects future, reversed and foreign-object bounds, including on an empty journal.

The view keeps its fixed upper bound across later activations. Rebuild to capture a new one. To reproduce an interval after a downstream write fails, pass both original bounds, for example `after_seq=1, through_seq=2`. Commit the cursor with all the destination changes, or deduplicate by image identity on retry. Save the returned cursor if it is newer, even when the checkpoint is the only row. Equal bounds return the same cursor. [Delta macros](../macros/delta.sql)

## Row timestamps

MPZF records the warehouse processing time as a time-zone-aware SQL value. Staging supplies only the input ordinal, operation and business columns. The producer can track its own business event time separately. The three column names and the rules below are MPZF conventions for the SAP-inspired table roles.

| Where to read it | Event recorded | Historical rows when upgrading |
| --- | --- | --- |
| Inbound table and view, `_mpzf_received_at` | All rows accepted by one append share a time. A one-step load uses that same instant for its load receipt. Closing a multipart load preserves each package's receive time. | Queued one-step rows recover the recorded `loaded_at`. Earlier multipart loads have no per-package receive time. |
| Active table and view, `_mpzf_last_changed_at` | The activation that inserted the key or changed its stored value. Resending an identical value preserves the existing timestamp. | The latest effective `new` or `after` image for the complete key identifies its activation receipt. If that receipt has no time, the result is `NULL`. |
| Change-log view, `mpzf_delta_sql` and `mpzf_export_delta_sql`, `_mpzf_activated_at` | Every image from an activation shows its receipt's time, including both sides of an update and the old value on a delete. | The view joins the physical journal to the shared receipt by ADSO name and request sequence. A missing historical time appears as `NULL`. |

Activation captures the time once inside the transaction. A failure rolls back the receipt and row changes together. Successful retries and rebuilding the views preserve the recorded instants. The raw journal stores image identity and business values. The JSON `mpzf_delta` operation retains its change and checkpoint format. A request can produce several images at the same instant, so sort by sequence, input row and image position.

On an original 0.1 schema, `mpzf_delta_sql` can read the original history before provisioning and returns a typed `NULL` for the activation time. Rebuild any view compiled against that schema after provisioning so it picks up the receipt timestamps for future changes.

Snowflake exposes these three timestamps with a UTC offset, including instants recovered from an older receipt with a different offset. DuckDB stores the instant as `TIMESTAMPTZ` and displays it in the reader's session time zone. On either adapter, use `mpzf.mpzf_utc_timestamp(expression)` for a UTC string ending in `Z`.

The warehouse samples the time during the write. Readers see the result after commit. DuckDB uses the transaction start time. Snowflake evaluates `CURRENT_TIMESTAMP` once for the statement that receives a package or stamps the activation receipt. [DuckDB timestamp functions](https://duckdb.org/docs/2.0/sql/functions/timestamptz) · [Snowflake context functions](https://docs.snowflake.com/en/sql-reference/functions-context)

## DuckDB verification plan

Run the [acceptance suite](../tests/acceptance/README.md) against a fresh database. Use the [cycle results](adso-verification.md#duckdb-edge-cases) to identify the cases covered by each check.

1. **Check the input contract before accepting data.** Change one field, ordinal or column type at a time. Require the specific input error, an empty queue and no receipt. Load the corrected delivery under the same ID and verify that it receives sequence 1.
2. **Check recovery across connections.** Remove a committed stage before retrying. Force a failure while recording a multipart receipt. Compare the part ledger, request, queued rows and timestamps before retrying the same package.
3. **Check what reports see.** Reverse physical input order while retaining the supplied ordinals. Compare the active rows and ordered changes in tables and generated views with the hand-written expectations. A replacement that restores the prior value must preserve its timestamp and produce zero images for that key.
4. **Check consumer progress.** Split a fixed export at a cancelled sequence after a later activation commits. Compare both intervals with the whole export, including their terminal cursors. Test sequence exhaustion last in the disposable database.
5. **Repeat the complete suite.** Include both legacy upgrades and the existing activation and cancellation rollback tests. Record which adapters ran and keep historical release results separate.

## SAP source decisions

| Supplied source | Behavior carried into the design |
| --- | --- |
| [Structure of the DataStore Object](https://help.sap.com/docs/SAP_S4HANA_ON-PREMISE/04030263a0d041309a039fa3ea586720/9d362aa473184e51b58d276475e28e11.html?version=1709.latest) | Inbound, active and change log each have a separate purpose. |
| [Modeling Properties](https://help.sap.com/docs/SAP_S4HANA_ON-PREMISE/04030263a0d041309a039fa3ea586720/1961a9b62f054cc5a4f0d98485b82fa9.html?version=1709.latest) | Fix the configuration to Activate Data and Write Change Log. |
| [Standard DataStore Object](https://help.sap.com/docs/SAP_S4HANA_ON-PREMISE/04030263a0d041309a039fa3ea586720/5561ce005bba4c2ea80d11f691c092c0.html?version=1709.latest) | A loaded request becomes reportable at activation. SAP also supports reversing an already activated request. That administrative feature falls outside this version. |
| [Overview of the Native DataStore Object](https://help.sap.com/docs/SAP_HANA_DATA_WAREHOUSING_FOUNDATION/dcc2ad3d29604f0da9673f8e77ba3a5d/10c100f55eb640c8ad71fdfd38ab4adf.html) | Move full values and process explicit deletes. The chosen package representation keeps both sides of an overwrite with their stored signs. |
| [Architecture and Tables](https://help.sap.com/docs/SAP_HANA_DATA_WAREHOUSING_FOUNDATION/dcc2ad3d29604f0da9673f8e77ba3a5d/5e28c6e327ed4eeaaf2a97d5e7782568.html) | Technical keys identify inbound and change-log rows. The semantic business key identifies the active row. One inbound queue per object and shared request metadata meet this use case. |

Planning mode, tiering, snapshots and key-figure aggregation settings fall outside the requested configuration. Last-row-wins within one request, unchanged-row suppression, digest checks on retries and consumer checkpoint conventions are package choices.

## Adapter coverage

dbt v2's adapter catalog describes which targets dbt can connect to. The ADSO package additionally requires exact data types, deterministic ordering, durable request identity and an atomic transaction spanning the physical tables and receipt. Use adapter dispatch at the database-specific boundaries. An adapter needs independent live acceptance before it can advertise ADSO writes. [dbt adapter lifecycle](https://docs.getdbt.com/docs/supported-data-platforms?version=2) · [Complete v2 adapter catalog](https://docs.getdbt.com/docs/community-adapters?version=2) · [dbt dispatch](https://docs.getdbt.com/reference/dbt-jinja-functions/dispatch)

| dbt v2 target | Package implementation or prerequisite |
| --- | --- |
| DuckDB (CLI), Snowflake | First implementation. DuckDB submits a complete transaction in one database call. Snowflake submits one scripting block with explicit transaction and error handling. Provisioning is separate because Snowflake DDL commits implicitly. [DuckDB transactions](https://duckdb.org/docs/2.0/sql/statements/transactions) · [Snowflake transactions](https://docs.snowflake.com/en/sql-reference/transactions) |
| BigQuery and Redshift (GA) | Candidates. BigQuery needs a multi-statement transaction and exact numeric type mapping. Redshift comparisons need special handling for trailing spaces in text keys. [BigQuery transactions](https://cloud.google.com/bigquery/docs/transactions) · [Redshift character types](https://docs.aws.amazon.com/redshift/latest/dg/r_Character_types.html) |
| Databricks (GA) | Qualify specific compute and Unity Catalog managed tables with catalog commits enabled for multi-table transactions. [Databricks transactions](https://docs.databricks.com/aws/en/transactions/) |
| Apache Spark (CLI) and ClickHouse (Beta) | Spark requires a suitable catalog and table format. ClickHouse documents experimental multi-statement transactions with deployment restrictions. [ClickHouse transactions](https://clickhouse.com/docs/concepts/transactional) |
| Exasol and Salesforce Data 360 (community-maintained) | Separate feasibility studies. Exasol's 36-digit decimal limit affects the supplied 38-digit fixture. Data 360 SQL's query surface restricts the DML this design uses. [Exasol data types](https://docs.exasol.com/db/latest/sql_references/data_types/datatypedetails.htm) · [Data 360 SQL INSERT](https://developer.salesforce.com/docs/data/data-cloud-query-guide/references/dc-sql-reference/insert.html) |

## Independence and trademark notice

MPZF is an independent open-source project inspired by data warehousing concepts implemented in SAP software. MPZF has no affiliation with, sponsorship from or endorsement by SAP SE.

SAP is a trademark or registered trademark of SAP SE or its affiliates in Germany and other countries.
