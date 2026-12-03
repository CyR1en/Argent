"""Shared G4 and G5 comparisons for collected pairs."""

from statistics import median
from typing import NamedTuple

SLIDER_PAIRS = 6
LOADED_DEVELOP_PAIRS = 7
AGENT_DEVELOP_PAIRS = 6


def arm_order(pair):
    return ("baseline", "head") if pair % 2 else ("head", "baseline")


class Clause(NamedTuple):
    name: str
    value: float
    relation: str
    limit: float

    @property
    def passed(self):
        return self.value <= self.limit if self.relation == "<=" else self.value >= self.limit


def slider_clauses(quiet, loaded):
    return (
        Clause("slider hard limit (ms)", max(loaded), "<=", 100),
        Clause("slider quiet spread (ms, loaded median vs quiet max)", median(loaded), "<=", max(quiet)),
    )


def peak_clauses(baseline, head):
    return (
        Clause("develop peak hard limit (MiB)", max(max(baseline), max(head)), "<=", 2000),
        Clause("develop relative peak (MiB, head median vs 105% of baseline median)",
               median(head), "<=", 1.05 * median(baseline)),
    )


def rate_clauses(baseline, head):
    return (
        Clause("develop relative rate (frames/s, head median vs 95% of baseline median)",
               median(head), ">=", 0.95 * median(baseline)),
    )


def report(metric, baseline, head, clauses):
    print(f"{metric}: baseline samples {baseline}, median {median(baseline)}", flush=True)
    print(f"{metric}: head samples {head}, median {median(head)}", flush=True)
    for clause in clauses:
        print(f"{clause.name}: {clause.value} {clause.relation} {clause.limit} "
              f"{'PASS' if clause.passed else 'FAIL'}", flush=True)
    return [clause.name for clause in clauses if not clause.passed]
