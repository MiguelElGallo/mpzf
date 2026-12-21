# Readability and Diátaxis review

**Passed after revision.** The review assessed navigation separately from the language within each step.

## Can a reader find the right task?

The original sequence put restart instructions between two exercises. Following every block could switch databases and leave the learner without the baseline. This was the highest-priority navigation issue.

The revised [start page](../tutorial/index.md) separates four reader goals using the [Diátaxis framework](https://diataxis.fr/).

| Need | Result |
| --- | --- |
| Learn by doing | The [six-step tutorial](../tutorial/setup.md) stays in one database. The cancellation drill is optional and the final exercise changes the dataset. |
| Resolve an incident | The [recovery guide](../tutorial/recover.md) starts with the original database and receipt. It offers a decision table and a separate restart option. |
| Look something up | The [reference](../tutorial/reference.md) lists stage fields, request states, operations, images and consumer positions. |
| Understand a decision | The [loading contract](../tutorial/contract.md) explains why keys, source order and completeness determine what survives. |

## Can a reader follow the next command?

Following the example of [FastAPI First Steps](https://fastapi.tiangolo.com/tutorial/first-steps/) and the [Diátaxis tutorial guidance](https://diataxis.fr/tutorials/), each lesson gives a concrete task, visible result and next step. The guide defines stage, upsert and digest where readers use them. It distinguishes the business value `ready` from the request’s activation flag. Expected failures have their own blocks and diagnostics.

The earlier heading about fixing bounds is now [Read the same changes twice](../tutorial/changes.md#read-the-same-changes-twice). A learner can compare the returned records directly. The second reviewer pass found no blockers.

Zensical built ten pages in strict mode. The 44 rendered shell blocks matched their Markdown sources. Local links and anchors resolved, and Chromium displayed each page at 390 and 1280 pixels wide. This was an editorial and runtime review, not a usability study with new users.

[Verification summary](../adso-verification.md#tutorial-review)
