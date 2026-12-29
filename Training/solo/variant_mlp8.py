"""Zero-Leakage Full-Length (`2..16` char) Residual Spelling-Channel & Lexical-Cohesion Network (`variant_mlp8.py`)
for `VariantRanker.hpp`.

Supports both 1-hidden-layer (`in_dim -> hid_dim -> 1`) and 2-hidden-layer (`in_dim -> hid_dim -> hid2_dim -> 1`,
default `38 -> 28 -> 16 -> 1`, 1,569 parameters, <0.8 us per candidate in C++) SiLU residual networks that predict
a bounded adjustment `[-2.5, +2.5]` over `VariantRanker.hpp`'s analytical log-probability + edit-evidence margin:
  - `feat[0..8]`  : Neural LM decomposition (`comb`, `cAvg`, `eSc`, rival gap, `rawOrig` gap, `evidence - guard - thresh`)
  - `feat[9..20]` : Parseability, multi-source consensus & edit-type bitmask (`direct`, `edit`, `bigram`, `beam`, `phonetic`, `repeat`, `swap`, `adj/ins`, `omit`)
  - `feat[21..31]`: Exact mixed match, full-syllable ratio, lexical path-cost advantage, QWERTY key prior, mixed compression delta, and `pairs.qpl` rival bigram deltas
  - `feat[32..37]`: Continuous utterance length, `original` per-char lexical fragmentation (`parseOrigCost / len`),
                    `original` internal bigram fracture (`-origBiWorst`), candidate bigram fracture healing (`mcBiWorst - origBiWorst`),
                    dictionary compound break indicator (`breaksProtectedCompound`), and context vs `<bos>` clause regime.
"""
from __future__ import annotations
from pathlib import Path
import torch
import torch.nn as nn
import torch.nn.functional as F

IN_DIM = 38
HID_DIM = 28
HID2_DIM = 16


class ResidualVariantMLP(nn.Module):
    def __init__(self, in_dim: int = IN_DIM, hid_dim: int = HID_DIM, hid2_dim: int = 0):
        super().__init__()
        self.in_dim = in_dim
        self.hid_dim = hid_dim
        self.hid2_dim = hid2_dim
        self.fc1 = nn.Linear(in_dim, hid_dim)
        nn.init.kaiming_normal_(self.fc1.weight, nonlinearity="relu")
        nn.init.zeros_(self.fc1.bias)
        if hid2_dim > 0:
            self.fc2 = nn.Linear(hid_dim, hid2_dim)
            self.fc3 = nn.Linear(hid2_dim, 1)
            nn.init.kaiming_normal_(self.fc2.weight, nonlinearity="relu")
            nn.init.zeros_(self.fc2.bias)
            nn.init.zeros_(self.fc3.weight)
            nn.init.zeros_(self.fc3.bias)
        else:
            self.fc2 = nn.Linear(hid_dim, 1)
            self.fc3 = None
            nn.init.zeros_(self.fc2.weight)
            nn.init.zeros_(self.fc2.bias)

    def forward(self, x: torch.Tensor, parse_guard: float = 0.0) -> torch.Tensor:
        h = F.silu(self.fc1(x))
        if self.fc3 is not None:
            h = F.silu(self.fc2(h))
            out = self.fc3(h).squeeze(-1)
        else:
            out = self.fc2(h).squeeze(-1)
        if parse_guard != 0.0:
            out = out - parse_guard * x[..., 9]
        out = torch.clamp(out, -2.5, 2.5)
        if x.shape[-1] >= 28:
            fc_block = (x[..., 27] > 0.5) & ~((x[..., 11] > 0.5) & (x[..., 21] > 0.5))
            out = torch.where(fc_block, torch.zeros_like(out), out)
        return out


