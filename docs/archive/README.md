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
  merged as PRs #676–#731 on 2026-12-05. Those two wait on a decision.
- `consolidation.md`: phase-3 cross-cutting consolidation campaign. ORG2's
  `ProcessedTextCache` retirement later shipped; that section is a snapshot of
  the investigation, not current status. `ChatPreviewRepair` is the remaining
  compatibility pass.
