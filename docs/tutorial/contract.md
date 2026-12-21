# How MPZF publishes changes

When you load data, MPZF saves the incoming rows in a separate table. You can inspect those rows through the **inbound view**. Queries of the **active view** still return the records you last published.

You choose which rows to publish together for one dataset. MPZF calls that group a **request**. In the [two-file example](correct.md), both files belong to one request. Finishing the load closes it to new parts. Publishing it is a separate step called **activation**.

Activation updates the current records, writes their changes to the change log, clears the request's waiting rows and saves the new checkpoint. The **checkpoint** identifies the latest request MPZF published. These writes succeed or fail together in one database transaction.

## When does a query see an update?

An analyst running SQL, a dbt model and an external application can all query the same active view. What matters is whether they query that view now or use a copy made earlier.

In the [DuckDB tutorial](publish.md#activate-the-baseline), two source systems each have a record numbered `007`. This query checks the one from `east`. A person or an application connected to the lab database can run it directly. The tutorial uses `dbt show` so you don't need a separate SQL client.

```sql
select status
from main.records__active_view
where source_id = 'east' and record_id = '007'
```

In a dbt model, use [`ref`](https://docs.getdbt.com/reference/dbt-jinja-functions/ref) to point to the same view. dbt resolves its database and schema for you.

```sql
select status
from {{ ref('records__active_view') }}
where source_id = 'east' and record_id = '007'
```

Consider two additional dbt models built with that query after the first four records are published. One creates a view. The other saves the result in a table. The two-file update changes the status of `east / 007` from `ready` to `closed`.

| When you query | Active view | dbt view | dbt table |
| --- | --- | --- | --- |
| Before the update | `ready` | `ready` | `ready` |
| After both files finish loading | `ready` | `ready` | `ready` |
| After activation | `closed` | `closed` | `ready` |
| After rebuilding the dbt table | `closed` | `closed` | `closed` |

The view runs its query when you read it. The table holds the rows from its last build. An application that saves query results also needs to refresh its copy. [How dbt builds views and tables](https://docs.getdbt.com/docs/build/materializations)

## Choose what must survive

Which columns identify one record? Together they form its **key**. The tutorial uses both `source_id` and `record_id`. Updating `east / 007` has no effect on `west / 007`. Only the separate delete in the second file removes `west / 007`.

Suppose a device sends three readings. If the key is `device_id`, activation keeps one current reading. If the key is `(device_id, event_id)`, all three distinct observations can survive. If every revision matters, retain each source event under its own stable identity or keep the raw history alongside MPZF.

| Desired result | Possible key | Common mistake |
| --- | --- | --- |
| Latest state per entity | `tenant_id, entity_id` | Merging two tenants because their IDs happen to match. |
| One record per message | `source_id, message_id` | Generating a new random ID on every retry. |
| One value per measured interval | `device_id, metric_id, interval_start` | Rounding timestamps so distinct observations collide. |
| One value per reporting period | `entity_id, period, currency` | Omitting a dimension and replacing a different value. |

Use stable, non-null fields. Preserve leading zeroes in text identifiers. MPZF compares text by its encoded bytes. Decide whether case, spaces or Unicode variants are meaningful before normalizing them. A key change requires an explicit delete for the old key and an upsert for the new one.

## Map the input to typed rows

Your dbt project prepares a table or view called a **stage**. MPZF reads [the required fields and types](reference.md#staging-columns) from it. Validate the original values before converting them. A cast can round a fractional ID or revision into an apparently valid integer.

For dates, nested JSON, arrays or binary files, choose a representation before loading. For example, extract typed fields from JSON, convert timestamps to UTC text with a consistent precision, or keep a file URI and version alongside its metadata. Preserve the source if later consumers need the original representation.

## Decide which version wins

In the tutorial, the first file sets the status of `east / 007` to `pending`. The second sets it to `closed`. Why does the active view go straight from `ready` to `closed`?

MPZF numbers the rows across both files in the order you supply. For each key, the row with the highest `_mpzf_row` determines the result. Row 3 (`closed`) comes after row 1 (`pending`), so only `closed` gets published.

For an upsert, MPZF compares every non-key value in that row with the published record. A new `revision` with the same `status` still produces an update. Identical values produce no change. MPZF publishes requests in sequence for each dataset.

**Source time and arrival order can disagree.** If the published revision is 8 and revision 6 arrives tomorrow, a later activation can overwrite 8 with 6. To prevent that, implement a source policy before loading.

1. Carry a reliable source revision or event position. Break ties deterministically. Quarantine conflicting values at the same version.
2. Track the last published source position per key. Track pending positions separately. Wait for earlier requests to resolve before deciding which candidates are stale. A cancelled request never advances the published position.
3. Reject or separately reconcile stale records. Save each deletion’s source position outside the active table. The delete row must leave non-key fields such as `revision` null. Without the saved position, an older event could recreate the key.
4. Number accepted rows consecutively in the chosen order. Keep the input immutable until its receipt is confirmed.

Warehouse times tell you when MPZF received or published data. They cannot establish which event happened last at the source. Keep a source timestamp or sequence when that distinction matters.

If the source sends patches, merge them with the correct prior version before staging. A null in a nullable column clears the value. An absent field in a patch may mean “leave unchanged.” Resolve that distinction upstream.

## Decide what counts as complete

The system sending the data needs to tell you what to expect. If you have only one of two files and use the counts from that file, MPZF has no way to detect the missing file.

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

## Adapt the lab to your own data

- **Define** a new name, ordered key and columns under `vars.mpzf_adsos`. Use lowercase names starting with a letter. For an incompatible key or type change, create a new dataset and validate the migration before pointing existing queries at it.
- **Map** your source in place of `models/stage_batch.sql`. Add checks for missing fields, invalid casts, ranges, unexpected codes and duplicate source positions. Preserve rejected rows with a reason and reconcile counts before publishing.
- **Publish** using the same operations with your dataset name and exact stage location. Serialize publishers for the same dataset and inspect receipts after uncertain writes.
- **Verify** a retry, a late update, a missing part, a deletion and a request that changes nothing. Check published values, change history and the progress saved by any job that copies changes.

[Build the lab project](setup.md) · [See a second source mapping](adapt.md)
