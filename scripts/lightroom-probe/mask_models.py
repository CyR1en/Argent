import numpy as np

import probe

LSTAR = probe.lstar
LUMINANCE = probe.luminance

def _pchip_slopes(x, y):
    h = np.diff(x)
    shape = (-1,) + (1,) * (y.ndim - 1)
    d = np.diff(y, axis=0) / h.reshape(shape)
    n = len(x)
    m = np.zeros_like(y)
    if n == 2:
        m[:] = d[0]
        return m
    for i in range(1, n - 1):
        d0, d1 = d[i - 1], d[i]
        w1, w2 = 2 * h[i] + h[i - 1], h[i] + 2 * h[i - 1]
        same = d0 * d1 > 0
        m[i] = np.where(same, (w1 + w2) / (w1 / np.where(d0 == 0, 1, d0) + w2 / np.where(d1 == 0, 1, d1)), 0)

    def end(h0, h1, d0, d1):
        e = ((2 * h0 + h1) * d0 - h0 * d1) / (h0 + h1)
        e = np.where(np.sign(e) != np.sign(d0), 0, e)
        return np.where((np.sign(d0) != np.sign(d1)) & (np.abs(e) > 3 * np.abs(d0)), 3 * d0, e)

    m[0] = end(h[0], h[1], d[0], d[1])
    m[-1] = end(h[-1], h[-2], d[-1], d[-2])
    return m


def pchip(x, y, xq):
    x, y = np.asarray(x, float), np.asarray(y, float)
    xq = np.clip(np.asarray(xq, float), x[0], x[-1])
    m = _pchip_slopes(x, y)
    i = np.clip(np.searchsorted(x, xq, side="right") - 1, 0, len(x) - 2)
    h = (x[i + 1] - x[i])
    t = (xq - x[i]) / h
    shape = (-1,) + (1,) * (y.ndim - 1)
    t, h = t.reshape(shape), h.reshape(shape)
    t2, t3 = t * t, t * t * t
    return ((2 * t3 - 3 * t2 + 1) * y[i] + (t3 - 2 * t2 + t) * h * m[i]
            + (-2 * t3 + 3 * t2) * y[i + 1] + (t3 - t2) * h * m[i + 1])


class ExposureResponse:
    def __init__(self, exposures, series, step=0.004, min_slope=0.7):
        e = np.asarray(exposures, float)
        order = np.argsort(e)
        self.series_e = e[order]
        S = np.asarray(series, float)[order]
        if S.ndim == 1:
            S = S[:, None]
        self.e = np.arange(self.series_e[0], self.series_e[-1] + step / 2, step)
        self.L = np.maximum.accumulate(pchip(self.series_e, S, self.e), axis=0)
        self.slope = np.gradient(self.L, self.e, axis=0)
        self.min_slope = min_slope

    @property
    def columns(self):
        return self.L.shape[1]

    def L_at(self, e):
        e = np.atleast_1d(np.asarray(e, float))
        idx = np.clip(np.searchsorted(self.e, e), 0, len(self.e) - 1)
        return self.L[idx]

    def exposure_of(self, obs):
        obs = np.asarray(obs, float)
        if obs.ndim == 1:
            obs = obs[:, None]
        out = np.full(obs.shape, np.nan)
        ramp = np.arange(self.L.shape[0]) * 1e-9
        for j in range(obs.shape[1]):
            col = self.L[:, min(j, self.columns - 1)]
            x = obs[:, j]
            ok = (x >= col[0]) & (x <= col[-1])
            e = np.interp(x[ok], col + ramp, self.e)
            s = np.interp(e, self.e, self.slope[:, min(j, self.columns - 1)])
            e[s < self.min_slope] = np.nan
            out[ok, j] = e
        return out

def smoothstep(t):
    t = np.clip(t, 0.0, 1.0)
    return t * t * (3 - 2 * t)


def smootherstep(t):
    t = np.clip(t, 0.0, 1.0)
    return t * t * t * (t * (6 * t - 15) + 10)


def linearstep(t):
    return np.clip(t, 0.0, 1.0)


def cosinestep(t):
    return 0.5 - 0.5 * np.cos(np.pi * np.clip(t, 0.0, 1.0))

