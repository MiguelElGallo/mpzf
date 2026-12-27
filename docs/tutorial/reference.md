# MPZF reference

## Requests and published data

| Term | Meaning | Example |
| --- | --- | --- |
| Request | Rows you want to publish together for one dataset. The request ID identifies the group within that dataset. | `refresh` for the `records` dataset |
| Part | One numbered portion of a request loaded in several steps. | `first.csv` is part 1 of `refresh`. |
| Receipt | Saved information about an operation, such as the number of rows MPZF accepted. | `"input_rows": 4` |
| Activation | The transaction that publishes a request's changes. | Activating `refresh` updates one record and deletes another. |
| Dataset checkpoint | The latest request sequence MPZF published for this dataset. | `records@2` |

## Views

MPZF creates these views for each dataset. Replace `records` with your dataset's name. Each view returns your registered columns plus the technical columns listed here.

| View | Rows | Technical columns |
| --- | --- | --- |
| `records__inbound_view` | Loaded and waiting for activation | `_mpzf_seq`, `_mpzf_row`, `_mpzf_op`, `_mpzf_request_id`, `_mpzf_received_at` |
| `records__active_view` | One published row per current key | `_mpzf_last_changed_at` |
| `records__change_log_view` | Published inserts, updates and deletes | `_mpzf_seq`, `_mpzf_row`, `_mpzf_part`, `_mpzf_image`, `_mpzf_activated_at` |

All timestamps are warehouse processing times. `_mpzf_last_changed_at` moves only when a value changes, so resending identical data leaves it alone. Every image of one activation has the same `_mpzf_activated_at`. Sort by sequence, row and part instead of by time.

## Staging columns

Use names matching `[a-z][a-z0-9_]{0,62}` for datasets and business columns. Use the exact catalog spelling for the stage database, schema and relation.

The **stage** is the table or view MPZF reads when it loads rows. It must contain exactly the registered business columns plus the two technical columns below. Any extra column is an error. On Snowflake, create the columns with quoted lowercase names.

| Field | Rule |
| --- | --- |
| `_mpzf_row` | An `int64` row number. Use each integer from 1 to the number of rows in this part exactly once. Preserve that order on retry. |
| `_mpzf_op` | A `text` value containing exactly `upsert` or `delete`. |
| Key fields | Present on every row, including deletes. Validate blank identifiers separately. |
| Other fields | An upsert supplies the full replacement row. A delete supplies typed nulls for **all** non-key fields. |

### Types

| Registry type | DuckDB stage | Snowflake stage |
| --- | --- | --- |
| `text` | `VARCHAR` | `VARCHAR` |
| `int64` | `BIGINT` | `NUMBER` with scale 0, within the signed 64-bit range |
| `bool` | `BOOLEAN` | `BOOLEAN` |
| `decimal(p,s)` | `DECIMAL(p,s)` | `NUMBER(p,s)` |

Precision can reach 38 and scale can reach the smaller of precision and 37. Decimal precision and scale must match the registry exactly. Non-key fields are required for upserts unless declared `nullable: true`.

## Request states

| State | Meaning | Available action |
| --- | --- | --- |
| `Writing` | A multipart request is open. | Append the next part, replay a matching part, finish with verified totals or cancel a withdrawn request. |
| `Loaded` | The request accepts no more parts. Its changes are still unpublished. | Activate when first in the queue. Cancellation is unavailable. |
| `Activated` | The warehouse published the request. | Replay activation for its receipt. Correct data in a new request. |
| `Cancelled` | MPZF discarded the request's queued rows and kept its receipt. | Replay cancellation with the exact original reason. The ID stays retired. |

`mpzf_request_status` sets `ready_to_activate` to true only for the oldest pending request when its state is `Loaded`. This flag checks queue order. It says nothing about whether the correct source files arrived.

## Operations

Run these with `dbt run-operation`, for example `mpzf.mpzf_load`. Every operation in this table takes the dataset as `name`. All except `mpzf_delta` also take `request_id`.

| Operation | Behavior |
| --- | --- |
| `mpzf_load` | One complete stage, request ID and SHA-256 digest. Returns the accepted row count and sequence. |
| `mpzf_begin_load` | Opens a multipart request with a stable ID. |
| `mpzf_append_load` | Accepts a stage, consecutive part number starting at 1 and part digest. An empty part counts as a part. |
| `mpzf_finish_load` | Checks `expected_parts` and `expected_rows` against accepted input. A successful finish moves the request to `Loaded`. |
| `mpzf_request_status` | Looks up a request by dataset and request ID. Returns its state, counts and whether it can be activated. |
| `mpzf_activate` | Rechecks the queued row count, ordinals, request IDs and row rules. Publishes the eligible request and returns its counts and checkpoint. |
| `mpzf_cancel_load` | Cancels a multipart request in `Writing`. Requires a nonblank reason. |
| `mpzf_delta` | Reads changes after an exclusive lower bound through an inclusive upper bound and returns a final checkpoint. |

