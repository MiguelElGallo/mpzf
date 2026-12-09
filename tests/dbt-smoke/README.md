# dbt 2 transaction smoke

Run this standalone project with dbt 2 and a profile named `mpzf_probe`.
From the repository root, create an isolated DuckDB profile and run the operation.

```sh
smoke_dir="$(mktemp -d)"
cat > "$smoke_dir/profiles.yml" <<YAML
mpzf_probe:
  target: local
  outputs:
    local:
      type: duckdb
      path: "$smoke_dir/smoke.duckdb"
      schema: main
      threads: 1
YAML
dbt run-operation activation_smoke --project-dir tests/dbt-smoke \
  --profiles-dir "$smoke_dir" --target local \
  --target-path "$smoke_dir/target-local" --log-path "$smoke_dir/log-local"
```

For Snowflake, add a `trial` output of type `snowflake` to the same profile.
Use your existing authenticated trial settings and a role, warehouse, database,
and schema that can run queries and create session temporary tables.

```sh
dbt run-operation activation_smoke --project-dir tests/dbt-smoke \
  --profiles-dir "$smoke_dir" --target trial \
  --target-path "$smoke_dir/target-trial" --log-path "$smoke_dir/log-trial"
```

A passing run prints one `MPZF_ACTIVATION_SMOKE_OK_<invocation>` marker.
The operation submits one adapter call so the temporary tables live in the
same database session as both transactions. It checks that rollback restores
the inbound rows, active rows, empty change log and activation receipt. It
then checks that commit consumes the inbound rows, advances the receipt, and
records the winning source row's before and after images as parts 0 and 1
with amounts 100 and 125 respectively.

Snowflake's query history can correlate the returned marker to the submitted
scripting block by searching its query text for the full marker. The probe
uses synthetic values and session temporary tables. It checks transaction
behavior for this fixture. Run the package acceptance suite to check the
production macros.