PROFILES = {"smoothstep": smoothstep, "linear": linearstep, "smootherstep": smootherstep, "cosine": cosinestep}

# Three self-consistent algebras of components. Intersect is Subtract of the inverted component (KOST24, MCP-325),
# so each satisfies intersect(c, v) = subtract(c, 1 - v).
ALGEBRAS = {
    "prob": {"add": lambda c, v: c + v - c * v, "sub": lambda c, v: c * (1 - v), "int": lambda c, v: c * v},
    "minmax": {"add": np.maximum, "sub": lambda c, v: np.minimum(c, 1 - v), "int": np.minimum},
    "luk": {"add": lambda c, v: np.minimum(1, c + v), "sub": lambda c, v: np.maximum(0, c - v),
            "int": lambda c, v: np.maximum(0, c + v - 1)},
}


def fit_edge(position, alpha, families=PROFILES, lo=None, hi=None, grid=41):
    position, alpha = np.asarray(position, float), np.asarray(alpha, float)
    ok = np.isfinite(position) & np.isfinite(alpha)
    position, alpha = position[ok], alpha[ok]
    lo = position.min() if lo is None else lo
    hi = position.max() if hi is None else hi
    results = []
    for name, S in families.items():
        best = (np.inf, None, None)
        a_grid = np.linspace(lo, hi, grid)
        b_grid = np.linspace(lo, hi, grid)
        for _ in range(3):
            for a in a_grid:
                for b in b_grid:
                    if b - a < 1e-3:
                        continue
                    err = np.mean((1 - S((position - a) / (b - a)) - alpha) ** 2)
                    if err < best[0]:
                        best = (err, a, b)
            sa = (a_grid[1] - a_grid[0])
            sb = (b_grid[1] - b_grid[0])
            a_grid = np.linspace(best[1] - sa, best[1] + sa, grid)
            b_grid = np.linspace(best[2] - sb, best[2] + sb, grid)
        results.append({"family": name, "a": float(best[1]), "b": float(best[2]), "rms": float(np.sqrt(best[0]))})
    return sorted(results, key=lambda r: r["rms"])

def pixel_grid(h, w):
    return (np.arange(w) + 0.5) / w, (np.arange(h) + 0.5) / h


def gradient_t(h, w, full, zero, pixel_space=True):
    u, v = pixel_grid(h, w)
    sx, sy = (w, h) if pixel_space else (1.0, 1.0)
    X, Y = np.meshgrid(u * sx, v * sy)
    fx, fy, zx, zy = full[0] * sx, full[1] * sy, zero[0] * sx, zero[1] * sy
    dx, dy = zx - fx, zy - fy
    return ((X - fx) * dx + (Y - fy) * dy) / (dx * dx + dy * dy)


def radial_n(h, w, left, top, right, bottom, angle=0.0):
    u, v = pixel_grid(h, w)
    X, Y = np.meshgrid(u * w, v * h)
    cx, cy = (left + right) / 2 * w, (top + bottom) / 2 * h
    rx, ry = abs(right - left) / 2 * w, abs(bottom - top) / 2 * h
    a = np.deg2rad(angle)
    dx, dy = X - cx, Y - cy
    px = np.cos(a) * dx + np.sin(a) * dy
    py = -np.sin(a) * dx + np.cos(a) * dy
    return np.sqrt((px / rx) ** 2 + (py / ry) ** 2), (rx, ry)

LOCAL_ORDER = ["H", "S"]
GLOBAL_ORDER = ["W", "B", "C"]


