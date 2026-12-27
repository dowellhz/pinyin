"""12-Configuration `(d, H, H_kv, L) x Token Budget (T)` Scaling Law & Hyperparameter Ablation (`scaling_dhl8.py`).

Provides:
  1. The 12 controlled architecture specifications spanning:
       - Group 1 (`depth_L`): `L in {4, 6, 8, 12}` at fixed `(d=256, H=8, H_kv=2, hd=32, ff=560)`
       - Group 2 (`iso8m_d_L`): Strict `~7.914M` iso-parameter `(d, L)` aspect-ratio sweep:
           * `(d=192, L=14, H=6/2, ff=516)`
           * `(d=256, L=8,  H=8/2, ff=560)`  [Production `ModernLM-8M`]
           * `(d=256, L=6,  H=8/2, ff=818)`
           * `(d=320, L=5,  H=10/2, ff=570)`
       - Group 3 (`heads_H`): Query head count & KV-sharing topology at fixed `(d=256, L=8, ~7.914M params)`:
           * `H=4/4` (`hd=64` MHA, `ff=432`)
           * `H=8/8` (`hd=32` MHA, `ff=432`)
           * `H=8/2` (`hd=32` GQA 4:1, `ff=560`)
           * `H=8/1` (`hd=32` MQA 8:1, `ff=580`)
       - Group 4 (`scale_width` & `arch_family`):
           * `16M` width/FFN scaling anchor `(d=384, L=8, H=12/3, ff=896)`
           * Controlled `LegacyGPT2` (`QPCAUS01`: `L=6, d=256, H=4/4, ff=1024`, learned pos + LayerNorm + GELU)
  2. Chinchilla-style empirical scaling-law solver (`fit_scaling_law`) fitting:
       `val_ce(N_non_emb, T) = E_inf + A / N_non_emb^alpha + B / T^beta`
     plus linear correlation `R^2` between `val_ce` and `<eos>`-enabled candidate ranking accuracy `qe`!
"""
from __future__ import annotations
import argparse
import json
from pathlib import Path
import numpy as np

SCALING_CONFIGS = (
    {"name": "L4_d256_H8x2",        "group": "depth_L",     "arch": "modern", "d": 256, "ff": 560,  "H": 8,  "Hkv": 2, "L": 4,  "lr": 2.6e-3},
    {"name": "L6_d256_H8x2",        "group": "depth_L",     "arch": "modern", "d": 256, "ff": 560,  "H": 8,  "Hkv": 2, "L": 6,  "lr": 2.5e-3},
    {"name": "L8_d256_H8x2",        "group": "depth_L",     "arch": "modern", "d": 256, "ff": 560,  "H": 8,  "Hkv": 2, "L": 8,  "lr": 2.4e-3},
    {"name": "L12_d256_H8x2",       "group": "depth_L",     "arch": "modern", "d": 256, "ff": 560,  "H": 8,  "Hkv": 2, "L": 12, "lr": 2.2e-3},
    {"name": "Iso8M_d192_L14_H6x2", "group": "iso8m_d_L",   "arch": "modern", "d": 192, "ff": 516,  "H": 6,  "Hkv": 2, "L": 14, "lr": 2.4e-3},
    {"name": "Iso8M_d256_L6_H8x2",  "group": "iso8m_d_L",   "arch": "modern", "d": 256, "ff": 818,  "H": 8,  "Hkv": 2, "L": 6,  "lr": 2.4e-3},
    {"name": "Iso8M_d320_L5_H10x2", "group": "iso8m_d_L",   "arch": "modern", "d": 320, "ff": 570,  "H": 10, "Hkv": 2, "L": 5,  "lr": 2.3e-3},
    {"name": "H4x4_MHA_hd64_L8",    "group": "heads_H",     "arch": "modern", "d": 256, "ff": 432,  "H": 4,  "Hkv": 4, "L": 8,  "lr": 2.4e-3},
    {"name": "H8x8_MHA_hd32_L8",    "group": "heads_H",     "arch": "modern", "d": 256, "ff": 432,  "H": 8,  "Hkv": 8, "L": 8,  "lr": 2.4e-3},
    {"name": "H8x1_MQA_hd32_L8",    "group": "heads_H",     "arch": "modern", "d": 256, "ff": 580,  "H": 8,  "Hkv": 1, "L": 8,  "lr": 2.4e-3},
    {"name": "Scale16M_d384_L8",    "group": "scale_width", "arch": "modern", "d": 384, "ff": 896,  "H": 12, "Hkv": 3, "L": 8,  "lr": 2.0e-3},
    {"name": "LegacyGPT2_L6_d256",  "group": "arch_family", "arch": "gpt2",   "d": 256, "ff": 1024, "H": 4,  "Hkv": 4, "L": 6,  "lr": 2.0e-3},
)


