# Adapt the framework to another source

The first dataset tracks current state. Now suppose you need to keep **every observation** from a device. Your source is a table with an ingestion offset, device ID, event ID, reading and quality flag. It supplies neither an operation nor an MPZF row number.

Use the same `mpzf-lab` project after [publishing the baseline](publish.md). You'll add a separate dataset named `readings`. Its schema and staging query change. The load, activation and checkpoint rules stay the same.

## Register the new key and types

Use this block in the original lab project. It adds `readings` alongside `records` under `vars.mpzf_adsos`. If `readings` is already present, skip this block. If you've edited the project, place the `readings` entry under that mapping manually.

```sh
if ! grep -q '^    readings:' dbt_project.yml; then
cat >> dbt_project.yml <<'YAML'
    readings:
      primary_key: [device_id, event_id]
      columns:
        - {name: device_id, type: text}
        - {name: event_id, type: int64}
        - {name: measurement, type: 'decimal(12,3)'}
        - {name: verified, type: bool}
YAML
fi
```

## Map a source relation

The `raw_events` query stands in for a frozen source table. Its offsets have gaps, and rows appear out of sequence. The model ranks them by a stable unique offset, assigns consecutive row numbers and maps every event to an upsert.

```sh
cat > models/stage_readings.sql <<'SQL'
{{ config(materialized='table') }}

with raw_events as (
    select * from (values
        (109, 'D1', 42, 18.625, false),
        (101, 'D1', 41, 18.500, true),
        (115, 'D2', 41, 21.000, true)
    ) as events(source_offset, device, event_no, reading, quality_ok)
)
select
    row_number() over (order by source_offset) as _mpzf_row,
    'upsert'::varchar as _mpzf_op,
    device::varchar as device_id,
    event_no::bigint as event_id,
    reading::decimal(12,3) as measurement,
    quality_ok::boolean as verified
from raw_events
SQL
python dbt_packages/mpzf/scripts/generate_adso.py readings --profiles-dir . &&
dbt run-operation mpzf.mpzf_create_registered --profiles-dir . \
  --args '{name: readings}' &&
dbt build --profiles-dir . --select stage_readings tag:mpzf_adso_readings &&
dbt show --profiles-dir . --inline \
  "select * from {{ ref('stage_readings') }} order by _mpzf_row"
```

Expect row numbers 1, 2 and 3 for `D1/41`, `D1/42` and `D2/41`. If your offsets repeat across partitions, use a stable way to break ties that respects source order. Never number rows from an unordered scan.

These example measurements already have at most three decimal places. For real readings, decide whether to reject or round extra digits **before** the cast. DuckDB can round `18.6247` to `18.625`. Check that event IDs are exact integers before converting them too.

## Reuse the same operations

Here the literal SQL file contains the entire fixed payload and mapping, so the lab hashes that file. When querying a real table, digest the immutable source batch including its order and operations. Hashing query text alone would miss changed source rows.

```sh
dbt run-operation mpzf.mpzf_load --profiles-dir . \
  --args "{name: readings, request_id: baseline,
           sha256: '$(python digest.py models/stage_readings.sql)',
           stage_schema: main, stage_identifier: stage_readings}"
```

Check that the load succeeded for `readings` with `"input_rows": 3` and `"seq": 1`. If the receipt differs or you see a digest conflict, stop and [verify the request](recover.md#check-the-receipt).

```sh
dbt run-operation mpzf.mpzf_activate --profiles-dir . \
  --args '{name: readings, request_id: baseline}' &&
dbt show --profiles-dir . --inline \
  "select device_id, count(*) as observations
   from {{ ref('readings__active_view') }} group by device_id order by device_id"
```

Expect **two observations for D1** and **one for D2**. A key of `device_id` alone would have lost one observation. A key of `event_id` alone would have merged two devices. The receipt is `readings@1`. Reusing the ID `baseline` is safe across datasets because each has its own queue and checkpoint.

You’ve now used the same operations for two different goals. The first dataset keeps one current value per record. The second keeps one observation per event.

## Move to your own source

Replace `raw_events` with a stable batch from your landing table or a dbt model. Keep the staging output typed and limited to the registered fields and two technical columns. For a feed that includes removals, map source operations explicitly and set non-key fields to typed nulls on deletes.

Before publishing, reconcile the expected count, validate the ordering fields and handle conflicting rows for the same `(device_id, event_id)`. MPZF permits updates to an existing event key. If events must be immutable, reject conflicting revisions upstream.

[Review the contract for your feed](contract.md) · [Check the recovery procedure](recover.md)