def export_variant_mlp_hpp(mlp: ResidualVariantMLP, parse_guard: float, out_path: Path) -> Path:
    """Export trained 1-layer or 2-layer `ResidualVariantMLP` weights to `VariantMlpWeights.hpp`."""
    in_dim, hid_dim, hid2_dim = mlp.in_dim, mlp.hid_dim, mlp.hid2_dim
    w1 = mlp.fc1.weight.detach().cpu().float().numpy()
    b1 = mlp.fc1.bias.detach().cpu().float().numpy()

    arch_str = f"{in_dim} -> {hid_dim} -> {hid2_dim} -> 1" if hid2_dim > 0 else f"{in_dim} -> {hid_dim} -> 1"
    lines = [
        "#pragma once",
        "",
        f"// Auto-generated zero-leakage {arch_str} Residual Spelling-Channel & Lexical-Cohesion MLP.",
        "namespace qp_variant_mlp {",
        f"constexpr int kInDim = {in_dim};",
        f"constexpr int kHidDim = {hid_dim};",
    ]
    if hid2_dim > 0:
        lines.append(f"constexpr int kHid2Dim = {hid2_dim};")
    lines.extend([
        f"inline constexpr float kParseableGuard = {parse_guard:.7f}f;",
        "",
        "inline constexpr float kW1[kHidDim][kInDim] = {",
    ])
    for h in range(hid_dim):
        row_str = ", ".join(f"{w1[h, i]:.7f}f" for i in range(in_dim))
        lines.append(f"    {{{row_str}}},")
    lines.append("};")
    b1_str = ", ".join(f"{b1[h]:.7f}f" for h in range(hid_dim))
    lines.append(f"inline constexpr float kB1[kHidDim] = {{{b1_str}}};")

    if hid2_dim > 0 and mlp.fc3 is not None:
        w2 = mlp.fc2.weight.detach().cpu().float().numpy()
        b2 = mlp.fc2.bias.detach().cpu().float().numpy()
        w3 = mlp.fc3.weight.detach().cpu().float().numpy().reshape(-1)
        b3 = float(mlp.fc3.bias.detach().cpu().float().item())
        lines.append("inline constexpr float kW2[kHid2Dim][kHidDim] = {")
        for h2 in range(hid2_dim):
            r2_str = ", ".join(f"{w2[h2, h1]:.7f}f" for h1 in range(hid_dim))
            lines.append(f"    {{{r2_str}}},")
        lines.append("};")
        b2_str = ", ".join(f"{b2[h2]:.7f}f" for h2 in range(hid2_dim))
        w3_str = ", ".join(f"{w3[h2]:.7f}f" for h2 in range(hid2_dim))
        lines.extend([
            f"inline constexpr float kB2[kHid2Dim] = {{{b2_str}}};",
            f"inline constexpr float kW3[kHid2Dim] = {{{w3_str}}};",
            f"inline constexpr float kB3 = {b3:.7f}f;",
            "inline constexpr bool kEnabled = true;",
            "",
            "inline float evalResidual(const float *feat) {",
            "    if (!kEnabled) return 0.0f;",
            "    static const bool disabled = []() {",
            '        const char *s = getenv("QP_NO_VARIANT_MLP");',
            "        return s && s[0] == '1';",
            "    }();",
            "    if (disabled) return 0.0f;",
            "    float h1[kHidDim];",
            "    for (int h = 0; h < kHidDim; ++h) {",
            "        float z = kB1[h];",
            "        const float *row = kW1[h];",
            "        for (int i = 0; i < kInDim; ++i) z += row[i] * feat[i];",
            "        h1[h] = z / (1.0f + std::exp(-z));",
            "    }",
            "    float out = kB3;",
            "    for (int h2 = 0; h2 < kHid2Dim; ++h2) {",
            "        float z2 = kB2[h2];",
            "        const float *row2 = kW2[h2];",
            "        for (int h = 0; h < kHidDim; ++h) z2 += row2[h] * h1[h];",
            "        float act2 = z2 / (1.0f + std::exp(-z2));",
            "        out += kW3[h2] * act2;",
            "    }",
            "    if (feat[9] > 0.5f) out -= kParseableGuard;",
            "    return std::clamp(out, -2.5f, 2.5f);",
            "}",
            "} // namespace qp_variant_mlp",
            "",
        ])
    else:
        w2 = mlp.fc2.weight.detach().cpu().float().numpy().reshape(-1)
        b2 = float(mlp.fc2.bias.detach().cpu().float().item())
        w2_str = ", ".join(f"{w2[h]:.7f}f" for h in range(hid_dim))
        lines.extend([
            f"inline constexpr float kW2[kHidDim] = {{{w2_str}}};",
            f"inline constexpr float kB2 = {b2:.7f}f;",
            "inline constexpr bool kEnabled = true;",
            "",
            "inline float evalResidual(const float *feat) {",
            "    if (!kEnabled) return 0.0f;",
            "    static const bool disabled = []() {",
            '        const char *s = getenv("QP_NO_VARIANT_MLP");',
            "        return s && s[0] == '1';",
            "    }();",
            "    if (disabled) return 0.0f;",
            "    float out = kB2;",
            "    for (int h = 0; h < kHidDim; ++h) {",
            "        float z = kB1[h];",
            "        const float *row = kW1[h];",
            "        for (int i = 0; i < kInDim; ++i) z += row[i] * feat[i];",
            "        float act = z / (1.0f + std::exp(-z));",
            "        out += kW2[h] * act;",
            "    }",
            "    if (feat[9] > 0.5f) out -= kParseableGuard;",
            "    return std::clamp(out, -2.5f, 2.5f);",
            "}",
            "} // namespace qp_variant_mlp",
            "",
        ])

    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text("\n".join(lines), encoding="utf-8")
    return out_path


