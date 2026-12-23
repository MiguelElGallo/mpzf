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

The [published tutorial](https://miguelelgallo.github.io/mpzf/) includes only pages under `docs/tutorial/`. The [Tutorial workflow](.github/workflows/pages.yml) runs a strict Zensical build in two ways.

- **Automatic builds** run on pull requests and pushes to `main` that change `docs/tutorial/**`, `zensical.toml` or `.github/workflows/pages.yml`. A pull request or push to `main` that changes only other files skips this automatic build.
- **Manual builds** use `workflow_dispatch`. You can start one from [Actions → Tutorial → Run workflow](https://github.com/MiguelElGallo/mpzf/actions/workflows/pages.yml) even when none of those paths changed.

Successful push and manual runs on `main` deploy to GitHub Pages. Pull requests only build the site. Keep generated files in the ignored `site/` directory.

Zensical only checks the tutorial. For other Markdown files such as `README.md`, `CONTRIBUTING.md`, `docs/adso-verification.md` and files in `docs/reviews/`, check the Markdown preview and follow any changed links on GitHub.

Run these commands from the repository root with Python 3.12 in a virtual environment.

```sh
python -m pip install 'zensical==0.1.7'
zensical build --clean --strict
zensical serve
```

Open the address printed by Zensical or open `site/index.html` directly for a static copy.

## Review a tutorial change

Write for data engineers who already use dbt and SQL. Explain MPZF's behavior, its guarantees and what they must decide. Skip definitions of views, keys and models. Read the opening page before looking at the code. Can you tell when to use MPZF, where the data goes and what a query returns while a file is missing? Introduce each MPZF term when the example first needs it. Make clear which tables and views the lab creates and which applications are only examples of how to use them.

Then follow the [lab](docs/tutorial/setup.md) in a fresh directory against the pinned Git package. Compare the same query after each file, after finishing the load and after activation. Check both expected failures, retry the first file and the export, run the cancellation exercise and verify the second dataset. Use a second database to test the restart instructions. Then follow the [scheduler](docs/tutorial/pipeline.md), [downstream](docs/tutorial/downstream.md) and [monitoring](docs/tutorial/monitor.md) guides in that order. They share one new database in the same lab project. Keep the release tag, inputs and displayed results in sync.

## Report a problem or propose a change

Include the dbt version, adapter, package revision and the smallest synthetic input that reproduces the behavior. Show the commands you ran, the result you expected and the result you observed. For ordering issues, include the full key, package numbers and `_mpzf_row` values. For delta issues, include the starting and ending checkpoints.

Review log excerpts before sharing them. `mpzf_delta` logs complete business values. Keep credentials, account identifiers, profiles, database files and real customer records out of issues and commits.

For a pull request, describe the behavior change and list the checks you ran on each adapter. Add a regression case for a corrected result. When changing activation semantics, check the active rows, ordered images and checkpoint together. Update the walkthrough if the commands or their output change. [Fixtures](tests/acceptance/fixtures) · [Expected results](tests/acceptance/expected) · [Design](docs/adso-dbt-design.md)
