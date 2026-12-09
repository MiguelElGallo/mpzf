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

The registry accepts `text`, `int64`, `bool` and `decimal(p,s)`. Precision ranges from 1 through 38 and scale from 0 through the smaller of precision and 37. These bounds preserve the same declaration across both write adapters. Key columns must be non-null. The registry also supports nullable non-key fields.

On Snowflake, use a session with `QUOTED_IDENTIFIERS_IGNORE_CASE=FALSE`. The package checks that setting before writing. Pass the stage database, schema and identifier with the exact spelling stored in the warehouse catalog. The package quotes them, as well as the stage columns `_mpzf_row`, `_mpzf_op` and the registered business columns. Downstream models should use dbt's `ref()` to resolve their configured database, schema and alias. [Snowflake identifier resolution](https://docs.snowflake.com/en/sql-reference/identifiers-syntax)

## What happens to a request

1. **Declare and generate.** Create one YAML entry per object. Generating a second name creates a separate dbt model set. The one-name provisioning command uses the same validated definition.
2. **Load.** Supply a caller-defined request ID and choose one-step or multipart ingestion. Each staged package contains the typed business fields, a stable one-based input ordinal and an operation (`upsert` or `delete`). The upstream loader supplies the immutable payload's SHA-256 digest. The one-step operation publishes all inbound rows and its completed load receipt in one transaction. Multipart ingestion publishes each package to inbound while its load remains open.
3. **Activate.** Select a request in load order for that object. The last staged row for each complete key determines its final state. Within one database transaction the package writes change images, applies the new active values, clears that request's inbound rows and stores the activation receipt. A retry of a committed request returns its receipt.
4. **Read.** Reports query active. Consumers can query change images after an exclusive lower checkpoint and through an inclusive upper checkpoint. The logical image order is request sequence, source row and image position. An object starts at sequence zero. A successful no-change activation advances its checkpoint.

For example, start with order line `(A,1)` at 100.00. Load a request with replacement amounts 115.00 and then 125.00 for the same key. Reporting still sees 100.00. Activation publishes 125.00 and writes two images, `before(100.00)` followed by `after(125.00)`. A missing input key stays active. An explicit delete records the original row and removes the key. An unchanged value produces zero images. These are native package operations and image names.

## Logical loads and the completion signal

A **logical load** is one request for one ADSO. All its physical inbound rows carry the same `_mpzf_request_id` and `_mpzf_seq`. The caller supplies the ID; the warehouse allocates the sequence when the request opens. `_mpzf_row` orders the records across the entire request, including repeated business keys in different packages.

| Request state | Durable evidence | Activation |
| --- | --- | --- |
| `Writing` | `mpzf_begin_load` recorded the request. Each successful append records a package, its digest and row count together with its inbound rows. | Blocked, even if some or all expected rows are visible. |
| `Loaded` | `mpzf_finish_load` matched the expected package and row counts, validated inbound, and recorded `loaded_at`. A one-step load reaches this state in one transaction. | Eligible when this is the oldest pending request for the ADSO. |
| `Activated` | The transaction committed the active changes, delta and activation receipt. `activated_at` records this transition. | A retry returns the saved activation receipt. |

The shared `_mpzf_requests` table holds one row per `(object_name, request_id)`. The read-only `mpzf_request_status` operation also returns `ready_to_activate`, calculated from the pending requests for that object. The activation operation checks the same conditions under the writer lock. `loaded_at` records the successful finish operation in the warehouse transaction. Readers see it after commit. A one-step load sets `started_at` and `loaded_at` together. If a multipart producer disconnects mid-load, the request stays `Writing`. It can resume at the next package or replay the last one.

Package numbers start at one and must be consecutive. Package-local row numbers also start at one. `_mpzf_request_parts` records the request-wide offset, row count and supplied digest for each accepted package. Replaying a committed package with the same digest returns its receipt, including after activation. A different digest for the same package fails. A producer closes the load with its expected totals, including `0` packages and `0` rows for an empty delivery.

For an existing installation, pause old load and activation clients before upgrading them. Version 0.1 activators recognized only `Loaded` as pending and could otherwise skip a new `Writing` request. Provisioning fills in IDs on already queued rows from the existing receipt and sequence. A write to an older object can also trigger its upgrade. The read-only status and JSON delta operations can inspect older receipts and images before migration. [1.0.0 upgrade commands](../README.md#upgrade-an-existing-adso-to-100)

SAP's ADSO write interface documents both one-step writes and a caller-managed open, send-packages, close sequence. Its NDSO administration guide describes monitoring the load and selecting a completed load for activation. The state names, expected-count checks and per-object FIFO rule above are the package's implementation. [SAP ADSO write interface](https://help.sap.com/docs/SAP_BW4HANA/107a6e8a38b74ede94c833ca3b7b6f51/8127edbcf2fa488ba04dfc1751d5261d.html) · [SAP NDSO request management](https://help.sap.com/doc/ea232fa98d6d49bbbbab616287b541a2/2.0_corr/en-US/1c6a7e4fc71c4ad4a4926733599df4c7.html)

## Row timestamps

MPZF records the warehouse processing time as a time-zone-aware SQL value. Staging supplies only the input ordinal, operation and business columns. The producer can track its own business event time separately. The three column names and the rules below are MPZF conventions for the SAP-inspired table roles.

| Where to read it | Event recorded | Historical rows when upgrading |
| --- | --- | --- |
| Inbound table and view, `_mpzf_received_at` | All rows accepted by one append share a time. A one-step load uses that same instant for its load receipt. Closing a multipart load preserves each package's receive time. | Queued one-step rows recover the recorded `loaded_at`. Earlier multipart loads have no per-package receive time. |
| Active table and view, `_mpzf_last_changed_at` | The activation that inserted the key or changed its stored value. Resending an identical value preserves the existing timestamp. | The latest effective `new` or `after` image for the complete key identifies its activation receipt. If that receipt has no time, the result is `NULL`. |
| Change-log view and bounded `mpzf_delta_sql`, `_mpzf_activated_at` | Every image from an activation shows its receipt's time, including both sides of an update and the old value on a delete. | The view joins the physical journal to the shared receipt by ADSO name and request sequence. A missing historical time appears as `NULL`. |

Activation captures the time once inside the transaction. A failure rolls back the receipt and row changes together. Successful retries and rebuilding the views preserve the recorded instants. The raw journal stores image identity and business values. The JSON `mpzf_delta` operation retains its change and checkpoint format. A request can produce several images at the same instant, so sort by sequence, input row and image position.

On an original 0.1 schema, `mpzf_delta_sql` can read the original history before provisioning and returns a typed `NULL` for the activation time. Rebuild any view compiled against that schema after provisioning so it picks up the receipt timestamps for future changes.

Snowflake exposes these three timestamps with a UTC offset, including instants recovered from an older receipt with a different offset. DuckDB stores the instant as `TIMESTAMPTZ` and displays it in the reader's session time zone. On either adapter, use `mpzf.mpzf_utc_timestamp(expression)` for a UTC string ending in `Z`.

The warehouse samples the time during the write. Readers see the result after commit. DuckDB uses the transaction start time. Snowflake evaluates `CURRENT_TIMESTAMP` once for the statement that receives a package or stamps the activation receipt. [DuckDB timestamp functions](https://duckdb.org/docs/2.0/sql/functions/timestamptz) · [Snowflake context functions](https://docs.snowflake.com/en/sql-reference/functions-context)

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