class DualRegimeVariantMLP(nn.Module):
    """Multiplicative Bounded-Gate Dual-Expert Channel Network:
      - `base32` (`32 -> 20 -> 1`): scores general spelling channel residual `out_b` (`feat[0..31]`).
      - `gate38` (`38 -> hid1 -> hid2 -> 1`): active strictly when `parseable && !hasRepeat && out_b > 0`,
        computing `out = out_b * sigmoid(gate38(feat[0..37]))` in `[0, out_b]`.
        Because `0 <= out <= out_b`, it mathematically NEVER penalizes true repairs that already exceed threshold
        on 8M LM + lexical evidence (`base >= 0`), while gating off positive MLP boosts on cohesive clean
        `short` / `long` / `suffix` inputs using `feat[32..37]` (length, `parseOrigCost/len`, `pairs.qpl` internal
        bigram fracture `-origBiWorst` & healing `mcBiWorst - origBiWorst`, `breaksProtectedCompound`, `<bos>` regime).
    """
    def __init__(self, in_dim: int = IN_DIM, base_dim: int = 32, base_hid: int = 20, coh_hid1: int = 20, coh_hid2: int = 12):
        super().__init__()
        self.in_dim = in_dim
        self.base_dim = base_dim
        self.base_hid = base_hid
        self.coh_hid1 = coh_hid1
        self.coh_hid2 = coh_hid2
        self.base_fc1 = nn.Linear(base_dim, base_hid)
        self.base_fc2 = nn.Linear(base_hid, 1)
        self.coh_fc1 = nn.Linear(in_dim, coh_hid1)
        self.coh_fc2 = nn.Linear(coh_hid1, coh_hid2)
        self.coh_fc3 = nn.Linear(coh_hid2, 1)
        nn.init.kaiming_normal_(self.coh_fc1.weight, nonlinearity="relu")
        nn.init.zeros_(self.coh_fc1.bias)
        nn.init.kaiming_normal_(self.coh_fc2.weight, nonlinearity="relu")
        nn.init.zeros_(self.coh_fc2.bias)
        nn.init.zeros_(self.coh_fc3.weight)
        nn.init.constant_(self.coh_fc3.bias, 1.5)

    def forward_raw(self, x: torch.Tensor, parse_guard: float = 0.08) -> torch.Tensor:
        hb = F.silu(self.base_fc1(x[..., :self.base_dim]))
        out_b = torch.clamp(self.base_fc2(hb).squeeze(-1) - parse_guard * x[..., 9], -2.5, 2.5)
        hc = F.silu(self.coh_fc1(x))
        hc = F.silu(self.coh_fc2(hc))
        gate = torch.sigmoid(self.coh_fc3(hc).squeeze(-1))
        need_gate = (x[..., 9] > 0.5) & ~(x[..., 17] > 0.5) & (out_b > 0.0)
        return torch.where(need_gate, out_b * gate, out_b)

    def forward(self, x: torch.Tensor, parse_guard: float = 0.08) -> torch.Tensor:
        out = self.forward_raw(x, parse_guard=parse_guard)
        fc_block = (x[..., 27] > 0.5) & ~(x[..., 21] > 0.5)
        parse_nonrep_pos = (x[..., 9] > 0.5) & ~(x[..., 17] > 0.5) & (out > 0.0)
        is_le4 = x[..., 32] <= 0.001
        bad_prior_or_lex = (
            (x[..., 28] < -0.60)
            | (x[..., 23] < -0.08)
            | (is_le4 & ~(x[..., 16] > 0.5))
        )
        block = fc_block | (parse_nonrep_pos & bad_prior_or_lex)
        return torch.where(block, torch.zeros_like(out), out)


