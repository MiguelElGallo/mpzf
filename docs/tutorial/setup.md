# Set up a dataset in DuckDB

You'll create a local DuckDB database and use dbt to publish four sample records. Then you'll load two files and run the same query before and after you publish the changes. You'll create all the sample data here.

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

Two systems, `east` and `west`, each assign their own record numbers. Look at these two rows from the sample data.

| source_id | record_id | revision | status |
| --- | --- | ---: | --- |
| east | 007 | 1 | ready |
| west | 007 | 1 | hold |

If you change the status of record `007`, which row should change? The record number alone can't tell you. You need the source system too. The columns that identify one record form its **primary key**.

Create `dbt_project.yml` to define a dataset named `records`. Look for `primary_key` below. The revision and status can change without creating a different record. Using `text` for the record number keeps the zeroes in `007`.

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

MPZF calls a dataset it manages an **advanced DataStore Object** (ADSO). That's where the name `mpzf_adsos` comes from. The `on-run-start` check stops dbt if another model targets one of MPZF's reserved table names.

## Connect dbt and install MPZF

The profile tells dbt which database to use. The package file tells it which version of MPZF to install. Each `--profiles-dir .` tells dbt to look for the profile in this directory.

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

Look for `Installed mpzf`. If `lab.duckdb` already exists, stop and choose a new lab directory. The profile requires `LAB_DB` so each command uses the same database.

## Create the tables and views

The first command writes SQL files for dbt under `models/adsos/records/`. The second creates the tables where MPZF stores your data. The third creates three views. A **view** is a saved SQL query you can use like a table.

```sh
python dbt_packages/mpzf/scripts/generate_adso.py records --profiles-dir . &&
dbt run-operation mpzf.mpzf_create_registered --profiles-dir . \
  --args '{name: records}' &&
dbt build --profiles-dir . --select tag:mpzf_adso_records
```

Use a different view for each question.

| Question | View |
| --- | --- |
| Which rows have I loaded but not published yet? | `records__inbound_view` |
| Which records are currently published? | `records__active_view` |
| Which records changed when I published the data? | `records__change_log_view` |

## Check the starting point

Run a SQL query with `dbt show`. Here `ref('records__active_view')` tells dbt which view to query.

```sh
dbt show --profiles-dir . --inline \
  "select last_load_seq, checkpoint,
          (select count(*) from {{ ref('records__active_view') }}) as active_rows
   from _mpzf_objects where object_name='records' and state='Ready'"
```

Expect **one row with three zeroes**.

| last_load_seq | checkpoint | active_rows |
| ---: | ---: | ---: |
| 0 | 0 | 0 |

You haven't started a load, published an update or added any records to the active view. Checking all three matters because the active view can still be empty while rows are waiting to be published. If the result differs, [choose a fresh database](recover.md#start-again) before continuing.

[Next · Validate input and publish the first version](publish.md)
