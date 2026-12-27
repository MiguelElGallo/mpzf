# dbt acceptance tests

Run with Python 3.11 or newer and dbt 2 on `PATH`. The default run installs this package into a temporary consumer project, generates its models by ADSO name and exercises a new on-disk DuckDB database. Each dbt invocation opens its own connection.

```sh
python3 -B tests/acceptance/run.py
```

Use `--dbt /path/to/dbt` to select the executable. Use `--check-fixtures` to replay the hand-authored input and expected images without dbt.

For Snowflake, create a fresh, empty, disposable schema first. Set the profile target's database and schema names exactly as stored in the catalog. Before writing, the runner checks that the schema exists and contains zero tables or views visible to the selected role. Repeat `--connection PROFILE[:TARGET]` to test multiple targets. [Snowflake setup](../../docs/snowflake.md)

```sh
python3 -B tests/acceptance/run.py \
  --profiles-dir /path/to/profiles \
  --connection mpzf_test:snowflake
```

The runner writes tables and views in the selected schema. An external test target keeps its managed objects and history for inspection. Use a fresh schema for each rerun.

The fixture check independently reconstructs active state from the request fixtures and compares it with replay of the expected change images.

## Storage and recovery checks

The local run deliberately narrows the decimal scale in each managed table, drops a timestamp column and changes an ownership marker. The next load must fail without consuming a sequence. It also removes or alters the winning correction in an accepted request. Each refusal must preserve the queue as found, the receipt, active rows, history and checkpoint. After repair, retrying must publish 125.00.

The [partial restore cases](integrity_checks.py) use a separate object to check for leftover inbound rows, images at loaded or cancelled sequences and a counter behind the queue. An empty delivery must still be empty after repair and retry. The [CLI cases](delta_checks.py) distinguish literal escape sequences from Unicode line separators and check fractional decimals with up to 37 places.

The local runner also runs the [generator tests](test_generator.py). Run them alone with `python3 -B tests/acceptance/test_generator.py` to check malformed bundles, interrupted recovery and concurrent editor changes without dbt.

## Fixture and lifecycle coverage

The [DuckDB verification plan](../../docs/adso-dbt-design.md#duckdb-verification-plan) and [twelve cycle results](../../docs/adso-verification.md#duckdb-edge-cases) describe the boundary checks. One-step deliveries reverse the physical column and row order while preserving the original ordinals. In `order_lines.r7`, a delete followed by restoration must leave the original timestamp unchanged. The fixture validator rejects identical before and after images.

The local run deliberately fails a multipart receipt insert with a temporary unique index, verifies the previous packages and retries the append. At the end of the local run the test moves the order sequence counter to one below the signed 64-bit limit. This simulated jump runs only in the disposable local database. External targets skip it.

The warehouse run uses typed staged relations with explicit input ordinals. It checks invalid ordinals and null keys, durable load and activation retries, request ID conflicts, FIFO activation, cursor bounds, and an empty request for each ADSO. Direct SQL reads compare the exact active, inbound, and change-log contents in the physical tables and generated views. The tests compare each active timestamp and each generated change image timestamp with the receipt for the corresponding activation. For active records, the expected timestamp comes from the most recent effective change to the full business key. The runner checks the generated model's source dependencies, verifies that a persisted delta SQL view follows the committed checkpoint and returns the same image timestamps, and compares the JSON delta with the existing fixtures. A full refresh runs with existing active rows, history, and a pending request. A final unselected `dbt build` exercises the entire consumer project with both ADSOs installed.

The multipart tests use separate dbt invocations to observe committed inbound rows before request completion. They check shared request IDs, global row ordinals, exact change images, finish totals, retry receipts, and status timestamps. Inbound timestamps match the one-step receipt or the observed window for the individual package. A package retains its original timestamp through append and finish retries. An unfinished request blocks later activation in its own ADSO. The other ADSO has an independent request with the same ID and sequence number. The suite also activates an empty multipart request and checks that its checkpoint advances.

In `line_notes` request `r1`, package 1 has a provisional value for `("A ", 1)` at row 3. Package 2 is empty. The same full key appears at local row 1 in package 3 and receives request-wide ordinal 4. The tests expect a single `new` image for that key at ordinal 4 with the final value.

DuckDB also tests physical key order, rejection of a generated view alias that would collide with a managed table, and atomic activation failure. An enforced index makes a correction fail during the active table write, after the activation transaction has written change images. The test verifies the old active rows, history, checkpoint, and inbound queue before removing the index and retrying.

The local run seeds separate DuckDB databases with the 0.1 and 0.2 table definitions. It checks request status and JSON history before provisioning, then compares the schema before and after those reads. On the original 0.1 tables, SQL delta returns a nullable timezone-aware activation column with null values and leaves the writer guard unchanged.

After upgrading from 0.1, unknown historical timestamps stay null and the queued request activates with the expected images. After upgrading from 0.2, a queued one-step load recovers its recorded load timestamp and an older multipart load keeps null receive times. The runner resumes an open legacy multipart load, verifies that the new package carries its own receive time through replay and finish, and activates the combined rows into the expected change images. An active row whose latest effective change has an unknown activation time stays null even if the preceding change has a known time.

The generator checks install a consumer macro also named `generate_adso` and verify that the writer calls the MPZF macro. They also check that regeneration preserves an edited bundle and recovers an interrupted upgrade while a downstream model references the change-log view.

## 1.1 lifecycle cases

After comparing both ADSOs with the reference fixtures, the suite opens a partial delivery at `line_notes` sequence 5 and queues a sealed correction at sequence 6. With both pending, a full refresh with a model aliased to `LINE_NOTES__ACTIVE` must fail through the configured startup hook.

The test then cancels sequence 5 and verifies that the accepted package digests and cancellation time survive retries. Sequence 6 updates one key and deletes another. A saved export view stays at `line_notes@4` while the live view picks up three new images. A final empty delivery at sequence 7 returns only the new checkpoint when read from `line_notes@6`. The suite compares SQL column types and rejects invalid cursors, including a cancelled sequence above the current checkpoint.

The local DuckDB run checks unselected seed and snapshot aliases, allows a valid destination in another schema and rejects provisioning and exporting with `MAIN` when the catalog contains `main`. It distinguishes the literal four characters `\x00` from a NUL byte in both request IDs and cancellation reasons. A forced constraint failure after inbound deletion checks that cancellation rolls back the rows, request and package receipts together.
