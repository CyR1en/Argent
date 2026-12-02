"""The main actor, suspended edit calls, and the recipe writer."""

from dataclasses import dataclass, replace
from enum import Enum
from typing import NamedTuple


class Key(NamedTuple):
    opening: int
    frame: int
    source: int
    revision: int

    def same_source(self, other):
        return (self.opening, self.frame, self.source) == (other.opening, other.frame, other.source)


@dataclass(frozen=True, slots=True)
class Frame:
    source: int = 0
    revision: int = 0
    value: int | None = None
    held: bool = False
    durable: int = 0


class Step(NamedTuple):
    owner: int | None
    key: Key
    previous_value: int


class Receipt(NamedTuple):
    key: Key
    outcome: str
    published: bool


@dataclass(frozen=True, slots=True)
class Waiting:
    key: Key
    early_base: int | None
    cancelled: bool = False
    expired: bool = False


@dataclass(frozen=True, slots=True)
class Applied:
    key: Key
    receipt: Receipt | None = None


class End(Enum):
    DONE = "done"


@dataclass(frozen=True, slots=True)
class Connection:
    access: str = "granted"
    call: Waiting | Applied | End | None = None


@dataclass(frozen=True, slots=True)
class State:
    frames: tuple[Frame, ...]
    connections: tuple[Connection, ...]
    opening: int = 0
    shown: int | None = 0
    open_group: tuple[Step, ...] | None = None
    history: tuple[tuple[Step, ...], ...] = ()
    pending: tuple[Key, ...] = ()


class Move(NamedTuple):
    name: str
    frame: int | None = None
    agent: int | None = None
    detail: str = ""


def initial(bounds):
    return State((Frame(),) * bounds["frames"], (Connection(),) * bounds["connections"])


def replaced(items, index, item):
    return items[:index] + (item,) + items[index + 1:]


def with_frame(state, index, **changes):
    frames = replaced(state.frames, index, replace(state.frames[index], **changes))
    return replace(state, frames=frames)


def with_connection(state, index, **changes):
    connections = replaced(state.connections, index, replace(state.connections[index], **changes))
    return replace(state, connections=connections)


def key_for(state, index):
    frame = state.frames[index]
    return Key(state.opening, index, frame.source, frame.revision)


def write(state, index, value, *, held):
    frame = state.frames[index]
    changed = with_frame(state, index, value=value, revision=frame.revision + 1, held=held)
    pending = tuple(sorted((*state.pending, key_for(changed, index))))
    return replace(changed, pending=pending)


def person_moves(state, bounds):
    for index, frame in enumerate(state.frames):
        if frame.value is None:
            yield Move("recipe becomes ready", index), with_frame(state, index, value=2)
        elif frame.held:
            yield Move("person releases gesture without an edit", index), with_frame(state, index, held=False)
            if frame.revision < bounds["revisions"]:
                changed = write(state, index, frame.value + 2, held=False)
                step = Step(None, key_for(changed, index), frame.value)
                if state.open_group is None:
                    changed = replace(changed, history=state.history + ((step,),))
                else:
                    changed = replace(changed, open_group=state.open_group + (step,))
                yield Move("person finishes gesture and writes", index), changed
        elif state.shown == index and frame.revision < bounds["revisions"]:
            yield Move("person holds gesture", index), with_frame(state, index, held=True)

        if frame.source < bounds["source_replacements"] and frame.revision < bounds["revisions"]:
            replaced_raw = with_frame(state, index, source=frame.source + 1, revision=frame.revision + 1,
                                      value=None, held=False, durable=0)
            yield Move("RAW is replaced", index), replaced_raw

    if state.shown is not None:
        yield Move("person returns to sheet"), replace(state, shown=None)
    for index in range(len(state.frames)):
        if state.shown != index:
            yield Move("person shows frame", index), replace(state, shown=index)

    if state.open_group is None:
        yield Move("person opens undo group"), replace(state, open_group=())
    else:
        history = state.history
        if state.open_group:
            history += (state.open_group,)
        yield Move("person closes undo group"), replace(state, open_group=None, history=history)

    if state.opening < bounds["reopens"]:
        connections = tuple(
            replace(connection, access="needs grant") if connection.access == "granted" else connection
            for connection in state.connections
        )
        yield Move("person reopens roll"), State(
            (Frame(),) * len(state.frames), connections, opening=state.opening + 1, pending=state.pending
        )


