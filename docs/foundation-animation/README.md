# One order, three tables

[Watch the 60-second animation](MPZF-foundation.mp4) · [Open the Blender project](MPZF-foundation.blend) · [English captions](MPZF-foundation.srt)

[![Order A with five waiting rows, two active lines and two original change records](poster.jpg)](MPZF-foundation.mp4)

Why does a report still show 100.00 when two corrections have already arrived? Follow order A through two deliveries in the [DuckDB walkthrough](../../examples/consumer/README.md).

| Time | What to watch |
| --- | --- |
| 00:04 | **Inbound** receives line 1 at 100.00 and line 2 at 9.00. Reports cannot see these rows yet. |
| 00:09 | Activation clears the two waiting rows, publishes both lines in **Active** and records two `new` entries in the **Change log**. |
| 00:15 | The next delivery repeats both lines, corrects line 1 twice and requests a delete for line 2. Reports still read the previous active values. |
| 00:31 | Each key combines the order ID and line number. Within this delivery, the highest inbound row number for each key wins. Row 4 sets line 1 to 125.00. Row 5 deletes line 2. |
| 00:36 | One transaction clears the five inbound rows, updates Active and writes the change records. The animation slows down the transition so you can follow it. |
| 00:41 | The log shows `before 100.00`, `after 125.00` and `delete 9.00`. The intermediate 115.00 never became active. |
| 00:49 | A consumer reads those three changes after `order_lines@1` through `order_lines@2`. It saves the new checkpoint after committing the changes. |

## Edit the animation

Open the project in Blender 5.3 and press **Space** in the camera view. Use the timeline markers to jump between sections. The Outliner groups each table, delivery, change record and caption. The Video Sequencer contains separate tracks for the locally generated English narration and original score. Change the render output directory if you move the project to another machine.

The 1920 × 1080 movie runs at 24 fps and includes ten chapters and selectable English captions. The project embeds the audio, [Inter fonts and license](Inter-OFL.txt), caption text and [DuckDB results](duckdb.json). No external model or database is needed for playback.

## Check the data

The seven recorded states come from MPZF commit `b6fda4c`, dbt 2.0.17 and DuckDB 2.0.1. The [readback](duckdb.json) includes the SQL queries, request states and ordered change records. The [activation macro](../../macros/activate.sql) shows how MPZF ranks inputs and commits the three table changes.

## Independence and trademark notice

MPZF is an independent open-source project inspired by data warehousing concepts implemented in SAP software. MPZF has no affiliation with, sponsorship from or endorsement by SAP SE.

SAP is a trademark or registered trademark of SAP SE or its affiliates in Germany and other countries.