def export_dual_regime_mlp_hpp(mlp: DualRegimeVariantMLP, parse_guard: float, out_path: Path) -> Path:
    """Export Multiplicative Bounded-Gate `DualRegimeVariantMLP` to C++17 `VariantMlpWeights.hpp`."""
    bw1 = mlp.base_fc1.weight.detach().cpu().float().numpy()
    bb1 = mlp.base_fc1.bias.detach().cpu().float().numpy()
    bw2 = mlp.base_fc2.weight.detach().cpu().float().numpy().reshape(-1)
    bb2 = float(mlp.base_fc2.bias.detach().cpu().float().item())

    cw1 = mlp.coh_fc1.weight.detach().cpu().float().numpy()
    cb1 = mlp.coh_fc1.bias.detach().cpu().float().numpy()
    cw2 = mlp.coh_fc2.weight.detach().cpu().float().numpy()
    cb2 = mlp.coh_fc2.bias.detach().cpu().float().numpy()
    cw3 = mlp.coh_fc3.weight.detach().cpu().float().numpy().reshape(-1)
    cb3 = float(mlp.coh_fc3.bias.detach().cpu().float().item())

    lines = [
        "#pragma once",
        "",
        f"// Auto-generated zero-leakage Bounded-Gate Dual-Expert ({mlp.base_dim}->{mlp.base_hid}->1 * sigmoid({mlp.in_dim}->{mlp.coh_hid1}->{mlp.coh_hid2}->1))",
        "// Residual Spelling-Channel & Lexical-Cohesion Network.",
        "namespace qp_variant_mlp {",
        f"constexpr int kInDim = {mlp.in_dim};",
        f"constexpr int kBaseDim = {mlp.base_dim};",
        f"constexpr int kHidDim = {mlp.base_hid};",
        f"constexpr int kCohHid1 = {mlp.coh_hid1};",
        f"constexpr int kCohHid2 = {mlp.coh_hid2};",
        f"inline constexpr float kParseableGuard = {parse_guard:.7f}f;",
        "",
        "inline constexpr float kW1[kHidDim][kBaseDim] = {",
    ]
    for h in range(mlp.base_hid):
        lines.append("    {" + ", ".join(f"{bw1[h, i]:.7f}f" for i in range(mlp.base_dim)) + "},")
    lines.extend([
        "};",
        "inline constexpr float kB1[kHidDim] = {" + ", ".join(f"{bb1[h]:.7f}f" for h in range(mlp.base_hid)) + "};",
        "inline constexpr float kW2[kHidDim] = {" + ", ".join(f"{bw2[h]:.7f}f" for h in range(mlp.base_hid)) + "};",
        f"inline constexpr float kB2 = {bb2:.7f}f;",
        "",
        "inline constexpr float kCW1[kCohHid1][kInDim] = {",
    ])
    for h in range(mlp.coh_hid1):
        lines.append("    {" + ", ".join(f"{cw1[h, i]:.7f}f" for i in range(mlp.in_dim)) + "},")
    lines.extend([
        "};",
        "inline constexpr float kCB1[kCohHid1] = {" + ", ".join(f"{cb1[h]:.7f}f" for h in range(mlp.coh_hid1)) + "};",
        "inline constexpr float kCW2[kCohHid2][kCohHid1] = {",
    ])
    for h2 in range(mlp.coh_hid2):
        lines.append("    {" + ", ".join(f"{cw2[h2, h1]:.7f}f" for h1 in range(mlp.coh_hid1)) + "},")
    lines.extend([
        "};",
        "inline constexpr float kCB2[kCohHid2] = {" + ", ".join(f"{cb2[h2]:.7f}f" for h2 in range(mlp.coh_hid2)) + "};",
        "inline constexpr float kCW3[kCohHid2] = {" + ", ".join(f"{cw3[h2]:.7f}f" for h2 in range(mlp.coh_hid2)) + "};",
        f"inline constexpr float kCB3 = {cb3:.7f}f;",
        "inline constexpr bool kEnabled = true;",
        "",
        "inline float evalResidual(const float *feat) {",
        "    if (!kEnabled) return 0.0f;",
        "    static const bool disabled = []() {",
        '        const char *s = getenv("QP_NO_VARIANT_MLP");',
        "        return s && s[0] == '1';",
        "    }();",
        "    if (disabled) return 0.0f;",
        "    float out = kB2;",
        "    for (int h = 0; h < kHidDim; ++h) {",
        "        float z = kB1[h];",
        "        const float *row = kW1[h];",
        "        for (int i = 0; i < kBaseDim; ++i) z += row[i] * feat[i];",
        "        float act = z / (1.0f + std::exp(-z));",
        "        out += kW2[h] * act;",
        "    }",
        "    if (feat[9] > 0.5f) out -= kParseableGuard;",
        "    out = std::clamp(out, -2.5f, 2.5f);",
        "    if (feat[9] > 0.5f && feat[17] < 0.5f && out > 0.0f) {",
        "        float ch1[kCohHid1];",
        "        for (int h = 0; h < kCohHid1; ++h) {",
        "            float z = kCB1[h];",
        "            const float *row = kCW1[h];",
        "            for (int i = 0; i < kInDim; ++i) z += row[i] * feat[i];",
        "            ch1[h] = z / (1.0f + std::exp(-z));",
        "        }",
        "        float gLogit = kCB3;",
        "        for (int h2 = 0; h2 < kCohHid2; ++h2) {",
        "            float z2 = kCB2[h2];",
        "            const float *row2 = kCW2[h2];",
        "            for (int h = 0; h < kCohHid1; ++h) z2 += row2[h] * ch1[h];",
        "            float act2 = z2 / (1.0f + std::exp(-z2));",
        "            gLogit += kCW3[h2] * act2;",
        "        }",
        "        float gate = 1.0f / (1.0f + std::exp(-std::clamp(gLogit, -15.0f, 15.0f)));",
        "        out *= gate;",
        "    }",
        "    return out;",
        "}",
        "} // namespace qp_variant_mlp",
        "",
    ])
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text("\n".join(lines), encoding="utf-8")
    return out_path


