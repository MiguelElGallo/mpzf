# Two files. One update.

[Download the 72-second video (MP4, 27 MB)](MPZF-two-files.mp4?raw=true) · [Download the Blender project](MPZF-two-files.blend?raw=true) · [Try the DuckDB tutorial](https://miguelelgallo.github.io/mpzf/)

[![Two CSV files and a clock. The second file is late. Can you load the first one now?](poster.jpg)](MPZF-two-files.mp4?raw=true)

The first file has arrived. Can you load it while people and applications still query the published records? Yes. MPZF saves incoming rows separately until you choose to publish them.

The orange panel shows the rows waiting in `records__inbound_view`. The green panel shows the records a query of `records__active_view` returns. You can run that query yourself, use it in another dbt model or run it from an application connected to DuckDB.

## Follow the update

The video is silent. The on-screen text and the two counters tell the story. The times below are rounded to the nearest second.

| Time | What happens |
| --- | --- |
| 00:00 | You expect two files with two rows each. The second file is late. |
| 00:06 | Four records are already published. Two have ID `007`. Use the source, `east` or `west`, to tell them apart. |
| 00:13 | You group both files into one request called `refresh`. Load `first.csv`. Two rows wait. The proposed status for `east / 007` is `pending`, while the active view still returns `ready`. |
| 00:19 | Send the same file again with the same request ID, part number and file fingerprint. The waiting count stays at two. |
| 00:25 | Try to finish the load. Only one of the two expected files has arrived, so the request stays open. |
| 00:31 | Load `second.csv`. Row 3 proposes `closed` for `east / 007`. It takes precedence over row 1 because it comes later for that record. Row 4 requests deletion of `west / 007`. |
| 00:37 | Finish loading. The totals match. All four rows are still waiting, and a query of the active view still returns the original four records. |
| 00:43 | Activate the request to publish it. The waiting count drops to zero. A new query returns three records. |
| 00:49 | One record changed and one was deleted. The value for `east / 009` was repeated. Neither file mentioned `east / 012`. Both records stayed the same. |
| 00:55 | The change log for `refresh` has three entries. It keeps both versions of `east / 007` and the deleted record with its old status, `hold`. |
| 01:00 | The published status went straight from `ready` to `closed`. The intermediate value `pending` never appeared in the active view. |
| 01:05 | [Run the two-file example](../tutorial/correct.md) and [query the change log](../tutorial/changes.md). |

## Edit the animation

Open [MPZF-two-files.blend](MPZF-two-files.blend?raw=true) in Blender 5.3. The file opens on the title card. Press **Shift + Left Arrow** to go to frame 1, then **Space** to play. Use the timeline markers to jump to a step. Each panel, row, label and moving part is editable. The Text Editor includes a guide called **Start here**, the data and the [Inter font license](Inter-OFL.txt).

The project includes the fonts. You can edit and render it offline. In **Output Properties**, choose an output folder with room for the frames. **Render → Render Animation** writes 1,728 PNG frames at 1920 × 1080 and 24 fps. The [finished MP4](MPZF-two-files.mp4?raw=true) uses H.264 and includes 12 chapters.

## Check the data

The [DuckDB results file](duckdb.json) contains the SQL queries and seven snapshots from a fresh run of the tutorial with MPZF v1.1.0, dbt 2.0.17 and DuckDB 2.0.1. The animation shows selected columns. The snapshots include the revision values and the request state at each step.
