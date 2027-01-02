"""Next-Generation QingPin 8M Causal Character Language Model (`ModernLM` / `QPCAUS06`, 7,914,240 params, 8,079,392 bytes INT8).

Architecture highlights (compared to legacy 6-layer GPT-2 `QPCAUS01` at the same ~7.91M parameter budget):
  1. 8 Transformer Layers (`dim = 256`, `ff_dim = 560`) with Pre-RMSNorm (`eps = 1e-5`).
  2. Grouped-Query Attention (GQA 4:1): 8 Query heads (`head_dim = 32`) sharing 2 KV heads (`kv_dim = 64`),
     reducing per-token candidate-tree KV cache footprint by 2x per layer (and 1.5x across 8 vs 6 layers).
  3. Per-head QK-RMSNorm (`eps = 1e-5`) before Rotary Position Embeddings for stable BF16 training and INT8 quantization.
  4. Half-split Rotary Position Embeddings (`RoPE`, `theta = 10000.0`, `MAX_POS = 64`, `MAX_CTX = 32`),
     mapping directly onto two 16-lane ARM64 NEON registers (`lo[0..15]`, `hi[16..31]`).
  5. Fused `SwiGLU` feed-forward network (`256 -> 1120 -> silu(gate) * up -> 256`).
  6. Shared Input/Output Embedding (`12,288 x 256`) + Output Bias (`12,288`) with `Z = 12.0` self-normalization,
     enabling sparse target-only dot-product scoring (`<eos>`-aware `(char_sum + beta * eos_val) / (L + beta)`).
"""
from __future__ import annotations
import hashlib
import json
import math
from pathlib import Path
import shutil
import struct
import numpy as np
import torch
from torch import nn
import torch.nn.functional as F

VOCAB = 12288
MODERN_LAYERS = 8
MODERN_SIZES = {
    "8m": (256, 560, 8, 2),    # (dim, ff_dim, n_heads, n_kv_heads) -> 7,914,240 params, 8,079,392 bytes INT8
    "16m": (384, 896, 12, 3),  # 15,942,144 params Full-Rank 16M Teacher
}
HEAD_DIM = 32
MODERN_POS = 64
MODERN_MAX_CTX = 32
ROPE_THETA = 10000.0
RMS_EPS = 1e-5
Z = 12.0
BOS = 2
EOS = 3
EOS_BETA = 0.30


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


class RMSNorm(nn.Module):
    def __init__(self, dim: int, eps: float = RMS_EPS):
        super().__init__()
        self.eps = eps
        self.weight = nn.Parameter(torch.ones(dim))

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        xf = x.float()
        normed = xf * torch.rsqrt(xf.pow(2).mean(-1, keepdim=True) + self.eps)
        return (normed * self.weight).type_as(x)


def precompute_rope_cos_sin(max_pos: int = MODERN_POS, head_dim: int = HEAD_DIM, theta: float = ROPE_THETA):
    assert head_dim % 2 == 0
    half = head_dim // 2
    inv_freq = 1.0 / (theta ** (torch.arange(0, half, dtype=torch.float32) / float(head_dim)))
    t = torch.arange(max_pos, dtype=torch.float32)
    freqs = torch.outer(t, inv_freq)
    return torch.cos(freqs), torch.sin(freqs)


def apply_half_rope(x: torch.Tensor, cos: torch.Tensor, sin: torch.Tensor) -> torch.Tensor:
    """Half-split RoPE on `x` of shape `(B, H, T, head_dim)`."""
    xf = x.float()
    half = xf.shape[-1] // 2
    x1, x2 = xf[..., :half], xf[..., half:]
    out = torch.cat([x1 * cos - x2 * sin, x2 * cos + x1 * sin], dim=-1)
    return out.type_as(x)


class FlexModernBlock(nn.Module):
    """Configurable Modern Transformer block supporting arbitrary `(dim, ff_dim, n_heads, n_kv_heads)`."""

    def __init__(self, dim: int, ff_dim: int, n_heads: int, n_kv_heads: int):
        super().__init__()
        if dim % n_heads != 0 or n_heads % n_kv_heads != 0:
            raise ValueError(f"Incompatible head topology: dim={dim}, n_heads={n_heads}, n_kv_heads={n_kv_heads}")
        self.dim = dim
        self.ff_dim = ff_dim
        self.n_heads = n_heads
        self.n_kv_heads = n_kv_heads
        self.head_dim = dim // n_heads
        self.kv_dim = n_kv_heads * self.head_dim

        self.attn_norm = RMSNorm(dim)
        self.qkv = nn.Linear(dim, dim + 2 * self.kv_dim, bias=False)
        self.q_norm = RMSNorm(self.head_dim)
        self.k_norm = RMSNorm(self.head_dim)
        self.proj = nn.Linear(dim, dim, bias=False)

        self.ffn_norm = RMSNorm(dim)
        self.gate_up = nn.Linear(dim, 2 * ff_dim, bias=False)
        self.down = nn.Linear(ff_dim, dim, bias=False)

    def forward(
        self,
        x: torch.Tensor,
        cos: torch.Tensor,
        sin: torch.Tensor,
        visible: torch.Tensor | None = None,
    ) -> torch.Tensor:
        bsz, seqlen, _ = x.shape
        q, k, v = self.qkv(self.attn_norm(x)).split([self.dim, self.kv_dim, self.kv_dim], dim=-1)

        q = self.q_norm(q.view(bsz, seqlen, self.n_heads, self.head_dim)).transpose(1, 2)
        k = self.k_norm(k.view(bsz, seqlen, self.n_kv_heads, self.head_dim)).transpose(1, 2)
        v = v.view(bsz, seqlen, self.n_kv_heads, self.head_dim).transpose(1, 2)

        q = apply_half_rope(q, cos, sin)
        k = apply_half_rope(k, cos, sin)

        use_gqa = self.n_heads != self.n_kv_heads
        if visible is None:
            attn_out = F.scaled_dot_product_attention(q, k, v, is_causal=True, enable_gqa=use_gqa)
        else:
            attn_out = F.scaled_dot_product_attention(q, k, v, attn_mask=visible, enable_gqa=use_gqa)

        x = x + self.proj(attn_out.transpose(1, 2).reshape(bsz, seqlen, self.dim))
        gate, up = self.gate_up(self.ffn_norm(x)).split(self.ff_dim, dim=-1)
        return x + self.down(F.silu(gate) * up)


