# Load and activate order lines on DuckDB

Start with two order lines. Send two corrections for one line and delete the
other. You can see what reports return while the delivery is open, which
value wins, and what the next delta contains.

## Set up DuckDB

Run the commands from `examples/consumer` in a checkout of this repository.
Use Python 3.10+ on macOS or Linux. Start with a fresh `example.duckdb` for
the exact sequences shown here. To repeat the walkthrough from scratch,
choose a new file path in `MPZF_EXAMPLE_DATABASE`.

To set up the dbt version used in the acceptance runs, create a local Python
environment in this directory. Skip this step if the dbt 2 CLI is already
available on your path.

```sh
python3 -m venv .venv
. .venv/bin/activate
python -m pip install 'dbt==2.0.17'
```

Use `dbt show` for the queries below. The tested dbt 2.0.17 installation
used DuckDB 2.0.1. Older standalone DuckDB clients can reject the file format.

Install the local package and generate the models for the composite key
`order_id, line_no`. The profile uses DuckDB's existing `main` schema.

```sh
export MPZF_EXAMPLE_DATABASE="${MPZF_EXAMPLE_DATABASE:-$PWD/example.duckdb}"
dbt deps --profiles-dir .
python3 ../../scripts/generate_adso.py order_lines --profiles-dir .
dbt run-operation mpzf.mpzf_create_registered --profiles-dir . --args '{name: order_lines}'
dbt build --profiles-dir . --select tag:mpzf_adso_order_lines
```

