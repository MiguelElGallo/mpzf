# ADSO verification

## Tutorial review

The [data loading tutorial](tutorial/index.md) was tested in a new dbt project with Python 3.12.13, dbt 2.0.17 and the public MPZF v1.1.0 Git package. The DuckDB lab used synthetic data. Snowflake was outside this tutorial run.

| Exercise | Observed result |
| --- | --- |
| [Validate a batch](tutorial/publish.md) | A null key rejected the batch with zero inbound rows and zero receipts. The baseline queued four records while active stayed empty. Activation retained both sources' copies of ID `007`. |
| [Resume a delivery](tutorial/correct.md) | Replaying the first part left two queued rows. An early finish failed. After the second part, one update and one delete produced three images. The unchanged and omitted records survived. |
| [Read changes](tutorial/changes.md) | Both bounded reads returned the same three changes and `records@2`. A new delivery of unchanged data produced only `records@3`. |
| [Unblock the queue](tutorial/queue.md) | Sequence 4 blocked 5. Cancelling 4 made the empty request ready. Its activation produced only `records@5`. Reopening the original database preserved the receipts. The workflow through sequence 5 also passed in a second database. |
| [Adapt the schema](tutorial/adapt.md) | Offsets 101, 109 and 115 became ordinals 1, 2 and 3. A different key with decimal measurements and Boolean flags retained two events for D1 and one for D2 at `readings@1`. |

Three independent reviewers checked the guide and rechecked the revisions. All three passed. The reports document the initial findings, changes and limits of the tests.

- [Data engineering](reviews/data-engineering.md) covers numeric conversion, ordering, source positions and stale extracts.
- [Readability and Diátaxis](reviews/readability.md) covers the six-step learning path, the separate recovery guide and the reference.
- [Reliability](reviews/reliability.md) includes the before-and-after result of a conflicting load followed by an unintended activation.

