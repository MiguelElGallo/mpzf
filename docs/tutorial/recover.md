# Diagnose and recover a load

After a timeout, first identify the dataset, target database and **original request ID**. An interrupted client can leave a committed write behind. Starting over with a new ID can create a second delivery.

## Return to the same database

If you still have the lab terminal open, skip this block. Otherwise start in the parent directory of `mpzf-lab`. Use the same filename as before.

```sh
cd mpzf-lab &&
. .venv/bin/activate &&
test -f "$PWD/lab.duckdb" &&
export LAB_DB="$PWD/lab.duckdb" &&
ls -l "$LAB_DB"
```

If the command fails or prints no file details, stop and locate the original database. Opening a new file can make all your previous requests appear to be missing.

## Check the receipt

These commands use the DuckDB lab profile. For a different target, confirm the database and schema first. Replace `records` and `refresh` in **each** command with the same dataset and request ID. The lab uses `baseline` for the first delivery, `refresh` for two parts and `reconfirm` for a later one-step delivery.

```sh
dbt run-operation mpzf.mpzf_request_status --profiles-dir . \
  --args '{name: records, request_id: refresh}'
```

If the request exists, compare the saved counts and digests with the **original producer manifest** before deciding what to send or activate. The first query shows the one-step digest. For multipart requests that field is null. Use the second query for the individual parts.

```sh
dbt show --profiles-dir . --inline \
  "select seq, state, input_rows, sha256 from _mpzf_requests
   where object_name='records' and request_id='refresh'"
dbt show --profiles-dir . --limit 20 --inline \
  "select part, first_row, input_rows, sha256 from _mpzf_request_parts
   where object_name='records' and request_id='refresh' order by part"
```

The second query previews up to 20 parts. Compare the **entire** ledger on larger deliveries. In the lab `refresh` has two parts starting at rows 1 and 3. Hash only the original files you have received. For example, with both parts present, compare these two results with the saved digests in part order.

```sh
if test -f first.csv; then python digest.py first.csv; fi
if test -f second.csv; then python digest.py second.csv; fi
```

**If the evidence conflicts, stop.** A ready request can still contain the wrong data. Do not finish or activate it. A sealed `Loaded` request cannot be cancelled. Pause publishers and reconcile it with the source owner. Do not edit the managed tables to skip it.

## Choose the next action

| Receipt | What to do after verifying the input |
| --- | --- |
| Unknown request | Check the target and ID. If no write committed, [restore the stage](#restore-the-stage) and repeat the original load or open the multipart request again. |
| `Writing` with missing parts | [Restore the stage](#restore-the-stage). Replay an uncertain part with its original number and digest or send the next missing part. |
| `Writing` with every part verified | [Finish the delivery](correct.md#seal-the-delivery) with the producer's original totals. |
| `Loaded` and ready | Activate the verified request. After a failed activation, check its state again before retrying. |
| `Loaded` and blocked | [Resolve the earlier request](#find-the-blocker) first. |
| `Activated` | Keep its receipt. After `baseline` continue to [multipart loading](correct.md). After `refresh` continue to [export](changes.md). After `reconfirm` expect checkpoint `records@3`. |
| `Cancelled` | The ID is retired. Give a replacement delivery a new ID. |

If a cancellation times out, check the receipt again. A retry must use the exact same reason, including spaces and case. If finish committed first, the state is `Loaded` and cancellation is no longer available.

## Restore the stage

Before an uncertain write, check the original file and mapping against the manifest. Rebuild only the stage you need. For example, restore the second part without recreating the file or opening another request.

```sh
dbt run --profiles-dir . --select stage_batch --vars '{batch: second}' &&
dbt show --profiles-dir . --inline "select * from stage_second order by _mpzf_row"
```

| Input | Value of `batch` | Table to inspect and load |
| --- | --- | --- |
| `base.csv` | `base` | `stage_base` |
| `first.csv` | `first` | `stage_first` |
| `second.csv` | `second` | `stage_second` |

Stop if the build fails or the rows differ. MPZF trusts the supplied digest. It cannot verify that the table contains the identified file. In production isolate each batch or lock its stage until the write commits.

## Find the blocker

```sh
dbt show --profiles-dir . --limit 20 --inline \
  "select seq, request_id, state, input_rows from _mpzf_requests
   where object_name='records' and state in ('Writing','Loaded') order by seq"
```

The oldest pending request goes first for this dataset. An empty result means nothing is waiting. A different dataset has its own queue.

## Other common failures

| Symptom | Check before retrying |
| --- | --- |
| Digest conflict | Compare the original artifact, mapping and digest with the saved receipt. Never substitute an old digest for changed data. |
| Wrong column, decimal scale or invalid operation | Repair the stage and inspect it again. A failed stage build may leave an older table present. |
| Wrong values already published | Submit a corrective delivery under a new ID. Keep the original history. |
| A late record overwrites a newer version | [Enforce the source ordering policy](contract.md#decide-which-version-wins) before accepting the next batch. |
| Downstream write failed halfway | Reuse the same [bounded export](changes.md#read-the-same-changes-twice) and the last committed consumer position. |

## Start again

With the environment active in `mpzf-lab` and the generated models still present, choose an unused filename. The original file stays intact.

```sh
if test -e "$PWD/second-lab.duckdb"; then
  echo "Stop. Choose an unused filename."
else
  export LAB_DB="$PWD/second-lab.duckdb"
  dbt run-operation mpzf.mpzf_create_registered --profiles-dir . \
    --args '{name: records}' &&
  dbt build --profiles-dir . --select tag:mpzf_adso_records
fi
```

[Check for three zeroes](setup.md#check-the-starting-point), then repeat [the first load](publish.md). If you already generated the sensor models, provision and build `readings` in this new database before using them.
