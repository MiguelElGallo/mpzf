# Set up a dataset in DuckDB

You'll create a dbt project and an empty DuckDB database. Then you'll publish four records, interrupt a delivery and check that readers still see the previous version. The lab uses synthetic data.

## Create a working directory

Use Bash or zsh on macOS or Linux with Git and Python 3.12 including `venv` and pip. Installation needs internet access. Check that `python3` points to the intended interpreter.

```sh
python3 --version
git --version
```

Start in a directory where `mpzf-lab` does not exist. Keep this terminal open throughout the lab. Stop if a command fails unless a step explicitly asks you to provoke a failure.

```sh
mkdir mpzf-lab && cd mpzf-lab
pwd
```

Confirm the path ends in `mpzf-lab` before writing any files. Create the environment and install the tested dbt version. It includes the DuckDB adapter.

```sh
python3 -m venv .venv &&
. .venv/bin/activate &&
python -m pip install 'dbt==2.0.17' &&
dbt --version &&
mkdir models
```

Check that dbt prints `2.0.17`. Keep using this version for the lab.

## Choose a key

Two independent sources can both send record `007`. The ordered pair `(source_id, record_id)` distinguishes them. Keep identifiers as text to preserve leading zeroes. A revision identifies a version of that record, so it belongs outside the key.

```sh
cat > dbt_project.yml <<'YAML'
name: loading_lab
version: '1.0.0'
config-version: 2
profile: loading_lab
on-run-start:
  - "{{ mpzf.mpzf_check_destinations() }}"
vars:
  mpzf_adsos:
    records:
      primary_key: [source_id, record_id]
      columns:
        - {name: source_id, type: text}
        - {name: record_id, type: text}
        - {name: revision, type: int64}
        - {name: status, type: text, nullable: true}
YAML
```

MPZF calls this managed dataset an **advanced DataStore Object (ADSO)**. Here its name is `records`. The startup hook checks dbt destinations for collisions with managed storage.

## Connect dbt and install MPZF

The profile keeps the database on disk between commands. Each `--profiles-dir .` tells dbt to read the profile in this directory.

```sh
cat > profiles.yml <<'YAML'
loading_lab:
  target: local
  outputs:
    local:
      type: duckdb
      path: "{{ env_var('LAB_DB') }}"
      schema: main
      threads: 1
YAML
cat > packages.yml <<'YAML'
packages:
  - git: "https://github.com/MiguelElGallo/mpzf.git"
    revision: "v1.1.0"
YAML
export LAB_DB="$PWD/lab.duckdb"
test ! -e "$LAB_DB" && dbt deps --profiles-dir .
```

Look for `Installed mpzf`. If the file already exists, stop and choose a new lab directory. The profile requires `LAB_DB` so a forgotten path cannot silently select a different database.

## Generate, provision and build

The generator writes dbt models under `models/adsos/records/`. Provisioning creates durable storage. The build creates the views you'll query.

```sh
python dbt_packages/mpzf/scripts/generate_adso.py records --profiles-dir . &&
dbt run-operation mpzf.mpzf_create_registered --profiles-dir . \
  --args '{name: records}' &&
dbt build --profiles-dir . --select tag:mpzf_adso_records
```

Expect three views for queued rows, active rows and change history.

## Check the starting point

Use `dbt show` to run a query. The `ref` expression resolves a dbt model to its relation in DuckDB.

```sh
dbt show --profiles-dir . --inline \
  "select last_load_seq, checkpoint,
          (select count(*) from {{ ref('records__active_view') }}) as active_rows
   from _mpzf_objects where object_name='records' and state='Ready'"
```

Expect **one row with three zeroes**. An empty active view can still have pending requests or earlier publications. If the result differs, [choose a fresh database](recover.md#start-again) before continuing.

[Next · Validate input and publish the first version](publish.md)
