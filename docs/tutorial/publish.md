# Load and publish your first four records

Continue in `mpzf-lab` after [setup](setup.md). First you'll load a file with a null key and confirm that MPZF rejects the whole batch. Then you'll load a valid file and publish it.

## Map the input once

MPZF loads from a **stage**, a table or view that you build with dbt. The stage returns the registered columns plus two technical ones.

- `_mpzf_row` numbers the rows from 1 without gaps. It decides which row wins when a key repeats.
- `_mpzf_op` is `upsert` or `delete`. An upsert replaces the **whole row**, so send every column.

This model accepts only the lab's file names and builds a separate table for each file. A retry can then never read another file's rows.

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

The model reads everything as text and checks for digits before it casts, because DuckDB silently rounds `7.9` to `8`. Deletes leave the revision null.

**Stop if the model fails to build.** The table from an earlier run may still be there, and loading it would send old rows.

## Identify the rows to publish together

A **request** is the unit you publish, retry and audit. You choose its `request_id`. Reuse the same ID on every retry of the same data.

You also supply a SHA-256 **digest** of the source file. MPZF uses it to tell a retry from different data sent under the same ID. Create a helper to calculate it.

```sh
cat > digest.py <<'PY'
import hashlib
import sys
from pathlib import Path

print(hashlib.sha256(Path(sys.argv[1]).read_bytes()).hexdigest())
PY
```

When MPZF accepts a load, it saves a **receipt** with the row count and digest. A retry with the same digest returns the receipt. A different digest fails. MPZF can't check that the digest matches the stage, so keep the file and the model unchanged between attempts.

## Reject a missing key

Create `broken.csv` and build its staging table. In the second row, notice the empty field after `west`. The stage can hold that null, but the dataset requires both key columns.

```sh
cat > broken.csv <<'CSV'
position_in_file,operation,source_id,record_id,revision,status
1,upsert,east,007,1,ready
2,upsert,west,,1,hold
CSV
dbt run --profiles-dir . --select stage_batch --vars '{batch: broken}'
```

**Expected failure.** Try loading these rows under the request ID `bad_input`. Run this command alone. Look for `MPZF_INPUT` and `invalid staged record`. Any other error needs investigation.

```sh
dbt run-operation mpzf.mpzf_load --profiles-dir . \
  --args "{name: records, request_id: bad_input, sha256: '$(python digest.py broken.csv)',
           stage_schema: main, stage_identifier: stage_broken}"
```

Check that the valid first row wasn't loaded either.

```sh
dbt show --profiles-dir . --inline \
  "select (select count(*) from {{ ref('records__inbound_view') }}) as queued,
          (select count(*) from _mpzf_requests
           where object_name='records' and request_id='bad_input') as receipts"
```

Both counts should be **0**. A load is all or nothing, and a rejected one leaves no receipt. You can fix the file and reuse the ID.

## Load a complete file

Create `base.csv` with four valid rows.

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

Check for **four rows**. This file is the entire request, so load it in one step with `mpzf_load`.

```sh
dbt run-operation mpzf.mpzf_load --profiles-dir . \
  --args "{name: records, request_id: baseline, sha256: '$(python digest.py base.csv)',
           stage_schema: main, stage_identifier: stage_base}" &&
dbt show --profiles-dir . --inline \
  "select (select count(*) from {{ ref('records__inbound_view') }}) as queued,
          (select count(*) from {{ ref('records__active_view') }}) as active_rows"
```

Check the receipt for `"seq": 1` and `"input_rows": 4`. Each dataset numbers its own requests, and they publish in that order.

The query should return **4 queued** and **0 active**. The rows are committed to the database, but readers can't see them yet.

## Activate the baseline

**Activation** compares the request with the active rows and publishes the difference in one transaction. Continue only if the load succeeded and the receipt matches the expected request and row count. If a digest conflicts, [check the existing request](recover.md#check-the-receipt).

```sh
dbt run-operation mpzf.mpzf_activate --profiles-dir . \
  --args '{name: records, request_id: baseline}' &&
dbt show --profiles-dir . --inline \
  "select source_id, record_id, revision, status
   from {{ ref('records__active_view') }} order by source_id, record_id"
```

The active view now returns four records.

| source_id | record_id | revision | status |
| --- | --- | ---: | --- |
| east | 007 | 1 | ready |
| east | 009 | 3 | review |
| east | 012 | 8 | paused |
| west | 007 | 1 | hold |

The composite key kept both `007` records. The next step updates `east / 007`, which starts as `ready`.

The result includes `"cursor": "records@1"`. This is the dataset's **checkpoint**, the last request published. Downstream consumers use it to track their progress.

[Next · Resume a two-file load](correct.md)
