"""Self-normalized CE for the character LM. Padding target 0 has zero gradient."""
import torch
import triton
import triton.language as tl


@triton.jit
def _ce(x, label, dx, stats, scale, strength, center: tl.constexpr,
        classes: tl.constexpr, block: tl.constexpr):
    i = tl.program_id(0)
    y = tl.load(label + i)
    cols = tl.arange(0, block)
    loc = i * classes + cols
    z = tl.load(x+loc, cols < classes, other=-float("inf")).to(tl.float32)
    peak = tl.max(z, axis=0)
    exp = tl.exp(z-peak)
    total = tl.sum(exp, axis=0)
    norm = peak + tl.log(total)
    r = norm-center
    valid = y != 0
    gold = tl.load(x + i*classes + y).to(tl.float32)
    grad = exp/total * (1. + 2.*strength*r) - (cols == y).to(tl.float32)
    tl.store(dx+loc, tl.where(valid, grad*scale, 0.), cols < classes)
    tl.store(stats+2*i, tl.where(valid, norm-gold, 0.))
    tl.store(stats+2*i+1, tl.where(valid, r*r, 0.))


def ce_grad(logits, targets, n, center, strength):
    assert logits.is_contiguous() and logits.is_cuda
    grad = torch.empty_like(logits)
    count, classes = targets.numel(), logits.shape[-1]
    assert logits.numel() == count*classes and logits.numel() < 2**31
    stats = torch.empty((count, 2), device=logits.device)
    _ce[(count,)](logits.detach(), targets.contiguous(), grad, stats, 1./n, strength,
                  center, classes, triton.next_power_of_2(classes), num_warps=16)
    return grad, stats.sum(0)


def selfcheck():
    for dtype, tol in [(torch.float32, 1e-6), (torch.bfloat16, 4e-5)]:
        x = (torch.randn(2, 19, 12288, device="cuda", dtype=dtype)*4).requires_grad_()
        label = torch.randint(1, x.size(-1), x.shape[:2], device="cuda")
        label[1, :4] = 0
        n = int(label.ne(0).sum())
        grad, totals = ce_grad(x, label, n, 12., .04)
        ce = torch.nn.functional.cross_entropy(x.float().flatten(0, 1), label.flatten(), ignore_index=0)
        z2 = (torch.logsumexp(x.float(), -1)[label.ne(0)] - 12.).square().mean()
        (ce + .04*z2).backward()
        torch.testing.assert_close(grad.float(), x.grad.float(), rtol=.01, atol=tol)
        torch.testing.assert_close(totals/n, torch.stack((ce, z2)), rtol=1e-5, atol=1e-5)
        print("CE verified", dtype, (grad-x.grad).abs().max().item(), flush=True)