The 1.1 example runs `mpzf_check_destinations` at the start of each build. It checks all enabled models, seeds and snapshots for aliases that could replace ADSO storage. To inspect the project separately, run `dbt run-operation mpzf.mpzf_check_destinations --profiles-dir .`. [Configure the hook in another project](../../README.md#check-destinations-before-a-build)

The build exposes the three durable tables through views. The example also
registers `inventory` with the single key `sku`. To create it, replace
`order_lines` with `inventory` in the last three commands. [Registry](dbt_project.yml) · [Reserved storage names](../../README.md#use-it-in-an-existing-dbt-project)

The Python command runs the native `mpzf.generate_adso` macro and installs the
bundle under the current project's `models/adsos/<name>/`. Pass
`--project-dir` to target another project, and use `--target`, `--profile`,
`--profiles-dir` or `--dbt` as needed. An identical bundle is a no-op.
For customized models, preview the bundle and merge changes in place so
dbt can resolve downstream references. [Upgrade instructions](../../README.md#upgrade-to-110)

To inspect the bundle without writing files, run the macro directly.

```sh
dbt run-operation mpzf.generate_adso --profiles-dir . --args '{name: order_lines}' --log-format text
```

It prints a single `MPZF_ADSO_BUNDLE` line carrying the JSON file bundle.

## Stage and activate example rows

The staging table is producer input. It has a stable, one-based `_mpzf_row`,
an `_mpzf_op` and the business columns. `mpzf_load` copies this sealed input
to the inbound queue and marks request `r1` as `Loaded`. Inspect the two
inbound rows before publishing them. [First staging model](models/staging/stg_order_lines_r1.sql)

```sh
dbt build --profiles-dir . --select stg_order_lines_r1
dbt run-operation mpzf.mpzf_load --profiles-dir . \
  --args '{name: order_lines, request_id: r1, sha256: "5e2290213f0263020305058affebf05319a2f4ac19e604d26a450e0f300ee233", stage_schema: main, stage_identifier: stg_order_lines_r1}'
dbt show --profiles-dir . --limit 5 --inline "select * from {{ ref('order_lines__inbound_view') }}"
dbt run-operation mpzf.mpzf_activate --profiles-dir . \
  --args '{name: order_lines, request_id: r1}'
dbt show --profiles-dir . --limit 5 --inline "select * from {{ ref('order_lines__active_view') }}"
```

The activation returns `order_lines@1`. Active now contains `(A, 1)` at
`100.00` and `(A, 2)` at `9.00`. Both rows have left inbound. The SHA-256
values in this walkthrough identify the two staging SQL files. In a pipeline,
use the digest of each immutable source payload. MPZF compares the digest
you supply with saved receipts and trusts the producer to identify the data.

## Write one logical load in packages

Start a second delivery using `delivery_42` as the shared request ID.
Package 1 repeats the initial two rows. Package 2 corrects line 1 twice and
deletes line 2. A delete supplies the key and a typed `NULL` for each
non-key column. [Second staging model](models/staging/stg_order_lines_r2.sql)

```sh
dbt build --profiles-dir . --select stg_order_lines_r2
dbt run-operation mpzf.mpzf_begin_load --profiles-dir . \
  --args '{name: order_lines, request_id: delivery_42}'
dbt run-operation mpzf.mpzf_append_load --profiles-dir . \
  --args '{name: order_lines, request_id: delivery_42, part: 1, sha256: "5e2290213f0263020305058affebf05319a2f4ac19e604d26a450e0f300ee233", stage_schema: main, stage_identifier: stg_order_lines_r1}'
dbt run-operation mpzf.mpzf_append_load --profiles-dir . \
  --args '{name: order_lines, request_id: delivery_42, part: 2, sha256: "ecf43bec5d78a0a1794d90905e7be357b80539a04a44ca81320165141a0eeb4f", stage_schema: main, stage_identifier: stg_order_lines_r2}'
dbt run-operation mpzf.mpzf_request_status --profiles-dir . \
  --args '{name: order_lines, request_id: delivery_42}'
dbt show --profiles-dir . --limit 5 --inline "select * from {{ ref('order_lines__inbound_view') }}"
dbt show --profiles-dir . --limit 5 --inline "select * from {{ ref('order_lines__active_view') }}"
```

Both stages number rows from one. Inbound assigns **one sequence of row
numbers across the delivery**. All five rows share the request ID `delivery_42`
and `_mpzf_seq = 2`. The greatest `_mpzf_row` for each
complete key wins, regardless of the order the query displays.

| Package | Stage row | Inbound row | Key | Operation | Amount |
| ---: | ---: | ---: | --- | --- | ---: |
| 1 | 1 | 1 | A, 1 | upsert | 100.00 |
| 1 | 2 | 2 | A, 2 | upsert | 9.00 |
| 2 | 1 | 3 | A, 1 | upsert | 115.00 |
| 2 | 2 | **4** | A, 1 | upsert | 125.00 |
| 2 | 3 | **5** | A, 2 | delete | `NULL` |

Status is `Writing`, `loaded_at` is null and activation is blocked. Reports
still show `100.00` and `9.00`. Close the delivery with the producer's
expected totals and check eligibility before activation.

```sh
dbt run-operation mpzf.mpzf_finish_load --profiles-dir . \
  --args '{name: order_lines, request_id: delivery_42, expected_parts: 2, expected_rows: 5}'
dbt run-operation mpzf.mpzf_request_status --profiles-dir . \
  --args '{name: order_lines, request_id: delivery_42}'
dbt run-operation mpzf.mpzf_activate --profiles-dir . \
  --args '{name: order_lines, request_id: delivery_42}'
dbt show --profiles-dir . --limit 5 --inline "select * from {{ ref('order_lines__active_view') }}"
```

Finish records `loaded_at` and changes the state to `Loaded`. The
`ready_to_activate` field becomes true when the request is first in the
ADSO's pending queue. Activation reports one update, one delete and three
images at `order_lines@2`. Only `(A, 1)` at `125.00` is active. The request
is `Activated` and its inbound rows are gone. [Recover a blocked delivery](../../docs/adso-dbt-design.md#recover-an-interrupted-load)

## Read the change log

Run the ordered query from the same directory.

```sh
dbt show --profiles-dir . --limit 5 --inline \
  "select * from {{ ref('order_lines__change_log_view') }} order by _mpzf_seq, _mpzf_row, _mpzf_part"
```

The following columns identify each image. All three images for sequence 2
also share one `_mpzf_activated_at` timestamp. `_mpzf_part` orders images
within a winning row. Package 2 produced both image positions `0` and `1`.

| `_mpzf_seq` | `_mpzf_row` | `_mpzf_part` | `_mpzf_image` | `order_id` | `line_no` | `amount` |
| ---: | ---: | ---: | --- | --- | ---: | ---: |
| 1 | 1 | 0 | new | A | 1 | 100.00 |
| 1 | 2 | 0 | new | A | 2 | 9.00 |
| 2 | 4 | 0 | before | A | 1 | 100.00 |
| 2 | 4 | 1 | after | A | 1 | 125.00 |
| 2 | 5 | 0 | delete | A | 2 | 9.00 |

The intermediate `115.00` never became active. The `delete` image contains
the previous `9.00`. To read just the second delivery, start after the first
checkpoint and finish at the checkpoint returned by the second activation.

```sh
dbt run-operation mpzf.mpzf_delta --profiles-dir . --log-format text --log-level info \
  --args '{name: order_lines, after: "order_lines@1", through: "order_lines@2"}'
```

Expect three `change` records and a final `checkpoint` record with cursor
`order_lines@2`. Once the destination has committed those changes, resume
after `order_lines@2`. With no further activations, the same database returns
just the checkpoint. The CLI logs every exported value. [SQL extraction and checkpoint rules](../../docs/adso-dbt-design.md#consume-a-delta-safely)

For the same three changes and a typed checkpoint row in a dbt model, follow the [1.1 SQL export example](../../docs/adso-dbt-design.md#export-a-fixed-interval-with-a-checkpoint). If a future delivery stalls in `Writing`, [resume it](../../docs/adso-dbt-design.md#recover-an-interrupted-load) or [cancel it](../../docs/adso-dbt-design.md#cancel-an-unfinished-delivery).

## Find the next request to activate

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
