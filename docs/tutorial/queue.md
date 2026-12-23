# Unblock a queue in DuckDB

Run this optional exercise after [publishing request 3](changes.md#publish-a-request-that-changes-nothing). MPZF publishes each dataset's requests in the order you open them. One request that never finishes blocks every request behind it.

Reproduce that. Open `abandoned` and leave it. Then open `later` and finish it as an empty request, with zero parts and zero rows.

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

**Only cancel a request after the source has stopped sending parts and confirmed that it has withdrawn the request.** Cancellation permanently discards the queued rows and keeps the receipt. You can only cancel a multipart request in the `Writing` state. Here you deliberately left `abandoned` open.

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

The checkpoint jumps from `records@3` to **`records@5`** with no new images. Cancelling request 4 left the checkpoint at 3. Activating the empty request moved it to 5.

In production, [alert on a stuck queue](monitor.md#find-a-blocked-queue) so you find it before the next batch is late.

[Next · Load sensor events](adapt.md)
