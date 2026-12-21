# Contributing to MPZF

Use the [DuckDB walkthrough](examples/consumer/README.md) to try the package. For changes to the generator or warehouse operations, run the acceptance suite from the repository root. It creates a temporary dbt consumer project and an on-disk DuckDB database. Each dbt invocation uses a fresh connection.

## Run the checks

Use Python 3.11 or newer on macOS or Linux. The DuckDB workflow uses Python 3.12 and dbt 2.0.17.

```sh
python3 -m venv .venv
. .venv/bin/activate
python -m pip install 'dbt==2.0.17'
python3 -B tests/acceptance/run.py
```

The run finishes with `Native dbt acceptance passed`. To check just the hand-authored inputs and expected images with Python, run `python3 -B tests/acceptance/run.py --check-fixtures`.

For Snowflake changes, use an empty disposable schema and a local profile. The external runner keeps the managed objects for inspection. After checking the results, remove the disposable schema you created for that run. Use a fresh schema on the next run. [Snowflake setup](docs/snowflake.md) · [Test options and coverage](tests/acceptance/README.md)

## Preview the tutorial

The [published tutorial](https://miguelelgallo.github.io/mpzf/) builds from `docs/tutorial/` and `zensical.toml`. Pull requests that change the site run a strict build. GitHub Actions deploys the built site from `main`. Keep generated files in the ignored `site/` directory.

Run these commands from the repository root with Python 3.12 in a virtual environment.

```sh
python -m pip install 'zensical==0.1.7'
zensical build --clean --strict
zensical serve
```

Open the address printed by Zensical or open `site/index.html` directly for a static copy. Keep the release tag, inputs and displayed results in sync. From a fresh directory, follow the [lab](docs/tutorial/setup.md) against the pinned Git package. Check both expected failures, replay the uncertain package and the export, run the cancellation drill and verify the second dataset. Use a second database to test the restart instructions.

## Report a problem or propose a change

Include the dbt version, adapter, package revision and the smallest synthetic input that reproduces the behavior. Show the commands you ran, the result you expected and the result you observed. For ordering issues, include the full key, package numbers and `_mpzf_row` values. For delta issues, include the starting and ending checkpoints.

Review log excerpts before sharing them. `mpzf_delta` logs complete business values. Keep credentials, account identifiers, profiles, database files and real customer records out of issues and commits.

For a pull request, describe the behavior change and list the checks you ran on each adapter. Add a regression case for a corrected result. When changing activation semantics, check the active rows, ordered images and checkpoint together. Update the walkthrough if the commands or their output change. [Fixtures](tests/acceptance/fixtures) · [Expected results](tests/acceptance/expected) · [Design](docs/adso-dbt-design.md)
