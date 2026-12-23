# Build models from published changes

Pick the pattern that matches what the consumer needs.

| Consumer needs | Read | Pattern |
| --- | --- | --- |
| Current state | Active view | [A normal `ref()`](#read-the-current-state) |
| Every published version with validity dates | Change log view | [SCD type 2 view](#build-an-scd-type-2-history) |
| A large table kept up to date without full rebuilds | Change log view | [Incremental model with deletes](#update-a-table-incrementally) |
| Changes delivered to another system | Export macro | [Fixed interval with a checkpoint](#export-to-another-system) |

The examples use the `records` dataset. To follow along, finish the [scheduler guide](pipeline.md#try-it-in-the-lab) first, so your lab database is at `records@2`. They were tested on DuckDB. On Snowflake, quote every MPZF column, for example `"_mpzf_seq"` and `"status"`.

## Read the current state

```sql
select source_id, record_id, status
from {{ ref('records__active_view') }}
```

A downstream **view** sees each activation at once. A downstream **table** changes when dbt rebuilds it, so schedule the build after `mpzf_activate`. [See the timing side by side](contract.md#when-does-a-query-see-an-update).

## Build an SCD type 2 history

The change log already holds each published version, so you don't need a snapshot. Each activation writes at most one new version per key. The next version, or a delete, closes the previous one.

```sh
cat > models/records_history.sql <<'SQL'
with versions as (
    select
        source_id, record_id, revision, status, _mpzf_image,
        _mpzf_activated_at as valid_from,
        lead(_mpzf_activated_at) over (
            partition by source_id, record_id order by _mpzf_seq
        ) as valid_to
    from {{ ref('records__change_log_view') }}
    where _mpzf_image <> 'before'
)

select
    source_id, record_id, revision, status,
    valid_from, valid_to,
    valid_to is null as is_current
from versions
where _mpzf_image <> 'delete'
SQL
dbt build --profiles-dir . --select records_history &&
dbt show --profiles-dir . --inline \
  "select source_id, record_id, status, is_current
   from {{ ref('records_history') }} order by source_id, record_id, valid_from"
```

| source_id | record_id | status | is_current |
| --- | --- | --- | --- |
| east | 007 | ready | false |
| east | 007 | closed | true |
| east | 009 | review | true |
| east | 012 | paused | true |
| west | 007 | hold | false |

`west / 007` was deleted, so its only version is closed. `pending` is missing because it was never published.

These dates say when the **warehouse published** each version, not when it became true at the source. For business validity, add a source timestamp column to the dataset and use that.

## Update a table incrementally

This model applies only the changes since its last run. It keeps deleted keys and marks them, because a dbt merge only inserts and updates.

```sh
cat > models/records_replica.sql <<'SQL'
{{ config(
    materialized='incremental',
    incremental_strategy='merge',
    unique_key=['source_id', 'record_id']
) }}

with latest as (
    select *,
           row_number() over (
               partition by source_id, record_id
               order by _mpzf_seq desc, _mpzf_row desc, _mpzf_part desc
           ) as recency
    from {{ ref('records__change_log_view') }}
    {% if is_incremental() %}
    where _mpzf_seq > (select coalesce(max(last_seq), 0) from {{ this }})
    {% endif %}
)

select
    source_id, record_id, revision, status,
    _mpzf_image = 'delete' as is_deleted,
    _mpzf_seq as last_seq,
    _mpzf_activated_at as changed_at
from latest
where recency = 1
SQL
dbt build --profiles-dir . --select records_replica &&
dbt show --profiles-dir . --inline \
  "select source_id, record_id, status, is_deleted, last_seq
   from {{ ref('records_replica') }} order by source_id, record_id"
```

| source_id | record_id | status | is_deleted | last_seq |
| --- | --- | --- | --- | ---: |
| east | 007 | closed | false | 2 |
| east | 009 | review | false | 1 |
| east | 012 | paused | false | 1 |
| west | 007 | hold | true | 2 |

Filter on `not is_deleted` when you read it.

**Why is `max(last_seq)` safe here?** Requests for a dataset activate in sequence, and all the images of a request commit together. A lower sequence can't appear later. The merge writes the rows and their `last_seq` in one statement. If a run fails, the table is unchanged and the next run starts from the same place.

**Don't switch to `delete+insert` without testing it.** With dbt 2.0.17 on DuckDB, a failed insert left the matching keys deleted until the next successful run.

Don't filter on `_mpzf_last_changed_at` in the active view instead. Deleted keys are gone from that view, so you would never see them.

## Export to another system

If the destination is outside the warehouse, you can't store progress in the same transaction as a dbt model. Export a fixed interval and save the cursor it returns.

```sh
cat > models/records_export.sql <<'SQL'
{{ config(materialized='table') }}

{{ mpzf.mpzf_export_delta_sql('records',
     after_seq=var('after', 0), through_seq=var('through', none)) }}
SQL
dbt build --profiles-dir . --select records_export --vars '{after: "records@1"}' &&
dbt show --profiles-dir . --inline \
  "select _mpzf_record_type, _mpzf_cursor, _mpzf_image, source_id, record_id, status
   from {{ ref('records_export') }}
   order by case when _mpzf_record_type = 'change' then 0 else 1 end,
            _mpzf_seq, _mpzf_row, _mpzf_part"
```

| Record type | Cursor | Image | Key | Status |
| --- | --- | --- | --- | --- |
| change | | before | east / 007 | ready |
| change | | after | east / 007 | closed |
| change | | delete | west / 007 | hold |
| checkpoint | records@2 | | | |

The export always ends with a `checkpoint` row, even when nothing changed. Without `through`, it stops at the latest published request at build time.

1. Build the export with `after` set to the consumer's saved cursor.
2. Send the changes in order. Apply `new` and `after` as upserts and `delete` as a delete.
3. When the destination confirms all of them, save the cursor from the `checkpoint` row.
4. If a send fails, send the same table again. If you must rebuild it, pass both original bounds as `after` and `through`.

A retry can send a change twice. Make the destination write idempotent, or deduplicate on dataset, `_mpzf_seq`, `_mpzf_row` and `_mpzf_part`. See the [consumer checkpoint rules](reference.md#consumer-checkpoints).

[Next · Monitor the queue](monitor.md)
