# Consumer dbt project

This example installs the local `mpzf` package and registers two objects in
`dbt_project.yml`. `order_lines` uses the composite key `order_id, line_no`.
`inventory` uses the single key `sku`.

To set up the dbt version used in the acceptance runs, create a local Python
environment in this directory. Skip this step if the dbt 2 CLI is already
available on your path.

```sh
python3 -m venv .venv
. .venv/bin/activate
python -m pip install 'dbt==2.0.17'
```

From this directory, with dbt 2 and Python 3.10+ on macOS or Linux:

```sh
export MPZF_EXAMPLE_DATABASE="$PWD/example.duckdb"
dbt deps --profiles-dir .
python3 ../../scripts/generate_adso.py order_lines --profiles-dir .
dbt run-operation mpzf_create_registered --profiles-dir . --args '{name: order_lines}'
dbt build --profiles-dir . --select tag:mpzf_adso_order_lines
```

Generate and build the second object by replacing `order_lines` with
`inventory` in the last three commands. The generated object directory
contains three view models and a YAML file declaring all three sources
and model descriptions. dbt builds views over the physical tables, so
rebuilding the views preserves the inbound queue, active rows and change log.
Custom aliases may use other names. ADSO table names and package metadata
names are reserved across schemas, including case variants.

The Python command runs the native `generate_adso` macro and installs the
bundle under the current project's `models/adsos/<name>/`. Pass
`--project-dir` to target another project, and use `--target`, `--profile`,
`--profiles-dir` or `--dbt` as needed. An identical bundle is a no-op.
For an untouched 0.1 or 0.2 bundle, rerunning the generator updates just
the change-log SQL. When files contain custom edits, move the existing
directory outside the project's model paths, regenerate, and merge your edits. Keep
`models` in the consumer's `model-paths`.

To inspect the bundle without writing files, run the macro directly.

```sh
dbt run-operation generate_adso --profiles-dir . --args '{name: order_lines}'
```

It prints a single `MPZF_ADSO_BUNDLE` line carrying the JSON file bundle.
Generation reads the registry and writes project files without provisioning
database objects. The separate `mpzf_create_registered` operation provisions
the physical tables from the same registry entry. The example uses an empty
local DuckDB database so all three views start empty.

## Stage and activate example rows

After provisioning and building `order_lines`, build the two-row staging
fixture, load it into the queue, then activate it.

```sh
dbt build --profiles-dir . --select stg_order_lines_r1
dbt run-operation mpzf_load --profiles-dir . \
  --args '{name: order_lines, request_id: r1, sha256: "5e2290213f0263020305058affebf05319a2f4ac19e604d26a450e0f300ee233", stage_schema: main, stage_identifier: stg_order_lines_r1}'
dbt run-operation mpzf_activate --profiles-dir . \
  --args '{name: order_lines, request_id: r1}'
dbt show --profiles-dir . --select order_lines__active_view --limit 5
```

The example SHA-256 identifies the fixed fixture. In a real load, use the
digest of the immutable source payload.

## Write one logical load in packages

After building the staging model above, try this in the same project. Use
`delivery_42` as the request ID for every package in the delivery. Keep
each package's staging relation immutable during its append.

```sh
dbt run-operation mpzf_begin_load --profiles-dir . \
  --args '{name: order_lines, request_id: delivery_42}'
dbt run-operation mpzf_append_load --profiles-dir . \
  --args '{name: order_lines, request_id: delivery_42, part: 1, sha256: "5e2290213f0263020305058affebf05319a2f4ac19e604d26a450e0f300ee233", stage_schema: main, stage_identifier: stg_order_lines_r1}'
dbt run-operation mpzf_request_status --profiles-dir . \
  --args '{name: order_lines, request_id: delivery_42}'
```

Both inbound rows now have `_mpzf_request_id = 'delivery_42'`. Status is
`Writing`, `loaded_at` is null, and activation is blocked. For a second
package use `part: 2` with its own stage and digest. Each package numbers
its input rows from one. The package writer assigns consecutive row
numbers within the full load.

The example delivery contains one package with two rows. Close it once
the producer has sent the whole delivery.

```sh
dbt run-operation mpzf_finish_load --profiles-dir . \
  --args '{name: order_lines, request_id: delivery_42, expected_parts: 1, expected_rows: 2}'
dbt run-operation mpzf_request_status --profiles-dir . \
  --args '{name: order_lines, request_id: delivery_42}'
dbt run-operation mpzf_activate --profiles-dir . \
  --args '{name: order_lines, request_id: delivery_42}'
```

Finish records `loaded_at` and changes the state to `Loaded`. The
`ready_to_activate` field becomes true when the request is first in the
ADSO's pending queue. After activation its state is `Activated`. An
empty delivery can be finished with zero packages and zero rows.

An activation job can discover the eligible request directly in the ADSO's
database and schema. This query returns one request or zero rows. It first
finds the oldest pending request so a later delivery cannot pass one that
is still being written.

```sql
select request_id, seq, loaded_at
from (
    select request_id, seq, state, loaded_at,
           row_number() over (order by seq) as position_in_queue
    from "_mpzf_requests"
    where object_name = 'order_lines' and state in ('Writing', 'Loaded')
) pending
where position_in_queue = 1 and state = 'Loaded'
```

## Read the change log

Use the generated model in a downstream dbt query. The activation time is
shared by all images for one request. The input ordinal and image position
put an update's `before` and `after` in order.

```sql
select "_mpzf_seq", "_mpzf_row", "_mpzf_part", "_mpzf_image",
       "order_id", "line_no", "amount", "_mpzf_activated_at"
from {{ ref('order_lines__change_log_view') }}
order by "_mpzf_seq", "_mpzf_row", "_mpzf_part"
```
