# Continue the AirBorder report and evaluation clarification

The immediate goal is to clarify the current report. Do not begin by shortening it, removing sections or reorganizing it for a later submission.

Canonical working document: [AirBorder report in Google Docs](https://docs.google.com/document/d/1O3CXD9Oqkg9-e8G5wpEcWZA25p8mffzcrJzl-0ycDEs/edit).

## Sources and version boundaries

- [Current report text snapshot](2026-11-30-current-report.txt) was retrieved on November 30, 2026. The source document reported a last modification of November 19, 2026 at 05:05:28 UTC. Private comment threads and their inline markers are excluded from this public snapshot. Figures and page layout are not reproduced in this text export.
- The Google Doc is the current working report. `Report/main.tex` is an older implementation-report source and has not been reconciled with the later Google Doc. Do not overwrite the current report with that source or treat its old evaluation method as authoritative.
- `AirBorder_Revision_Handoff.txt`, dated October 5, is obsolete proposal context.
- This publication does not revise report prose, answer document comments, conduct evaluations or claim new participant findings.

## First issue to resolve

The November 23 instructor feedback asks what exactly participants evaluate and how AirBorder is compared with Flighty Connection Assistant.

The current Appendix A describes two tasks using still screens: identify the leave-by time and gate-arrival target; then identify the new gate and a feasible action after reassignment. It compares AirBorder with a prepared offline two-panel reference. Flighty is discussed as a related product, rather than used as that prepared interface. A custom reference cannot establish performance against Flighty itself.

Four subsequent AirBorder-only tasks cover opening a route from a gate alert, revising selected stops after a café wait changes, restoring a saved journey offline and identifying remaining airport procedures. Distinguish these four tasks from the two comparison tasks and the two scenario cases.

Before editing, propose a task matrix stating what participants see, do and answer, how each answer is judged, the measure and reset. Explain whether the study will retain an explicitly named custom information reference or use actual Flighty screens for overlapping tasks. Paid Flighty access and trial access are unconfirmed; do not invent access or require a flight purchase. Keep the pilot separate from the six participant sessions whose results enter the analysis.

Check the current appendix's procedure, case assignment, scoring, hypotheses and schedule together. Distinguish a wording clarification from a study-design change. Show the proposed clarification batch before editing and obtain approval for any substantive removal. Do not reply to or resolve document comments without an explicit request.

## Current app behavior

The publication branch is `feat/haneda-scene-and-walk-launcher` (PR #22), not yet merged into `main`.

- The independent indoor driver supplies continuous position, heading, floor and route events; the airport driver supplies gate and operational changes.
- Map and Camera follow the same confirmed driver position. Gate reassignment replans from that position.
- The 3D interior is illustrative and Haneda-referenced, not a surveyed digital twin or validated physical indoor tracking.
- Camera's route preview has a separate viewing cursor with Play/Pause, Restart and Exit. It cannot move the actual passenger, complete a stop or confirm a checkpoint. Exit returns to the latest actual driver position. Gate or route changes invalidate the old preview.
- The launcher detects Device Hub on Xcode 27 and Simulator on older Xcode.
- The external-driver launcher accepts gate, observation-deck, Narita-bus and Narita-rail walkthrough selection.
- A pending café with an unavailable wait retains spatial directions but has no precise stop deadlines until a fresh report arrives. Finish and Skip persist distinct stop resolutions; remaining schedules and routes exclude those visits after reopening. Explicitly adding the venue again starts a new pending visit.

Use [HanedaWalk.md](../HanedaWalk.md) to launch the app. Principal sources are `JourneyStore.swift`, `PlanEngine.swift`, `TerminalReplay.swift`, `OfficialGateWalk.swift`, `RouteView.swift` and `TerminalReplayView.swift`.

Actual simulator evidence:
- [Continuous Map/Camera walk and Gate 108A reassignment](../HCI/review-evidence/haneda-walk/continuous-map-camera-108a.mp4)
- [Play, pause, restart and exit route preview](../HCI/review-evidence/route-preview/play-pause-restart-exit.mp4)
- [Paused route preview](../HCI/review-evidence/route-preview/paused.png)

These recordings document simulator behavior, not participant-study results or physical airport positioning accuracy.
