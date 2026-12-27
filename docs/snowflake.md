# Run the inventory example on Snowflake

This example loads one stock count into a fresh ADSO. Use a dbt 2 project with a working Snowflake profile, a warehouse and a dedicated, existing schema. The commands use a target named `snowflake` and a schema named `MPZF_DEV`. Substitute your own names throughout. For a first run, choose an empty development schema.

## Check the connection and permissions

Set `database` and `schema` in the target exactly as Snowflake stores them. For names created without quotes, that usually means uppercase. MPZF quotes the names when it looks up the physical tables. Each connection needs `QUOTED_IDENTIFIERS_IGNORE_CASE` set to `FALSE` so quoted lowercase names keep their spelling. Check the setting in the session that creates the stage. MPZF also checks it on every dbt write. [Snowflake identifier rules](https://docs.snowflake.com/en/sql-reference/identifiers-syntax)

```sql
show parameters like 'QUOTED_IDENTIFIERS_IGNORE_CASE' in session;
```

An `ALTER SESSION` in a worksheet affects only that session. Ensure each new dbt connection inherits `FALSE`.

Give each role `USAGE` on its warehouse, database and schemas. The table lists the additional access for each job. A single role can perform all steps in an isolated development schema.

| Job | Access |
| --- | --- |
| Provision and upgrade | `CREATE TABLE` on the schema and ownership of the managed tables for schema changes and backfills. |
| Prepare the example stage | `CREATE TABLE` on the staging schema. |
| Load and activate | `SELECT` on the stage, the ADSO tables and the four metadata tables. See the write privileges below. |
| Build the views | `CREATE VIEW` on the destination schema, ownership of any views being replaced, and `SELECT` on the three physical tables and `"_mpzf_requests"`. |
| Read reports | `SELECT` on the relevant published views. |
| Extract deltas | For `mpzf_delta` and checkpoint lookup, grant `SELECT` on `"inventory__change_log"` and `"_mpzf_objects"`. For timestamped `mpzf_delta_sql` results, also grant `SELECT` on `"_mpzf_requests"`. |

After provisioning or upgrading storage, the writer needs these privileges in addition to `SELECT`.

- `UPDATE` on `"_mpzf_guard"` and `"_mpzf_objects"`.
- `INSERT` and `UPDATE` on `"_mpzf_requests"`.
- `INSERT` on `"_mpzf_request_parts"` and `"inventory__change_log"`.
- `INSERT` and `DELETE` on `"inventory__inbound"` and `"inventory__active"`.

When upgrading from a version before 1.1.0, the provisioning role adds the cancellation audit columns to `"_mpzf_requests"`. The writer grants above also cover cancellation. A model using `mpzf_export_delta_sql` needs the timestamped delta grants, including `SELECT` on `"_mpzf_objects"` for checkpoint validation. [Upgrade to 1.1.1](../README.md#upgrade-to-111) · [Destination check](../README.md#check-destinations-before-a-build)

Reserve the physical table names for MPZF. Keep ownership separate from unrelated dbt builds. Send writes through the operation macros so the request, rows and checkpoint stay consistent. Provisioning can issue DDL that commits separately from load and activation. [Reserved names](../README.md#use-it-in-an-existing-dbt-project) · [Snowflake views](https://docs.snowflake.com/en/sql-reference/sql/create-view) · [Transactions](https://docs.snowflake.com/en/sql-reference/transactions)

## Install and provision

Copy the Git dependency and the **two-column** `inventory` definition from the installation guide into `packages.yml` and `dbt_project.yml`. The definition here uses `sku` and `quantity`. The separate DuckDB walkthrough's registry includes a third `description` field. [Installation guide](../README.md#use-it-in-an-existing-dbt-project)

Run the following commands at the root of your project with the default package directory.

```sh
dbt deps
python3 dbt_packages/mpzf/scripts/generate_adso.py inventory --target snowflake
dbt ls --target snowflake --resource-type model --resource-type seed --resource-type snapshot \
  --output json --output-keys database schema alias name
```

Run the destination check against the same target. Resolve any collisions in `MPZF_DEV` before creating tables or building views.

```sh
dbt run-operation mpzf.mpzf_check_destinations --target snowflake
dbt run-operation mpzf.mpzf_create_registered --target snowflake --args '{name: inventory}'
dbt build --target snowflake --select tag:mpzf_adso_inventory
```

## Stage and publish one row

Run this SQL in the target database. The table must remain available across dbt connections. The unquoted table name is stored as `STG_INVENTORY_R1`. The quoted columns match the lowercase names expected by the loader.

```sql
create table MPZF_DEV.STG_INVENTORY_R1 as
select 1::number(19,0) as "_mpzf_row",
       'upsert'::varchar as "_mpzf_op",
       'SKU-1'::varchar as "sku",
       12::number(19,0) as "quantity";
```

For this example the producer's payload is the UTF-8 text `SKU-1,12` with a final line feed. The command supplies its SHA-256 digest. Use a new request ID and the digest of the new payload for subsequent deliveries. [Staging rules](adso-dbt-design.md#prepare-a-staging-relation)

```sh
dbt run-operation mpzf.mpzf_load --target snowflake \
  --args '{name: inventory, request_id: stock_1, sha256: "42c35b182e89700b52a459f6480cb117ba339cc3abee319b7877de92eb9cf663", stage_schema: MPZF_DEV, stage_identifier: STG_INVENTORY_R1}'
dbt run-operation mpzf.mpzf_request_status --target snowflake \
  --args '{name: inventory, request_id: stock_1}'
```

For a fresh ADSO, expect `Loaded`, one input row, a populated `loaded_at` and `ready_to_activate` set to `true`. If the request is waiting for an earlier delivery, check the queue before proceeding. [Recovery steps](adso-dbt-design.md#recover-an-interrupted-load)

```sh
dbt run-operation mpzf.mpzf_activate --target snowflake \
  --args '{name: inventory, request_id: stock_1}'
dbt show --target snowflake --limit 5 --inline "select * from {{ ref('inventory__active_view') }}"
dbt show --target snowflake --limit 5 --inline "select * from {{ ref('inventory__change_log_view') }}"
```

Expect checkpoint `inventory@1`, active quantity `12` for `SKU-1` and one `new` image with the same value. The active row and the image share the activation time. Repeating activation with `stock_1` returns the original receipt. [Read deltas](adso-dbt-design.md#consume-a-delta-safely) · [Run the full Snowflake suite](../tests/acceptance/README.md)
