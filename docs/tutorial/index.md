# Load in parts, publish atomically

MPZF is a dbt package for DuckDB and Snowflake that puts a **publish step** between ingestion and your downstream models. Batches land in a queue. Readers keep getting the last published version until you activate the next one, in a single transaction.

If you know write-audit-publish, this is that pattern with keyed upserts, deletes, retry receipts and an ordered change log.

```mermaid
flowchart LR
  A[Files, pages or<br/>landing tables] --> B[Your dbt<br/>staging model]
  B -->|load| C[Inbound<br/>queued rows]
  C -->|activate| D[Active<br/>one row per key]
  C -->|activate| E[Change log<br/>before and after images]
  D --> F[Marts, BI,<br/>applications]
  E --> G[History and<br/>incremental consumers]
```

## What it handles for you

| Pipeline problem | What MPZF does |
| --- | --- |
| Part 2 of 2 is late | Part 1 waits in the queue. Active doesn't change until you activate the whole request. |
| A task times out and the scheduler retries it | An accepted load returns its saved receipt. No rows are added twice. |
| A batch arrives incomplete | `mpzf_finish_load` fails unless parts and rows match the totals from your source. |
| One row in the batch is invalid | The whole load is rejected. No partial batch and no receipt. |
| A key appears several times in one batch | The last row in the order you supply wins. |
| The source sends deletes | An explicit `delete` removes the key and keeps its last values in the change log. |
| A downstream job needs only what changed | It reads ordered images after its saved checkpoint, deletes included. |

MPZF can't decide everything. You still own the key, the source order, the expected totals and the digest for each batch. [Design the loading contract](contract.md) before you connect a real feed.

## When to use it

| Your situation | Use |
| --- | --- |
| Each run reads one complete source, and rerunning the model is enough to recover | A dbt [incremental model](https://docs.getdbt.com/docs/build/incremental-models) |
| You want the history of a mutable table, sampled each time you run | A dbt [snapshot](https://docs.getdbt.com/docs/build/snapshots) |
| Several files or pages must become visible together, or consumers need every published change including deletes | **MPZF** |
| Append-only events with no updates or deletes | A plain append table |
| Continuous, low-latency streaming | A streaming tool. Each MPZF operation is a dbt command, so it fits batches and micro-batches. |

Weigh the [write cost and limits](contract.md#know-the-costs-and-limits) too. MPZF keeps every changed version and allows one writer at a time in a schema.

<a id="what-readers-see"></a>

## Which view do I query?

You register a dataset once in `dbt_project.yml`. MPZF generates three dbt views for it, which you use with `ref()` like any other model.

| View | Grain | Use it for |
| --- | --- | --- |
| `records__active_view` | One row per key | Marts, BI and applications |
| `records__inbound_view` | One row per queued input row | Audits before publishing |
| `records__change_log_view` | One row per change image | History, incremental models and exports |

## See it with a late file

The [tutorial](setup.md) publishes four records, then loads an update that arrives in two files. All the rows you publish together form a **request**, and each file is a **part** of it.

| Step | State | Queued rows | Active rows |
| --- | --- | ---: | ---: |
| Append `first.csv` | `Writing` | 2 | 4 |
| Append `second.csv` | `Writing` | 4 | 4 |
| Finish, with totals checked | `Loaded` | 4 | 4 |
| Activate | `Activated` | 0 | 3 |

The four input rows produce one update and one delete. One row was superseded by a later row for the same key and another repeated the published values. MPZF calls the publish step **activation**.

## Where to start

- **Evaluate it.** Run the [DuckDB tutorial](setup.md) on your laptop. It needs no warehouse account.
- **Add it to your project.** [Install MPZF](install.md) on DuckDB or Snowflake.
- **Put it in production.** [Run a load from your scheduler](pipeline.md), [build incremental models from the changes](downstream.md) and [monitor the queue](monitor.md).
- **Fix a failed run.** [Diagnose and recover a load](recover.md) before you retry with a new ID.
- **Look something up.** The [reference](reference.md) lists arguments, types, states and errors.
