# Read the changes between two checkpoints

You [published the second request](correct.md#publish-and-reconcile), which updated one record and deleted another. The change log gives you those changes directly, so a downstream job doesn't have to compare full copies of the dataset.

## Read the history in order

Query the change log for the second request.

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

Each row in the log is an **image**, one version of a record.

- The update has two images, `before` and `after`. The value `pending` was never published, so it has no image.
- The delete has one image, which keeps the last published values.

An insert would have one `new` image.

Across requests, order by `_mpzf_seq`, `_mpzf_row`, then `_mpzf_part`. The last field is the image position within a row. It is independent of the part number used during loading.

## Read the same changes twice

Suppose a consumer last applied `records@1`. Ask for the changes after that cursor, up to and including `records@2`.

Run the command twice, as if the first run crashed before it saved its progress. This command writes business values to the dbt log, so don't use it with sensitive data.

```sh
dbt run-operation mpzf.mpzf_delta --profiles-dir . --log-format text --log-level info \
  --args '{name: records, after: "records@1", through: "records@2"}'
```

Both runs should return the same four `MPZF_RESULT` lines. The first three contain the images you just saw. The last contains the checkpoint `records@2`.

A consumer applies `new` and `after` as upserts and `delete` as a delete. It can use `before` to check the previous value or to reverse an aggregate. For large volumes, use a dbt model instead of the log. [Choose a pattern](downstream.md).

<a id="publish-a-delivery-with-zero-changes"></a>

## Publish a request that changes nothing

Load the same file under a **new request ID**, as a source does when it sends a delivery twice. Rebuild the stage with `second.csv`. Its upsert already matches the published row and its delete targets a key that is already absent.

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

Activation produces **zero images**. The final command returns only **`records@3`**. The highest sequence in the change log is still 2, so only the returned checkpoint shows that the consumer is up to date.

| Operation | Effect on progress |
| --- | --- |
| Retry an accepted load with its original digest while the ID is still valid | Return its saved receipt. No new sequence. |
| Activate a new request with unchanged values | Advance the checkpoint. No new images. |
| Cancel an unfinished request | Leave the checkpoint unchanged. A later activation can advance past the gap. |

A consumer outside the warehouse should [save the returned checkpoint](reference.md#consumer-checkpoints) after it applies the changes, even when there were none.

[Next · Unblock the queue](queue.md) · [Skip to sensor events](adapt.md)