class RampTables:
    def __init__(self, x, base, globals_, transfer=None):
        self.x = np.asarray(x, float)
        self.T_cols = np.maximum.accumulate(np.asarray(base, float))
        if transfer is None:
            self.T_levels, self.T_vals = self.x, self.T_cols
        else:
            self.T_levels, self.T_vals = np.asarray(transfer[0], float), np.maximum.accumulate(np.asarray(transfer[1], float))
        self._ramp = np.arange(len(self.T_levels)) * 1e-9
        self.values = {}
        self.L = {}
        for (ctrl, value), L in globals_.items():
            self.values.setdefault(ctrl, []).append(value)
            self.L[(ctrl, value)] = np.asarray(L, float)
        for ctrl in list(self.values):
            self.values[ctrl] = sorted(self.values[ctrl])
        self._gains = {}

    def T(self, level):
        return np.interp(level, self.T_levels, self.T_vals)

    def Tinv(self, lstar):
        return np.interp(lstar, self.T_vals + self._ramp, self.T_levels)

    def invertible(self, lstar, margin=0.6):
        return (np.asarray(lstar) > self.T_vals[0] + margin) & (np.asarray(lstar) < self.T_vals[-1] - margin)

    def has(self, ctrl):
        return ctrl in self.values

    def L_of_value(self, ctrl, value):
        vs = [0.0] + [v for v in self.values[ctrl] if v != 0]
        Ls = [self.T_cols] + [self.L[(ctrl, v)] for v in self.values[ctrl] if v != 0]
        order = np.argsort(vs)
        vs, Ls = np.asarray(vs)[order], np.asarray(Ls)[order]
        value = np.asarray(value, float)
        flat = np.clip(value, vs[0], vs[-1])
        return pchip(vs, Ls, flat.ravel()).reshape(value.shape + (len(self.x),))

    def gain_cols(self, ctrl, value):
        if ctrl == "E":
            return np.full(len(self.x), float(value))
        key = (ctrl, float(value))
        if key not in self._gains:
            L = self.L_of_value(ctrl, np.array(value))
            self._gains[key] = self.Tinv(np.clip(L, self.T_vals[0], self.T_vals[-1])) - self.x
        return self._gains[key]

    def gain(self, ctrl, value, level):
        if ctrl == "E":
            return np.full(np.shape(level), float(value))
        return np.interp(level, self.x, self.gain_cols(ctrl, value))

    def layer_local(self, values, level):
        t = np.zeros(np.shape(level))
        for ctrl in LOCAL_ORDER:
            if values.get(ctrl):
                t = t + self.gain(ctrl, values[ctrl], level + t)
        return t

    def layer_global(self, values, level):
        t = np.zeros(np.shape(level))
        for ctrl in GLOBAL_ORDER:
            if values.get(ctrl):
                t = t + self.gain(ctrl, values[ctrl], level + t)
        return t

    def r5_level(self, x, xb, panel, layers, coverage, panel_first=True):
        e = panel.get("E", 0.0) + sum(c * layer.get("E", 0.0) for layer, c in zip(layers, coverage))
        u, ub = x + e, xb + e
        t = self.layer_local(panel, ub)
        for layer, c in zip(layers, coverage):
            t = t + c * self.layer_local(layer, ub)
        if panel_first:
            t = t + self.layer_global(panel, u + t)
        for layer, c in zip(layers, coverage):
            t = t + c * self.layer_global(layer, u + t)
        if not panel_first:
            t = t + self.layer_global(panel, u + t)
        return u + t

    def r5_lstar(self, x, xb, panel, layers, coverage, panel_first=True):
        return self.T(self.r5_level(x, xb, panel, layers, coverage, panel_first))

    def summed_row(self, panel, layers, coverage):
        sliders = {ctrl: panel.get(ctrl, 0.0) + sum(c * layer.get(ctrl, 0.0) for layer, c in zip(layers, coverage)) for ctrl in "CHSWB"}
        e = panel.get("E", 0.0) + sum(c * layer.get("E", 0.0) for layer, c in zip(layers, coverage))
        u = self.x + e
        t = np.zeros_like(u)
        for ctrl in LOCAL_ORDER:
            if sliders[ctrl] != 0 and self.has(ctrl):
                t = t + np.interp(u + t, self.x, self.gain_cols(ctrl, sliders[ctrl]))
        for ctrl in GLOBAL_ORDER:
            if sliders[ctrl] != 0 and self.has(ctrl):
                t = t + np.interp(u + t, self.x, self.gain_cols(ctrl, sliders[ctrl]))
        return self.T(u + t)


def seq_level(tables, x, steps):
    level = np.array(x, float)
    for ctrl, value in steps:
        level = level + tables.gain(ctrl, value, level)
    return level