def resume(state, bounds, agent, call, fault):
    index = call.key.frame
    frame = state.frames[index]
    current = key_for(state, index)
    if call.cancelled:
        reason = "cancelled"
    elif call.expired:
        reason = "timed_out"
    elif call.key.opening != current.opening and fault != "opening":
        reason = "roll_changed"
    elif state.connections[agent].access != "granted":
        reason = "not_allowed"
    elif state.shown != index:
        reason = "frame_not_open"
    elif frame.held and fault != "gesture":
        reason = "frame_busy"
    elif call.key.source != current.source or (call.key.revision != current.revision and fault != "revision"):
        reason = "edit_changed"
    elif state.open_group is not None and fault != "group":
        reason = "app_busy"
    elif frame.value is None or frame.revision == bounds["revisions"]:
        return
    else:
        base = call.early_base if call.early_base is not None else frame.value
        changed = write(state, index, base + 1, held=frame.held)
        key = key_for(changed, index)
        step = Step(agent, key, frame.value)
        if state.open_group is None:
            changed = replace(changed, history=state.history + ((step,),))
        else:
            changed = replace(changed, open_group=state.open_group + (step,))
        yield Move("agent commits and queues save", index, agent), with_connection(
            changed, agent, call=Applied(key)
        )
        return
    yield Move("agent refuses", index, agent, reason), with_connection(state, agent, call=End.DONE)


def agent_moves(state, bounds, fault):
    for agent, connection in enumerate(state.connections):
        call = connection.call
        if connection.access == "granted":
            yield Move("person disconnects agent", agent=agent), with_connection(
                state, agent, access="disconnected"
            )
        elif connection.access == "needs grant":
            yield Move("person grants new opening", agent=agent), with_connection(state, agent, access="granted")

        if call is None and connection.access == "granted" and state.shown is not None:
            index = state.shown
            frame = state.frames[index]
            if not frame.held and state.open_group is None:
                early_base = (frame.value or 0) if fault == "offset" else None
                waiting = Waiting(key_for(state, index), early_base)
                yield Move("agent checks request and suspends", index, agent), with_connection(
                    state, agent, call=waiting
                )
        elif isinstance(call, Waiting):
            if not call.cancelled:
                yield Move("agent cancels during wait", call.key.frame, agent), with_connection(
                    state, agent, call=replace(call, cancelled=True)
                )
            if not call.expired:
                yield Move("deadline passes", call.key.frame, agent), with_connection(
                    state, agent, call=replace(call, expired=True)
                )
            yield from resume(state, bounds, agent, call, fault)
        elif isinstance(call, Applied):
            finished = with_connection(state, agent, call=End.DONE)
            if connection.access != "granted" or call.key.opening != state.opening:
                yield Move("agent drops reply after access ends", call.key.frame, agent), finished
            else:
                outcome = "unwritten" if fault == "cancel_after_write" else "dropped"
                yield Move("agent cancels after write", call.key.frame, agent, outcome), finished
                receipt = call.receipt
                if receipt is not None:
                    if receipt.outcome == "superseded":
                        yield Move("agent discards superseded acknowledgement", call.key.frame, agent), finished
                    else:
                        outcome = receipt.outcome
                        if outcome == "saved":
                            outcome = "saved and published" if receipt.published else "saved in journal only"
                        yield Move("agent reports save outcome", call.key.frame, agent, outcome), finished

        if connection.access == "granted" and state.history and state.open_group is None:
            top = state.history[-1]
            if len(top) == 1:
                step = top[0]
                index = step.key.frame
                frame = state.frames[index]
                if not frame.held and step.key == key_for(state, index) and frame.revision < bounds["revisions"]:
                    if step.owner == agent or fault == "undo_owner":
                        changed = write(state, index, step.previous_value, held=False)
                        yield Move("agent undoes top step", index, agent), replace(
                            changed, history=state.history[:-1]
                        )
                    else:
                        yield Move("agent refuses another owner's undo", index, agent), state


