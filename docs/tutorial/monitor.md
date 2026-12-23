# Monitor loads and freshness

MPZF records every request in `_mpzf_requests`, in the same schema as your data. Query it to find stuck loads, late data and unexpected volumes. These examples were tested on DuckDB and use the lab profile. On Snowflake, quote the table names.

## Find a blocked queue

A request left in `Writing` or `Loaded` blocks every later request for its dataset. Other datasets continue.

```sh
dbt show --profiles-dir . --inline \
  "select o.object_name, o.checkpoint, o.last_load_seq,
          count(r.seq) as pending, min(r.started_at) as oldest_started_at
   from _mpzf_objects o
   left join _mpzf_requests r
     on r.object_name = o.object_name and r.state in ('Writing', 'Loaded')
   group by o.object_name, o.checkpoint, o.last_load_seq
   order by o.object_name"
```

`pending` should return to 0 after each run. A `checkpoint` below `last_load_seq` with nothing pending is normal after a cancellation.

Turn this into a dbt test. MPZF already declares the request table as a source, so you can use it from your project.

```sh
mkdir -p tests
cat > tests/records_queue_is_moving.sql <<'SQL'
{{ config(severity='warn') }}

select request_id, seq, state, started_at
from {{ source('mpzf_request_catalog', 'requests') }}
where object_name = 'records'
  and state in ('Writing', 'Loaded')
  and started_at < current_timestamp - interval '{{ var("max_pending_hours", 2) }} hours'
SQL
dbt test --profiles-dir . --select records_queue_is_moving
```

Run it on its own schedule. If it runs only at the end of the loading job, a job that stops halfway never reaches it. Set the limit above your longest normal wait between parts. Use `severity='error'` if the test should fail the job.

When it fires, [find the blocker and decide what to do](recover.md#find-the-blocker).

## Measure freshness

Use the time of the last activation.

```sh
dbt show --profiles-dir . --inline \
  "select object_name, max(activated_at) as last_published_at
   from _mpzf_requests where state = 'Activated' group by object_name"
```

Don't use `max(_mpzf_last_changed_at)` from the active view. It doesn't move when a batch arrives on time but changes nothing, so a healthy feed can look late.

This is warehouse time. To measure how far behind the source you are, compare it with a source timestamp that you load as a column.

## Review what each load changed

```sh
dbt show --profiles-dir . --limit 20 --inline \
  "select seq, request_id, input_rows, inserted_keys, updated_keys, deleted_keys,
          loaded_at, activated_at
   from _mpzf_requests
   where object_name = 'records' and state = 'Activated' order by seq desc"
```

| Signal | What it can mean |
| --- | --- |
| `deleted_keys` jumps | A partial extract was treated as complete. [Check how deletes are derived](contract.md#when-a-full-extract-can-delete-data). |
| `input_rows` is normal but nothing changed | The same delivery arrived again under a new ID |
| `updated_keys` is close to `input_rows` on every load | A column changes on every row, such as an extract timestamp. Each one writes two images. |
| A long gap between `loaded_at` and `activated_at` | Activation is waiting for an earlier request or for the scheduler |

## Track consumer lag

Compare the dataset's checkpoint with the position each consumer has saved. This query checks the [incremental model](downstream.md#update-a-table-incrementally).

```sh
dbt show --profiles-dir . --inline \
  "select o.checkpoint as published,
          (select max(last_seq) from {{ ref('records_replica') }}) as applied
   from _mpzf_objects o where o.object_name = 'records'"
```

`applied` can stay behind `published` without a problem, because a request with no changes writes nothing to the log. To check for real lag, compare `applied` with `max(_mpzf_seq)` in the change log view. An external consumer that saves the exported cursor doesn't have this gap.

## Plan storage

Activation clears the inbound rows, so that table stays small. The change log grows with every change, and MPZF has no operation to trim it. Request receipts are also kept.

Estimate growth as one row per insert or delete and two per update. Track the table size from the start. Before you archive or delete history yourself, check that every consumer has read past it, that nothing rebuilds from it and that your retention policy allows it. The change log keeps the values of deleted records, so include it when you handle personal data requests.