class FlexModernLM(nn.Module):
    """Generalized Modern Causal Character LM used for both `ModernLM-8M` and `(d, H, H_kv, L)` scaling studies."""

    def __init__(self, dim: int, ff_dim: int, n_heads: int, n_kv_heads: int, n_layers: int, max_pos: int = MODERN_POS):
        super().__init__()
        self.arch = "qpcaus06"
        self.dim = dim
        self.ff_dim = ff_dim
        self.n_heads = n_heads
        self.n_kv_heads = n_kv_heads
        self.n_layers = n_layers
        self.head_dim = dim // n_heads
        self.max_pos = max_pos

        self.emb = nn.Embedding(VOCAB, dim)
        self.layers = nn.ModuleList(
            FlexModernBlock(dim, ff_dim, n_heads, n_kv_heads) for _ in range(n_layers)
        )
        self.out_norm = RMSNorm(dim)
        self.bias = nn.Parameter(torch.zeros(VOCAB))

        cos_buf, sin_buf = precompute_rope_cos_sin(max_pos, self.head_dim, ROPE_THETA)
        self.register_buffer("rope_cos", cos_buf, persistent=False)
        self.register_buffer("rope_sin", sin_buf, persistent=False)

        for mod in self.modules():
            if isinstance(mod, (nn.Linear, nn.Embedding)):
                nn.init.normal_(mod.weight, std=0.02)
        residual_std = 0.02 / math.sqrt(2.0 * max(1, n_layers))
        for blk in self.layers:
            nn.init.normal_(blk.proj.weight, std=residual_std)
            nn.init.normal_(blk.down.weight, std=residual_std)

    def _rope_slice(self, positions: torch.Tensor | None, seqlen: int, device: torch.device):
        if positions is None:
            pos_clamped = torch.arange(seqlen, device=device).clamp(max=self.max_pos - 1)
            return self.rope_cos[pos_clamped][None, None, :, :], self.rope_sin[pos_clamped][None, None, :, :]
        pos_clamped = positions.clamp(min=0, max=self.max_pos - 1).long()
        if pos_clamped.ndim == 1:
            return self.rope_cos[pos_clamped][None, None, :, :], self.rope_sin[pos_clamped][None, None, :, :]
        return self.rope_cos[pos_clamped][:, None, :, :], self.rope_sin[pos_clamped][:, None, :, :]

    def hidden(
        self,
        ids: torch.Tensor,
        positions: torch.Tensor | None = None,
        visible: torch.Tensor | None = None,
    ) -> torch.Tensor:
        x = self.emb(ids)
        cos, sin = self._rope_slice(positions, ids.shape[1], ids.device)
        for layer in self.layers:
            x = layer(x, cos, sin, visible)
        return self.out_norm(x)

    def forward(self, ids: torch.Tensor) -> torch.Tensor:
        return F.linear(self.hidden(ids), self.emb.weight, self.bias)

    def sparse_scores(self, seq: torch.Tensor, mask: torch.Tensor) -> torch.Tensor:
        h = self.hidden(seq[:, :-1])
        tok = seq[:, 1:]
        v = (h * self.emb(tok)).sum(-1) + self.bias[tok] - Z
        return (v * mask).sum(-1) / mask.sum(-1).clamp(min=1)

    @torch.no_grad()
    def score_candidates(
        self,
        context: str,
        candidates: list[str],
        vocab_ids: dict[str, int],
        include_eos: bool = True,
        eos_beta: float = EOS_BETA,
    ) -> list[float]:
        """Score a list of Chinese candidate strings given recent left context."""
        if not candidates:
            return []
        ctx_tokens = [BOS] + [vocab_ids.get(c, 1) for c in context[-MODERN_MAX_CTX:]]
        seqs = []
        word_lens = []
        for cand in candidates:
            w_ids = [vocab_ids[c] for c in cand]
            seqs.append(ctx_tokens + w_ids)
            word_lens.append(len(w_ids))
        max_len = max(len(s) for s in seqs)
        inp = torch.zeros((len(seqs), max_len), dtype=torch.long, device=self.emb.weight.device)
        for i, s in enumerate(seqs):
            inp[i, :len(s)] = torch.tensor(s, dtype=torch.long, device=inp.device)
        h = self.hidden(inp)
        c_len = len(ctx_tokens)
        scores = []
        for i, w_len in enumerate(word_lens):
            w_tok = inp[i, c_len:c_len + w_len]
            h_prev = h[i, c_len - 1:c_len - 1 + w_len]
            char_sum = float(((h_prev * self.emb(w_tok)).sum(-1) + self.bias[w_tok] - Z).sum().item())
            if include_eos and eos_beta > 0.0:
                h_last = h[i, c_len + w_len - 1]
                eos_val = float(((h_last * self.emb.weight[EOS]).sum() + self.bias[EOS] - Z).item())
                scores.append((char_sum + eos_beta * eos_val) / (float(w_len) + eos_beta))
            else:
                scores.append(char_sum / max(1.0, float(w_len)))
        return scores