def save_moves(state, fault):
    for key in state.pending:
        frame = state.frames[key.frame]
        active = key.opening == state.opening and key.source == frame.source
        if not active or key.revision <= frame.durable:
            completions = (("superseded", False, state),)
        else:
            durable = with_frame(state, key.frame, durable=key.revision)
            completions = (("saved", True, durable), ("saved", False, durable), ("save_failed", False, state))
        for outcome, published, updated in completions:
            receipt = Receipt(key, outcome, published)
            for agent, connection in enumerate(state.connections):
                call = connection.call
                if not isinstance(call, Applied) or call.receipt is not None:
                    continue
                matches = key == call.key or (fault == "save_revision" and key.same_source(call.key))
                if matches:
                    updated = with_connection(updated, agent, call=replace(call, receipt=receipt))
            remaining = tuple(item for item in state.pending if item != key)
            result = f"opening {key.opening}, RAW generation {key.source}, revision {key.revision}: {outcome}"
            if published:
                result += ", sidecar published"
            yield Move("recipe writer completes save", key.frame, detail=result), replace(
                updated, pending=remaining
            )


def successors(state, bounds, fault):
    yield from person_moves(state, bounds)
    yield from agent_moves(state, bounds, fault)
    yield from save_moves(state, fault)


def violation(before, move, after):
    if move.name == "agent commits and queues save":
        call = before.connections[move.agent].call
        frame = before.frames[move.frame]
        changed = after.frames[move.frame]
        if call.key.opening != before.opening:
            return "opening", "an old opening's call wrote to the reopened roll"
        if call.key.source != frame.source or call.key.revision != frame.revision:
            return "revision", f"reference revision {call.key.revision} wrote over revision {frame.revision}"
        if frame.held:
            return "gesture", "the agent wrote while the person held a gesture"
        if (call.cancelled or call.expired or before.connections[move.agent].access != "granted"
                or before.shown != move.frame):
            return "admission", "the write lost its deadline, grant, or visible frame"
        if frame.value is None or changed.value != frame.value + 1:
            return "offset", f"the offset wrote {changed.value} when the current value was {frame.value}"
        applied = after.connections[move.agent].call
        expected_step = Step(move.agent, applied.key, frame.value)
        if before.open_group is not None or after.history != before.history + ((expected_step,),):
            return "group", "the write did not close an undo group of its own"
        if applied.key != key_for(after, move.frame) or applied.key not in after.pending:
            return "save_ticket", "the write did not queue a save for its new revision"

    if move.name == "agent undoes top step":
        step, = before.history[-1]
        if step.owner != move.agent:
            return "undo_owner", "the agent undid a step owned by someone else"
        if step.key != key_for(before, move.frame) or before.open_group is not None:
            return "undo_freshness", "the undo step is stale or the undo manager has an open group"
        if before.shown != after.shown or any(
            old.held != new.held for old, new in zip(before.frames, after.frames)
        ):
            return "undo_interaction", "undo moved the frame or disturbed a held gesture"

    if move.name == "agent reports save outcome":
        applied = before.connections[move.agent].call
        if applied.receipt.key != applied.key:
            return "save_revision", (
                f"edit revision {applied.key.revision} received the outcome for revision {applied.receipt.key.revision}"
            )
        if (applied.receipt.outcome, applied.receipt.published, move.detail) not in {
            ("saved", True, "saved and published"),
            ("saved", False, "saved in journal only"),
            ("save_failed", False, "save_failed"),
        }:
            return "save_publication", "the reply misstated the save outcome or sidecar publication"
        if applied.key.opening != before.opening or before.connections[move.agent].access != "granted":
            return "reply_access", "the reply used a grant or opening that ended"

    if move.name == "recipe writer completes save":
        if any(old.durable > new.durable for old, new in zip(before.frames, after.frames)):
            return "journal_regression", "the recipe writer replaced a newer durable revision"

    if move.name == "agent refuses":
        call = before.connections[move.agent].call
        if call.cancelled and move.detail != "cancelled":
            return "cancel_precedence", "the call reported another refusal after it was cancelled"

    if move.name in {"agent refuses", "agent drops reply after access ends", "agent cancels after write"}:
        work_preserved = (
            (before.frames, before.history, before.open_group, before.pending)
            == (after.frames, after.history, after.open_group, after.pending)
        )
        if move.name == "agent cancels after write" and (move.detail != "dropped" or not work_preserved):
            return "cancel_after_write", "cancellation after the write reported it unwritten or discarded its work"
        if not work_preserved:
            return "refusal_side_effect", "ending the call changed an edit, its undo history, or its save"

    return None
