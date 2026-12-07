"""Halation from first principles: how much light the base returns, and how far it spreads.

Light scattered at the bottom of the emulsion goes down through the antihalation undercoat
(normal density D per pass), crosses the base (thickness t, index n_b, an optional dye density
Db through its thickness), reflects at the base's back surface and comes back. Below the critical
angle the back surface returns the Fresnel share; above it, where n_g sin(theta_g) > 1 in the
gelatin, it reflects totally, so the halo is a ring that starts at r = 2 t tan(asin(1 / n_b)).
The scattering into the gelatin is taken as Lambertian, which gives the most light past the
critical angle and so the widest, strongest halo this geometry allows; forward-peaked scattering
gives a tighter, weaker one. The undercoat is crossed at the gelatin's angle and the base at its
own, each path 1 / cos(theta) longer than the normal.

The base, 0.10 mm ESTAR, is printed on the Portra, Ektar and Gold sheets (verified). Kodak's
TI-2598 gives ESTAR's index as 1.64 and 1.66 in the plane and 1.50 through the thickness, and
Kodak's US2481770 gives emulsions "about 1.54" (both reported by the research agent from the
primary sources); 1.65 is the default here and 1.50 the other polarisation's bound, which moves
the ring out by about a sixth. No sheet publishes its undercoat's density. Kodak's colour negative
patents of 1993 to 2002 coat it with 0.107 to 0.236 g/m2 of grey or black colloidal silver
(typically 0.151), and such silver reads 1.2 to 2.1 density per g/m2, so 0.13 to 0.49 per pass
(reported, inference; docs/research/film.md section 4.4), which bounds what a stock's halation
strength can be. `tools/halation_geometry.py` prints the
tables; the render's kernel (`HalationField.mixture` in the app) is weighted to this geometry.
"""

import numpy as np

BASE_UM = 100.0
GELATIN = 1.54
RADIUS_UM = 180.0  # the profiles' radiusMicrometres, the kernel's scale a
SCALES = np.array([0.5, 1.0, 2.0, 4.0, 8.0, 16.0])  # HalationField.mixture's sigmas, in units of a
HEAVY_TAILED = np.array([0.1479, 0.3522, 0.2423, 0.1443, 0.0603, 0.0530])  # its weights until 2026-10-07
# The undercoat at which the geometry returns about 2.5 percent, so that a red layer absorbing half
# to all of what reaches it again gives the profiles' strength of 1.5 percent (inference). The
# weights fitted there with gelatin at 1.52, 0.293 and 0.707, rounded, are HalationField.mixture
# since 2026-10-07; with gelatin at 1.54 the fit is 0.26 and 0.74, which moves the halo's median
# by 6 micrometres, so the weights were not refitted.
REFERENCE_UNDERCOAT = 0.4
MIXTURE = np.array([0.30, 0.70, 0.0, 0.0, 0.0, 0.0])
# The undercoat's density per pass from Kodak's patents' silver coverages (reported, inference).
UNDERCOAT_RANGE = (0.13, 0.49)


def polarized_reflection(n1, n2, c1, c2):
    return np.stack((((n1*c1-n2*c2)/(n1*c1+n2*c2))**2,
                     ((n2*c1-n1*c2)/(n2*c1+n1*c2))**2))


def fresnel(n1, n2, cos_i):
    sin_t2 = (n1/n2)**2 * (1-cos_i**2)
    return polarized_reflection(n1, n2, cos_i, np.sqrt(np.maximum(0, 1-sin_t2))).mean(axis=0)


def slab_returns(undercoat, base_dye, base_index, samples, thickness):
    # Uniform midpoints in u² carry equal Lambertian flux. Exclude launch TIR first.
    u = np.sqrt((np.arange(samples)+.5)/samples)
    u = u[u < min(1., base_index/GELATIN)]
    s = GELATIN*u/base_index
    cg, cb = np.sqrt(1-u*u), np.sqrt((1-s)*(1+s))
    r1 = polarized_reflection(GELATIN, base_index, cg, cb)
    r2 = polarized_reflection(base_index, 1., cb, np.sqrt(np.maximum(0, 1-(GELATIN*u)**2)))
    survival = 10.**(-2*base_dye/cb)
    first = (1-r1)**2 * r2 * survival * 10.**(-2*undercoat/cg) / samples
    return 2*thickness*s/cb, first, r1*r2*survival


