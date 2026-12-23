# Design the loading contract

MPZF applies the keys, order and totals you give it. It can't tell whether they are right. Make these decisions for each feed before you load production data.

| Decision | If you get it wrong |
| --- | --- |
| [Key](#choose-what-must-survive) | Distinct rows overwrite each other |
| [Types and stage](#map-the-input-to-typed-rows) | Values are rounded or normalized before MPZF sees them |
| [Row and batch order](#decide-which-version-wins) | Late data replaces newer data |
| [Completeness](#decide-what-counts-as-complete) | A partial delivery is published as if it were whole |
| [Deletes](#when-a-full-extract-can-delete-data) | Valid rows disappear, or removed rows stay |

## What happens at activation

Loading writes rows to the inbound table. **Activation** then does all of this in one database transaction.

1. Pick the last row for each key in the request.
2. Compare it with the active row. Identical rows are ignored.
3. Write the `new`, `before`, `after` and `delete` images to the change log.
4. Update the active table.
5. Clear the request's inbound rows, save the receipt and advance the dataset's checkpoint.

If any step fails, all of them roll back. The transaction covers **one dataset**. If two datasets must change together, such as order headers and lines, readers can briefly see one without the other. Build the joined model after both activations.

## When does a query see an update?

A query of the active view sees an update as soon as activation commits. A downstream table sees it at its next build. Take two dbt models that select from the active view, one materialized as a view and one as a table. The [two-file update](correct.md) changes `east / 007` from `ready` to `closed`.

| When you query | Active view | dbt view | dbt table |
| --- | --- | --- | --- |
| Before the update | `ready` | `ready` | `ready` |
| After both files finish loading | `ready` | `ready` | `ready` |
| After activation | `closed` | `closed` | `ready` |
| After rebuilding the dbt table | `closed` | `closed` | `closed` |

Schedule downstream tables after `mpzf_activate`. The same applies to BI extracts and application caches.

## Choose what must survive

The key sets the grain of the active table. If a device sends three readings and the key is `device_id`, activation keeps one. If the key is `(device_id, event_id)`, it keeps all three.

The change log doesn't make up for a key that is too coarse. Rows superseded **within** a request never reach it. If you need every source revision, make the revision part of the key or keep the raw data.

| Desired result | Possible key | Common mistake |
| --- | --- | --- |
| Latest state per entity | `tenant_id, entity_id` | Merging two tenants because their IDs happen to match. |
| One record per message | `source_id, message_id` | Generating a new random ID on every retry. |
| One value per measured interval | `device_id, metric_id, interval_start` | Rounding timestamps so distinct observations collide. |
| One value per reporting period | `entity_id, period, currency` | Omitting a dimension and replacing a different value. |

Use stable, non-null fields. Preserve leading zeroes in text identifiers. MPZF compares text by its encoded bytes. Decide whether case, spaces or Unicode variants are meaningful before normalizing them. A key change requires an explicit delete for the old key and an upsert for the new one.

## Map the input to typed rows

The **stage** is a dbt model with [the required columns and types](reference.md#staging-columns). Validate the original values before converting them. A cast can round a fractional ID or revision into an apparently valid integer.

For dates, nested JSON, arrays or binary files, choose a representation before loading. For example, extract typed fields from JSON, convert timestamps to UTC text with a consistent precision, or keep a file URI and version alongside its metadata. Preserve the source if later consumers need the original representation.

## Decide which version wins

MPZF uses arrival order at both levels.

- **Within a request**, the row with the highest `_mpzf_row` for a key wins. Row numbers continue across parts, so a later part beats an earlier one.
- **Across requests**, the one you open later publishes later and overwrites.

MPZF never looks at your revision or timestamp columns to decide. It compares every non-key column to detect a change, so a new `revision` with the same `status` counts as an update. Leave out volatile columns such as an extract time, or every row becomes an update on every load.

**Source time and arrival order can disagree.** If the published revision is 8 and revision 6 arrives tomorrow, a later activation can overwrite 8 with 6. To prevent that, implement a source policy before loading.

1. Carry a reliable source revision or event position. Break ties deterministically. Quarantine conflicting values at the same version.
2. Track the last published source position per key. Track pending positions separately. Wait for earlier requests to resolve before deciding which candidates are stale. A cancelled request never advances the published position.
3. Reject or separately reconcile stale records. Save each deletion’s source position outside the active table. The delete row must leave non-key fields such as `revision` null. Without the saved position, an older event could recreate the key.
4. Number accepted rows consecutively in the chosen order. Keep the input immutable until its receipt is confirmed.

Warehouse times tell you when MPZF received or published data. They cannot establish which event happened last at the source. Keep a source timestamp or sequence when that distinction matters.

If the source sends patches, merge them with the correct prior version before staging. A null in a nullable column clears the value. An absent field in a patch may mean “leave unchanged.” Resolve that distinction upstream.

## Decide what counts as complete

The totals must come from the source. If you count what arrived, a missing file goes unnoticed.

| What the source sends | How to handle it |
| --- | --- |
| One complete table or file | Validate the expected input, keep the stage stable and call `mpzf_load`. |
| Several files or pages | Open one request, append consecutive parts, then finish with the expected part and row counts from the source. |
| No rows | Confirm that the source intended to send zero rows. A missing file alone cannot tell you that. Activating an empty request advances the checkpoint. |
| Full replacement extract | Verify the scope and the source position of the entire extract [before inferring deletes](#when-a-full-extract-can-delete-data). |
| Incremental feed | Omitted keys remain active. Send explicit deletes for removals. |

Two copies of the first file could have the right total row count. Ask the source for a **manifest**, a list of the expected parts, their order, row counts and file fingerprints (digests). Keep it with the dataset name and request ID. Compare each file with that list. Use a new request to correct data that MPZF already accepted.

## When a full extract can delete data

A complete extract taken at source position 100 cannot tell you whether a key created at 101 still exists. Comparing that extract to a newer active table could delete a valid row.

1. Establish one consistent source position for all pages and verify the covered scope, such as a tenant or partition.
2. Pause competing publishers. Resolve pending requests up to that position. Hold newer changes for replay after the extract. If newer changes are already queued ahead of the extract or active, stop. The extract cannot jump the queue. Reconcile source versions or get a fresh extract after resolving earlier requests.
3. Check all expected parts, counts and digests. Resolve rejected rows before deriving removals. A failed parse must never turn into a delete.
4. Compare keys only within the verified scope. Publish explicit deletes for confirmed removals while writers remain paused, then resume newer changes in source order.

## Know the costs and limits

| Property | What it means for you |
| --- | --- |
| Rows are copied | Each row is written to your stage, then inbound. If it changes a key, it's also written to active and the change log. |
| Activation joins to the active table | MPZF adds no partition filter. On a very large table, measure activation with a realistic batch. |
| One writer per schema | Loads and activations for all datasets in a schema share a lock. Use separate schemas for feeds that must run in parallel. |
| One dbt command per operation | Every step pays dbt's startup time. Combine many tiny files into fewer parts. |
| The change log only grows | There is no purge operation. [Plan storage](monitor.md#plan-storage). |
| Definitions are fixed | Adding a column or changing a type means [a new dataset and a backfill](install.md#change-a-schema-later). |
| No rollback of a published request | Publish a correction under a new ID. The change log has the previous values. |
| Four data types | `text`, `int64`, `bool` and `decimal`. Store dates and timestamps as text in one consistent UTC format. |

## Test the contract before production

Run these cases against a development schema with your own stage. After each one, check the active rows, the change log and the checkpoint.

1. Retry a load that already succeeded.
2. Leave out one part and try to finish.
3. Send an older revision after a newer one.
4. Delete a key, then send it again.
5. Send the same delivery under a new ID.
6. Send a row with a null key and one with a value that can't be cast.

[Install MPZF in your project](install.md) · [Run a load from your scheduler](pipeline.md)
