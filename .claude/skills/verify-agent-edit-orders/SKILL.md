---
name: verify-agent-edit-orders
description: "Check Argent agent edit ordering when transaction preparation or commit, frame revisions, roll openings, gestures, undo groups, cancellation, or recipe save acknowledgements change. Run the bounded model and replay affected orders through Swift."
---

# Verify agent edit ordering

An edit may write only while its reference, grant, and interaction state still hold. Otherwise an
agent can overwrite the person's edit, take back the wrong undo group, or misstate what was saved.

Run this check when changing `AgentEditTransaction`, its edit or undo callers, or any work that can
suspend them. Rerun it when changing the source or opening identity, frame revision, grant, page,
gesture, undo stack, or save result those callers use.

## Run the checks

From the repository root, with Python 3.10 or later on the path, run:

```sh
scripts/verify-agent-edit-orders.sh all
scripts/verify-agent-edit-orders.sh wide
python3 -B -m unittest discover -s scripts/agent-gates/edit-orders
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
scripts/build-slot.zsh swift test --filter EditOrderReplayTests
```

`all` runs both sets of bounds and requires each of the eleven broken variants to violate its expected
rule. Save stdout, the exit status, and the wall time. Each correct run prints its bounds and the
number of distinct states visited. Keep both state counts at or above the floors in
`scripts/agent-gates/edit-orders/bounds.json`. The whole `all` run has a 300-second budget.

Run a single broken variant to read its shortest failing order:

```sh
scripts/verify-agent-edit-orders.sh v1
```

Exit 1 means an invariant failed. In a variant run, that failure must match the rule named by the
variant. Exit 2 means a usage error, a missed expected failure, or missing coverage. The variant
files live in `scripts/agent-gates/edit-orders/variants/`.

## Follow a failing order into Swift

1. Read the moves from the start. Admission captures an opening, a frame, a RAW generation, and a
   revision. The call then waits for preparation.
2. Pause preparation with `EditOrderGate` from `EditOrderReplayTests.swift`. Use `withPausedCall`
   to apply the intervening action and resume. The helper cancels and joins the suspended call if
   the runner exits early. Assert the outcome and examine the edit, history, or save state.
3. When adding a new suspension or write rule, extend the model and its coverage requirements.
   Keep a deliberately broken variant for a new rule and check that the replay catches the equivalent
   behavior through the Swift entry point.

## Check the model against Swift

At `27be5843a40ed17e7b6af334b79d88bdb385d58d`, `AgentEditTransaction.run` in
`Sources/ArgentApp/Agent/AgentToolHandler.swift` checks cancellation, deadline, and access on both
sides of `await prepare()`. Its second validation and commit run in one main-actor turn. The
revision replay supplies a revision and an edit to those callbacks. The cancellation replay holds
preparation past the deadline, cancels the call, and then releases it. The remaining model moves
describe the edit, undo, and save contract for the production handlers.

When the Swift path changes, compare each suspension and guard with the model. Advance the
recorded commit once the model and replay match the changed path.

## Read the model's limits

The checker takes each move as one turn and explores distinct states breadth-first. The correct
model checks up to 15 turns with one frame and one connection. The wide model checks up to
eight turns with two frames and two connections. Both allow one reopen, one RAW replacement per
frame per opening, and one edit request per connection. A connection can repeat that request with
its original key once the call has ended. Each frame's revision is bounded separately.

- Preparation exposes one wait. Recipe restoration can make a previously unknown base value
  available during that wait. Once ready, edits and RAW replacement advance the revision.
- The commit turn checks access, deadline, cancellation, opening, visible frame, source, revision,
  gesture, and the undo group. It reads the offset base and queues the save in that same turn.
  If the deadline passes and the call is cancelled during preparation, cancellation takes precedence.
- Undo restores the latest closed single step. An agent must also own that step. A hand Undo
  restores the value under a new revision, so a repeat using the original key gets `edit_changed`.
  The model assumes an attached undo manager and represents whether a group is open.
- Journal completions may be reordered. A save ticket includes the opening, frame, RAW generation,
  and revision. Reopening waits for the old queue to drain, including retries after a failed write.
  An eligible applied call can reply with `saving` before the writer acknowledges its ticket.
  A reply reports the writer's current outcome for that exact ticket. If a retry succeeds before
  sending, the reply says `saved` and gives that ticket's publication outcome. A failure reply sent
  before the retry stands. Supersession or a replaced RAW yields `applied` with `save_failed` when
  the requested revision never reached the journal. Cancellation drops only that call's reply.
- The model covers a single-frame edit or undo per turn. The Swift cases cover integration with real
  gestures, native Undo and Redo, batch writes, and disk I/O as those implementations land.
