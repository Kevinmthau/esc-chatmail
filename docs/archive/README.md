# Archived campaign closeouts

Historical records of finished refactoring campaigns, kept for their decision
notes. They are not roadmaps. File paths inside them predate the ORG1 folder
moves, and some status claims (for example `consolidation.md`'s "CI cannot go
green / 90-minute timeout") are no longer true.

- `decomposition.md`: phase-2 service decomposition campaign.
- `performance-reliability-plan.md`: the v2 performance/reliability plan behind PR #94.
- `PR-DESCRIPTION.md`: PR #94's description.
- `architecture-review-2026-11.md`: the November 2026 architecture review (165
  findings) and its closeout of 2026-11-30, with every finding's final status, the
  Later list and what never ran on a device. Its file:line citations read at the
  main commits it names.
- `performance-review-2026-12.md` and `performance-review-2026-12-evidence.md`:
  the December 2026 performance review and implementation plan (65 clusters,
  44 work items in 4 phases), written at `265aa4bf`. Every item but 3.10 and 3.11
  has a merged PR among #676–#731, of 2026-12-04 and 2026-12-05. Those two wait on
  a decision. Item 1.10's PR, #685, changed tests only: mail taken out of Spam or
  Trash in Gmail is still fetched only inside the missed-message check's window
  of a few minutes, four strict `XCTExpectFailure`s in
  `FakeGmailIncrementalSyncTests` (`sync-persist-7`) pin the gap, and the fix
  waits on a capture of Gmail's history records for Not spam and untrash and on
  the two questions in the item's "Kevin decides".
- `scalability-review-2026-10.md`: the October 2026 scalability review (100k+
  messages) with every finding, its re-ranking for the Mac and its "Suggested
  order". Code comments that cite `docs/scalability-review.md` by a finding's
  slug or by a step mean this file; that path now holds only what is still open.
- `consolidation.md`: phase-3 cross-cutting consolidation campaign. ORG2's
  `ProcessedTextCache` retirement later shipped; that section is a snapshot of
  the investigation, not current status. `ChatPreviewRepair` is the remaining
  compatibility pass.
