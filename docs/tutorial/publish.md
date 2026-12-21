# Load and publish your first four records

Continue in `mpzf-lab` after [setup](setup.md). First you'll try to load a file with a missing record number. Then you'll load a valid file and see exactly when its rows appear in the active view.

## Map the input once

MPZF reads rows from a table or view called a **stage**. You'll use a dbt model, a SQL query saved in a file, to turn each CSV file into a staging table.

Alongside the four columns you defined in [setup](setup.md#choose-a-key), the model prepares two more.

- `_mpzf_row` gives each row a position in the file, starting at 1.
- `_mpzf_op` tells MPZF what to do when you publish. An `upsert` inserts a record or replaces the entire record with that key. A `delete` removes the record.

Create the model below. It accepts only the lab's file names and builds a separate table for each file.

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

Reading text first preserves `007`. Empty fields become SQL nulls. The model checks row numbers and revisions for digits before converting them to integers because DuckDB can round `7.9` to `8`. Deletes leave the revision empty.

**Stop if the model fails to build.** A staging table from an earlier run may still be there.

## Identify the rows to publish together

A **request** groups the rows you want to publish together for one dataset. In this step all the rows come from one file. You'll give each request a name, its `request_id`, so you can check what happened if a command times out.

How can MPZF tell if you're retrying the same file? You'll supply a **digest**, a fingerprint calculated from the file's contents. Create this helper to calculate it.

```sh
cat > digest.py <<'PY'
import hashlib
import sys
from pathlib import Path

print(hashlib.sha256(Path(sys.argv[1]).read_bytes()).hexdigest())
PY
```

When MPZF accepts the rows, it saves a **receipt**, a record of what it accepted. On a retry it compares the digest you supply with the saved one. MPZF trusts that you used the right file. Keep the file, its order and the model unchanged between attempts.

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

Did MPZF keep the valid first row? Count the rows waiting in the inbound view and the receipts saved for `bad_input`.

```sh
dbt show --profiles-dir . --inline \
  "select (select count(*) from {{ ref('records__inbound_view') }}) as queued,
          (select count(*) from _mpzf_requests
           where object_name='records' and request_id='bad_input') as receipts"
```

Both counts should be **0**. MPZF rejected both rows and saved no receipt. Keep `broken.csv` so you can inspect the problem later.

## Load a complete file

Create `base.csv` with all four records. This time both sources have a record number for every row.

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

Check for **four rows**. The first two share an ID but have different sources. Since this file contains the entire request, load it in one step with `mpzf_load`. Call the request `baseline`.

```sh
dbt run-operation mpzf.mpzf_load --profiles-dir . \
  --args "{name: records, request_id: baseline, sha256: '$(python digest.py base.csv)',
           stage_schema: main, stage_identifier: stage_base}" &&
dbt show --profiles-dir . --inline \
  "select (select count(*) from {{ ref('records__inbound_view') }}) as queued,
          (select count(*) from {{ ref('records__active_view') }}) as active_rows"
```

Check the `baseline` receipt for `"seq": 1` and `"input_rows": 4`. This is the first accepted request for `records`. MPZF assigned it sequence number 1.

The query should return **4 queued** and **0 active**. MPZF has saved the four rows in the database. A query of the active view still returns no records.

## Activate the baseline

**Activation** publishes the changes in a request. Continue only if the load succeeded and the receipt matches the expected request and row count. If a digest conflicts, [check the existing request](recover.md#check-the-receipt).

```sh
dbt run-operation mpzf.mpzf_activate --profiles-dir . \
  --args '{name: records, request_id: baseline}' &&
dbt show --profiles-dir . --inline \
  "select source_id, record_id, revision, status
   from {{ ref('records__active_view') }} order by source_id, record_id"
```

The same active view now returns four records.

| source_id | record_id | revision | status |
| --- | --- | ---: | --- |
| east | 007 | 1 | ready |
| east | 009 | 3 | review |
| east | 012 | 8 | paused |
| west | 007 | 1 | hold |

Both records numbered `007` are present because the key includes the source. Watch the status of `007` from `east` in the next step. It starts as `ready`.

The activation result includes `"cursor": "records@1"`. This **checkpoint** tells you that MPZF has published request number 1 for the `records` dataset.

[Next · Resume a two-file load](correct.md)
