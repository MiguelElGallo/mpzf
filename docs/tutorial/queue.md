# Unblock a queue in DuckDB

Run this optional drill **after** the [zero-change delivery](changes.md#publish-a-delivery-with-zero-changes). Open a test request, then queue a later empty delivery whose producer confirms zero parts and zero rows.

```sh
dbt run-operation mpzf.mpzf_begin_load --profiles-dir . \
  --args '{name: records, request_id: abandoned}' &&
dbt run-operation mpzf.mpzf_begin_load --profiles-dir . \
  --args '{name: records, request_id: later}' &&
dbt run-operation mpzf.mpzf_finish_load --profiles-dir . \
  --args '{name: records, request_id: later, expected_parts: 0, expected_rows: 0}'
```

The last result should say `Loaded` with `ready_to_activate` false. Check the queue. Sequence 4 is still `Writing` and holds up sequence 5.

```sh
dbt show --profiles-dir . --limit 20 --inline \
  "select seq, request_id, state, input_rows from _mpzf_requests
   where object_name='records' and state in ('Writing','Loaded') order by seq"
```

You should see `abandoned` followed by `later`. If your queue differs, stop and [inspect the requests](recover.md).

## Cancel only the abandoned request

**Only cancel a delivery that the producer has stopped and withdrawn.** Cancellation permanently discards its queued rows and retains the audit receipt. Only a `Writing` multipart request can be cancelled. The following command targets the deliberately abandoned lab request.

```sh
dbt run-operation mpzf.mpzf_cancel_load --profiles-dir . \
  --args '{name: records, request_id: abandoned, reason: "Test feed withdrawn"}' &&
dbt run-operation mpzf.mpzf_request_status --profiles-dir . \
  --args '{name: records, request_id: later}'
```

Verify that `later` is ready. Activate it and inspect progress.

```sh
dbt run-operation mpzf.mpzf_activate --profiles-dir . \
  --args '{name: records, request_id: later}' &&
dbt run-operation mpzf.mpzf_delta --profiles-dir . \
  --args '{name: records, after: "records@3"}'
```

The checkpoint jumps to **`records@5`** with no new images. Cancellation did not publish data. The confirmed empty delivery advanced the cursor past the cancelled sequence.

[Next · Load sensor events](adapt.md)