class ModernLM(FlexModernLM):
    """Production `ModernLM-8M` (`QPCAUS06`: `L=8, d=256, ff=560, H=8, H_kv=2`, `7,914,240` parameters)."""

    def __init__(self, size: str = "8m"):
        if size not in MODERN_SIZES:
            raise KeyError(f"Unsupported ModernLM size: {size!r}")
        dim, ff_dim, n_heads, n_kv_heads = MODERN_SIZES[size]
        super().__init__(dim=dim, ff_dim=ff_dim, n_heads=n_heads, n_kv_heads=n_kv_heads, n_layers=MODERN_LAYERS)
        self.size = size


def simulate_modern_int8_inplace(lm: FlexModernLM) -> FlexModernLM:
    """Apply exact `QPCAUS06` per-output-channel symmetric INT8 + FP16 matmul simulation in-place."""
    with torch.no_grad():
        for mod in lm.modules():
            if mod is not lm.emb and not isinstance(mod, nn.Linear):
                continue
            w = mod.weight.detach()
            scale = (w.abs().amax(dim=1, keepdim=True) / 127.0).clamp(min=1e-10)
            if mod is not lm.emb:
                scale = scale.half().float()
            q = (w / scale).round().clamp(-127, 127)
            w_sim = q * scale
            if mod is not lm.emb:
                w_sim = w_sim.half().float()
            mod.weight.copy_(w_sim)
    return lm


def export_qpcaus06(
    state_dict: dict[str, torch.Tensor],
    out_dir: Path,
    vocab_path: Path,
    digest_fn=sha256_file,
    size: str = "8m",
) -> Path:
    """Export byte-exact `QPCAUS06` INT8 native bundle (`8,079,392` bytes for 8M)."""
    out_dir.mkdir(parents=True, exist_ok=True)
    lm_cpu = ModernLM(size)
    clean_sd = {
        k.replace("_orig_mod.", ""): v
        for k, v in state_dict.items()
        if not k.endswith(("rope_cos", "rope_sin"))
    }
    lm_cpu.load_state_dict(clean_sd, strict=True)
    lm_cpu.eval()

    dim, ff_dim, _, _ = MODERN_SIZES[size]
    if sum(p.numel() for p in lm_cpu.parameters()) != 7_914_240:
        raise AssertionError("Unexpected ModernLM-8M parameter count")
    qpc_path = out_dir / "lm.qpc"

    def write_floats(f, t: torch.Tensor):
        arr = t.detach().cpu().float().numpy().astype("<f4", copy=False)
        if not np.isfinite(arr).all():
            raise ValueError("Non-finite float tensor in QPCAUS06 export")
        f.write(arr.tobytes())

    def write_int8_matrix(f, weight: torch.Tensor, transpose_codes: bool):
        w_np = weight.detach().cpu().float().numpy()
        if not np.isfinite(w_np).all():
            raise ValueError("Non-finite weight matrix in QPCAUS06 export")
        scale = np.maximum(np.abs(w_np).max(axis=1) / 127.0, 1e-10).astype("<f4")
        codes = (w_np / scale[:, None]).round().clip(-127, 127).astype(np.int8)
        payload = np.ascontiguousarray(codes.T if transpose_codes else codes)
        f.write(scale.tobytes())
        f.write(payload.tobytes())

    with qpc_path.open("wb") as f:
        f.write(struct.pack("<8s6I", b"QPCAUS06", dim, ff_dim, MODERN_LAYERS, MODERN_POS, VOCAB, MODERN_MAX_CTX))
        write_int8_matrix(f, lm_cpu.emb.weight, transpose_codes=False)
        write_floats(f, lm_cpu.bias)
        for blk in lm_cpu.layers:
            write_floats(f, blk.attn_norm.weight)
            write_int8_matrix(f, blk.qkv.weight, transpose_codes=True)
            write_floats(f, blk.q_norm.weight)
            write_floats(f, blk.k_norm.weight)
            write_int8_matrix(f, blk.proj.weight, transpose_codes=True)
            write_floats(f, blk.ffn_norm.weight)
            write_int8_matrix(f, blk.gate_up.weight, transpose_codes=True)
            write_int8_matrix(f, blk.down.weight, transpose_codes=True)
        write_floats(f, lm_cpu.out_norm.weight)

    if vocab_path.resolve() != (out_dir / "vocab.json").resolve():
        shutil.copyfile(vocab_path, out_dir / "vocab.json")
    expected_bytes = (
        32
        + (12288 * 4 + 12288 * 256)
        + 12288 * 4
        + 8 * (
            256 * 4
            + (384 * 4 + 384 * 256)
            + 64 * 4
            + (256 * 4 + 256 * 256)
            + 256 * 4
            + (1120 * 4 + 1120 * 256)
            + (256 * 4 + 256 * 560)
        )
        + 256 * 4
    )
    actual_bytes = qpc_path.stat().st_size
    if actual_bytes != expected_bytes:
        raise AssertionError(f"Unexpected QPCAUS06 size: {actual_bytes} vs {expected_bytes}")

    meta = {
        "format": "qingpin-native-v1",
        "arch": "qpcaus06-rope-gqa-swiglu",
        "size": size,
        "parameters": sum(p.numel() for p in lm_cpu.parameters()),
        "context_chars": MODERN_MAX_CTX,
        "vocabulary": digest_fn(out_dir / "vocab.json"),
        "graph": digest_fn(qpc_path),
        "graph_bytes": actual_bytes,
        "quantization": "int8-weights-fp16-matmul",
        "version": 1,
    }
    (out_dir / "model.json").write_text(json.dumps(meta, indent=2) + "\n")
    return qpc_path

