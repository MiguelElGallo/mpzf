# Load data in parts and publish it all at once

An update to a database table comes in two files. The first file has arrived, but the second is late. **Can you start loading the first file without changing the current records?**

Yes. When you **load** rows, MPZF saves them in a separate table. When you **publish**, MPZF applies the changes to the current records. You decide when to publish.

MPZF is a package for **dbt**, a tool that uses SQL to build tables and views. You can use MPZF with DuckDB or Snowflake.

<a id="what-readers-see"></a>

## Which data will my query return?

A **view** is a saved SQL query you can use like a table. Choose the view that answers your question.

- To get the current records, query the **active view**.
- To inspect rows waiting to be published, query the **inbound view**.
- To see what changed when you published, query the **change log view**.

Anyone with read access can use these views. An analyst can run SQL directly. A **dbt model** (a query saved in a dbt project) can use a view as its input. An application outside dbt can query the same view through a database connection.

## What happens while the second file is missing?

In the [DuckDB tutorial](setup.md), you first publish four sample records. Then you load an update from two files.

A **request** groups the rows you want to publish together for one dataset. Each file here is one **part** of that request. You give both parts the same request ID.

The source system tells you to expect two files with four rows in total. When you finish loading, MPZF checks the number of parts and rows against those totals. You still need to [check that the right files arrived](contract.md#decide-what-counts-as-complete).

| Step | Waiting rows | Published records |
| --- | ---: | ---: |
| Load the first file | 2 | 4 |
| Load the second file | 4 | 4 |
| Finish loading | 4 | 4 |
| Publish the request | 0 | 3 |

Why three records? Two rows update the same record, so only the last value takes effect. One row repeats an existing value. The fourth deletes a record.

MPZF calls the publishing step **activation**. A query of the active view returns the original four records until activation completes. The next query returns the three that remain after the update.

If another process copies the results into its own table, that copy stays unchanged until the process updates it. [See how queries and saved copies differ](contract.md#when-does-a-query-see-an-update).

## What do you want to do?

- [Try the DuckDB tutorial](setup.md). Compare the results of the same query before and after activation. Then [keep multiple readings from a sensor](adapt.md).
- [Recover a load after a timeout](recover.md). Find out what MPZF saved before you retry.
- [Look up a field or command](reference.md). Check the required inputs and possible results.
- [Understand how loading works](contract.md). See why some rows replace earlier ones and others stay separate.
