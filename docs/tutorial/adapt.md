# Keep each reading from a sensor

`records` keeps the latest state per entity. Event data needs a different grain. If the key is only `device_id`, each reading replaces the one before. Add the event number to the key and you keep **every reading**.

Use the same `mpzf-lab` project after [publishing the first four records](publish.md). You'll add a separate dataset named `readings` and use the same commands to load and publish its rows.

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

## Put the readings in order

The `raw_events` query supplies three sample readings. The first field, `source_offset`, gives each reading's position in the source. The positions are out of order and have gaps. The model sorts by that field to assign consecutive MPZF row numbers and treats each reading as an upsert.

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

The SQL file contains all three readings and the instructions for preparing them. Use the file to calculate the digest. For a real table, calculate the digest from the source data, including row order and operations. The query text can stay the same even when the data changes.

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

Expect **two observations for D1** and **one for D2**. A key of `device_id` alone would have lost one observation. A key of `event_id` alone would have merged two devices. The activation receipt includes the checkpoint `readings@1`. Reusing the ID `baseline` is safe across datasets because each has its own queue and checkpoint.

The operations are the same for both datasets. The key decides whether you store state or events.

## Move to your own source

Replace `raw_events` with a stable batch from your landing table or a dbt model. Keep the staging output typed and limited to the registered fields and two technical columns. For a feed that includes removals, map source operations explicitly and set non-key fields to typed nulls on deletes.

Before publishing, reconcile the expected count, validate the ordering fields and handle conflicting rows for the same `(device_id, event_id)`. MPZF permits updates to an existing event key. If events must be immutable, reject conflicting revisions upstream.

You've finished the tutorial. Next, [run a load from your scheduler](pipeline.md) with the same lab files, or [install MPZF in your own project](install.md).
