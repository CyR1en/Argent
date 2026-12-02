"""Explore every distinct state within the committed bounds, in breadth-first order."""

import argparse
import json
from pathlib import Path

from model import Applied, Waiting, initial, successors, violation, writer_receipt_for


HERE = Path(__file__).resolve().parent
VARIANTS = tuple(f"v{number}" for number in range(1, 12))


def describe(move):
    who = []
    if move.agent is not None:
        who.append(f"connection {move.agent + 1}")
    if move.frame is not None:
        who.append(f"frame {move.frame + 1}")
    location = f" ({', '.join(who)})" if who else ""
    detail = f": {move.detail}" if move.detail else ""
    return f"{move.name}{location}{detail}"


def path_to(state, reached):
    path = []
    while reached[state] is not None:
        state, move = reached[state]
        path.append(move)
    return list(reversed(path))


def record_coverage(state, move, after, coverage):
    coverage.add(move.name)
    if move.name in {"agent refuses", "agent reports save outcome", "agent cancels after write",
                     "agent repeats request after undo by hand"}:
        coverage.add(f"{move.name}: {move.detail}")
    if move.name == "agent refuses" and move.detail == "cancelled":
        if state.connections[move.agent].call.expired:
            coverage.add("agent refuses a cancelled call after its deadline passed")
    if move.name == "agent reports save outcome" and move.detail == "save_failed":
        outcome = state.connections[move.agent].call.receipt.outcome
        coverage.add(f"agent reports save failure after {outcome}")
    if move.name == "recipe writer completes save":
        for receipt in state.writer_receipts:
            if receipt.outcome == "save_failed":
                retried = writer_receipt_for(after, receipt.key)
                if retried is not None and retried.outcome == "saved":
                    coverage.add("retry saves an applied call's previously failed ticket")
    if move.name == "agent refuses another owner's undo":
        owner = state.history[-1][0].owner
        if owner is not None and owner != move.agent:
            coverage.add("agent refuses another connection's undo")
    if len(after.connections) != 2:
        return
    first, second = (connection.call for connection in after.connections)
    if isinstance(first, Waiting) and isinstance(second, Waiting) and first.key.frame != second.key.frame:
        coverage.add("both connections wait on different frames")
    if isinstance(first, Applied) and isinstance(second, Applied) and first.key.frame != second.key.frame:
        coverage.add("both connections have applied edits on different frames")
    if move.name == "agent refuses" and move.detail == "edit_changed":
        refused = state.connections[move.agent].call
        other = state.connections[1 - move.agent].call
        if (isinstance(other, Applied) and other.key.same_source(refused.key)
                and other.key.revision == refused.key.revision + 1):
            coverage.add("one connection loses a race to the other on the same revision")


def explore(bounds, fault=None):
    start = initial(bounds)
    reached = {start: None}
    frontier = [start]
    coverage = set()
    for _ in range(bounds["turns"]):
        next_frontier = []
        for state in frontier:
            for move, after in successors(state, bounds, fault):
                failure = violation(state, move, after)
                if failure is not None:
                    return len(reached), coverage, failure, path_to(state, reached) + [move]
                if fault is None:
                    record_coverage(state, move, after, coverage)
                if after not in reached:
                    reached[after] = (state, move)
                    next_frontier.append(after)
        frontier = next_frontier
        if not frontier:
            break
    return len(reached), coverage, None, []


def run(name, configurations):
    variant = None
    if name in VARIANTS:
        variant = json.loads((HERE / "variants" / f"{name}.json").read_text())
        print(f"{name}: {variant['description']}", flush=True)
    fault = variant["fault"] if variant else None
    bounds = configurations[variant.get("bounds", "correct") if variant else name]
    print(
        f"{name} bounds: {bounds['frames']} frame(s), {bounds['connections']} connection(s), "
        f"{bounds['turns']} turns, revision <= {bounds['revisions']}, "
        f"{bounds['reopens']} reopen(s), {bounds['source_replacements']} RAW replacement(s) per frame per opening",
        flush=True,
    )
    count, coverage, failure, path = explore(bounds, fault)
    print(f"{name}: {count} distinct states visited")
    if failure is not None:
        rule, message = failure
        print(f"{name} violated {rule}: {message}")
        for index, move in enumerate(path, start=1):
            print(f"  {index}. {describe(move)}")
        return 1 if fault is None or rule == fault else 2

    if fault is not None:
        print(f"{name}: expected a violation of {fault}")
        return 2

    missing = sorted(set(bounds["required_moves"]) - coverage)
    if count < bounds["minimum_states"] or missing:
        if count < bounds["minimum_states"]:
            print(f"{name}: expected at least {bounds['minimum_states']} states")
        for move in missing:
            print(f"{name}: did not reach {move}")
        return 2
    print(f"{name}: all invariants hold and all required moves were reached")
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", nargs="?", default="all", choices=("all", "correct", "wide", *VARIANTS))
    mode = parser.parse_args().mode
    bounds = json.loads((HERE / "bounds.json").read_text())
    if mode == "all":
        for name in ("correct", "wide"):
            result = run(name, bounds)
            if result != 0:
                return result
        for name in VARIANTS:
            if run(name, bounds) != 1:
                return 2
        print(f"all: {len(VARIANTS)} broken variants violated their expected invariants")
        return 0
    return run(mode, bounds)


if __name__ == "__main__":
    raise SystemExit(main())
