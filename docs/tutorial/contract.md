# Design the loading contract

Before writing SQL, finish this sentence for your dataset.

> One active row represents ____. Two rows describe the same thing when ____ matches. If they disagree, ____ wins. I can publish when ____. A record disappears only when ____.

Write down those answers with the source owner. They determine which data survives a retry, an update or a late arrival.

## Choose what must survive

Suppose a device reports three times. If the key is `device_id`, activation can publish one current reading. If the key is `(device_id, event_id)`, all three distinct observations can survive. If every revision matters, retain each source event under its own stable identity or keep the raw history alongside MPZF.

| Desired result | Possible key | Common mistake |
| --- | --- | --- |
| Latest state per entity | `tenant_id, entity_id` | Merging two tenants because their IDs happen to match. |
| One record per message | `source_id, message_id` | Generating a new random ID on every retry. |
| One value per measured interval | `device_id, metric_id, interval_start` | Rounding timestamps so distinct observations collide. |
| One value per reporting period | `entity_id, period, currency` | Omitting a dimension and replacing a different value. |

Use stable, non-null fields. Preserve leading zeroes in text identifiers. MPZF compares text by its encoded bytes. Decide whether case, spaces or Unicode variants are meaningful before normalizing them. A key change requires an explicit delete for the old key and an upsert for the new one.

## Map the input to typed rows

Your staging table is the boundary between the source and MPZF. Convert the source into [the required fields and types](reference.md#staging-columns) there. Validate the original values before converting them. A cast can round a fractional ID or revision into an apparently valid integer.

For dates, nested JSON, arrays or binary files, choose a representation before loading. For example, extract typed fields from JSON, convert timestamps to UTC text with a consistent precision, or keep a file URI and version alongside its metadata. Preserve the source if later consumers need the original representation.

## Decide which version wins

Within a request MPZF keeps the row with the greatest `_mpzf_row` for each complete key, after offsetting successive parts. It compares every non-key value in that row with the published record. A new `revision` with the same `status` still produces an update. Identical values produce no change. Across requests it activates in request sequence for each dataset.

**Source time and arrival order can disagree.** If the published revision is 8 and revision 6 arrives tomorrow, a later activation can overwrite 8 with 6. To prevent that, implement a source policy before loading.

1. Carry a reliable source revision or event position. Break ties deterministically. Quarantine conflicting values at the same version.
2. Track the last published source position per key. Track pending positions separately. Wait for earlier requests to resolve before deciding which candidates are stale. A cancelled request never advances the published position.
3. Reject or separately reconcile stale records. Save each deletion’s source position outside the active table. The delete row must leave non-key fields such as `revision` null. Without the saved position, an older event could recreate the key.
4. Number accepted rows consecutively in the chosen order. Keep the input immutable until its receipt is confirmed.

Warehouse times tell you when MPZF received or published data. They cannot establish which event happened last at the source. Keep a source timestamp or sequence when that distinction matters.

If the source sends patches, merge them with the correct prior version before staging. A null in a nullable column clears the value. An absent field in a patch may mean “leave unchanged.” Resolve that distinction upstream.

## Decide what counts as complete

| Delivery | How to handle it |
| --- | --- |
| One sealed table or file | Validate the expected input, keep the stage stable and call `mpzf_load`. |
| Several files or pages | Open one request, append consecutive parts, then finish with the producer's expected part and row counts. |
| No rows | Require a positive signal that the delivery is empty. A missing file is still missing. A valid empty activation can advance the checkpoint. |
| Full replacement extract | Verify the scope and the source position of the entire extract [before inferring deletes](#when-a-full-extract-can-delete-data). |
| Incremental feed | Omitted keys remain active. Send explicit deletes for removals. |

Counts alone cannot detect two copies of one file in place of another. Record a manifest with the dataset, stable request ID, part numbers, source positions, expected counts and digests. Match actual files to that manifest. Use separate deliveries for corrections to an accepted payload.

## When a full extract can delete data

A complete extract taken at source position 100 cannot tell you whether a key created at 101 still exists. Comparing that extract to a newer active table could delete a valid row.

1. Establish one consistent source position for all pages and verify the covered scope, such as a tenant or partition.
2. Pause competing publishers. Resolve pending requests up to that position. Hold newer changes for replay after the extract. If newer changes are already queued ahead of the extract or active, stop. The extract cannot jump the queue. Reconcile source versions or get a fresh extract after resolving earlier requests.
3. Check all expected parts, counts and digests. Resolve rejected rows before deriving removals. A failed parse must never turn into a delete.
4. Compare keys only within the verified scope. Publish explicit deletes for confirmed removals while writers remain paused, then resume newer changes in source order.

## Adapt the lab to your own data

- **Define** a new name, ordered key and columns under `vars.mpzf_adsos`. Use lowercase names starting with a letter. For an incompatible key or type change, provision a new dataset and validate the migration before switching readers.
- **Map** your source in place of `models/stage_batch.sql`. Add checks for missing fields, invalid casts, ranges, unexpected codes and duplicate source positions. Preserve rejected rows with a reason and reconcile counts before publishing.
- **Publish** using the same operations with your dataset name and exact stage location. Serialize publishers for the same dataset and inspect receipts after uncertain writes.
- **Verify** a replay, a stale input, a missing part, a deletion and an unchanged delivery. Check active values, ordered history and the consumer checkpoint together.

[Build the lab project](setup.md) · [See a second source mapping](adapt.md)
