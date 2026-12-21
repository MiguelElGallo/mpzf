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

MPZF creates these views for each dataset. Replace `records` with your dataset's name.

| View | What a query returns |
| --- | --- |
| `records__inbound_view` | Rows loaded and still waiting for activation. |
| `records__active_view` | One published row per current key. Use this in SQL, dbt models or external applications that need current records. |
| `records__change_log_view` | Versions of records inserted, changed or removed by activation. |

## Staging columns

Use names matching `[a-z][a-z0-9_]{0,62}` for datasets and business columns. Use the exact catalog spelling for the stage database, schema and relation.

The **stage** is the table or view MPZF reads when it loads rows. It must contain exactly the registered business columns plus the two technical columns below. The lab uses DuckDB. For Snowflake, see the [adapter setup](https://github.com/MiguelElGallo/mpzf/blob/v1.1.0/docs/snowflake.md).

| Field | Rule |
| --- | --- |
| `_mpzf_row` | A `BIGINT` row number. Use each integer from 1 to the number of rows in this part exactly once. Preserve that order on retry. |
| `_mpzf_op` | A `VARCHAR` containing exactly `upsert` or `delete`. |
| Key fields | Present on every row, including deletes. Validate blank identifiers separately. |
| Other fields | An upsert supplies the full replacement row. A delete supplies typed nulls for **all** non-key fields. |

The registry supports `text`, `int64`, `bool` and `decimal(p,s)`. In DuckDB use `VARCHAR`, `BIGINT`, `BOOLEAN` and matching `DECIMAL(p,s)`. Precision can reach 38 and scale can reach the smaller of precision and 37. Non-key fields are required for upserts unless declared `nullable: true`.

## Request states

| State | Meaning | Available action |
| --- | --- | --- |
| `Writing` | A multipart request is open. | Append the next part, replay a matching part, finish with verified totals or cancel a withdrawn request. |
| `Loaded` | The request accepts no more parts. Its changes are still unpublished. | Activate when first in the queue. Cancellation is unavailable. |
| `Activated` | The warehouse published the request. | Replay activation for its receipt. Correct data in a new request. |
| `Cancelled` | MPZF discarded the request's queued rows and kept its receipt. | Replay cancellation with the exact original reason. The ID stays retired. |

`mpzf_request_status` sets `ready_to_activate` to true only for the oldest pending request when its state is `Loaded`. This flag checks queue order. It says nothing about whether the correct source files arrived.

## Operations

| dbt operation | Input and result |
| --- | --- |
| `mpzf_load` | One complete stage, request ID and SHA-256 digest. Returns the accepted row count and sequence. |
| `mpzf_begin_load` | Opens a multipart request with a stable ID. |
| `mpzf_append_load` | Accepts a stage, consecutive part number starting at 1 and part digest. An empty part counts as a part. |
| `mpzf_finish_load` | Checks `expected_parts` and `expected_rows` against accepted input. A successful finish moves the request to `Loaded`. |
| `mpzf_request_status` | Looks up a request by dataset and request ID. Returns its state, counts and whether it can be activated. |
| `mpzf_activate` | Publishes the eligible request and returns its counts and checkpoint. |
| `mpzf_cancel_load` | Cancels a multipart request in `Writing`. Requires a nonblank reason. |
| `mpzf_delta` | Reads changes after an exclusive lower bound through an inclusive upper bound and returns a final checkpoint. |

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
- Fix both bounds before processing. Require a successful export and the expected final checkpoint. Never infer progress from the largest image sequence.
- Allow one writer per consumer position or verify the stored lower bound in the transaction before applying changes. A delayed retry must never overwrite newer state.
- Commit effects and progress together. If the destination cannot do that, make each effect idempotent or atomically record its identity with the write. Use the same scope as the cursor plus sequence, row and image position. Advance only after every effect succeeds.

[Read a fixed interval](changes.md) · [Recover after a timeout](recover.md)