def fit_scaling_law(runs: list[dict]) -> dict:
    """Fit power-law scaling `val_ce(N_non_emb, T) = E_inf + A * N^-alpha + B * T^-beta`
    across `ModernLM` trajectories (`T >= 30M` post-warmup) via grid-refined non-negative least squares,
    and fit linear mapping `qe = c0 + c1 * val_ce`."""
    n_vals, t_vals, ce_vals = [], [], []
    ce_for_qe, qe_vals = [], []

    for run in runs:
        arch = run.get("arch", "modern")
        n_non_emb = float(run["non_emb_params"])
        pts = run.get("trajectory") or run.get("curve", [])
        for pt in pts:
            tok_m = float(pt["tokens_M"])
            tok_exact = float(pt.get("tokens", tok_m * 1e6))
            ce = float(pt["val_ce"])
            # Exclude cosine LR decay tail jump or include uniform schedule milestones across scale configs
            if arch == "modern" and tok_m >= 30.0:
                n_vals.append(n_non_emb)
                t_vals.append(tok_exact)
                ce_vals.append(ce)
            qe_v = pt.get("rank_qe", pt.get("qe"))
            if qe_v is not None:
                ce_for_qe.append(ce)
                qe_vals.append(float(qe_v))

    if len(ce_vals) < 4:
        raise ValueError("Need at least 4 (N, T, val_ce) observations to fit scaling law")

    n_arr = np.asarray(n_vals, dtype=np.float64)
    t_arr = np.asarray(t_vals, dtype=np.float64)
    y_arr = np.asarray(ce_vals, dtype=np.float64)

    best_rss = float("inf")
    best_params = (3.0, 1.0, 0.25, 1.0, 0.30)

    for alpha in np.linspace(0.10, 0.75, 66):
        n_term = n_arr ** (-alpha)
        for beta in np.linspace(0.12, 0.75, 64):
            t_term = t_arr ** (-beta)
            x_mat = np.column_stack([np.ones_like(n_arr), n_term, t_term])
            coef, _, _, _ = np.linalg.lstsq(x_mat, y_arr, rcond=None)
            e_inf, a_c, b_c = float(coef[0]), float(coef[1]), float(coef[2])
            if e_inf < 2.4 or e_inf > 3.7 or a_c <= 0.0 or b_c <= 0.0:
                continue
            pred = x_mat @ coef
            rss = float(np.sum((y_arr - pred) ** 2))
            if rss < best_rss:
                best_rss = rss
                best_params = (e_inf, a_c, float(alpha), b_c, float(beta))

    e_inf, a_c, alpha, b_c, beta = best_params
    pred_y = e_inf + a_c * (n_arr ** (-alpha)) + b_c * (t_arr ** (-beta))
    ss_tot = float(np.sum((y_arr - y_arr.mean()) ** 2))
    r2_ce = 1.0 - best_rss / max(1e-12, ss_tot)
    rmse_ce = float(np.sqrt(best_rss / len(y_arr)))

    qe_fit = {}
    if len(qe_vals) >= 3:
        cx = np.asarray(ce_for_qe, dtype=np.float64)
        qy = np.asarray(qe_vals, dtype=np.float64)
        x_q = np.column_stack([np.ones_like(cx), cx])
        q_coef, _, _, _ = np.linalg.lstsq(x_q, qy, rcond=None)
        q_pred = x_q @ q_coef
        q_rss = float(np.sum((qy - q_pred) ** 2))
        q_tot = float(np.sum((qy - qy.mean()) ** 2))
        qe_fit = {
            "intercept": round(float(q_coef[0]), 6),
            "slope_per_nat": round(float(q_coef[1]), 6),
            "gain_pp_per_0p1_nat_drop": round(float(-q_coef[1] * 0.1 * 100.0), 3),
            "r2": round(1.0 - q_rss / max(1e-12, q_tot), 5),
            "n_points": len(qe_vals),
        }

    return {
        "formula": "val_ce(N_non_emb, T) = E_inf + A * N_non_emb^(-alpha) + B * T^(-beta)",
        "E_inf": round(e_inf, 5),
        "A": round(a_c, 4),
        "alpha": round(alpha, 4),
        "B": round(b_c, 4),
        "beta": round(beta, 4),
        "chinchilla_optimal_N_over_T_exponent_ratio": round(beta / max(1e-9, alpha + beta), 4),
        "r2_val_ce": round(r2_ce, 5),
        "rmse_nats": round(rmse_ce, 5),
        "n_observations": len(y_arr),
        "val_ce_to_ranking_qe": qe_fit,
    }


def main():
    default_json = Path(__file__).with_name("scaling_dhl8_results.json")
    ap = argparse.ArgumentParser(description="Analyze 12-configuration (d, H, L) x Token scaling law.")
    ap.add_argument("--results", type=Path, default=default_json)
    a = ap.parse_args()
    data = json.loads(a.results.read_text(encoding="utf-8"))
    runs = data["runs"] if isinstance(data, dict) and "runs" in data else data
    fit = fit_scaling_law(runs)
    print(json.dumps(fit, indent=2, ensure_ascii=False))


if __name__ == "__main__":
    main()