### Arguments

| Operation | Additional arguments |
| --- | --- |
| `mpzf_load` | `sha256`, `stage_schema`, `stage_identifier`, optional `stage_database` |
| `mpzf_append_load` | `part`, `sha256`, `stage_schema`, `stage_identifier`, optional `stage_database` |
| `mpzf_finish_load` | `expected_parts`, `expected_rows` |
| `mpzf_cancel_load` | `reason` |
| `mpzf_delta` | Optional `after` and `through`, each a cursor such as `records@2` or a sequence number |

`sha256` is 64 hexadecimal digits in either case. `stage_database` defaults to the target database. A request ID must be a nonempty string without a NUL character. Quote IDs that look like dates or numbers, because YAML can read them as another type.

### Setup operations

| Operation | Arguments | Behavior |
| --- | --- | --- |
| `mpzf_create_registered` | `name` | Creates the tables for a registered dataset. On an existing one, checks the definition. |
| `mpzf_check_destinations` | None | Fails if a model, seed or snapshot in your project would overwrite an MPZF table. |
| `mpzf_describe` | `name` | Returns the stored key and columns. |

### Output

Each operation in the first table logs its result as JSON after the marker `MPZF_RESULT`. A failed operation returns a nonzero exit code and an [`MPZF_INPUT` or `MPZF_BACKEND` message](recover.md#find-the-error-message).

```text
MPZF_RESULT {"cursor": "records@2", "deleted_keys": 1, "image_count": 3, "inserted_keys": 0, "object": "records", "request_id": "refresh", "seq": 2, "updated_keys": 1}
```

## SQL macros for changes

Use these in dbt models. Both read changes after `after_seq` through `through_seq`.

| Macro | Returns |
| --- | --- |
| `mpzf.mpzf_export_delta_sql(name, after_seq=0, through_seq=none)` | The changes plus a final `checkpoint` row. Bounds are validated and fixed when dbt builds the model. [See an example](downstream.md#export-to-another-system). |
| `mpzf.mpzf_delta_sql(name, after_seq=0, through_seq=none)` | The changes only. Without `through_seq`, a view reads up to the current checkpoint each time you query it. A `through_seq` beyond the checkpoint is not rejected. |

The export adds `_mpzf_record_type`, which is `change` or `checkpoint`, and `_mpzf_cursor`, which is set only on the checkpoint row.

## Metadata tables

All datasets in a schema share these tables. Read them for [monitoring](monitor.md). Write to them only through the operations.

| Table | One row per | Useful columns |
| --- | --- | --- |
| `_mpzf_objects` | Dataset | `object_name`, `state`, `last_load_seq`, `checkpoint` |
| `_mpzf_requests` | Request | `object_name`, `request_id`, `seq`, `state`, `sha256`, `input_rows`, `inserted_keys`, `updated_keys`, `deleted_keys`, `image_count`, `started_at`, `loaded_at`, `activated_at`, `cancelled_at`, `cancel_reason` |
| `_mpzf_request_parts` | Accepted part | `object_name`, `request_id`, `part`, `first_row`, `input_rows`, `sha256` |
| `_mpzf_guard` | Schema | The writer lock |

In dbt, use `source('mpzf_request_catalog', 'requests')` for the requests table.

## Change records

An **image** is a version of a record saved in the change log. Process images in order of `_mpzf_seq`, `_mpzf_row` and `_mpzf_part`. The last field is the position within the change, independent of the incoming part number.

| Image | Position | Value |
| --- | ---: | --- |
| `new` | 0 | Inserted record |
| `before` | 0 | Previous version of a changed record |
| `after` | 1 | Replacement version |
| `delete` | 0 | Removed record with its previous values |

The CLI emits decimal values as strings and 64-bit integers as JSON numbers. Use a parser that preserves integer precision for business values and for `seq` and `row`. For example, `9223372036854775807` cannot be represented exactly by a JavaScript `Number`. The CLI logs every exported business value.

## Consumer checkpoints

A **consumer** is a job or application that processes changes. Its checkpoint records how far it has processed them. For example, MPZF might have published through `records@3` while a job has only applied changes through `records@1`.

A cursor such as `records@3` belongs to one dataset. Sequence zero is the starting position. A successful activation advances the dataset checkpoint even when the change log receives no rows.

- Store progress separately for each consumer, environment, database, schema and dataset.
- Fix both bounds before processing. Require a successful export and the expected final checkpoint. For an external consumer, don't infer progress from the largest image sequence. A dbt model that commits rows and progress together [can use it](downstream.md#update-a-table-incrementally).
- Allow one writer per consumer position or verify the stored lower bound in the transaction before applying changes. A delayed retry must never overwrite newer state.
- Commit effects and progress together. If the destination cannot do that, make each effect idempotent or atomically record its identity with the write. Use the same scope as the cursor plus sequence, row and image position. Advance only after every effect succeeds.

[Choose a downstream pattern](downstream.md) · [Recover after a timeout](recover.md)
