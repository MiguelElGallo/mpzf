# Install MPZF in a dbt project

Add MPZF to an existing dbt 2 project on DuckDB or Snowflake. To try it in a throwaway project first, use the [DuckDB tutorial](setup.md).

You need the dbt 2 CLI, Python 3.10 or newer on macOS or Linux, and a target schema that already exists.

## Add the package

Pin the release in `packages.yml`.

```yaml
packages:
  - git: "https://github.com/MiguelElGallo/mpzf.git"
    revision: "v1.1.0"
```

Register a dataset and the destination check in `dbt_project.yml`. This example holds one stock level per warehouse and SKU.

```yaml
on-run-start:
  - "{{ mpzf.mpzf_check_destinations() }}"

vars:
  mpzf_adsos:
    inventory:
      primary_key: [warehouse_id, sku]
      columns:
        - {name: warehouse_id, type: text}
        - {name: sku, type: text}
        - {name: quantity, type: int64}
        - {name: unit_cost, type: 'decimal(12,2)', nullable: true}
```

[Choose the key](contract.md#choose-what-must-survive) carefully. You can't change it, or any column, once the dataset exists. See [how to change a schema](#change-a-schema-later) for the alternative. MPZF calls a managed dataset an **ADSO**, short for advanced DataStore Object.

## Check your target

MPZF creates its tables in the **target schema of your profile**, even if your project sends models to custom schemas. Each environment therefore has its own queue, data and checkpoints. Provision each one separately.

=== "DuckDB"

    Use a file path in the profile. An in-memory database disappears between dbt commands. The schema is usually `main`.

    ```yaml
    my_project:
      target: dev
      outputs:
        dev:
          type: duckdb
          path: warehouse.duckdb
          schema: main
          threads: 1
    ```

=== "Snowflake"

    Write `database` and `schema` exactly as Snowflake stores them. That usually means uppercase. The schema must already exist.

    New dbt sessions must have `QUOTED_IDENTIFIERS_IGNORE_CASE` set to `FALSE`. MPZF refuses to write otherwise. Check the value that dbt's user inherits.

    ```sql
    show parameters like 'QUOTED_IDENTIFIERS_IGNORE_CASE' in session;
    ```

    **Quote column names in your SQL.** MPZF creates lowercase columns, so `select quantity` fails on Snowflake and `select "quantity"` works. The staging table needs quoted lowercase names too.

    For grants, see [Snowflake roles](#snowflake-roles).

Keep other models, seeds and snapshots away from the names MPZF reserves in that schema. These are `<name>__inbound`, `<name>__active`, `<name>__change_log` and the four `_mpzf_*` tables. The hook you added stops a run when one of your aliases would replace them.

## Generate, provision and build

```sh
dbt deps
python3 dbt_packages/mpzf/scripts/generate_adso.py inventory
dbt run-operation mpzf.mpzf_check_destinations
dbt run-operation mpzf.mpzf_create_registered --args '{name: inventory}'
dbt build --select tag:mpzf_adso_inventory
```

| Command | What it does | When to run it |
| --- | --- | --- |
| `generate_adso.py` | Writes three models and a YAML file to `models/adsos/inventory/`. Existing edits are kept and reported. | Once per dataset. **Commit the files.** |
| `mpzf_create_registered` | Creates the physical tables. On an existing dataset it checks that the definition still matches. | On each deployment, for each environment. |
| `dbt build` | Creates the three views. It never rebuilds the stored data, even with `--full-refresh`. | As part of your normal build. |

Pass `--target`, `--profiles-dir` or `--project-dir` to the Python script when you use them with dbt.

## Map your source to a stage

Write a dbt model that returns the registered columns plus `_mpzf_row` and `_mpzf_op`. Materialize it as a table so its rows stay fixed while MPZF reads them.

=== "DuckDB"

    ```sql
    {{ config(materialized='table') }}

    select
        row_number() over (order by source_offset) as _mpzf_row,
        case when is_deleted then 'delete' else 'upsert' end as _mpzf_op,
        warehouse_id::varchar as warehouse_id,
        sku::varchar as sku,
        case when not is_deleted then quantity::bigint end as quantity,
        case when not is_deleted then unit_cost::decimal(12,2) end as unit_cost
    from {{ source('erp', 'stock_changes') }}
    where batch_id = '{{ var("batch_id") }}'
    ```

=== "Snowflake"

    ```sql
    {{ config(materialized='table') }}

    select
        row_number() over (order by source_offset) as "_mpzf_row",
        case when is_deleted then 'delete' else 'upsert' end as "_mpzf_op",
        warehouse_id::varchar as "warehouse_id",
        sku::varchar as "sku",
        case when not is_deleted then quantity::number(19,0) end as "quantity",
        case when not is_deleted then unit_cost::number(12,2) end as "unit_cost"
    from {{ source('erp', 'stock_changes') }}
    where batch_id = '{{ var("batch_id") }}'
    ```

Three details matter here.

- **Order by something unique** in the source, such as an offset or log position. MPZF uses that order to pick the winning row.
- **Validate before you cast.** A cast can round `7.9` to `8` without an error.
- **Null every non-key column on a delete.** MPZF rejects a delete that carries values.

See the [staging rules](reference.md#staging-columns) for types on each adapter. Then [run the load from your scheduler](pipeline.md).

## Snowflake roles

One role can do everything in a development schema. In production, separate the role that owns the tables from the roles that load and read. Every role also needs `USAGE` on its warehouse, database and schemas.

| Job | Privileges |
| --- | --- |
| Provision and upgrade | `CREATE TABLE` on the schema and ownership of the MPZF tables |
| Build the views | `CREATE VIEW` on the schema, plus `SELECT` on the three dataset tables and `"_mpzf_requests"` |
| Load and activate | `SELECT` on the stage and all MPZF tables, plus the writes below |
| Read | `SELECT` on the published views |
| Export changes | `SELECT` on the change log table, `"_mpzf_objects"` and `"_mpzf_requests"` |

The loading role needs these write privileges.

| Table | Privileges |
| --- | --- |
| `"_mpzf_guard"`, `"_mpzf_objects"` | `UPDATE` |
| `"_mpzf_requests"` | `INSERT`, `UPDATE` |
| `"_mpzf_request_parts"`, `"inventory__change_log"` | `INSERT` |
| `"inventory__inbound"`, `"inventory__active"` | `INSERT`, `DELETE` |

The [Snowflake walkthrough](https://github.com/MiguelElGallo/mpzf/blob/main/docs/snowflake.md) loads one row from start to finish with these settings.

## Change a schema later

MPZF rejects a changed definition with `incompatible definition for inventory`. To add a column, change a type or change the key, create a new dataset and backfill it.

1. Pause the jobs that write to `inventory`. Activate or cancel everything still in its queue.
2. Register `inventory_v2` with the new columns. Generate, provision and build it as above.
3. Stage the current rows and load them as the first request.
4. Compare counts and values, then point downstream models and the loading job at the new dataset.

This stage copies the active rows and adds a `bin_code` column. It works on both adapters.

```sql
{{ config(materialized='table') }}

select
    row_number() over (order by "warehouse_id", "sku") as "_mpzf_row",
    cast('upsert' as varchar) as "_mpzf_op",
    "warehouse_id", "sku", "quantity", "unit_cost",
    cast(null as varchar) as "bin_code"
from {{ ref('inventory__active_view') }}
```

The new dataset starts its own change log and checkpoints. Keep the old one for as long as you need its history, and reset any consumer that stored a cursor such as `inventory@42`.

[Next · Run a load from your scheduler](pipeline.md)