def load_qpcaus06(qpc_path: Path) -> ModernLM:
    """De-quantize a binary `QPCAUS06` `lm.qpc` file back into a CPU `ModernLM` instance."""
    raw = qpc_path.read_bytes()
    magic, dim, ff_dim, n_layers, max_pos, vocab_sz, max_ctx = struct.unpack_from("<8s6I", raw, 0)
    if magic != b"QPCAUS06" or (dim, ff_dim, n_layers, max_pos, vocab_sz, max_ctx) != (256, 560, 8, 64, 12288, 32):
        raise ValueError(f"Invalid QPCAUS06 header in {qpc_path}")
    off = 32

    def read_floats(count: int) -> torch.Tensor:
        nonlocal off
        arr = np.frombuffer(raw, dtype="<f4", count=count, offset=off).copy()
        off += count * 4
        return torch.from_numpy(arr)

    def read_int8_matrix(out_features: int, in_features: int, transposed_codes: bool) -> torch.Tensor:
        nonlocal off
        scale = np.frombuffer(raw, dtype="<f4", count=out_features, offset=off).copy()
        off += out_features * 4
        n_codes = out_features * in_features
        codes = np.frombuffer(raw, dtype=np.int8, count=n_codes, offset=off).copy()
        off += n_codes
        if transposed_codes:
            mat = codes.reshape(in_features, out_features).T.astype(np.float32)
        else:
            mat = codes.reshape(out_features, in_features).astype(np.float32)
        return torch.from_numpy(mat * scale[:, None])

    lm = ModernLM("8m")
    with torch.no_grad():
        lm.emb.weight.copy_(read_int8_matrix(VOCAB, dim, transposed_codes=False))
        lm.bias.copy_(read_floats(VOCAB))
        for blk in lm.layers:
            blk.attn_norm.weight.copy_(read_floats(dim))
            blk.qkv.weight.copy_(read_int8_matrix(dim + 128, dim, transposed_codes=True))
            blk.q_norm.weight.copy_(read_floats(HEAD_DIM))
            blk.k_norm.weight.copy_(read_floats(HEAD_DIM))
            blk.proj.weight.copy_(read_int8_matrix(dim, dim, transposed_codes=True))
            blk.ffn_norm.weight.copy_(read_floats(dim))
            blk.gate_up.weight.copy_(read_int8_matrix(2 * ff_dim, dim, transposed_codes=True))
            blk.down.weight.copy_(read_int8_matrix(dim, ff_dim, transposed_codes=True))
        lm.out_norm.weight.copy_(read_floats(dim))
    if off != len(raw):
        raise ValueError(f"Trailing bytes in QPCAUS06 file: {len(raw) - off}")
    return lm.eval()


# ==================== QPCAUS09: Asymmetric INT8-Emb + INT4-Trunk + Value Residual ====================

MIX4_QUANT = "int8-emb-int4-block64-fp16-matmul"
INT8_V2_QUANT = "int8-v2-weights-fp16-matmul"


