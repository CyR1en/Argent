"""Monotone development curves and integrated slope-modulated interimage inhibition."""
import numpy as np

from .densitometry import status_density

LOG2 = np.log10(2.)
LOW_EV, HIGH_EV = -12., 11.
DOMAIN = (LOW_EV,) * 3 + (HIGH_EV,) * 3
EPSILON = .02


def isotonic(values):
    """Equal-weight least-squares projection onto nondecreasing samples (PAVA)."""
    if np.all(np.diff(values) >= 0):
        return values
    means, sizes = [], []
    for value in values:
        means.append(value)
        sizes.append(1)
        while len(means) > 1 and means[-2] > means[-1]:
            n = sizes.pop()
            last = means.pop()
            sizes[-1] += n
            means[-1] += (last - means[-1]) * n / sizes[-1]
    return np.repeat(means, sizes)


def monotone_fit(initial, targets, base, dyes, weights):
    """Joint projected least squares in measured Status density, with nonnegative amounts."""
    def project(a):
        return np.maximum(np.column_stack([isotonic(col) for col in a.T]), 0.)

    a = project(initial)
    if not np.array_equal(a, initial):
        z, momentum = a, 1.
        for _ in range(1250):
            transmission = 10. ** -(base + z @ dyes.T)
            signal = transmission @ weights
            residual = -np.log10(signal) - targets
            gradient = (((residual / signal) @ weights.T) * transmission) @ dyes
            updated = project(z - .45 * gradient)
            if np.max(np.abs(updated - a)) < 2e-12:
                a = updated
                break
            step = (1 + np.sqrt(1 + 4 * momentum**2)) / 2
            z = updated + (momentum - 1) / step * (updated - a)
            a, momentum = updated, step
    residual = status_density(base + a @ dyes.T, weights) - targets
    return a, float(np.max(abs(residual))), float(np.sqrt(np.mean(residual**2)))


def soft_floor(raw, reference):
    """Positive homogeneous exposure, evaluated stably on either side of zero."""
    width = EPSILON * reference
    root = np.hypot(raw, width)
    denominator = 1 + np.hypot(1., EPSILON)
    with np.errstate(divide='ignore', invalid='ignore'):
        return np.where(raw >= 0, raw + root, width**2 / (root - raw)) / denominator


class DIRTable:
    def __init__(self, profile):
        from .negative import _amount, mid_gray_log_exposure
        mid = mid_gray_log_exposure(profile.box_speed)
        self.floor = mid + LOG2 * LOW_EV
        bottom = min(self.floor, profile.log_exposure[0]) - 2 * LOG2
        top = mid + LOG2 * HIGH_EV
        weights = profile.couplers
        for _ in range(32):
            x = np.linspace(bottom, top, int(np.ceil((top - bottom) / (.008 * LOG2))) + 1)
            amounts = np.column_stack([_amount(profile, k, x) for k in range(3)])
            if weights.shape[1] == 4:
                # Inhibitor development is a bounded sigmoid prior in native exposure stops.
                amounts = np.column_stack((amounts, 1. / (1 + np.exp(-(x - mid) / LOG2))))
            gamma = np.array([(np.interp(mid+.3, x, a)-np.interp(mid-.3, x, a))/.6 for a in amounts.T])
            slopes = np.diff(amounts, axis=0) / np.diff(x)[:, None]
            g = np.clip(slopes / np.maximum(gamma, 1e-12), 0, 1)**2
            q = np.vstack((np.zeros(weights.shape[1]), np.cumsum(g * np.diff(x)[:, None], axis=0)))
            f = x[:, None] - q @ weights.T
            qlow = np.array([np.interp(self.floor, x, col) for col in q.T])
            qhigh = np.array([np.interp(mid + HIGH_EV*LOG2, x, col) for col in q.T])
            lower = self.floor - weights @ qhigh
            upper = mid + HIGH_EV*LOG2 - weights @ qlow
            if np.all(f[0] <= lower) and np.all(f[-1] >= upper):
                self.x, self.q, self.f = x, q, f
                return
            bottom = min(bottom, lower.min() - LOG2)
            if np.any(f[-1] < upper):
                top += 2 * LOG2
        raise ValueError("DIR inverse failed to bracket the attainable exposures")

    def inverse(self, x, weights):
        q = np.stack([np.interp(x[..., k], self.x, col) for k, col in enumerate(self.q.T)], axis=-1)
        rhs = x[..., :3] - q @ weights.T
        return np.maximum(self.floor, np.stack([np.interp(rhs[..., j], f, self.x)
                                                 for j, f in enumerate(self.f.T)], axis=-1))
