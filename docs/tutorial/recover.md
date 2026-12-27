# Diagnose and recover a load

After a timeout, the database may have committed the rows even though your task failed. **Keep the original request ID.** Retrying with the same ID and digest is safe. A new ID queues the same rows again.

If you have an error message, [look it up first](#find-the-error-message). Otherwise check the receipt.

## Return to the same database

In your own project, use the same dbt target as the failed run and skip to [the receipt](#check-the-receipt). The commands on this page use the lab's DuckDB profile.

If you still have the lab terminal open, skip this block. Otherwise start in the parent directory of `mpzf-lab`. Set `lab_file` to the database you were using when the command timed out. If you followed [Start again](#start-again), change `lab.duckdb` to `second-lab.duckdb` before running the block. Both files can exist.

```sh
lab_file=lab.duckdb
cd mpzf-lab &&
. .venv/bin/activate &&
test -f "$PWD/$lab_file" &&
export LAB_DB="$PWD/$lab_file" &&
ls -l "$LAB_DB"
```

If the command fails or prints no file details, stop and locate the original database. Opening a new file can make all your previous requests appear to be missing.

## Check the receipt

MPZF saves a **receipt** for each request. It tells you how many rows MPZF accepted and which step the request reached.

Replace `records` and `refresh` in **each** command with the same dataset and request ID. In the lab, `baseline` loads `base.csv`, `refresh` groups two files together and `reconfirm` loads `second.csv` again under a new ID.

```sh
dbt run-operation mpzf.mpzf_request_status --profiles-dir . \
  --args '{name: records, request_id: refresh}'
```

If the request exists, compare it with the original **manifest**, the source's list of expected files, counts and file fingerprints (digests). The first query shows the digest for a one-step load. For a request loaded in parts that field is null. Use the second query for the individual parts.

```sh
dbt show --profiles-dir . --inline \
  "select seq, state, input_rows, sha256 from _mpzf_requests
   where object_name='records' and request_id='refresh'"
dbt show --profiles-dir . --limit 20 --inline \
  "select part, first_row, input_rows, sha256 from _mpzf_request_parts
   where object_name='records' and request_id='refresh' order by part"
```

The second query previews up to 20 parts. For a larger request, increase the limit to check **every part**. In the lab `refresh` has two parts starting at rows 1 and 3. Run the lab's helper on the original files you have and compare each result with the digest saved for that part.

```sh
if test -f first.csv; then python digest.py first.csv; fi
if test -f second.csv; then python digest.py second.csv; fi
```

**If the evidence conflicts, stop.** `ready_to_activate` only checks the queue, not the data. Do not finish or activate the request. If it's still `Writing`, you can [cancel it](queue.md#cancel-only-the-abandoned-request). A `Loaded` request cannot be cancelled. Pause the jobs that publish changes and check the files with the source owner. Do not edit the managed tables to skip the request.

## Choose the next action

| Receipt | What to do after verifying the input |
| --- | --- |
| Unknown request | Check the target and ID. If no write committed, [restore the stage](#restore-the-stage) and repeat the original load or open the multipart request again. |
| `Writing` with missing parts | [Restore the stage](#restore-the-stage). Replay an uncertain part with its original number and digest or send the next missing part. |
| `Writing` with every part verified | [Finish loading](correct.md#finish-loading-both-files) with the original totals from the source. |
| `Loaded` and ready | Activate the verified request. After a failed activation, check its state again before retrying. |
| `Loaded` and blocked | [Resolve the earlier request](#find-the-blocker) first. |
| `Activated` | Keep its receipt. After `baseline` continue to [multipart loading](correct.md). After `refresh` continue to [export](changes.md). After `reconfirm` expect checkpoint `records@3`. |
| `Cancelled` | The ID is retired. Use a new ID for a replacement request. |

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

## Find the error message

Messages that start with `MPZF_INPUT` mean the input or the order of operations is wrong. A retry fails again until you fix the cause. `MPZF_BACKEND` points to the target, its settings or the managed tables.

| Message contains | Cause and fix |
| --- | --- |
| `request content differs` or `part content differs` | This ID or part was accepted with another digest. Find out which data is right. Send different data under a new ID. |
| `after earlier pending request` | The named request is ahead in the queue. [Resolve it first](#find-the-blocker). |
| `request input is still being written` | Finish the request before you activate it. |
| `request parts or rows differ from expected totals` | A part is missing, or the totals are wrong. Compare with the manifest. |
| `part must follow the preceding committed part` | Send the parts in order, starting at 1. |
| `request input is already complete` | The request is closed. Send more data under a new ID. |
| `request is cancelled` | The ID is retired. Use a new one. |
| `only a Writing multipart request can be cancelled` | It is already `Loaded` or `Activated`, or `mpzf_load` created it. |
| `invalid staged record type, operation or value` | Look for a null key, a null in a required column, a delete with values, or an `_mpzf_op` other than `upsert` or `delete`. |
| `stage ordinals must be unique and contiguous from one` | `_mpzf_row` has gaps or duplicates, or doesn't start at 1. |
| `missing staged column`, `unexpected staged column` or `must have type` | The stage doesn't match the registered columns. On Snowflake, also check for unquoted column names. |
| `inbound rows do not match request` | The queued rows failed a count, ordinal, request ID or value check. Pause writers. Compare the inbound view and receipt with the original input. Have the database owner restore consistent data from a trusted backup before retrying the same request. |
| `inbound rows already exist`, `inbound rows exceed`, `outside the pending range` or `unpublished images` | The queue, counters or history disagree with the receipts. Pause writers and check whether all managed tables were restored together. Ask the database owner to recover a consistent set. |
| `incompatible physical column`, `unexpected physical table shape` or `unmanaged or missing physical table` | Check the target. A managed table may have been altered or replaced. Pause writers and have the database owner verify the schema, ownership marker and data before retrying. Changing a decimal column back cannot recover lost digits. |
| `unknown object` | The dataset isn't provisioned in this target. Check the target, then run `mpzf_create_registered`. |
| `incompatible definition` | The registered columns or key changed. [Create a new dataset](install.md#change-a-schema-later). |
| `must be an existing schema with exact catalog spelling` | Create the schema, or fix the case in your profile. |
| `QUOTED_IDENTIFIERS_IGNORE_CASE` | Set it to `FALSE` for new Snowflake sessions. |

## Other common failures

| Symptom | Check before retrying |
| --- | --- |
| Digest conflict | Compare the original file, staging model and digest with the saved receipt. Never send an old digest with changed data. |
| The stage model failed to build | Fix it and build again before you load. An older table may still be there. |
| An audit failed before finish | [Cancel the request](pipeline.md#when-the-audit-fails) and send corrected data under a new ID. |
| Wrong values already published | Load the corrected rows under a new request ID. Keep the original history. |
| A late record overwrites a newer version | [Enforce the source ordering policy](contract.md#decide-which-version-wins) before accepting the next batch. |
| A job stopped halfway through copying changes | [Read the same changes again](changes.md#read-the-same-changes-twice) using the last checkpoint the job saved and the same end checkpoint. |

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