class ModernV2Block(nn.Module):
    """QPCAUS09 Transformer Block: GQA 4:1 + QK-RMSNorm + Half-Split RoPE + First-Layer Value Residual + Head Gate + SwiGLU."""

    def __init__(self, dim: int, ff_dim: int, n_heads: int, n_kv_heads: int, layer_idx: int):
        super().__init__()
        if dim % n_heads != 0 or n_heads % n_kv_heads != 0:
            raise ValueError(f"Incompatible head topology: dim={dim}, n_heads={n_heads}, n_kv_heads={n_kv_heads}")
        self.dim = dim
        self.ff_dim = ff_dim
        self.n_heads = n_heads
        self.n_kv_heads = n_kv_heads
        self.head_dim = dim // n_heads
        self.kv_dim = n_kv_heads * self.head_dim
        self.layer_idx = layer_idx

        self.attn_norm = RMSNorm(dim)
        self.qkv = nn.Linear(dim, dim + 2 * self.kv_dim, bias=False)
        self.q_norm = RMSNorm(self.head_dim)
        self.k_norm = RMSNorm(self.head_dim)
        # First-layer Value Residual parameter (layer 0 keeps alpha=0 fixed; layers >=1 learn sigmoid(v0_logit))
        if layer_idx > 0:
            self.v0_logit = nn.Parameter(torch.full((n_kv_heads,), -3.2))  # sigmoid(-3.2) ≈ 0.039 at warm-start
        else:
            self.register_buffer("v0_logit", torch.full((n_kv_heads,), -100.0), persistent=False)
        self.head_gate = nn.Parameter(torch.ones(n_heads))
        self.proj = nn.Linear(dim, dim, bias=False)

        self.ffn_norm = RMSNorm(dim)
        self.gate_up = nn.Linear(dim, 2 * ff_dim, bias=False)
        self.down = nn.Linear(ff_dim, dim, bias=False)

    def v0_alpha(self) -> torch.Tensor:
        if self.layer_idx == 0:
            return torch.zeros(self.n_kv_heads, device=self.head_gate.device, dtype=torch.float32)
        return torch.sigmoid(self.v0_logit.float())

    def forward(
        self,
        x: torch.Tensor,
        cos: torch.Tensor,
        sin: torch.Tensor,
        v0: torch.Tensor | None = None,
        visible: torch.Tensor | None = None,
    ) -> tuple[torch.Tensor, torch.Tensor]:
        bsz, seqlen, _ = x.shape
        q, k, v = self.qkv(self.attn_norm(x)).split([self.dim, self.kv_dim, self.kv_dim], dim=-1)
        q = self.q_norm(q.view(bsz, seqlen, self.n_heads, self.head_dim)).transpose(1, 2)
        k = self.k_norm(k.view(bsz, seqlen, self.n_kv_heads, self.head_dim)).transpose(1, 2)
        v = v.view(bsz, seqlen, self.n_kv_heads, self.head_dim).transpose(1, 2)

        if self.layer_idx == 0:
            v0_out = v
        else:
            assert v0 is not None
            alpha = self.v0_alpha().view(1, self.n_kv_heads, 1, 1).to(v.dtype)
            v = (1.0 - alpha) * v + alpha * v0
            v0_out = v0

        q = apply_half_rope(q, cos, sin)
        k = apply_half_rope(k, cos, sin)

        use_gqa = self.n_heads != self.n_kv_heads
        if visible is None:
            attn_out = F.scaled_dot_product_attention(q, k, v, is_causal=True, enable_gqa=use_gqa)
        else:
            attn_out = F.scaled_dot_product_attention(q, k, v, attn_mask=visible, enable_gqa=use_gqa)

        attn_out = attn_out * self.head_gate.to(attn_out.dtype).view(1, self.n_heads, 1, 1)
        x = x + self.proj(attn_out.transpose(1, 2).reshape(bsz, seqlen, self.dim))
        gate, up = self.gate_up(self.ffn_norm(x)).split(self.ff_dim, dim=-1)
        return x + self.down(F.silu(gate) * up), v0_out


class ModernLMv2(nn.Module):
    """Next-Gen `QPCAUS09` Causal Character LM:
      - Full-rank `12,288 x 256` per-row INT8 shared character embedding (`3.19 MB`)
      - Group-64 INT4 wide-SwiGLU GQA Transformer trunk (`ff_dim = 1024..1152`, `~8.4M` non-emb params!)
      - First-layer Value Residual (`v0_logit`), Per-Head Output Gate (`head_gate`), and Direct Orthographic Skip (`emb_skip`)
    """

    def __init__(
        self,
        dim: int = 256,
        ff_dim: int = 1152,
        n_heads: int = 8,
        n_kv_heads: int = 2,
        n_layers: int = 8,
        max_pos: int = MODERN_POS,
        arch: str | None = None,
    ):
        super().__init__()
        if arch is None:
            arch = "qpcaus09" if (ff_dim % 64 == 0) else "qpcaus10"
        if dim != 256 or arch not in ("qpcaus09", "qpcaus10"):
            raise ValueError(f"Unsupported ModernLMv2 arch={arch}, dim={dim}")
        align = 64 if arch == "qpcaus09" else 16
        if ff_dim % align != 0:
            raise ValueError(f"{arch} requires ff_dim%{align}==0, got ff_dim={ff_dim}")
        self.arch = arch
        self.size = "8m"
        self.dim = dim
        self.ff_dim = ff_dim
        self.n_heads = n_heads
        self.n_kv_heads = n_kv_heads
        self.n_layers = n_layers
        self.head_dim = dim // n_heads
        self.max_pos = max_pos

        self.emb = nn.Embedding(VOCAB, dim)
        self.emb_skip = nn.Parameter(torch.zeros(dim))
        self.layers = nn.ModuleList(
            ModernV2Block(dim, ff_dim, n_heads, n_kv_heads, l_idx) for l_idx in range(n_layers)
        )
        self.out_norm = RMSNorm(dim)
        self.bias = nn.Parameter(torch.zeros(VOCAB))

        cos_buf, sin_buf = precompute_rope_cos_sin(max_pos, self.head_dim, ROPE_THETA)
        self.register_buffer("rope_cos", cos_buf, persistent=False)
        self.register_buffer("rope_sin", sin_buf, persistent=False)

        for mod in self.modules():
            if isinstance(mod, (nn.Linear, nn.Embedding)):
                nn.init.normal_(mod.weight, std=0.02)
        residual_std = 0.02 / math.sqrt(2.0 * max(1, n_layers))
        for blk in self.layers:
            nn.init.normal_(blk.proj.weight, std=residual_std)
            nn.init.normal_(blk.down.weight, std=residual_std)

    def _rope_slice(self, positions: torch.Tensor | None, seqlen: int, device: torch.device):
        if positions is None:
            pos_clamped = torch.arange(seqlen, device=device).clamp(max=self.max_pos - 1)
            return self.rope_cos[pos_clamped][None, None, :, :], self.rope_sin[pos_clamped][None, None, :, :]
        pos_clamped = positions.clamp(min=0, max=self.max_pos - 1).long()
        if pos_clamped.ndim == 1:
            return self.rope_cos[pos_clamped][None, None, :, :], self.rope_sin[pos_clamped][None, None, :, :]
        return self.rope_cos[pos_clamped][:, None, :, :], self.rope_sin[pos_clamped][:, None, :, :]

    def hidden(
        self,
        ids: torch.Tensor,
        positions: torch.Tensor | None = None,
        visible: torch.Tensor | None = None,
    ) -> torch.Tensor:
        x0 = self.emb(ids)
        x = x0
        cos, sin = self._rope_slice(positions, ids.shape[1], ids.device)
        v0 = None
        for layer in self.layers:
            x, v0 = layer(x, cos, sin, v0, visible)
        x = x + x0 * self.emb_skip.to(x.dtype)
        return self.out_norm(x)

    def forward(self, ids: torch.Tensor) -> torch.Tensor:
        return F.linear(self.hidden(ids), self.emb.weight, self.bias)

    def sparse_scores(self, seq: torch.Tensor, mask: torch.Tensor) -> torch.Tensor:
        h = self.hidden(seq[:, :-1])
        tok = seq[:, 1:]
        v = (h * self.emb(tok)).sum(-1) + self.bias[tok] - Z
        return (v * mask).sum(-1) / mask.sum(-1).clamp(min=1)

    score_candidates = FlexModernLM.score_candidates


