# Run a load from your scheduler

Turn the tutorial's commands into one task that your scheduler can run and retry. The task loads every file in a manifest, audits the queued rows and publishes them only if the audit passes.

```mermaid
flowchart LR
  A[Verify<br/>digests] --> B[Begin<br/>request]
  B --> C[Stage and<br/>append each part]
  C --> D{Audit<br/>passes?}
  D -->|yes| E[Finish]
  E --> F[Activate]
  F --> G[Build<br/>downstream]
  D -->|no| H[Fix or cancel]
```

## Settle three rules first

**Name the batch, not the attempt.** Use an ID such as `2026-07-02` or the source's delivery ID. If the ID contains a run ID or the current time, each retry becomes a new request and loads the rows again.

**Audit before you finish.** You can cancel a request while it is `Writing`. Once it is `Loaded` you can't, and it blocks everything behind it until you activate it. `mpzf_load` goes straight to `Loaded`, so use it only when you've already tested the stage. The multipart operations work for a single file too.

**Open requests in source order.** MPZF publishes requests in the order you open them. It doesn't read dates in your IDs. If you backfill Monday after publishing Tuesday, Monday's values win. [Handle late data](contract.md#decide-which-version-wins) before it reaches MPZF.

## Try it in the lab

These steps reuse the files and staging model from the [tutorial](setup.md). Work in `mpzf-lab` with the environment active, and use a new database so the sequence numbers match.

```sh
export LAB_DB="$PWD/pipeline.duckdb"
test ! -e "$LAB_DB" &&
dbt run-operation mpzf.mpzf_create_registered --profiles-dir . \
  --args '{name: records}' &&
dbt build --profiles-dir . --select tag:mpzf_adso_records
```

### Describe each delivery

A **manifest** records what the source says it sent. Here you write it by hand. In production it should come from the source system. If you count the files you received, you can't detect a missing one.

```sh
cat > day1.json <<'JSON'
{
  "dataset": "records",
  "request_id": "2026-07-01",
  "parts": [
    {"file": "base.csv", "rows": 4,
     "sha256": "1fcbe58a53415335270a0131ab4ffecb8af3ce1caf72ebe6045a4dd65e5dc4f9"}
  ]
}
JSON
cat > day2.json <<'JSON'
{
  "dataset": "records",
  "request_id": "2026-07-02",
  "parts": [
    {"file": "first.csv", "rows": 2,
     "sha256": "cb0dc0e74ac64ca4275a20d66929a6499eb85e4cce053fcc97f12903434f2c97"},
    {"file": "second.csv", "rows": 2,
     "sha256": "37aa414e36d1a0479505c921d552d69b1ea5f14d323c1fabe9f52b07069d1e3c"}
  ]
}
JSON
```

### Audit the queued rows

Write the audit as a dbt test on the inbound view. This one checks the status codes. Add your own rules for ranges, references or row counts.

```sh
mkdir -p tests
cat > tests/records_pending_audit.sql <<'SQL'
{% set request_id = var('request_id', none) %}

select *
from {{ ref('records__inbound_view') }}
where _mpzf_op = 'upsert'
  and (status is null
       or status not in ('ready', 'hold', 'review', 'paused', 'pending', 'closed'))
  {% if request_id %}
  and _mpzf_request_id = '{{ request_id }}'
  {% endif %}
SQL
```

Keep the default for `request_id`. A `dbt build` that selects the view also runs this test, and it would fail to compile without one.

### Write the task

```sh
cat > load_manifest.py <<'PY'
import hashlib
import json
import subprocess
import sys
from pathlib import Path

manifest = json.loads(Path(sys.argv[1]).read_text())
parts = manifest["parts"]


def dbt(*args):
    subprocess.run(["dbt", *args, "--profiles-dir", "."], check=True)


def mpzf(operation, **extra):
    args = {"name": manifest["dataset"], "request_id": manifest["request_id"], **extra}
    dbt("run-operation", f"mpzf.{operation}", "--args", json.dumps(args))


for part in parts:
    if hashlib.sha256(Path(part["file"]).read_bytes()).hexdigest() != part["sha256"]:
        sys.exit(f"{part['file']} does not match the manifest")

mpzf("mpzf_begin_load")
for number, part in enumerate(parts, start=1):
    batch = Path(part["file"]).stem
    dbt("run", "--select", "stage_batch", "--vars", json.dumps({"batch": batch}))
    mpzf("mpzf_append_load", part=number, sha256=part["sha256"],
         stage_schema="main", stage_identifier=f"stage_{batch}")

dbt("test", "--select", "records_pending_audit",
    "--vars", json.dumps({"request_id": manifest["request_id"]}))

mpzf("mpzf_finish_load", expected_parts=len(parts),
     expected_rows=sum(part["rows"] for part in parts))
mpzf("mpzf_activate")
PY
python load_manifest.py day1.json && python load_manifest.py day2.json
```

`check=True` stops the task at the first dbt command that fails, so nothing is activated after a failed load or audit. Look for the cursor in the last `MPZF_RESULT` line of each day, `records@1` and then `records@2`.

### Retry the whole task

Run the second day again, as your scheduler would after losing contact with the worker.

```sh
python load_manifest.py day2.json
```

It succeeds and still reports `records@2`. MPZF recognized every step and returned the saved receipts.

| Operation | What a retry with the same arguments does |
| --- | --- |
| `mpzf_begin_load` | Returns the existing request in its current state |
| `mpzf_append_load`, `mpzf_load` | Return the saved receipt without reading the stage |
| `mpzf_finish_load` | Checks the totals again and returns the receipt |
| `mpzf_activate` | Returns the original counts and cursor |
| `mpzf_cancel_load` | Returns the original cancellation, if the reason matches exactly |

## When the audit fails

The request stays `Writing` and active doesn't change. Later requests for that dataset can load, but they can't be activated yet.

Accepted parts can't be edited. If the data is wrong, cancel the request and send the corrected files under a new ID, such as `2026-07-03-r2`.

```sh
dbt run-operation mpzf.mpzf_cancel_load --profiles-dir . \
  --args '{name: records, request_id: "2026-07-03", reason: "Failed audit"}'
```

This command is for a request you've opened under that ID. In the lab it reports `unknown request` until you do.

## Configure the scheduler

| Setting | Recommendation |
| --- | --- |
| Concurrency | Run one MPZF writer at a time per schema. All datasets in a schema share a lock. In Airflow, use a pool with one slot. DuckDB also allows only one writing process per file. |
| Order | Run batches for a dataset one after another, oldest first. In Airflow, set `max_active_runs=1` and `depends_on_past=True`. |
| Retries | Safe for timeouts and lost connections, as shown above. |
| Don't retry | Errors that contain `MPZF_INPUT`. The input or the order is wrong, so a retry fails again until you fix the cause. [Look up the message](recover.md#find-the-error-message). |
| Downstream | Start it after `mpzf_activate` succeeds, not after the load. |
| Logs | dbt logs one `MPZF_RESULT` JSON line per operation. Save `seq`, `input_rows` and `cursor` with your run metadata. `mpzf_delta` also logs business values. |

## Choose a digest for tables

With files, hash the bytes. A batch that is already in the warehouse has no file to hash. MPZF only checks whether two digests are equal, so you can hash an identifier that fully determines the rows.

- **A versioned table**, such as Iceberg or Delta. Hash the table name, snapshot ID and the version of your staging model.
- **An immutable landing partition.** Hash the partition name and a load ID that changes if the partition is rewritten.
- **A mutable table.** Copy the batch to an immutable table first.

Don't hash the staging SQL alone. The same query can return different rows tomorrow, and MPZF would treat the new batch as a retry of the old one.

[Next · Build models from the changes](downstream.md) · [Monitor the queue](monitor.md)
