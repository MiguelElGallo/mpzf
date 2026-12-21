# Reliability review

**Passed after revision.** The most serious finding was an unsafe command sequence after a rejected load. The fix is in the instructions. MPZF still activates by dataset and request ID.

## Reproduced failure

In an isolated DuckDB database, a four-row request called `reconfirm` was already `Loaded`. The earlier tutorial block tried to load a different two-row file with that ID. A normal shell continued after the digest conflict and executed the activation command.

| Check | Original block | Revised load block |
| --- | --- | --- |
| Conflicting input | Rejected | Rejected |
| Previously accepted request | Activated | Stayed `Loaded` |
| Active rows | 4 | 0 |
| Checkpoint | 1 | 0 |

The revised [zero-change lesson](../tutorial/changes.md#publish-a-delivery-with-zero-changes) and [sensor lesson](../tutorial/adapt.md#reuse-the-same-operations) isolate activation in a separate block. Readers must check the receipt before continuing. An automated caller must enforce this condition itself.

## Other findings

| Priority | Failure mode | Resolution |
| --- | --- | --- |
| High | Correct totals and queue eligibility can accompany the wrong payload. | The [recovery guide](../tutorial/recover.md#check-the-receipt) compares one-step or multipart digests with the original manifest. A suspect sealed request must remain paused for reconciliation. |
| Medium | An old stage or a different database can make a retry unsafe. | The lab uses a separate stage per file and requires `LAB_DB`. With an unset variable dbt stopped. A pending request returned sequence 1, checkpoint 0 and zero active rows, which the new freshness check distinguishes from a new database. |
| Medium | A delayed consumer retry can overwrite newer data. | The [consumer rules](../tutorial/reference.md#consumer-checkpoints) require one writer or a transactional position check. They describe atomic progress and scoped deduplication. |
| Low | A cancellation can time out or race with finish. | The guide checks state again and specifies exact reason matching. A request sealed first cannot be cancelled. |

The reviewer rechecked the revised paths and reported no blockers. The lab ran in zsh and Bash against separate DuckDB files. It exercised an incomplete delivery, replay, cancellation and resumption. It did not simulate simultaneous destination writers or run Snowflake.

[Verification summary](../adso-verification.md#tutorial-review) · [Activation](../../macros/activate.sql) · [Cancellation](../../macros/cancel.sql)
