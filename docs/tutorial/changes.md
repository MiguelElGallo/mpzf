# Deliver changes without losing progress

Continue after [publishing the second request](correct.md#publish-and-reconcile). A downstream system already has the baseline at `records@1`. It needs only what changed through `records@2`.

## Read the history in order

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

An **image** is a version of a record. The update has two images. The deletion preserves the old value. The intermediate `pending` value was never published, so it has no image. A first insertion produces one `new` image.

Across requests, order by `_mpzf_seq`, `_mpzf_row`, then `_mpzf_part`. The last field is the image position within a row. It is independent of the part number used during loading.

## Read the same changes twice

You already have `records@1`. Ask for changes after that point, up to and including `records@2`. Run the command twice, as if the first run stopped before saving its progress. Use synthetic data because the CLI logs every business value.

```sh
dbt run-operation mpzf.mpzf_delta --profiles-dir . --log-format text --log-level info \
  --args '{name: records, after: "records@1", through: "records@2"}'
```

Both runs should return the same four `MPZF_RESULT` records. The three changes are followed by checkpoint `records@2`. A consumer that maintains a current copy can apply `new` and `after` as upserts, remove keys for `delete` and use `before` to verify the previous value.

## Publish a delivery with zero changes

What happens if the source sends the same data in a **new delivery**? Rebuild the stage with `second.csv`. Its upsert already matches the published row and its delete targets a key that is already absent.

```sh
dbt run --profiles-dir . --select stage_batch --vars '{batch: second}'
```

```sh
dbt run-operation mpzf.mpzf_load --profiles-dir . \
  --args "{name: records, request_id: reconfirm, sha256: '$(python digest.py second.csv)',
           stage_schema: main, stage_identifier: stage_second}"
```

Check the result for `"request_id": "reconfirm"`, `"seq": 3` and `"input_rows": 2`. **Stop if the load failed or the receipt differs.** Activating by ID alone could publish an earlier delivery. [Check the receipt](recover.md#check-the-receipt) before retrying.

```sh
dbt run-operation mpzf.mpzf_activate --profiles-dir . \
  --args '{name: records, request_id: reconfirm}' &&
dbt run-operation mpzf.mpzf_delta --profiles-dir . --log-format text --log-level info \
  --args '{name: records, after: "records@2"}'
```

Activation reports **zero images**. The final command returns only **`records@3`**. The highest sequence in the change log is still 2. Saving that maximum would lose the information that the consumer finished delivery 3.

| Operation | Effect on progress |
| --- | --- |
| Retry an accepted load with its original digest while the ID is still valid | Return its saved receipt. No new sequence. |
| Activate a new request with unchanged values | Advance the checkpoint. No new images. |
| Cancel an unfinished request | Leave the checkpoint unchanged. A later activation can advance past the gap. |

You’ve now seen the difference between replaying a request and sending unchanged data under a new ID. This lab reads changes. A real destination must [save its own checkpoint](reference.md#consumer-checkpoints).

[Next · Unblock the queue](queue.md) · [Skip to sensor events](adapt.md)