Zensical 0.1.7 built all ten pages in strict mode. All 44 rendered shell blocks matched their sources, internal links and anchors resolved, and Chromium displayed each page at 390 and 1280 pixels wide. The exercises ran in zsh and Bash on separate DuckDB 2.0.1 files. [Build instructions](../CONTRIBUTING.md#preview-the-tutorial)

## DuckDB edge cases

On December 21, 2026, the baseline suite, twelve focused cycles and the expanded suite passed with Python 3.12.13 and dbt 2.0.17. A query through the dbt adapter returned DuckDB v2.0.1. Each focused run used a fresh on-disk database. The complete run also checked the 0.1 and 0.2 upgrade paths. This pass covered DuckDB only.

| Cycle | Case added | Observed result |
| ---: | --- | --- |
| 1 | CLI cursor types and bounds | Boolean, negative, fractional, padded and overflowing bounds failed. Zero returned an empty interval with a checkpoint. |
| 2 | Mixed valid and invalid rows | Nulls, zero and skipped ordinals, invalid operations, a missing amount and a delete carrying an amount left no receipt or partial load. |
| 3 | Empty stages with schema drift | Missing and extra columns, wrong precision or scale and incorrect catalog spelling failed before loading. |
| 4 | Retry after dropping the stage | An uppercase digest returned the original receipt. Malformed and conflicting digests failed. |
| 5 | Reversed staging columns and input order | The supplied row numbers still selected 125.00 over 115.00. |
| 6 | Multipart numbers | Invalid part numbers and expected totals left the request open with zero accepted parts. |
| 7 | Forced failure while recording part 3 | The previous rows, timestamps, request and part ledger survived rollback. Retrying succeeded. |
| 8 | [Seventh order delivery](../tests/acceptance/fixtures/order_lines.r7.ndjson) | Restoring line A2 kept its timestamp. B2 reached −9,999,999,999.99. A quoted Unicode key with a backslash survived unchanged. |
| 9 | Two cancellations before any append | Trailing spaces distinguished both IDs and retry reasons. Neither cancellation advanced the checkpoint. |
| 10 | Last signed 64-bit sequence | Both load APIs rejected another request. Retrying the last one succeeded and both exports preserved the full cursor. |
| 11 | Deliberately redundant expected update | The fixture validator rejected an identical before/after pair. The valid seven-delivery replay matched DuckDB. |
| 12 | Export split at a cancelled sequence | After a later activation, the first interval returned only a checkpoint and the second returned all three changes exactly once. |

The fixture phase ended with 13 ordered images and three active keys for `order_lines`, plus 11 images and five keys for `line_notes`. The subsequent lifecycle checks use these states as inputs. [Verification plan](adso-dbt-design.md#duckdb-verification-plan) · [Run the suite](../tests/acceptance/README.md)

## Version 1.1.1

The patch was tested locally with Python 3.12.13, dbt 2.0.17 and DuckDB 2.0.1. Snowflake received a code review only for this patch. [Run the checks](../tests/acceptance/README.md#storage-and-recovery-checks) · [Storage checks and limits](adso-dbt-design.md#check-managed-storage-before-publishing)

| Case | Observed result |
| --- | --- |
| Narrowed decimal scale, missing timestamp or changed ownership marker | Loading stopped before allocating a receipt. A changed inbound ownership marker also blocked cancellation. |
| Missing final correction, invalid ordinal, different request ID, unsupported operation, invalid delete or missing amount | Activation preserved the previous value, receipt and checkpoint. After restoring the original rows, the same request published 125.00. |
| Multipart row changed to a delete with values | Finish left the request open. Restoring the row allowed finish and activation. |
| Partial restore | Neither load API adopted an orphan row. Append refused rows beyond its saved offset. Cancellation preserved a row carrying another request ID. A stale counter or change image, including one at a cancelled sequence, blocked activation. The repaired empty request published no changes. |
| CLI values | Unicode line separators survived as one JSON record. Literal backslash escapes stayed distinct. DuckDB fractions kept a leading zero and up to 37 decimal places. |
| Generator recovery | Duplicate fields, blank files and symlink backups were rejected. A retry preserved an editor's changes and recovered an interrupted file link. |
| Upgrade from 1.1.0 | A fresh consumer kept the receipts, queued rows and history through a full refresh, replayed loads after stage removal and resumed a multipart load. Final reads showed two active rows, eight images and `inventory@5`. |

## Version 1.1.0

On December 11–12, 2026, the [acceptance suite](../tests/acceptance/README.md#11-lifecycle-cases) passed on DuckDB 2.0.1 with dbt 2.0.17 and 2.0.19 and on Snowflake with dbt 2.0.17. [Install 1.1.0](https://github.com/MiguelElGallo/mpzf/blob/v1.1.0/README.md#use-it-in-an-existing-dbt-project) · [Upgrade an existing project](../README.md#upgrade-to-111)

| Check | Observed result |
| --- | --- |
| Destination check | With the startup hook enabled, a full refresh stopped before a model could replace an active table. DuckDB also rejected collisions from unselected seeds and snapshots. A model in another schema built successfully. |
| Fixed SQL export | The walkthrough returned `before 100.00`, `after 125.00`, `delete 9.00` and `order_lines@2`. A later activation left that view at 2. Rebuilding picked up the next interval. An empty interval returned just a typed checkpoint row. |
| Atomic cancellation | A DuckDB constraint forced failure after the inbound delete. A new connection found the original rows, request and package receipts. Retry succeeded after the constraint was removed. |
| Interrupted upgrade | A DuckDB consumer installed from the public 1.0.1 tag held an open delivery and a later sealed request. Provisioning resumed with one audit column present. Repeated provisioning and a full refresh preserved both requests. Cancelling sequence 3 allowed the queued load to activate at `inventory@4`. |

After both objects passed the original fixture checks, the suite cancelled `line_notes` sequence 5, published an update and a deletion at 6, then activated an empty delivery at 7. A separate Snowflake client matched the physical tables and generated views to the expected business values and ordered images. All six active timestamps and all 24 change timestamps matched their activation receipts.

| ADSO | Activated | Cancelled | Active keys | Change images | Queued rows | Checkpoint |
| --- | ---: | ---: | ---: | ---: | ---: | --- |
| `order_lines` | 7 | 0 | 2 | 10 | 0 | `order_lines@7` |
| `line_notes` | 6 | 1 | 4 | 14 | 0 | `line_notes@7` |

The saved export still contained its original five images and one `line_notes@4` checkpoint. The cancelled request retained the reason, cancellation time and both package receipts. A catalog query confirmed removal of the disposable schema.

Separate Snowflake tests on dbt 2.0.17 upgraded 1.0.1 storage with both open and sealed requests. The stored quantity stayed at 12 while the first request was cancelled. Activating the next request wrote `before 12` and `after 31` at `inventory@3`. The saved export stayed at `inventory@1` and the live view included the correction.

Two Snowflake clients exercised both commit orders for cancellation against append and finish. When cancellation committed first, the other writer was refused. An earlier append left its accepted package receipt after cancellation. An earlier finish kept the request `Loaded` and blocked cancellation.

Peer review found two boundary cases. Export now rejects a target spelled `MAIN` when the catalog contains `main`, preventing a missing timestamp lookup. The request ID and reason validators reject actual NUL characters and preserve the literal text `\x00`.

## Version 1.0.1

The published [v1.0.1 package](https://github.com/MiguelElGallo/mpzf/releases/tag/v1.0.1) passed a fresh Git install on DuckDB. Its twelve runtime files matched the tested checkout. The consumer generated four files and exercised load, activation, deletion and timestamp reads. The [main branch workflow](https://github.com/MiguelElGallo/mpzf/actions/runs/48882488393) passed on the release commit.

On Snowflake with dbt 2.0.17, the acceptance suite and a separate read of the physical tables and generated views agreed on seven active keys and 21 ordered images. All eleven requests were activated and both inbound queues were empty. The [Snowflake walkthrough](snowflake.md) produced quantity 12 for `SKU-1`.

On December 11, 2026, a DuckDB project upgraded from the published `v1.0.0` package to the 1.0.1 candidate on dbt 2.0.17. The installed writer succeeded even with a consumer macro named `generate_adso`. Existing generated files, receipts, timestamps, pending rows and reports survived the upgrade. A partially written delivery resumed at row 4. A later sealed delivery waited its turn and advanced the checkpoint to `inventory@3` with zero new images. [1.0.1 upgrade instructions](https://github.com/MiguelElGallo/mpzf/blob/v1.0.1/README.md#upgrade-to-101)

In the DuckDB walkthrough, a five-row delivery in two packages stayed in `Writing` until the producer confirmed both counts. Activation selected inbound row 4 for `(A, 1)` and row 5 for `(A, 2)`. The delta from `order_lines@1` through `order_lines@2` contained `before 100.00`, `after 125.00` and `delete 9.00`. Resuming at `order_lines@2` returned only the checkpoint. [Reproduce the walkthrough](../examples/consumer/README.md)

The expanded DuckDB suite passed on dbt 2.0.17 and 2.0.19. In `line_notes` the first and third packages supplied values for the same key, with an empty package between them. The third package's first row became inbound row 4 and produced the only `new` image for that key. The suite also exercised generation with a downstream reference to an edited view. [Acceptance cases](../tests/acceptance/README.md)

## Version 1.0.0 installation and DuckDB checks

On December 11, 2026, a fresh consumer installed the published `v1.0.0` Git dependency with `dbt deps`, generated four files, provisioned storage and built the three views. A repeated key produced a single active row. A second delivery deleted it and advanced the checkpoint to `inventory@2`. The release's DuckDB acceptance suite passed on dbt 2.0.17 and 2.0.19. [Release](https://github.com/MiguelElGallo/mpzf/releases/tag/v1.0.0) · [Installation](../README.md#use-it-in-an-existing-dbt-project)

## Version 0.3 row timestamps

On December 9, 2026, the dbt 2.0.17 CLI generated the model files, built the models and ran the package operations on a local DuckDB file and a live Snowflake account. The same hand-authored input files and expected results drove both warehouse runs. The Snowflake tests ran in a disposable schema. After verification, a catalog lookup confirmed that the schema had been dropped.

Version 1.0.0 releases the row-timestamp implementation verified as version 0.3.

The dbt acceptance tests compare inbound times with the accepted package, active times with the last effective change for each business key, and every timestamp in the generated change log and bounded SQL delta with its activation receipt. They also compare JSON deltas with the original hand-authored fixtures. [Runnable acceptance suite](../tests/acceptance/README.md)

The final suite passed on DuckDB and Snowflake with dbt 2.0.17, including a full consumer `dbt build`. Separate Snowflake connections compared every active value and change image from the physical tables and generated views with the fixtures. All seven active timestamps matched the most recent effective change for their keys and all 21 image timestamps matched their own request's receipt.

| ADSO | Activated requests | Active keys | Change images | Queued rows | Timestamp mismatches |
| --- | ---: | ---: | ---: | ---: | ---: |
| `order_lines` | 7 | 2 | 10 | 0 | 0 |
| `line_notes` | 4 | 5 | 11 | 0 | 0 |

An independent DuckDB test forced a constraint failure after activation had stamped its receipt and written change images. A new connection saw the initial receipt, active rows, inbound rows, images and checkpoint. After retry, only the corrected key got a new timestamp. A separate migration test recovered stored instants from receipts with UTC+05:30 and UTC−05:00 offsets and read them from an America/New_York session.

On Snowflake, the original 0.1 and 0.2 packages created active and queued data. The 0.3 migration resumed with one physical column already added, then ran a second time with identical results. A queued one-step load recovered its known time. A completed multipart load with no per-package timestamp kept `NULL` on its queued row. Historical receipts with UTC−08:00 offsets supplied the exact instants shown in UTC on all three row surfaces. A no-change activation on a 0.1 key preserved its unknown timestamp. A subsequent correction recorded both images and stamped the active key.

The following rows came from the generated Snowflake change-log view for item `A`. Request 5 received its deletion at `2026-12-09T18:20:46.465000Z`. Its change image records when activation removed the key. Retrying the load and activation and rebuilding the models preserved all four rows and times.

| Request sequence | Image | Item | Value | Activation time (UTC) |
| ---: | --- | --- | ---: | --- |
| 1 | new | A | 10 | `2026-12-09T18:15:41.352000Z` |
| 2 | before | A | 10 | `2026-12-09T18:16:04.026000Z` |
| 2 | after | A | 30 | `2026-12-09T18:16:04.026000Z` |
| 5 | delete | A | 30 | `2026-12-09T18:21:02.549000Z` |

Two additional Snowflake cases checked ordering and transaction failure.

- A one-step load delivered 1,000 rows with one receive timestamp. Item `P1` appeared at ordinals 1, 99 and 823. Activation published 998 distinct keys. The change log for `P1` reported ordinal 823 and value 3, and its active row carried the activation time `2026-12-09T18:23:44.376000Z`.
- A required extra column on an empty active table forced an insert failure late in activation. An independent connection found the original receive time, a null activation time, the queued row, zero new images and the original checkpoint and guard. After removing the test constraint, the same request produced one active row stamped with its receipt time.

Four GPT-6.2 Sol specialists reviewed the warehouse writes and migration, the generator and SQL readers, and the acceptance cases. The DuckDB reviewer reproduced a late rollback. The dbt/Snowflake reviewer found an editor-save race during generation. The corrected generator preserves edits and recovers after an interruption even when dbt must resolve a downstream `ref()`. The SAP reviewer checked key-based publication and request completion against the SAP lifecycle. The test reviewer independently ran the 0.1 and 0.2 upgrade regressions, including a multipart request resumed across the upgrade.

## Version 0.2 logical-load verification

| Test | Observed result |
| --- | --- |
| Partial load across Snowflake sessions | Two clients submitted the first package of `truck42` simultaneously and received the same receipt. An independent connection saw one row for that package. With `truck42` still `Writing`, activation rejected it and the later completed `truck43`. Active rows, change images and checkpoint all remained zero. |
| Explicit close and activation | An early finish expecting two packages failed. After the second package committed, Snowflake showed rows 1 and 2 carrying the same ID `truck42` and sequence 1. Finish set `loaded_at` to `2026-12-09T17:24:06.412000Z`. Activation set `activated_at` to `2026-12-09T17:24:11.466000Z` and published the final value for the repeated key. |
| Upgrade with live data | The original dbt package created an ADSO, activated its first request and left the second queued on Snowflake. The upgraded package replayed the pending receipt, backfilled the queued row's ID, and activated it with the original before and after images. Older timestamps remained null. Independent DuckDB tests exercised the same two receipt states and rejected an unmappable inbound row. |
| Read-only status before upgrade | On both engines, the new status command read the two prior-version requests before any migration. It returned the queued request as eligible, the activated request as ineligible, and null historical times. The column catalog remained identical. A separate Snowflake query also confirmed the writer guard stayed at epoch 5. |
| Black-box suite on DuckDB and Snowflake | Both passed one-step and multipart loads, an empty middle package, empty loads, digest conflicts, missed packages, repeat finish, durable retries and cross-object isolation. The suite read request IDs from physical inbound tables and their generated views. |
| Independent Snowflake readback | Across the two objects, all eleven completed requests had load and activation timestamps and both inbound queues were empty. A separate Snowflake CLI connection compared every active row and ordered change image against the hand-authored fixtures for both physical tables and generated views. |
| Example activation-job query | On DuckDB the documented SQL returned zero rows while the oldest load was open, then its ID after finish, the following ID after the first activation, and zero rows after both had activated. |

| ADSO | Completed requests, including empty loads | Final checkpoint | Active rows | Ordered images |
| --- | ---: | --- | ---: | ---: |
| `order_lines` | 7 | `order_lines@7` | 2 | 10 |
| `line_notes` | 4 | `line_notes@4` | 5 | 11 |

Four GPT-6.2 Sol specialists reviewed the design and the implementation across physical storage, request operations and acceptance tests. The DuckDB reviewer checked migration rollback and read-only legacy monitoring. The dbt/Snowflake reviewer checked DDL ordering, transaction gates and the scheduler query. The SAP reviewer matched the explicit producer completion to the ADSO write interface. The tester validated partial, complete, retried and migrated loads using separate dbt invocations. [Runnable acceptance suite](../tests/acceptance/README.md)

## Version 0.1 warehouse results

Each fixture request was loaded and activated through separate dbt commands. The suite also loaded and activated one empty request per object. Both warehouses produced these results.

| ADSO | Fixture requests | Empty requests | Active rows | Ordered change images | Final checkpoint |
| --- | ---: | ---: | ---: | ---: | --- |
| `order_lines` | 6 | 1 | 2 | 10 | `order_lines@7` |
| `line_notes` | 2 | 1 | 5 | 11 | `line_notes@3` |

- **Generation.** Each name produced three SQL files and one YAML file. dbt parsed the source dependencies, built the generated views, and resolved the active model through a downstream `ref()`. Generating the same name again preserved identical files. In a separate filesystem check, regenerating over an edited model preserved the edit and returned an error.
- **Publication.** Loading left reporting and the delta checkpoint unchanged. Activating a later request first returned the earlier pending request ID. Repeated activations returned their original receipts. A full refresh with committed records and pending rows preserved physical state. A persistent delta view picked up new images without a rebuild.
- **Data boundaries.** The expected results cover repeated changes to a composite key, unchanged values, explicit deletes, nullable text, case differences, trailing spaces, distinct Unicode spellings, both signed 64-bit endpoints and decimals with 38 digits of precision.
- **Independent Snowflake readback.** After both objects completed, a separate Snowflake CLI connection read every active row and ordered image from the physical tables and the generated views. All four comparisons matched the fixture files for each object. Both inbound queues were empty.
- **Concurrent Snowflake clients.** Two independent dbt processes loaded the same new request at the same time. Both returned sequence 1. Two simultaneous activations then returned the same receipt. An independent query after replay found one request, one active row, one image and checkpoint 1.
- **DuckDB rollback.** An enforced unique index rejected the active-table write after change images were written. A fresh connection saw the old active rows, history, inbound queue and checkpoint. Removing the fault and retrying completed the request.
- **Snowflake rollback.** A separate disposable ADSO had a required extra column on its empty active table. The production activation failed when inserting into that table. Independent reads before and after the failure matched exactly, including one pending row, the `Loaded` receipt, an empty change log, checkpoint zero and the writer guard. After removing the extra column, the same activation produced one active row, one image and checkpoint one.

The runnable suite, fixture data and goldens are in [acceptance tests](../tests/acceptance/README.md). The [transaction smoke](../tests/dbt-smoke/README.md) isolates the transaction API from the package behavior.

## Version 0.1 peer review

The four specialists reviewed the generator and its dbt graph, the warehouse operations, and the black-box acceptance suite. The code-writing and code-review subagents used GPT-6.2 Sol. A separate software-engineering review covered the file writer and failure handling.

| Specialist | Findings and verification |
| --- | --- |
| DuckDB | Verified collision rejection, ordered primary-key validation and the live upper bound of a persisted delta view. Replayed a late write failure from rendered activation SQL and confirmed rollback, retry and unchanged rows. Reviewed the acceptance checks against the production operations. |
| dbt and Snowflake | Reproduced a destructive custom-alias collision under full refresh. Verified the fix rejects all three reserved aliases before materialization, while custom reporting names in a different schema build normally. Flagged manually reconstructed view names in the tests. The runner now uses `ref()`; Snowflake execution also uncovered a scripting assertion that was corrected and rerun. |
| SAP functionality | Mapped the inbound, active and change-log behavior to the linked SAP material. Reviewed complete-key activation, FIFO publication, retry receipts and checkpointed extraction. Confirmed the documented scope and the test coverage for empty requests, pending rows and rollback. |
| Black-box testing | Recomputed every expected image independently from the values before and after each request and the ordinal of its winning row. Checked both generated bundles, late rollback and cross-object isolation on DuckDB, including rejection of another object's cursor. |
| Software engineering | Verified the file writer preserves edited files. Reproduced a failure when the caller configured dbt JSON logging, then verified generation with both JSON and default logging after the writer explicitly requested text output. Independently induced and checked a late DuckDB rollback. |

The package's supported write adapters are DuckDB and Snowflake. The [adapter plan](adso-dbt-design.md) lists the transaction and type requirements for extending that support.

## Independence and trademark notice

MPZF is an independent open-source project inspired by data warehousing concepts implemented in SAP software. MPZF has no affiliation with, sponsorship from or endorsement by SAP SE.

SAP is a trademark or registered trademark of SAP SE or its affiliates in Germany and other countries.
