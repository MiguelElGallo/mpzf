# Read the changes between two checkpoints

You [published the second request](correct.md#publish-and-reconcile). One record changed and another disappeared. How can you see what changed without comparing two copies of the entire dataset?

## Read the history in order

Query the change log for the second request, `_mpzf_seq = 2`. Look for the original status of each record.

```sh
dbt show --profiles-dir . --limit 10 --inline \
  "select _mpzf_row, _mpzf_part, _mpzf_image, source_id, record_id, status
   from {{ ref('records__change_log_view') }}
   where _mpzf_seq = 2 order by _mpzf_row, _mpzf_part"
```

| Row | Position | Image | Key | Status |
| ---: | ---: | --- | --- | --- |
| 3 | 0 | before | east / 007 | ready |
| 3 | 1 | after | east / 007 | closed |
| 4 | 0 | delete | west / 007 | hold |

The two changes produced three rows in the log. MPZF calls each stored version of a record an **image**.

- The update has two images, `ready` before the update and `closed` after it. The intermediate value `pending` never appeared in the active view, so it has no image.
- The deletion has one image. It preserves the removed record with its old status, `hold`.

Across requests, order by `_mpzf_seq`, `_mpzf_row`, then `_mpzf_part`. The last field is the image position within a row. It is independent of the part number used during loading.

## Read the same changes twice

Suppose another application keeps a copy of the records. It last updated its copy at `records@1`. Ask MPZF for changes after that checkpoint, up to and including `records@2`.

Run the command twice, as if the first run stopped before saving its progress. Use synthetic data because the command logs every business value.

```sh
dbt run-operation mpzf.mpzf_delta --profiles-dir . --log-format text --log-level info \
  --args '{name: records, after: "records@1", through: "records@2"}'
```

Both runs should return the same four `MPZF_RESULT` lines. The first three contain the images you just saw. The last contains the checkpoint `records@2`.

An application that reads these changes is a **consumer**. To update its copy, it can use `before` to check the previous value, apply `after` or `new` as an upsert and remove records marked `delete`. This exercise only reads the changes.

<a id="publish-a-delivery-with-zero-changes"></a>

## Publish a request that changes nothing

What happens if you load the same file under a **new request ID**? Rebuild the stage with `second.csv`. Its upsert already matches the published row and its delete targets a key that is already absent.

```sh
dbt run --profiles-dir . --select stage_batch --vars '{batch: second}'
```

```sh
dbt run-operation mpzf.mpzf_load --profiles-dir . \
  --args "{name: records, request_id: reconfirm, sha256: '$(python digest.py second.csv)',
           stage_schema: main, stage_identifier: stage_second}"
```

Check the result for `"request_id": "reconfirm"`, `"seq": 3` and `"input_rows": 2`. **Stop if the load failed or the receipt differs.** Activating by ID alone could publish data previously loaded under that ID. [Check the receipt](recover.md#check-the-receipt) before retrying.

```sh
dbt run-operation mpzf.mpzf_activate --profiles-dir . \
  --args '{name: records, request_id: reconfirm}' &&
dbt run-operation mpzf.mpzf_delta --profiles-dir . --log-format text --log-level info \
  --args '{name: records, after: "records@2"}'
```

Activation produces **zero images**. The final command returns only **`records@3`**. The highest sequence in the change log is still 2. Only the returned checkpoint tells the application it has caught up through request 3.

| Operation | Effect on progress |
| --- | --- |
| Retry an accepted load with its original digest while the ID is still valid | Return its saved receipt. No new sequence. |
| Activate a new request with unchanged values | Advance the checkpoint. No new images. |
| Cancel an unfinished request | Leave the checkpoint unchanged. A later activation can advance past the gap. |

An application should [save its own checkpoint](reference.md#consumer-checkpoints) after it has processed all the changes, even when there were none.

[Next · Unblock the queue](queue.md) · [Skip to sensor events](adapt.md)
