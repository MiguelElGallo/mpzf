# Resume a two-file load

Start with the [four records you published](publish.md#activate-the-baseline) at `records@1`. Record `007` from `east` currently has status `ready`. The next update changes that status twice, once in each file. You'll check which values reach the active view.

## Open the request

The source system tells you which files to expect. This list is called a **manifest**.

| Part | File | Expected rows |
| ---: | --- | ---: |
| 1 | `first.csv` | 2 |
| 2 | `second.csv` | 2 |

You want to publish both files together. Open one request called `refresh`. Each file is a numbered **part** of this request. Keep the expected totals of **two parts and four rows** for the check below.

```sh
dbt run-operation mpzf.mpzf_begin_load --profiles-dir . \
  --args '{name: records, request_id: refresh}'
```

Check for `"state": "Writing"`. That means the request is open and can accept rows. Create the first file. Notice the new status, `pending`.

```sh
cat > first.csv <<'CSV'
position_in_file,operation,source_id,record_id,revision,status
1,upsert,east,007,2,pending
2,upsert,east,009,3,review
CSV
dbt run --profiles-dir . --select stage_batch --vars '{batch: first}'
```

## Retry the first file

Send part 1. Imagine the connection drops before you find out whether MPZF accepted it. To simulate a retry, **run this block twice** with the same request ID, part number and digest.

```sh
dbt run-operation mpzf.mpzf_append_load --profiles-dir . \
  --args "{name: records, request_id: refresh, part: 1,
           sha256: '$(python digest.py first.csv)',
           stage_schema: main, stage_identifier: stage_first}"
```

Both responses should have `first_row = 1` and `input_rows = 2`. Check the request, then query the published status and count the rows waiting for activation.

```sh
dbt run-operation mpzf.mpzf_request_status --profiles-dir . \
  --args '{name: records, request_id: refresh}' &&
dbt show --profiles-dir . --inline \
  "select status, (select count(*) from {{ ref('records__inbound_view') }}) as queued
   from {{ ref('records__active_view') }}
   where source_id='east' and record_id='007'"
```

Expect `Writing`, one part and two rows. The query returns `ready` and **2 queued**. The retry didn't add two more rows. The new status, `pending`, is still waiting in the inbound view.

## Try to finish too soon

Can you finish the request while the second file is missing? Use the totals from the manifest. Counting only what arrived would tell MPZF to expect just one file.

**Expected failure.** Run this command alone. Look for `request parts or rows differ`.

```sh
dbt run-operation mpzf.mpzf_finish_load --profiles-dir . \
  --args '{name: records, request_id: refresh, expected_parts: 2, expected_rows: 4}'
```

## Supply the missing part

The request is still open. Create the second file. It changes the status of `east / 007` to `closed` and deletes `west / 007`. The delete row leaves the revision and status empty because only the key identifies the record to remove.

```sh
cat > second.csv <<'CSV'
position_in_file,operation,source_id,record_id,revision,status
1,upsert,east,007,3,closed
2,delete,west,007,,
CSV
dbt run --profiles-dir . --select stage_batch --vars '{batch: second}'
```

Append part 2 to `refresh` and inspect all the rows in the inbound view.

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
| 1 | east / 007 | Skip `pending` because row 3 changes the same record again. |
| 2 | east / 009 | Keep `review`. Every field matches the published row. |
| 3 | east / 007 | Replace `ready` with `closed`. |
| 4 | west / 007 | Delete this key. |

Each file starts at row 1. MPZF continues numbering from the end of the first file, so the second file's rows become 3 and 4. **The last row for each key wins.** MPZF uses `_mpzf_row` to decide which row comes last, even if a different row has a higher `revision`. [See how to handle late updates](contract.md#decide-which-version-wins).

Run the status query from the first part again. Both versions are waiting in the inbound view. Has the published status changed?

```sh
dbt show --profiles-dir . --inline \
  "select status, (select count(*) from {{ ref('records__inbound_view') }}) as queued
   from {{ ref('records__active_view') }}
   where source_id='east' and record_id='007'"
```

You should see `ready` and **4 queued**.

<a id="seal-the-delivery"></a>

## Finish loading both files

Check the four rows above before continuing. With larger files, [compare each accepted part with its manifest](recover.md#check-the-receipt). Matching counts alone can't tell you whether the right files arrived.

```sh
dbt run-operation mpzf.mpzf_finish_load --profiles-dir . \
  --args '{name: records, request_id: refresh, expected_parts: 2, expected_rows: 4}'
```

Look for `"state": "Loaded"` and `"ready_to_activate": true`. The request is closed to new parts and can now be published. If another request is ahead of it, [check the queue](recover.md#find-the-blocker).

Check what `Loaded` means for a query of the active view.

```sh
dbt show --profiles-dir . --inline \
  "select status, (select count(*) from {{ ref('records__inbound_view') }}) as queued
   from {{ ref('records__active_view') }}
   where source_id='east' and record_id='007'"
```

The result is still `ready` and **4 queued**. Finishing the load checked the totals. You still need to publish the changes.

## Publish and reconcile

Activate `refresh` and check the same record one last time.

```sh
dbt run-operation mpzf.mpzf_activate --profiles-dir . \
  --args '{name: records, request_id: refresh}' &&
dbt show --profiles-dir . --inline \
  "select status, (select count(*) from {{ ref('records__inbound_view') }}) as queued
   from {{ ref('records__active_view') }}
   where source_id='east' and record_id='007'"
```

Now you should see **`closed` and 0 queued**. The active view went straight from `ready` to `closed`. It never returned `pending` for this record.

Check the rest of the records.

```sh
dbt show --profiles-dir . --inline \
  "select source_id, record_id, revision, status
   from {{ ref('records__active_view') }} order by source_id, record_id"
```

| source_id | record_id | revision | status |
| --- | --- | ---: | --- |
| east | 007 | 3 | closed |
| east | 009 | 3 | review |
| east | 012 | 8 | paused |

Four input rows caused one update and one deletion. The explicit `delete` removed `west / 007`. Neither file mentioned `east / 012`, so it stayed in the active view.

The activation receipt includes `"cursor": "records@2"` and `"image_count": 3`. Why did two changes produce three rows in the change log?

[Next · Read the changes](changes.md)