class MTPHead(nn.Module):
    """Training-only Multi-Token Prediction (`t+2` lookahead) auxiliary module, stripped at `QPCAUS09` export."""

    def __init__(self, dim: int = 256, ff_dim: int = 512):
        super().__init__()
        self.norm_h = RMSNorm(dim)
        self.norm_e = RMSNorm(dim)
        self.fuse = nn.Linear(2 * dim, dim, bias=False)
        self.ffn_norm = RMSNorm(dim)
        self.gate_up = nn.Linear(dim, 2 * ff_dim, bias=False)
        self.down = nn.Linear(ff_dim, dim, bias=False)
        self.out_norm = RMSNorm(dim)
        self.ff_dim = ff_dim
        nn.init.normal_(self.fuse.weight, std=0.02)
        nn.init.normal_(self.gate_up.weight, std=0.02)
        nn.init.normal_(self.down.weight, std=0.01)

    def forward(self, h_t: torch.Tensor, next_emb: torch.Tensor) -> torch.Tensor:
        z = self.fuse(torch.cat([self.norm_h(h_t), self.norm_e(next_emb)], dim=-1))
        g, u = self.gate_up(self.ffn_norm(z)).split(self.ff_dim, dim=-1)
        z = z + self.down(F.silu(g) * u)
        return self.out_norm(z)


