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

    def test_reopen_waits_for_queued_saves(self):
        applied = self.applied_edit()
        self.assertFalse(any(move.name == "person reopens roll"
                             for move, _ in successors(applied, BOUNDS, None)))

        _, failed = take(applied, "recipe writer completes save",
                         detail="opening 0, RAW generation 0, revision 1: save_failed")
        self.assertEqual(failed.pending, applied.pending)
        self.assertFalse(any(move.name == "person reopens roll"
                             for move, _ in successors(failed, BOUNDS, None)))

        _, saved = take(failed, "recipe writer completes save",
                        detail="opening 0, RAW generation 0, revision 1: saved, sidecar published")
        self.assertEqual(saved.frames[0].durable, 1)
        self.assertFalse(saved.pending)
        reopen, reopened = take(saved, "person reopens roll")
        self.assertEqual(reopened.opening, 1)
        self.assertEqual(violation(applied, reopen, reopened), (
            "reopen_pending", "the new opening was installed with saves still queued"
        ))

    def test_applied_call_can_reply_while_its_save_is_pending(self):
        applied = self.applied_edit()
        reply, replied = take(applied, "agent reports save outcome", detail="saving")
        self.assertEqual(replied.pending, applied.pending)
        dropped = reply._replace(name="agent discards superseded acknowledgement")
        self.assertEqual(violation(applied, dropped, replied), (
            "applied_reply", "an applied call ended without a reply or a reason to drop it"
        ))

    def test_superseded_save_still_replies_with_the_applied_edit(self):
        applied = self.applied_edit()
        _, held = take(applied, "person holds gesture")
        _, edited = take(held, "person finishes gesture and writes")
        _, saved = take(edited, "recipe writer completes save",
                        detail="opening 0, RAW generation 0, revision 2: saved, sidecar published")
        _, superseded = take(saved, "recipe writer completes save",
                             detail="opening 0, RAW generation 0, revision 1: superseded")

        move, replied = take(superseded, "agent reports save outcome", detail="save_failed")
        self.assertIsNone(violation(superseded, move, replied))
        self.assertEqual(replied.frames[0].durable, 2)

    def test_replaced_raw_still_replies_with_the_applied_edit(self):
        applied = self.applied_edit()
        _, replaced = take(applied, "RAW is replaced")
        moves = (move for move, _ in successors(replaced, BOUNDS, None))
        self.assertFalse(any("saved" in move.detail for move in moves if move.name == "recipe writer completes save"))
        _, rejected = take(replaced, "recipe writer completes save",
                           detail="opening 0, RAW generation 0, revision 1: source_changed")

        move, replied = take(rejected, "agent reports save outcome", detail="save_failed")
        self.assertIsNone(violation(rejected, move, replied))
        self.assertEqual(replied.frames[0].durable, 0)

    def applied_edit(self):
        _, ready = take(initial(BOUNDS), "recipe becomes ready")
        _, waiting = take(ready, "agent checks request and suspends")
        _, applied = take(waiting, "agent commits and queues save")
        return applied

    def test_repeating_the_same_request_after_undo_by_hand_is_rejected(self):
        applied = self.applied_edit()
        self.assertEqual((applied.frames[0].value, applied.frames[0].revision), (3, 1))
        self.assertEqual(applied.connections[0].retry.key.revision, 0)

        undo, undone = take(applied, "person undoes top step")
        self.assertEqual((undone.frames[0].value, undone.frames[0].revision), (2, 2))
        reused_revision = replace(undone, frames=(replace(undone.frames[0], revision=1),))
        self.assertEqual(violation(applied, undo, reused_revision), (
            "revision_reuse", "a write, undo or RAW replacement reused the frame revision"
        ))

        _, answered = take(undone, "agent reports save outcome", detail="saving")
        repeat, rejected = take(answered, "agent repeats request after undo by hand", detail="edit_changed")
        self.assertIsNone(violation(answered, repeat, rejected))
        self.assertEqual(rejected, answered)

    def test_reply_after_retry_uses_the_exact_tickets_current_save_state(self):
        _, failed = take(self.applied_edit(), "recipe writer completes save",
                         detail="opening 0, RAW generation 0, revision 1: save_failed")
        self.assertEqual(failed.pending[0].revision, 1)
        for writer_result, expected_reply in (
            ("saved, sidecar published", "saved and published"),
            ("saved", "saved in journal only"),
        ):
            with self.subTest(writer_result=writer_result):
                _, saved = take(failed, "recipe writer completes save",
                                detail=f"opening 0, RAW generation 0, revision 1: {writer_result}")
                self.assertFalse(saved.pending)
                reply, finished = take(saved, "agent reports save outcome")
                self.assertEqual(reply.detail, expected_reply)
                self.assertIsNone(violation(saved, reply, finished))

                stale_call = replace(saved.connections[0].call, receipt=failed.connections[0].call.receipt)
                stale = replace(saved, connections=(replace(saved.connections[0], call=stale_call),))
                stale_reply = reply._replace(detail="save_failed")
                self.assertEqual(violation(stale, stale_reply, finished), (
                    "stale_save_reply", "the reply used an outdated result for its save ticket"
                ))

    def test_a_failure_reply_sent_before_retry_stays_sent(self):
        _, failed = take(self.applied_edit(), "recipe writer completes save",
                         detail="opening 0, RAW generation 0, revision 1: save_failed")
        reply, finished = take(failed, "agent reports save outcome", detail="save_failed")
        self.assertIsNone(violation(failed, reply, finished))

        _, saved = take(finished, "recipe writer completes save",
                        detail="opening 0, RAW generation 0, revision 1: saved, sidecar published")
        self.assertEqual(saved.frames[0].durable, 1)
        self.assertFalse(any(move.name == "agent reports save outcome"
                             for move, _ in successors(saved, BOUNDS, None)))

    def test_a_newer_publication_does_not_change_the_retried_tickets_reply(self):
        _, failed = take(self.applied_edit(), "recipe writer completes save",
                         detail="opening 0, RAW generation 0, revision 1: save_failed")
        _, saved = take(failed, "recipe writer completes save",
                        detail="opening 0, RAW generation 0, revision 1: saved")
        _, undone = take(saved, "person undoes top step")
        _, newer = take(undone, "recipe writer completes save",
                        detail="opening 0, RAW generation 0, revision 2: saved, sidecar published")
        reply, finished = take(newer, "agent reports save outcome", detail="saved in journal only")
        self.assertIsNone(violation(newer, reply, finished))
