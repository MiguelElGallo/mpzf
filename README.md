# MPZF ADSOs for dbt

MPZF brings SAP-inspired advanced DataStore Objects (ADSOs) to **dbt 2 on DuckDB and Snowflake**. Define a business key and columns once in `dbt_project.yml`. Generate the dbt models by name, load the data in one or more packages, then activate the complete delivery in one transaction.

For example, a report shows an order line at **100.00** while corrections to **115.00** and **125.00** arrive. Activation publishes **125.00** and records `before 100.00` and `after 125.00`. A downstream consumer can read just the changes since its last checkpoint.

[Try the DuckDB walkthrough](examples/consumer/README.md) · [Install in an existing project](#use-it-in-an-existing-dbt-project) · [Run on Snowflake](docs/snowflake.md) · [See the verified results](docs/adso-verification.md)

## Generate your first ADSO

From a checkout, use the dbt 2 CLI and Python 3.10+ on macOS or Linux. The example uses a local DuckDB file and the composite key `order_id, line_no`. [Set up the CLI](examples/consumer/README.md#set-up-duckdb)

```sh
cd examples/consumer
export MPZF_EXAMPLE_DATABASE="${MPZF_EXAMPLE_DATABASE:-$PWD/example.duckdb}"
dbt deps --profiles-dir .
python3 ../../scripts/generate_adso.py order_lines --profiles-dir .
dbt run-operation mpzf.mpzf_create_registered --profiles-dir . --args '{name: order_lines}'
dbt build --profiles-dir . --select tag:mpzf_adso_order_lines
```

The Python command writes four files under `models/adsos/order_lines/`. Provisioning creates durable storage. The build creates three views, initially empty on a fresh database. [Load and activate the first two rows](examples/consumer/README.md#stage-and-activate-example-rows)

| File | What it exposes |
| --- | --- |
| `order_lines__inbound_view.sql` | Rows awaiting activation, with `_mpzf_received_at` for the package that delivered each row |
| `order_lines__active_view.sql` | The current row for each business key, with `_mpzf_last_changed_at` for its last effective change |
| `order_lines__change_log_view.sql` | Change images with sequence, input row, image position and the request's `_mpzf_activated_at` |
| `_adso.yml` | The three physical sources, their identifiers and the generated model descriptions |

Use `{{ ref('order_lines__active_view') }}` in downstream models. To add another ADSO, register its name, columns and key in `vars.mpzf_adsos` and use its name in the same commands. [Generated files](examples/generated/order_lines) · [Two-object registry](examples/consumer/dbt_project.yml)

## Use it in an existing dbt project

Choose a dbt CLI target with an existing schema. Use the same target throughout. For DuckDB, use a persistent file with `schema: main` or the exact catalog spelling of a custom schema. For Snowflake, check the [profile and permissions](docs/snowflake.md).

**Reserve the storage names before building.** Keep other models, aliases, seeds and snapshots away from `<name>__inbound`, `<name>__active`, `<name>__change_log`, `_mpzf_guard`, `_mpzf_objects`, `_mpzf_requests` and `_mpzf_request_parts`, including case variants. MPZF checks its generated views. An unrelated dbt model with a conflicting destination can replace a populated table. Prefer a dedicated schema and restrict table ownership to the provisioning role where possible.

Add the Git dependency to `packages.yml`. The example in this checkout uses a local path. [v1.0.1 release](https://github.com/MiguelElGallo/mpzf/releases/tag/v1.0.1) · [Local package declaration](examples/consumer/packages.yml)

```yaml
packages:
  - git: "https://github.com/MiguelElGallo/mpzf.git"
    revision: "v1.0.1"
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

From the project root, install the package and generate the files. If your project sets `packages-install-path`, use that directory in place of `dbt_packages`. Inspect the destinations dbt resolves for your project before provisioning or building.

```sh
dbt deps
python3 dbt_packages/mpzf/scripts/generate_adso.py inventory
dbt ls --resource-type model --resource-type seed --resource-type snapshot \
  --output json --output-keys database schema alias name
```

Check each `alias` in the target database and schema against the reserved names above. For example, `inventory__active_view` is the generated view. If an unrelated model resolves to `inventory__active`, change its alias or destination schema first. Repeat this check when adding models or changing aliases. Then provision the tables and build the views.

```sh
dbt run-operation mpzf.mpzf_create_registered --args '{name: inventory}'
dbt build --select tag:mpzf_adso_inventory
dbt show --limit 5 --inline "select * from {{ ref('inventory__active_view') }}"
```

An empty result is expected before the first activation. Use `{{ ref('inventory__active_view') }}` to report on current stock. Provisioning again checks the registered definition. To change the key or column layout, plan a migration to a new ADSO. [Types and staging rules](docs/adso-dbt-design.md#prepare-a-staging-relation)

## Call the generator macro directly

```sh
dbt run-operation mpzf.generate_adso --args '{name: inventory}' --log-format text
```

The Jinja macro prints one `MPZF_ADSO_BUNDLE` JSON line. The Python writer calls `mpzf.generate_adso` by its qualified name and installs the bundle so dbt can discover it during parsing. Repeating generation with identical files is safe. If the destination contains edits, the writer keeps them and reports the conflict. [Jinja generator](macros/generation/generate_adso.sql) · [File writer](scripts/generate_adso.py)

## Load, activate and consume deltas

1. Give each logical load a `request_id`. Every inbound row in that load carries the same `_mpzf_request_id` and `_mpzf_seq`. The row's `_mpzf_row` distinguishes it within the load. IDs are scoped to one ADSO.
2. For a single sealed staging relation, `mpzf_load` writes all rows and marks the request `Loaded` in one transaction. For a feed that arrives in packages, use `mpzf_begin_load`, repeat `mpzf_append_load`, then call `mpzf_finish_load` with the expected package and row counts. The request remains `Writing` until finish succeeds.
3. The shared `_mpzf_requests` table stores one row per ADSO and request ID. Use `mpzf_request_status` to read its `state`, `loaded_at` and computed `ready_to_activate` flag. `mpzf_activate` also checks eligibility inside its transaction. An earlier open request blocks later activation for that ADSO. Successful activation updates active data, writes change images, clears that load's inbound rows and records its receipt.
4. Read the change log in sequence, row and image order. Save a committed checkpoint after processing the entire interval, including an interval with zero changes. The CLI `mpzf_delta` operation logs complete business values. For in-warehouse consumption, use `mpzf.mpzf_delta_sql`. [Checkpointed extraction](docs/adso-dbt-design.md#consume-a-delta-safely)

The warehouse supplies the timestamps. A correction gives its `before` and `after` images the same activation time. Sending the current value again preserves the active row's time. A delete records the removed value and the time it took effect in the change log. To read changes in order, use `_mpzf_seq`, `_mpzf_row`, then `_mpzf_part`. [Logical-load walkthrough](examples/consumer/README.md#write-one-logical-load-in-packages) · [Change-log query](examples/consumer/README.md#read-the-change-log)

## Upgrade to 1.0.1

### From 1.0.0

Set the MPZF revision in `packages.yml` to `v1.0.1` and run `dbt deps` in each project. Existing generated models and warehouse storage are compatible with 1.0.1.

### From 0.1 or 0.2

Pause older load and activation clients. Set the MPZF revision in `packages.yml` to `v1.0.1`, run `dbt deps` in each project, and run these commands per ADSO against its existing target. Schedule the commands together because existing views defined with `SELECT *` can require rebuilding as soon as the physical tables gain a column. The provisioning role needs permission to alter the managed tables. The role that builds the change-log view also needs `SELECT` on the shared `_mpzf_requests` table.

```sh
dbt run-operation mpzf.mpzf_create_registered --args '{name: order_lines}'
python3 dbt_packages/mpzf/scripts/generate_adso.py order_lines
dbt build --select tag:mpzf_adso_order_lines
```

The generator updates the change-log SQL in an untouched older bundle. For customized files, keep the current models in place so downstream `ref()` calls resolve. Save a copy outside the model paths, preview the replacement with `dbt run-operation mpzf.generate_adso --args '{name: order_lines}' --log-format text`, merge the changes into the existing files, then run the build above. Rebuild downstream models that materialize the delta SQL before resuming the upgraded clients. Historical rows recover timestamps when their receipts establish the event time. An unknown time stays `NULL`. [Historical timestamp rules](docs/adso-dbt-design.md#row-timestamps)

## Reference and contributing

The [design and adapter plan](docs/adso-dbt-design.md) maps the five SAP sources to the implemented behavior. The [acceptance suite](tests/acceptance/README.md) includes reusable fixtures and expected results. See [Contributing](CONTRIBUTING.md) to reproduce an issue or test a change. MPZF uses the [MIT license](LICENSE).
