# Load data reliably with MPZF

A file arrives twice. A second file never arrives. A record turns up three days late. A job loses its connection just after writing. **Which data can readers trust, and where should the job resume?**

MPZF is a dbt framework for loading keyed records into DuckDB or Snowflake. You define what identifies a record and how to represent a change. MPZF keeps incoming rows separate from published data, records which deliveries it accepted and publishes a complete request in one transaction.

## What do you want to do?

| Your goal | Start here |
| --- | --- |
| Learn by loading data | [Run the DuckDB tutorial](setup.md). You'll catch a bad row, retry a missing part and publish changes. |
| Resume a job after a timeout | [Check what committed](recover.md) before you retry. |
| Look up a field or operation | [Find the types, request states and checkpoint rules](reference.md). |
| Design a pipeline for your data | [Choose a key and decide which version wins](contract.md). |

## What readers see

**Loading** copies a delivery into a queue. A report that reads the active view still sees the previous version. **Activation** publishes the new rows, records the changes, clears that delivery from the queue and saves a checkpoint in one transaction.

| Question | Where to look |
| --- | --- |
| Did every part arrive? | Compare the warehouse receipts with the producer's **manifest**, a list of the expected files, counts and digests. The inbound view shows queued rows. |
| What can a report read now? | The active view holds the latest published value for each key. |
| What changed since the last export? | Read the change log after the last checkpoint your consumer saved. |

## Try two different datasets

The [first exercise](setup.md) keeps the current state of each record. Two sources share the ID `007`. You'll see how the key keeps their records separate.

In the [sensor exercise](adapt.md), one device sends two readings. You'll change the key to keep both events and reuse the same load and activation steps.

## Where the framework starts and ends

Your pipeline reads files, APIs, source tables or messages and turns them into stable, typed rows. It owns source completeness, business rules and the meaning of time. MPZF manages requests, activation and the published history. Each downstream consumer owns its checkpoint and the writes at its destination.

A successful load means the input passed the configured checks. It cannot establish that the producer sent every expected record or that a value is correct for your business. [Define those checks before writing the first row](contract.md).