def qpcaus09_byte_size(dim: int, ff_dim: int, n_layers: int) -> int:
    if dim != 256 or ff_dim % 64 != 0:
        raise ValueError("Unsupported QPCAUS09 geometry")
    emb_bytes = VOCAB * 4 + VOCAB * dim
    bias_skip_out = VOCAB * 4 + dim * 4 + dim * 4
    def p4(out_f: int, in_f: int) -> int:
        n = out_f * in_f
        return (n // 64) * 2 + (n // 2)
    per_layer = (
        dim * 4                           # attn_norm
        + p4(dim + 128, dim)              # qkv
        + 64 * 4                          # q_norm + k_norm
        + (2 + 8) * 4                     # v0_mix (2) + head_gate (8)
        + p4(dim, dim)                    # proj
        + dim * 4                         # ffn_norm
        + p4(2 * ff_dim, dim)             # gate_up
        + p4(dim, ff_dim)                 # down
    )
    return 32 + emb_bytes + bias_skip_out + n_layers * per_layer


def simulate_qpcaus09_inplace(lm: ModernLMv2) -> ModernLMv2:
    """Apply exact `QPCAUS09` per-token INT8 embedding + Group-64 INT4 FP16 trunk simulation in-place."""
    if __package__:
        from .int4 import quantize4
    else:
        from int4 import quantize4
    with torch.no_grad():
        w_e = lm.emb.weight.detach()
        sc_e = (w_e.abs().amax(dim=1, keepdim=True) / 127.0).clamp(min=1e-10)
        lm.emb.weight.copy_((w_e / sc_e).round().clamp(-127, 127) * sc_e)
        for blk in lm.layers:
            for mod in (blk.qkv, blk.proj, blk.gate_up, blk.down):
                sc4, vals4 = quantize4(mod.weight)
                sim = torch.from_numpy((vals4.astype(np.float32) * sc4.astype(np.float32)[:, None])).reshape(mod.weight.shape)
                mod.weight.copy_(sim.to(mod.weight.device).half().float())
    return lm


def export_qpcaus09(
    lm_or_sd: ModernLMv2 | dict[str, torch.Tensor],
    out_dir: Path,
    vocab_path: Path,
    digest_fn=sha256_file,
    ff_dim: int = 1152,
    n_layers: int = 8,
) -> Path:
    """Export byte-exact `QPCAUS09` native bundle (Full-Rank INT8 Emb + Group-64 INT4 Trunk + Value Residual)."""
    if __package__:
        from .int4 import quantize4, pack4
    else:
        from int4 import quantize4, pack4

    out_dir.mkdir(parents=True, exist_ok=True)
    if isinstance(lm_or_sd, ModernLMv2):
        ff_dim = lm_or_sd.ff_dim
        n_layers = lm_or_sd.n_layers
        lm_cpu = ModernLMv2(dim=256, ff_dim=ff_dim, n_heads=8, n_kv_heads=2, n_layers=n_layers)
        lm_cpu.load_state_dict(lm_or_sd.state_dict(), strict=True)
    else:
        clean_sd = {
            k.replace("_orig_mod.", ""): v
            for k, v in lm_or_sd.items()
            if not k.endswith(("rope_cos", "rope_sin", "v0_logit")) or "layers." in k
        }
        # Infer ff_dim and n_layers directly from state_dict if present
        if "layers.0.down.weight" in clean_sd:
            ff_dim = int(clean_sd["layers.0.down.weight"].shape[1])
            n_layers = max(int(k.split(".")[1]) for k in clean_sd if k.startswith("layers.")) + 1
        clean_sd.pop("layers.0.v0_logit", None)
        lm_cpu = ModernLMv2(dim=256, ff_dim=ff_dim, n_heads=8, n_kv_heads=2, n_layers=n_layers)
        lm_cpu.load_state_dict(clean_sd, strict=True)
    lm_cpu.eval()

    qpc_path = out_dir / "lm.qpc"

    def write_floats(f, t: torch.Tensor):
        arr = t.detach().cpu().float().numpy().astype("<f4", copy=False)
        if not np.isfinite(arr).all():
            raise ValueError("Non-finite float tensor in QPCAUS09 export")
        f.write(arr.tobytes())

    def write_int8_emb(f, weight: torch.Tensor):
        w_np = weight.detach().cpu().float().numpy()
        if not np.isfinite(w_np).all():
            raise ValueError("Non-finite embedding in QPCAUS09 export")
        scale = np.maximum(np.abs(w_np).max(axis=1) / 127.0, 1e-10).astype("<f4")
        codes = (w_np / scale[:, None]).round().clip(-127, 127).astype(np.int8)
        f.write(scale.tobytes())
        f.write(np.ascontiguousarray(codes).tobytes())

    def write_int4_mat(f, weight: torch.Tensor):
        sc, vals = quantize4(weight)
        payload = pack4(vals)
        f.write(sc.tobytes())
        f.write(payload.tobytes())

    with qpc_path.open("wb") as f:
        f.write(struct.pack("<8s6I", b"QPCAUS09", 256, ff_dim, n_layers, MODERN_POS, VOCAB, MODERN_MAX_CTX))
        write_int8_emb(f, lm_cpu.emb.weight)
        write_floats(f, lm_cpu.bias)
        write_floats(f, lm_cpu.emb_skip)
        for blk in lm_cpu.layers:
            write_floats(f, blk.attn_norm.weight)
            write_int4_mat(f, blk.qkv.weight)
            write_floats(f, blk.q_norm.weight)
            write_floats(f, blk.k_norm.weight)
            write_floats(f, blk.v0_alpha())
            write_floats(f, blk.head_gate)
            write_int4_mat(f, blk.proj.weight)
            write_floats(f, blk.ffn_norm.weight)
            write_int4_mat(f, blk.gate_up.weight)
            write_int4_mat(f, blk.down.weight)
        write_floats(f, lm_cpu.out_norm.weight)

    if vocab_path.resolve() != (out_dir / "vocab.json").resolve():
        shutil.copyfile(vocab_path, out_dir / "vocab.json")
    expected_bytes = qpcaus09_byte_size(256, ff_dim, n_layers)
    actual_bytes = qpc_path.stat().st_size
    if actual_bytes != expected_bytes:
        raise AssertionError(f"Unexpected QPCAUS09 size: {actual_bytes} vs {expected_bytes}")

    meta = {
        "format": "qingpin-native-v1",
        "arch": "qpcaus09-int8emb-int4swiglu-vres",
        "size": "8m",
        "parameters": sum(p.numel() for p in lm_cpu.parameters()),
        "context_chars": MODERN_MAX_CTX,
        "vocabulary": digest_fn(out_dir / "vocab.json"),
        "graph": digest_fn(qpc_path),
        "graph_bytes": actual_bytes,
        "quantization": MIX4_QUANT,
        "version": 1,
    }
    (out_dir / "model.json").write_text(json.dumps(meta, indent=2) + "\n")
    return qpc_path


def qpcaus10_byte_size(dim: int = 256, ff_dim: int = 560, n_layers: int = 8) -> int:
    if dim != 256 or ff_dim % 16 != 0:
        raise ValueError("Unsupported QPCAUS10 geometry")
    emb_bytes = VOCAB * 4 + VOCAB * dim
    bias_skip_out = VOCAB * 4 + dim * 4 + dim * 4
    def p8(out_f: int, in_f: int) -> int:
        return out_f * 4 + out_f * in_f
    per_layer = (
        dim * 4                           # attn_norm
        + p8(dim + 128, dim)              # qkv
        + 64 * 4                          # q_norm + k_norm
        + (2 + 8) * 4                     # v0_mix (2) + head_gate (8)
        + p8(dim, dim)                    # proj
        + dim * 4                         # ffn_norm
        + p8(2 * ff_dim, dim)             # gate_up
        + p8(dim, ff_dim)                 # down
    )
    return 32 + emb_bytes + bias_skip_out + n_layers * per_layer


def simulate_qpcaus10_inplace(lm: ModernLMv2) -> ModernLMv2:
    """Apply exact `QPCAUS10` per-row INT8 embedding + FP16-scale INT8 trunk simulation in-place."""
    with torch.no_grad():
        w_e = lm.emb.weight.detach()
        sc_e = (w_e.abs().amax(dim=1, keepdim=True) / 127.0).clamp(min=1e-10)
        lm.emb.weight.copy_((w_e / sc_e).round().clamp(-127, 127) * sc_e)
        for blk in lm.layers:
            for mod in (blk.qkv, blk.proj, blk.gate_up, blk.down):
                w = mod.weight.detach()
                sc = (w.abs().amax(dim=1, keepdim=True) / 127.0).clamp(min=1e-10)
                q = (w / sc).round().clamp(-127, 127)
                mod.weight.copy_((q * sc.half().float()).half().float())
    return lm


def export_qpcaus10(
    lm_or_sd: ModernLMv2 | dict[str, torch.Tensor],
    out_dir: Path,
    vocab_path: Path,
    digest_fn=sha256_file,
    ff_dim: int = 560,
    n_layers: int = 8,
) -> Path:
    """Export byte-exact `QPCAUS10` native bundle (Full-INT8 ModernLMv2 + Value Residual + Head Gate + Emb Skip)."""
    out_dir.mkdir(parents=True, exist_ok=True)
    if isinstance(lm_or_sd, ModernLMv2):
        ff_dim = lm_or_sd.ff_dim
        n_layers = lm_or_sd.n_layers
        lm_cpu = ModernLMv2(dim=256, ff_dim=ff_dim, n_heads=8, n_kv_heads=2, n_layers=n_layers, arch="qpcaus10")
        lm_cpu.load_state_dict(lm_or_sd.state_dict(), strict=True)
    else:
        clean_sd = {
            k.replace("_orig_mod.", ""): v
            for k, v in lm_or_sd.items()
            if not k.endswith(("rope_cos", "rope_sin", "v0_logit")) or "layers." in k
        }
        if "layers.0.down.weight" in clean_sd:
            ff_dim = int(clean_sd["layers.0.down.weight"].shape[1])
            n_layers = max(int(k.split(".")[1]) for k in clean_sd if k.startswith("layers.")) + 1
        clean_sd.pop("layers.0.v0_logit", None)
        lm_cpu = ModernLMv2(dim=256, ff_dim=ff_dim, n_heads=8, n_kv_heads=2, n_layers=n_layers, arch="qpcaus10")
        lm_cpu.load_state_dict(clean_sd, strict=True)
    lm_cpu.eval()

    qpc_path = out_dir / "lm.qpc"

    def write_floats(f, t: torch.Tensor):
        arr = t.detach().cpu().float().numpy().astype("<f4", copy=False)
        if not np.isfinite(arr).all():
            raise ValueError("Non-finite float tensor in QPCAUS10 export")
        f.write(arr.tobytes())

    def write_int8_matrix(f, weight: torch.Tensor, transpose_codes: bool):
        w_np = weight.detach().cpu().float().numpy()
        if not np.isfinite(w_np).all():
            raise ValueError("Non-finite INT8 matrix in QPCAUS10 export")
        scale = np.maximum(np.abs(w_np).max(axis=1) / 127.0, 1e-10).astype("<f4")
        codes = (w_np / scale[:, None]).round().clip(-127, 127).astype(np.int8)
        payload = np.ascontiguousarray(codes.T if transpose_codes else codes)
        f.write(scale.tobytes())
        f.write(payload.tobytes())

    with qpc_path.open("wb") as f:
        f.write(struct.pack("<8s6I", b"QPCAUS10", 256, ff_dim, n_layers, MODERN_POS, VOCAB, MODERN_MAX_CTX))
        write_int8_matrix(f, lm_cpu.emb.weight, transpose_codes=False)
        write_floats(f, lm_cpu.bias)
        write_floats(f, lm_cpu.emb_skip)
        for blk in lm_cpu.layers:
            write_floats(f, blk.attn_norm.weight)
            write_int8_matrix(f, blk.qkv.weight, transpose_codes=True)
            write_floats(f, blk.q_norm.weight)
            write_floats(f, blk.k_norm.weight)
            write_floats(f, blk.v0_alpha())
            write_floats(f, blk.head_gate)
            write_int8_matrix(f, blk.proj.weight, transpose_codes=True)
            write_floats(f, blk.ffn_norm.weight)
            write_int8_matrix(f, blk.gate_up.weight, transpose_codes=True)
            write_int8_matrix(f, blk.down.weight, transpose_codes=True)
        write_floats(f, lm_cpu.out_norm.weight)

    if vocab_path.resolve() != (out_dir / "vocab.json").resolve():
        shutil.copyfile(vocab_path, out_dir / "vocab.json")
    expected_bytes = qpcaus10_byte_size(256, ff_dim, n_layers)
    actual_bytes = qpc_path.stat().st_size
    if actual_bytes != expected_bytes:
        raise AssertionError(f"Unexpected QPCAUS10 size: {actual_bytes} vs {expected_bytes}")

    meta = {
        "model": "Zizai-1",
        "format": "qingpin-native-v1",
        "arch": "qpcaus10-int8-v2-vres-hgate-swiglu",
        "size": "8m",
        "parameters": sum(p.numel() for p in lm_cpu.parameters()),
        "context_chars": MODERN_MAX_CTX,
        "vocabulary": digest_fn(out_dir / "vocab.json"),
        "graph": digest_fn(qpc_path),
        "graph_bytes": actual_bytes,
        "quantization": INT8_V2_QUANT,
        "version": 1,
    }
    (out_dir / "model.json").write_text(json.dumps(meta, indent=2) + "\n")
    return qpc_path
