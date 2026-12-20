# 05 · Review Machia inside Machia

[Screen designs and walkthrough](screens.md)

[Single-player roadmap](README.md) · [Related multiplayer contracts](../machia%20multiplayer%20track/slice-01.md) · [Code map](../machia%20multiplayer%20track/architecture.md)

**Demonstration** — Correct a running development build while the controlling session stays available.

**Start in** crates/preview/src/lib.rs, ds/selection_menu.luau, screens/chat/comments.luau and task evidence.

## 5.1 Launch the selected build safely

**Requires** 4.1.

Run a named revision from chat. Show build output, active revision, readiness and Stop beside the task.

**Implementation**

Start with a fixture app. Materialise the prepared tree separately. Record build command, artifact path, process identity and readiness probe. For Machia use separate build output, application data, locks and endpoints. Verify instance separation before launch.

**Recovery and exceptions**

A build failure keeps the last good preview labelled with its actual revision. If instance isolation is unavailable, show build-only results and why launch is blocked.

**Prove** — Launch two revisions with separate data. Stop one and verify the controller, drafts and other process survive. Force a port collision and a failed build.

## 5.2 Attach feedback to what was visible

**Requires** 5.1, 2.3.

Select a control or screenshot region, describe the correction and send it to the owning task.

**Implementation**

Store run ID, revision, window or route, capture dimensions, region, comment and optional control identity. Show the excerpt before sending. Route to the local task through the steering command. Keep unrelated windows out of captures.

**Recovery and exceptions**

If the app closes or layout changes, retain the original image and mark the anchor historical. Allow manual reattachment.

**Prove** — Annotate a button, resize the window and rebuild before submitting. Confirm the comment still points to the old button and arrives once.

## 5.3 Compare and accept the correction

**Requires** 5.2, 4.3.

Reopen the same view in the corrected build, compare before and after, then approve or request another pass.

**Implementation**

Link each correction to its parent candidate. Record reproduction steps and comparable captures. Rerun affected checks and use the ordinary integration command. Stop only owned preview processes.

**Recovery and exceptions**

Show when the new build cannot reproduce the view. Keep feedback open until resolved or dismissed. A screenshot alone cannot satisfy required checks.

**Prove** — Change a label in a Machia development build. Reject the first pass, accept the second and verify only the approved result reaches the target.

