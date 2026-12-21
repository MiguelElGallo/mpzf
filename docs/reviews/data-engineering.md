# Data engineering review

**Passed after revision.** The review compared the loading contract and both datasets with the v1.1.0 staging, activation and export rules. The two high-priority findings concern information that can be lost before MPZF sees the rows.

| Priority | Risk | Resolution and evidence |
| --- | --- | --- |
| High | An integer cast can silently change a source position or revision. | Through dbt, DuckDB 2.0.1 converted `1.4` to 1 and `7.9` to 8. The [staging model](../tutorial/publish.md#map-the-input-once) now checks the original text. Separate runs rejected both inputs. A delete with a null revision still passed. |
| High | A complete extract at source position 100 can delete a valid key created at 101. | The [extract procedure](../tutorial/contract.md#when-a-full-extract-can-delete-data) now requires consistent scope, a source position shared across pages, queue reconciliation and serialization. A newer queued request cannot be skipped. This is a pipeline design rule, not an automatic package check. |
| Medium | Tracking pending and published source positions together can lose data after cancellation. A delete also removes the active row that could have supplied its last position. | [Version selection](../tutorial/contract.md#decide-which-version-wins) separates pending and published positions, retains deletion positions outside active storage and distinguishes warehouse time from source order. |
| Medium | A consumer can lose precision or deduplicate changes from different sources together. | The [reference](../tutorial/reference.md#change-records) distinguishes decimal strings from integer JSON numbers and scopes replay by consumer and source before image identity. |

The sensor example keeps both observations for D1 and the independent event for D2. Its decimals have at most three places. A separate probe rounded `18.6247` to `18.625`. The guide asks the source owner to choose an explicit policy before conversion.

The reviewer rechecked the changes and found no blockers. The full-extract and late-arrival policies were reviewed as design guidance. The lab does not implement a source watermark store.

[Verification summary](../adso-verification.md#tutorial-review) · [Staging checks](../../macros/load.sql) · [Change selection](../../macros/activate.sql) · [Delta output](../../macros/delta.sql)
