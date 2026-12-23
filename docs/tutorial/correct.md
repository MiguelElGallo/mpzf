# Resume a two-file load

Start from the [four published records](publish.md#activate-the-baseline) at `records@1`. The next delivery comes in two files, and both change `east / 007`. You'll replay a part, try to close the request early, and check what readers see at each point.

## Open the request

The source sends a **manifest** that lists the files to expect.

| Part | File | Expected rows |
| ---: | --- | ---: |
| 1 | `first.csv` | 2 |
| 2 | `second.csv` | 2 |

Open one request, `refresh`, for the whole delivery. Each file becomes a numbered **part**. You'll need the totals, **two parts and four rows**, to close it.

```sh
dbt run-operation mpzf.mpzf_begin_load --profiles-dir . \
  --args '{name: records, request_id: refresh}'
```

Check for `"state": "Writing"`, which means the request accepts parts. Create the first file, which sets the status to `pending`.

```sh
cat > first.csv <<'CSV'
position_in_file,operation,source_id,record_id,revision,status
1,upsert,east,007,2,pending
2,upsert,east,009,3,review
CSV
dbt run --profiles-dir . --select stage_batch --vars '{batch: first}'
```

## Retry the first file

Suppose the connection drops after you send part 1, and you can't tell whether it committed. **Run this block twice** to simulate the retry. The ID, part number and digest stay the same.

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

Expect `Writing`, one part and two rows. The query returns `ready` and **2 queued**, so the retry added nothing and readers still see the old status.

## Try to finish too soon

Try to finish while the second file is missing. Always pass the totals from the manifest. If you count the parts that arrived, the check passes on incomplete data.

**Expected failure.** Run this command alone. Look for `request parts or rows differ`.

```sh
dbt run-operation mpzf.mpzf_finish_load --profiles-dir . \
  --args '{name: records, request_id: refresh, expected_parts: 2, expected_rows: 4}'
```

## Supply the missing part

The failed finish left the request open. Create the second file. It sets `east / 007` to `closed` and deletes `west / 007`. A delete carries only the key, and every other column must be null.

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

Check the published status again.

```sh
dbt show --profiles-dir . --inline \
  "select status, (select count(*) from {{ ref('records__inbound_view') }}) as queued
   from {{ ref('records__active_view') }}
   where source_id='east' and record_id='007'"
```

You should see `ready` and **4 queued**.

<a id="seal-the-delivery"></a>

## Finish loading both files

This is the last point where you can reject the data. A `Writing` request can be cancelled, but a `Loaded` one can't. Check the four rows above first. In a pipeline, [run your tests here](pipeline.md#settle-three-rules-first) and [compare each part with the manifest](recover.md#check-the-receipt). Matching counts don't prove that the right files arrived.

```sh
dbt run-operation mpzf.mpzf_finish_load --profiles-dir . \
  --args '{name: records, request_id: refresh, expected_parts: 2, expected_rows: 4}'
```

Look for `"state": "Loaded"` and `"ready_to_activate": true`. If another request is ahead of it, [check the queue](recover.md#find-the-blocker).

`Loaded` still isn't published.

```sh
dbt show --profiles-dir . --inline \
  "select status, (select count(*) from {{ ref('records__inbound_view') }}) as queued
   from {{ ref('records__active_view') }}
   where source_id='east' and record_id='007'"
```

The result is still `ready` and **4 queued**.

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

Now you should see **`closed` and 0 queued**. No reader ever saw `pending`.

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

Four input rows produced one update and one delete. Neither file mentioned `east / 012`, so it stayed. MPZF never infers a delete from a missing key.

The activation receipt includes `"cursor": "records@2"` and `"image_count": 3`. Why did two changes produce three rows in the change log?

[Next · Read the changes](changes.md)
