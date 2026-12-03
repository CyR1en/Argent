"""Shared G4 slider comparisons for collected pairs."""

from statistics import median
from typing import NamedTuple

SLIDER_PAIRS = 10


def arm_order(pair):
    return ("baseline", "head") if pair % 2 else ("head", "baseline")


class Clause(NamedTuple):
    name: str
    value: float
    limit: float

    @property
    def passed(self):
        return self.value <= self.limit


def slider_clauses(quiet, loaded):
    return (
        Clause("slider hard limit (ms)", max(loaded), 100),
        Clause("slider quiet spread (ms, loaded median vs quiet max)", median(loaded), max(quiet)),
    )


def report_slider(quiet, loaded):
    clauses = slider_clauses(quiet, loaded)
    print(f"slider p95 (ms): baseline samples {quiet}, median {median(quiet)}", flush=True)
    print(f"slider p95 (ms): head samples {loaded}, median {median(loaded)}", flush=True)
    for clause in clauses:
        print(f"{clause.name}: {clause.value} <= {clause.limit} "
              f"{'PASS' if clause.passed else 'FAIL'}", flush=True)
    return [clause.name for clause in clauses if not clause.passed]