def fit_residual_mlp(
    feats: torch.Tensor,
    bases: torch.Tensor,
    valid: torch.Tensor,
    gold: torch.Tensor,
    weights: torch.Tensor | None = None,
    epochs: int = 30,
    lr: float = 3.5e-3,
    seed: int = 20262715,
    hid_dim: int = 20,
    hid2_dim: int = 0,
) -> ResidualVariantMLP:
    """Fit `ResidualVariantMLP` via listwise marginal log-likelihood over candidate pools."""
    torch.manual_seed(seed)
    in_dim = feats.shape[-1]
    mlp = ResidualVariantMLP(in_dim=in_dim, hid_dim=hid_dim, hid2_dim=hid2_dim)
    trainable = (gold.sum(dim=1) > 0) & ((valid & ~gold).sum(dim=1) > 0)
    idx = torch.nonzero(trainable, as_tuple=False).squeeze(-1)
    if idx.numel() == 0:
        return mlp

    w_vec = weights if weights is not None else torch.ones(len(feats), dtype=torch.float32)
    opt = torch.optim.AdamW(mlp.parameters(), lr=lr, weight_decay=5e-3)
    sched = torch.optim.lr_scheduler.CosineAnnealingLR(opt, T_max=max(1, epochs), eta_min=1.5e-4)

    mlp.train()
    for _ in range(epochs):
        perm = idx[torch.randperm(len(idx))]
        for s in range(0, len(perm), 256):
            bi = perm[s:s + 256]
            opt.zero_grad(set_to_none=True)
            fb, bb, vb, gb, wb = feats[bi], bases[bi], valid[bi], gold[bi], w_vec[bi]
            res = mlp(fb[:, 1:, :])
            logits = bb.clone()
            logits[:, 1:] = logits[:, 1:] + res
            logits = (logits * 1.40).masked_fill(~vb, -1e4)
            log_all = torch.logsumexp(logits, dim=1)
            log_gold = torch.logsumexp(logits.masked_fill(~gb, -1e4), dim=1)
            reg = 0.025 * (res.square() * vb[:, 1:].float()).sum(dim=1) / vb[:, 1:].float().sum(dim=1).clamp(min=1.0)
            loss = ((-(log_gold - log_all) + reg) * wb).mean()
            loss.backward()
            torch.nn.utils.clip_grad_norm_(mlp.parameters(), 2.0)
            opt.step()
        sched.step()
    return mlp.eval()