def returned(undercoat: float, base_dye: float = 0.0, base_index: float = 1.65, samples: int = 200_000):
    """First round-trip radius and polarized, incoherently averaged transmitted flux."""
    radius, first, _ = slab_returns(undercoat, base_dye, base_index, samples, BASE_UM)
    return radius, first.mean(axis=0)


def multibounce_tails(cuts=(1000., 2000., 3000.), *, base_index=1.49, thickness=125., base_dye=.025):
    radius, first, repeat = slab_returns(0., base_dye, base_index, 200_000, thickness)
    total = first/(1-repeat)
    return np.array([(total * repeat**np.floor(cut/radius)).sum()/total.sum() for cut in cuts])


def ring_weights(radius, clear_base=False):
    # A narrow negative Gaussian carves a central dip into the broader Gaussian.
    # With cell-integrated Gaussians G1/G0 >= 1/4 pointwise for the 2:1 scale ratio.
    # A 1/8 subtraction retains a positive margin after coefficient quantization.
    ratio = .125
    ring = np.array([-ratio, 1., 0., 0., 0., 0.]) / (1-ratio)
    if not clear_base:
        return ring
    cuts = np.array([1000., 2000., 3000.])
    tails = np.exp(-.5*(cuts[:,None]/(radius*SCALES))**2)
    system = np.vstack((np.ones(4), np.column_stack((tails @ ring, tails[:, 2:5]))))
    mixture = np.linalg.solve(system, np.r_[1., multibounce_tails(cuts)])
    if np.min(mixture) < 0:
        raise ValueError("Fresnel tails require a wider Gaussian basis")
    weights = mixture[0]*ring
    weights[2:5] = mixture[1:]
    return weights


def cell_integrated_ring(pitch_um, radius, weights):
    """Normalized discrete stencil for the six Gaussian bands on a square pixel lattice."""
    from math import erf
    support = int(np.ceil(6 * radius * SCALES[np.flatnonzero(weights)[-1]] / pitch_um))
    edges = np.arange(-support-.5, support+1.5)*pitch_um
    kernel = np.zeros((edges.size-1, edges.size-1))
    for scale, weight in zip(SCALES, weights):
        if weight:
            cdf = np.array([.5*erf(z) for z in edges/(np.sqrt(2)*radius*scale)])
            mass = np.diff(cdf)
            kernel += weight*np.outer(mass, mass)
    return (kernel/kernel.sum()).astype(np.float32)


def cdf_on(grid: np.ndarray, radius: np.ndarray, energy: np.ndarray) -> np.ndarray:
    order = np.argsort(radius)
    return np.interp(grid, radius[order], np.cumsum(energy[order]) / energy.sum())


def mixture_cdf(grid: np.ndarray, weights: np.ndarray, a: float = RADIUS_UM) -> np.ndarray:
    """Energy inside each radius for the Gaussian mixture: 1 - exp(-r^2 / 2 sigma^2) per Gaussian."""
    return (weights[None, :] * (1 - np.exp(-grid[:, None] ** 2 / (2 * (SCALES * a) ** 2)))).sum(axis=1)


def quantiles(grid: np.ndarray, cdf: np.ndarray) -> tuple:
    return tuple(float(grid[min(np.searchsorted(cdf, q), grid.size - 1)]) for q in (0.1, 0.5, 0.9))


def strength_bounds(base_dye: float = 0.0) -> tuple:
    """The halation strength the geometry allows over the undercoat range.

    The strength is the halo's energy over the light the red layer took directly. The light that
    passes the layer is at most all of it and the layer re-absorbs the return at most as it did
    the first time, so the strength is at most what the base returns at the thinnest undercoat;
    at least a quarter of it (half the light passing, half re-absorbed, inference) at the densest.
    """
    low = 0.25 * float(returned(UNDERCOAT_RANGE[1], base_dye)[1].sum())
    high = float(returned(UNDERCOAT_RANGE[0], base_dye)[1].sum())
    return low, high
