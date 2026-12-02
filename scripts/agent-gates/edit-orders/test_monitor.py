import json
from dataclasses import replace
from pathlib import Path
from unittest import TestCase

from model import Step, initial, successors, violation


BOUNDS = json.loads(Path(__file__).with_name("bounds.json").read_text())["correct"]


def take(state, name, *, detail=None):
    for move, after in successors(state, BOUNDS, None):
        if move.name == name and (detail is None or move.detail == detail):
            return move, after
    raise AssertionError(f"no move named {name!r} with detail {detail!r}")


class MonitorTests(TestCase):
    def test_saved_reply_reports_whether_the_sidecar_was_published(self):
        _, ready = take(initial(BOUNDS), "recipe becomes ready")
        _, waiting = take(ready, "agent checks request and suspends")
        _, applied = take(waiting, "agent commits and queues save")
        _, saved = take(applied, "recipe writer completes save",
                        detail="opening 0, RAW generation 0, revision 1: saved, sidecar published")
        move, finished = take(saved, "agent reports save outcome", detail="saved and published")
        misreported = move._replace(detail="saved in journal only")

        self.assertEqual(violation(saved, misreported, finished), (
            "save_publication", "the reply misstated the save outcome or sidecar publication"
        ))

    def test_refusal_leaves_the_open_undo_group_untouched(self):
        _, waiting = take(initial(BOUNDS), "agent checks request and suspends")
        _, group_open = take(waiting, "person opens undo group")
        move, refused = take(group_open, "agent refuses", detail="app_busy")
        step = Step(0, waiting.connections[0].call.key, 2)
        polluted = replace(refused, open_group=(step,))

        self.assertEqual(violation(group_open, move, polluted), (
            "refusal_side_effect", "ending the call changed an edit, its undo history, or its save"
        ))

    def test_cancellation_takes_precedence_over_a_passed_deadline(self):
        _, waiting = take(initial(BOUNDS), "agent checks request and suspends")
        _, expired = take(waiting, "deadline passes")
        _, cancelled = take(expired, "agent cancels during wait")
        move, refused = take(cancelled, "agent refuses", detail="cancelled")
        mistimed = move._replace(detail="timed_out")

        self.assertEqual(violation(cancelled, mistimed, refused), (
            "cancel_precedence", "the call reported another refusal after it was cancelled"
        ))
