# Validate a batch before publishing it

Continue in `mpzf-lab` after [setup](setup.md). You'll load a file with a missing key, check that nothing was accepted, then publish a valid file. The same checks apply when the source is a table or a view.

## Map the input once

A **stage** is a table dbt prepares for MPZF. Each CSV row has a number and an operation. An `upsert` inserts a new key or replaces the full row for an existing key. A `delete` removes it.

Create the model below. It builds a separate table per input file, so a later part cannot replace an earlier part's stage. In a real project, this model is where you map the source's fields to [your contract](contract.md). Use only the lab's file names with this model.

```sh
cat > models/stage_batch.sql <<'SQL'
{% set batch = var('batch', 'base') %}
{% if batch not in ['broken', 'base', 'first', 'second'] %}
  {{ exceptions.raise_compiler_error('Unknown lab file') }}
{% endif %}
{{ config(materialized='table', alias='stage_' ~ batch) }}

select
    case when regexp_full_match(position_in_file, '[0-9]+')
         then position_in_file::bigint
         else error('Invalid row number') end as _mpzf_row,
    operation as _mpzf_op,
    source_id,
    record_id,
    case when operation = 'delete' and revision is null then null
         when regexp_full_match(revision, '[0-9]+') then revision::bigint
         else error('Invalid revision') end as revision,
    status
from read_csv('{{ batch }}.csv',
              header=true, all_varchar=true, nullstr='')
SQL
```

Reading text first preserves `007`. Empty fields become SQL nulls. The lab accepts only digits for row numbers and revisions. It checks the text before casting because DuckDB can round `7.9` to `8`. Deletes leave the revision empty. Stop on a build error so you never load an old staging table by accident.

A **digest** is a fingerprint used to recognize retries. Create a helper to compute it. MPZF **trusts the producer's digest**. It checks the format and compares retries with the saved receipt. Keep the file and mapping unchanged between staging and loading. In production, identify the immutable payload that determines the staged rows, including order and operations.

```sh
cat > digest.py <<'PY'
import hashlib
import sys
from pathlib import Path

print(hashlib.sha256(Path(sys.argv[1]).read_bytes()).hexdigest())
PY
```

## Reject a missing key

The second record has no ID. The table can hold that null, but the dataset requires both key columns.

```sh
cat > broken.csv <<'CSV'
position_in_file,operation,source_id,record_id,revision,status
1,upsert,east,007,1,ready
2,upsert,west,,1,hold
CSV
dbt run --profiles-dir . --select stage_batch --vars '{batch: broken}'
```

**Expected failure.** Run this command alone. Look for `MPZF_INPUT` and `invalid staged record`. Any other error needs investigation.

```sh
dbt run-operation mpzf.mpzf_load --profiles-dir . \
  --args "{name: records, request_id: bad_input, sha256: '$(python digest.py broken.csv)',
           stage_schema: main, stage_identifier: stage_broken}"
```

Check the whole batch. A valid first row must not leak into the queue.

```sh
dbt show --profiles-dir . --inline \
  "select (select count(*) from {{ ref('records__inbound_view') }}) as queued,
          (select count(*) from _mpzf_requests
           where object_name='records' and request_id='bad_input') as receipts"
```

Both counts should be **0**. Keep the rejected input for diagnosis. Here the producer provides a corrected, complete delivery.

## Load a complete file

```sh
cat > base.csv <<'CSV'
position_in_file,operation,source_id,record_id,revision,status
1,upsert,east,007,1,ready
2,upsert,west,007,1,hold
3,upsert,east,009,3,review
4,upsert,east,012,8,paused
CSV
dbt run --profiles-dir . --select stage_batch --vars '{batch: base}' &&
dbt show --profiles-dir . --inline \
  "select * from {{ ref('stage_batch') }} order by _mpzf_row"
```

Check for **four rows**. The first two share an ID but have different sources. The file is complete, so use a single `mpzf_load` call. Give the delivery a stable request ID.

```sh
dbt run-operation mpzf.mpzf_load --profiles-dir . \
  --args "{name: records, request_id: baseline, sha256: '$(python digest.py base.csv)',
           stage_schema: main, stage_identifier: stage_base}" &&
dbt show --profiles-dir . --inline \
  "select (select count(*) from {{ ref('records__inbound_view') }}) as queued,
          (select count(*) from {{ ref('records__active_view') }}) as active_rows"
```

Check the `baseline` receipt for `"seq": 1` and `"input_rows": 4`. Expect **4 queued** and **0 active**. The four staged rows are now durable in inbound. Keep the source file separately if you need to replay it. Readers still see the previous publication, which was empty.

## Activate the baseline

Only proceed after the load succeeds and matches the expected file and count. If a digest conflicts, [check the existing request](recover.md#check-the-receipt).

```sh
dbt run-operation mpzf.mpzf_activate --profiles-dir . \
  --args '{name: records, request_id: baseline}' &&
dbt show --profiles-dir . --inline \
  "select source_id, record_id, revision, status
   from {{ ref('records__active_view') }} order by source_id, record_id"
```

Expect **four inserted keys** and checkpoint `records@1`. Both copies of `007` must be present. If you had keyed this feed by `record_id` alone, the second would have replaced the first.

[Next · Interrupt and resume a delivery](correct.md)
