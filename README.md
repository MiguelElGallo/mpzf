# MPZF ADSOs for dbt

MPZF brings SAP-inspired advanced DataStore Objects (ADSOs) to dbt on DuckDB and Snowflake. Define an ADSO once in `dbt_project.yml`, then generate its inbound, active and change-log models by name. Each object has its own business key, durable tables and activation history.

## Generate your first ADSO

The example project registers `order_lines` with the composite key `order_id, line_no`, and `inventory` with the key `sku`. With the dbt 2 CLI and Python 3.10+ on macOS or Linux, run these commands from this repository.

```sh
cd examples/consumer
export MPZF_EXAMPLE_DATABASE="$PWD/example.duckdb"
dbt deps --profiles-dir .
python3 ../../scripts/generate_adso.py order_lines --profiles-dir .
dbt run-operation mpzf_create_registered --profiles-dir . --args '{name: order_lines}'
dbt build --profiles-dir . --select tag:mpzf_adso_order_lines
```

The generation command writes four files under `models/adsos/order_lines/`.

| File | What it exposes |
| --- | --- |
| `order_lines__inbound_view.sql` | Rows awaiting activation, with `_mpzf_received_at` for the package that delivered each row |
| `order_lines__active_view.sql` | The current row for each business key, with `_mpzf_last_changed_at` for its last effective change |
| `order_lines__change_log_view.sql` | Change images with sequence, input row, image position and the request's `_mpzf_activated_at` |
| `_adso.yml` | The three physical sources, their identifiers and the generated model descriptions |

Use `{{ ref('order_lines__active_view') }}` in downstream models. To add another ADSO, register its name, columns and key in `vars.mpzf_adsos` and use its name in the same commands. See the [four generated example files](examples/generated/order_lines), [example registry](examples/consumer/dbt_project.yml) and [load, activate and query walkthrough](examples/consumer/README.md).

## Use it in an existing dbt project

Add the Git package pinned to the v1.0.0 tag in your `packages.yml`, then run `dbt deps` from your project. [GitHub repository](https://github.com/MiguelElGallo/mpzf) · [v1.0.0 release](https://github.com/MiguelElGallo/mpzf/releases/tag/v1.0.0)

```yaml
packages:
  - git: "https://github.com/MiguelElGallo/mpzf.git"
    revision: "v1.0.0"
```

Keep `models` in your project's `model-paths`. For example, an inventory ADSO needs this entry in your `dbt_project.yml`.

```yaml
vars:
  mpzf_adsos:
    inventory:
      primary_key: [sku]
      columns:
        - {name: sku, type: text}
        - {name: quantity, type: int64}
```

From that project, run `python3 dbt_packages/mpzf/scripts/generate_adso.py inventory`. If your project sets `packages-install-path`, use that directory in place of `dbt_packages`. Select a DuckDB or Snowflake target in your dbt profile. The example project installs from a local checkout. [Local package declaration](examples/consumer/packages.yml)

## Call the generator macro directly

```sh
dbt run-operation generate_adso --profiles-dir . --args '{name: order_lines}'
```

The Jinja macro renders the four files and prints a JSON bundle. The Python command above calls that macro and writes the bundle into the consumer project so dbt can discover it during parsing. An identical second generation succeeds without changing the files. If the destination contains edits, the writer keeps them and reports the conflict. [Jinja generator](macros/generation/generate_adso.sql) · [File writer](scripts/generate_adso.py)

## Load, activate and consume deltas

1. Give each logical load a `request_id`. Every inbound row in that load carries the same `_mpzf_request_id` and `_mpzf_seq`. The row's `_mpzf_row` distinguishes it within the load. IDs are scoped to one ADSO.
2. For a single sealed staging relation, `mpzf_load` writes all rows and marks the request `Loaded` in one transaction. For a feed that arrives in packages, use `mpzf_begin_load`, repeat `mpzf_append_load`, then call `mpzf_finish_load` with the expected package and row counts. The request remains `Writing` until finish succeeds.
3. The shared `_mpzf_requests` table stores one row per ADSO and request ID. Use `mpzf_request_status` to read its `state`, `loaded_at` and computed `ready_to_activate` flag. `mpzf_activate` also checks eligibility inside its transaction. An earlier open request blocks later activation for that ADSO. Successful activation updates active data, writes change images, clears that load's inbound rows and records its receipt.
4. `mpzf_delta` exports an ordered interval, for example `--args '{name: order_lines, after: "order_lines@0", through: "order_lines@1"}'`. Consumers can save the returned checkpoint to resume.

The warehouse supplies the timestamps. A correction gives its `before` and `after` images the same activation time. Sending the current value again preserves the active row's time. A delete records the removed value and the time it took effect in the change log. To read changes in order, use `_mpzf_seq`, `_mpzf_row`, then `_mpzf_part`. [Logical-load walkthrough](examples/consumer/README.md#write-one-logical-load-in-packages) · [Change-log query](examples/consumer/README.md#read-the-change-log)

## Upgrade an existing ADSO to 1.0.0

Pause older load and activation clients, install the new package in each project with `dbt deps`, then run these commands per ADSO. Schedule the commands together because existing views defined with `SELECT *` can require rebuilding as soon as the physical tables gain a column. The provisioning role needs permission to alter the managed tables. The role that builds the change-log view also needs `SELECT` on the shared `_mpzf_requests` table.

```sh
dbt run-operation mpzf_create_registered --args '{name: order_lines}'
python3 dbt_packages/mpzf/scripts/generate_adso.py order_lines
dbt build --select tag:mpzf_adso_order_lines
```

The generator updates the change-log SQL in an untouched older bundle. If you customized the files, move the directory outside the project's model paths, regenerate, and merge your edits. Rebuild any downstream models that materialize the delta SQL, then resume the upgraded clients. Historical rows recover timestamps when their receipts establish the event time. An unknown time stays `NULL`. [Historical timestamp rules](docs/adso-dbt-design.md#row-timestamps)

The [design and adapter plan](docs/adso-dbt-design.md) maps the five SAP sources to the implemented behavior and lists the prerequisites for additional dbt adapters. The [verification report](docs/adso-verification.md) records the warehouse runs and expert reviews. The [acceptance suite](tests/acceptance/README.md) includes reusable fixtures and expected results.
