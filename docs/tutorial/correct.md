# Interrupt and resume a delivery

Start with the [four active records](publish.md#activate-the-baseline) at `records@1`. The next delivery has two files and four rows. You'll simulate a lost acknowledgement and a missing file, then publish the whole delivery in one transaction.

## Open the request

The producer lists **two parts and four rows** in its manifest. Each part is a file in this lab. Record those totals independently of what has arrived. Use one request ID, `refresh`, across both parts.

```sh
dbt run-operation mpzf.mpzf_begin_load --profiles-dir . \
  --args '{name: records, request_id: refresh}'
```

Check for `"state": "Writing"`. Create the first part.

```sh
cat > first.csv <<'CSV'
position_in_file,operation,source_id,record_id,revision,status
1,upsert,east,007,2,pending
2,upsert,east,009,3,review
CSV
dbt run --profiles-dir . --select stage_batch --vars '{batch: first}'
```

## Replay an uncertain write

Send part 1. Imagine the connection drops before you see a response. **Run this block twice** with the same ID, part number and digest.

```sh
dbt run-operation mpzf.mpzf_append_load --profiles-dir . \
  --args "{name: records, request_id: refresh, part: 1,
           sha256: '$(python digest.py first.csv)',
           stage_schema: main, stage_identifier: stage_first}"
```

Both responses should have `first_row = 1` and `input_rows = 2`. Check the saved request and the published version.

```sh
dbt run-operation mpzf.mpzf_request_status --profiles-dir . \
  --args '{name: records, request_id: refresh}' &&
dbt show --profiles-dir . --inline \
  "select status, (select count(*) from {{ ref('records__inbound_view') }}) as queued
   from {{ ref('records__active_view') }}
   where source_id='east' and record_id='007'"
```

Expect `Writing`, one part and two rows. The active record `east / 007` still shows `ready`. The new value `pending` waits in the queue. You should see **2 queued**, even though you sent the same part twice.

## Try to finish too soon

**Expected failure.** Run this command alone. Look for `request parts or rows differ`. A producer that used the observed counts of one part and two rows here could accidentally seal half a delivery.

```sh
dbt run-operation mpzf.mpzf_finish_load --profiles-dir . \
  --args '{name: records, request_id: refresh, expected_parts: 2, expected_rows: 4}'
```

## Supply the missing part

Keep the same request ID. The second file revises a key that already appeared in part 1 and explicitly deletes a different key. The last two fields on the delete row are empty so both non-key columns become typed nulls.

```sh
cat > second.csv <<'CSV'
position_in_file,operation,source_id,record_id,revision,status
1,upsert,east,007,3,closed
2,delete,west,007,,
CSV
dbt run --profiles-dir . --select stage_batch --vars '{batch: second}'
```

```sh
dbt run-operation mpzf.mpzf_append_load --profiles-dir . \
  --args "{name: records, request_id: refresh, part: 2,
           sha256: '$(python digest.py second.csv)',
           stage_schema: main, stage_identifier: stage_second}" &&
dbt show --profiles-dir . --inline \
  "select _mpzf_row, _mpzf_op, source_id, record_id, revision, status
   from {{ ref('records__inbound_view') }} order by _mpzf_row"
```

| Row in request | Key | What activation will do |
| ---: | --- | --- |
| 1 | east / 007 | Skip `pending` because row 3 supersedes it. |
| 2 | east / 009 | Keep `review`. Every field matches the published row. |
| 3 | east / 007 | Replace `ready` with `closed`. |
| 4 | west / 007 | Delete this key. |

Each file starts at row 1. MPZF offsets the second file by the two rows already accepted. **The highest request-wide row number wins for each full key.** MPZF does not compare the business column `revision`. [Handle stale versions before staging](contract.md#decide-which-version-wins).

## Seal the delivery

Check the four rows above before continuing. In the lab you can inspect every value. For a larger feed, [compare each accepted part with its manifest](recover.md#check-the-receipt). Totals alone cannot tell you if the right files arrived.

```sh
dbt run-operation mpzf.mpzf_finish_load --profiles-dir . \
  --args '{name: records, request_id: refresh, expected_parts: 2, expected_rows: 4}'
```

Look for `"state": "Loaded"` and `"ready_to_activate": true` in the result. If the request is blocked, [check the queue](recover.md#find-the-blocker). Finishing closes the input. Reports still read the previous version.

## Publish and reconcile

```sh
dbt run-operation mpzf.mpzf_activate --profiles-dir . \
  --args '{name: records, request_id: refresh}' &&
dbt show --profiles-dir . --inline \
  "select source_id, record_id, revision, status
   from {{ ref('records__active_view') }} order by source_id, record_id"
```

| source_id | record_id | revision | status |
| --- | --- | ---: | --- |
| east | 007 | 3 | closed |
| east | 009 | 3 | review |
| east | 012 | 8 | paused |

Four input rows caused one update and one deletion. The omitted record `east / 012` survived. The activation receipt says `records@2` and reports three change images. Replaying the activation returns that same receipt.

[Next · Deliver changes to a consumer](changes.md)
