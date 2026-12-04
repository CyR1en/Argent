"""Shared G4 slider and G5 develop timing comparisons for alternating pairs."""

from statistics import median, quantiles
from typing import NamedTuple

SLIDER_PAIRS = 10
SLIDER_HARD_CAP_MS = 100.0
# One 120 Hz display refresh (8.333 ms) absorbs grid quantization without hiding a 2-frame slowdown.
SLIDER_MEDIAN_TOLERANCE_MS = 8.5

DEVELOP_PAIRS = 6
DEVELOP_HARD_CAP_MIB = 2000
DEVELOP_PEAK_FACTOR = 1.10
DEVELOP_RATE_FACTOR = 0.90


def arm_order(pair):
    return ("baseline", "head") if pair % 2 else ("head", "baseline")


def lower_quartile(samples):
    return quantiles(samples, n=4, method="inclusive")[0] if len(samples) >= 2 else float(samples[0])


class Clause(NamedTuple):
    name: str
    value: float
    limit: float
    at_least: bool = False

    @property
    def passed(self):
        return self.value >= self.limit if self.at_least else self.value <= self.limit

    @property
    def comparator(self):
        return ">=" if self.at_least else "<="


def slider_clauses(quiet, loaded):
    return (
        Clause("slider hard limit (ms)", float(max(loaded)), SLIDER_HARD_CAP_MS),
        Clause(
            f"slider median shift (ms, loaded median vs quiet median + {SLIDER_MEDIAN_TOLERANCE_MS:g})",
            float(median(loaded)),
            float(median(quiet)) + SLIDER_MEDIAN_TOLERANCE_MS,
        ),
    )


def develop_peak_clauses(baseline, head):
    return (
        Clause("develop hard peak limit (MiB)", float(max(head)), float(DEVELOP_HARD_CAP_MIB)),
        Clause(
            f"develop relative peak (MiB, head Q1 vs {int(round(DEVELOP_PEAK_FACTOR * 100))}% baseline Q1)",
            lower_quartile(head),
            lower_quartile(baseline) * DEVELOP_PEAK_FACTOR,
        ),
    )


def develop_rate_clauses(baseline, head):
    return (
        Clause(
            f"develop relative rate (frames/s, head Q1 vs {int(round(DEVELOP_RATE_FACTOR * 100))}% baseline Q1)",
            lower_quartile(head),
            lower_quartile(baseline) * DEVELOP_RATE_FACTOR,
            at_least=True,
        ),
    )


def _print_clauses(clauses):
    for clause in clauses:
        print(f"{clause.name}: {clause.value:.3f} {clause.comparator} {clause.limit:.3f} "
              f"{'PASS' if clause.passed else 'FAIL'}", flush=True)
    return [clause.name for clause in clauses if not clause.passed]


def report_slider(quiet, loaded):
    clauses = slider_clauses(quiet, loaded)
    print(f"slider p95 (ms): baseline samples {list(quiet)}, median {median(quiet):.2f}", flush=True)
    print(f"slider p95 (ms): head samples {list(loaded)}, median {median(loaded):.2f}", flush=True)
    return _print_clauses(clauses)


def report_develop_peaks(baseline, head):
    clauses = develop_peak_clauses(baseline, head)
    print(f"develop peak (MiB): baseline samples {list(baseline)}, Q1 {lower_quartile(baseline):.1f}", flush=True)
    print(f"develop peak (MiB): head samples {list(head)}, Q1 {lower_quartile(head):.1f}", flush=True)
    return _print_clauses(clauses)


def report_develop_job(baseline_peaks, head_peaks, baseline_rates, head_rates):
    failures = report_develop_peaks(baseline_peaks, head_peaks)
    clauses = develop_rate_clauses(baseline_rates, head_rates)
    print(f"develop rate (frames/s): baseline samples {[round(r, 3) for r in baseline_rates]}, "
          f"Q1 {lower_quartile(baseline_rates):.3f}", flush=True)
    print(f"develop rate (frames/s): head samples {[round(r, 3) for r in head_rates]}, "
          f"Q1 {lower_quartile(head_rates):.3f}", flush=True)
    failures.extend(_print_clauses(clauses))
    return failures
