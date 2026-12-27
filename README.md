# MPZF ADSOs for dbt

MPZF is a package for **dbt 2 on DuckDB and Snowflake**. It lets you load data in parts and publish all the changes together. If an update arrives in two files, you can load the first one while you wait for the second. Queries of the **active view** still return the last published records.

The rows you want to publish together for one dataset form a **request**. Each file in this example is one part of that request. When you **activate** the request, MPZF applies the changes in one transaction. An analyst, a dbt model or an external application can query the active view to get the updated records.

MPZF calls each managed dataset an **advanced DataStore Object (ADSO)**, a concept inspired by SAP. You define the columns and the key that identifies each record in `dbt_project.yml`. MPZF generates views for incoming rows, current records and change history.

**[Read the MPZF documentation](https://miguelelgallo.github.io/mpzf/)** · [DuckDB tutorial](https://miguelelgallo.github.io/mpzf/setup.html) · [Install](https://miguelelgallo.github.io/mpzf/install.html) · [Run from a scheduler](https://miguelelgallo.github.io/mpzf/pipeline.html) · [Build downstream models](https://miguelelgallo.github.io/mpzf/downstream.html) · [Monitor](https://miguelelgallo.github.io/mpzf/monitor.html) · [Recover a load](https://miguelelgallo.github.io/mpzf/recover.html) · [Reference](https://miguelelgallo.github.io/mpzf/reference.html)

[DuckDB command reference](examples/consumer/README.md) · [Install in an existing project](#use-it-in-an-existing-dbt-project) · [Run on Snowflake](docs/snowflake.md) · [See the verified results](docs/adso-verification.md)

**[Version 1.1.1](https://github.com/MiguelElGallo/mpzf/releases/tag/v1.1.1)** checks managed table layouts before loading and rechecks queued rows before publishing. If a correction disappears from the queue, activation stops and the last published value stays visible. [Upgrade an existing project](#upgrade-to-111) · [Verification results](docs/adso-verification.md#version-111)

## Watch the examples

| [Five questions for data engineers](docs/mpzf-five-questions/MPZF-five-questions.mp4?raw=true) | [Two files. One update.](docs/tutorial-animation/MPZF-two-files.mp4?raw=true) | [Data ingestion with DuckDB and dbt 2.0](https://youtu.be/8FKa6dzD8PI) |
| --- | --- | --- |
| [<img src="docs/mpzf-five-questions/poster.png" alt="Watch how MPZF checks a batch, publishes it, handles retries and tracks changes" width="280">](docs/mpzf-five-questions/MPZF-five-questions.mp4?raw=true) | [<img src="docs/tutorial-animation/poster.jpg" alt="Watch what happens to published records while the second file is late" width="280">](docs/tutorial-animation/MPZF-two-files.mp4?raw=true) | [<img src="https://i.ytimg.com/vi/8FKa6dzD8PI/maxresdefault.jpg" alt="Watch the DuckDB and dbt 2.0 data ingestion video on YouTube" width="280">](https://youtu.be/8FKa6dzD8PI) |
| [Download the narrated MP4](docs/mpzf-five-questions/MPZF-five-questions.mp4?raw=true) · 52 seconds · [English captions](docs/mpzf-five-questions/MPZF-five-questions.en.vtt?raw=true) | [Download the silent MP4](docs/tutorial-animation/MPZF-two-files.mp4?raw=true) · 72 seconds · [Follow the steps](docs/tutorial-animation/README.md) | [Watch on YouTube](https://youtu.be/8FKa6dzD8PI) |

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

Add the Git dependency to `packages.yml`. The bundled DuckDB example uses a [local package declaration](examples/consumer/packages.yml) so you can test the checkout directly.

```yaml
packages:
  - git: "https://github.com/MiguelElGallo/mpzf.git"
    revision: "v1.1.1"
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

For example, `inventory__active_view` is the generated view. If an unrelated model resolves to `inventory__active`, change its alias or destination schema first. Run the destination check before provisioning and building. [Enable the automatic check](#check-destinations-before-a-build) to catch new conflicts on future builds.

```sh
dbt run-operation mpzf.mpzf_check_destinations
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
2. For a single sealed staging relation, `mpzf_load` writes all rows and marks the request `Loaded` in one transaction. For a feed that arrives in packages, use `mpzf_begin_load`, repeat `mpzf_append_load`, then call `mpzf_finish_load` with the expected package and row counts. A successful finish moves the request from `Writing` to `Loaded`. Version 1.1 also lets you cancel an unfinished request.
3. The shared `_mpzf_requests` table stores one row per ADSO and request ID. Use `mpzf_request_status` to read its `state`, `loaded_at` and computed `ready_to_activate` flag. `mpzf_activate` also checks eligibility inside its transaction. An earlier open request blocks later activation for that ADSO. Successful activation updates active data, writes change images, clears that load's inbound rows and records its receipt.
4. Read the change log in sequence, row and image order. Save the returned checkpoint after processing the entire interval, including an interval with zero changes. For a fixed SQL export with a checkpoint, use `mpzf.mpzf_export_delta_sql`. For a live view, use `mpzf.mpzf_delta_sql`. The CLI `mpzf_delta` operation logs complete business values. [Checkpointed extraction](docs/adso-dbt-design.md#consume-a-delta-safely)

The warehouse supplies the timestamps. A correction gives its `before` and `after` images the same activation time. Sending the current value again preserves the active row's time. A delete records the removed value and the time it took effect in the change log. To read changes in order, use `_mpzf_seq`, `_mpzf_row`, then `_mpzf_part`. [Logical-load walkthrough](examples/consumer/README.md#write-one-logical-load-in-packages) · [Change-log query](examples/consumer/README.md#read-the-change-log)

## Check destinations before a build

To check automatically, put this hook first in the root project's `on-run-start` list in `dbt_project.yml`. The bundled example enables it. To inspect the project immediately, run `dbt run-operation mpzf.mpzf_check_destinations` with the same profile, target and variables as your build.

```yaml
on-run-start:
  - "{{ mpzf.mpzf_check_destinations() }}"
```

The hook checks the resolved destinations of enabled models, seeds and snapshots across the project, even outside the build selection. It compares aliases in the target database and schema with the reserved names, including case variants. It skips ephemeral models. An alias like `OLD_STOCK__ACTIVE` blocks a full refresh even if you have removed `old_stock` from the registry. Rename the alias or move the unrelated model to another schema. Restrict direct DDL and review custom SQL separately, since it can write to destinations outside dbt's graph. [Example project](examples/consumer/dbt_project.yml)

## Upgrade to 1.1.1

**From 1.1.0**, pin `v1.1.1` in each writer's `packages.yml` and run `dbt deps`. Keep your existing tables, generated views and request IDs. This patch requires no schema migration. If you compare CLI output as text, DuckDB fractions such as `.50` now include a leading zero (`0.50`). SQL column types stay the same.

**From earlier versions**, follow all five steps below.

1. Pause load and activation jobs that share the target schema. Upgrade all writers before using cancellation. Older clients may return a saved package receipt for a cancelled request.
2. Set the MPZF revision in each project's `packages.yml` to `v1.1.1` and run `dbt deps`. Use the existing target with the exact database and schema spelling from the catalog.
3. Run `dbt run-operation mpzf.mpzf_check_destinations` in each project. Resolve any conflicts. To repeat the check on future builds, [enable the hook](#check-destinations-before-a-build).
4. With the provisioning role, run `dbt run-operation mpzf.mpzf_create_registered --args '{name: inventory}'` for each registered ADSO, substituting its name. This adds nullable `cancelled_at` and `cancel_reason` columns to the shared request table. You can repeat provisioning after an interruption.
5. If upgrading from 0.1 or 0.2, complete the [additional view upgrade](#from-01-or-02) below. Run your build and verify the reports and queued requests before resuming the writers.

Existing generated models from 1.0.0 and 1.0.1 work without regeneration. Cancellation permanently removes the selected request's inbound rows and retires its ID. [When to cancel a request](docs/adso-dbt-design.md#cancel-an-unfinished-delivery)

### From 0.1 or 0.2

Follow steps 1–4 above. After provisioning each ADSO, regenerate its views and build them against the same target. Schedule these commands together because existing views defined with `SELECT *` can require rebuilding as soon as the physical tables gain a column. The provisioning role needs permission to alter the managed tables. The role that builds the change-log view also needs `SELECT` on the shared `_mpzf_requests` table.

```sh
python3 dbt_packages/mpzf/scripts/generate_adso.py order_lines
dbt build --select tag:mpzf_adso_order_lines
```

The generator updates the change-log SQL in an untouched older bundle. For customized files, keep the current models in place so downstream `ref()` calls resolve. Save a copy outside the model paths, preview the replacement with `dbt run-operation mpzf.generate_adso --args '{name: order_lines}' --log-format text`, merge the changes into the existing files, then run the build above. Rebuild downstream models that materialize the delta SQL before resuming the upgraded clients. Historical rows recover timestamps when their receipts establish the event time. An unknown time stays `NULL`. [Historical timestamp rules](docs/adso-dbt-design.md#row-timestamps)

## Reference and contributing

The [design and adapter plan](docs/adso-dbt-design.md) maps the five SAP sources to the implemented behavior. The [acceptance suite](tests/acceptance/README.md) includes reusable fixtures and expected results. See [Contributing](CONTRIBUTING.md) to reproduce an issue or test a change. MPZF uses the [MIT license](LICENSE).

## Independence and trademark notice

MPZF is an independent open-source project inspired by data warehousing concepts implemented in SAP software. MPZF has no affiliation with, sponsorship from or endorsement by SAP SE.

SAP is a trademark or registered trademark of SAP SE or its affiliates in Germany and other countries.
