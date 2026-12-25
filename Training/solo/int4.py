"""Group-wise INT4 quantization shared by training and export. CPU only."""
import numpy as np

BLOCK=64


def quantize4(x,fixed=None):
    """One floating scale per 64 consecutive weights. No examples or labels for calibration."""
    if x.ndim!=2 or x.shape[1]%BLOCK:
        raise ValueError("Invalid INT4 projection shape")
    weights=x.detach().cpu().float().numpy()
    if not np.isfinite(weights).all(): raise ValueError("Nonfinite INT4 input")
    data=weights.reshape(-1,BLOCK)
    if fixed is not None:
        scale=fixed.detach().cpu().numpy().astype("<f2").reshape(-1)
        if len(scale)!=len(data) or not np.isfinite(scale).all() or np.any(scale<=0):
            raise ValueError("Wrong number or value of group scales")
        unit=scale.astype(np.float32)[:,None]
        values=np.clip(np.rint(data/unit),-8,7).astype(np.int8)
        if not np.array_equal(unit*values,data):
            raise ValueError("Checkpoint is not representable with its recorded scales")
        return scale,values
    floor=np.float32(2**-22)
    bound=np.maximum(np.maximum(data.max(1)/7.,-data.min(1)/8.),floor)
    # Refine the scale for each rounding grid by least squares. Use the
    # actual half-precision stored scale when choosing the lowest-error grid.
    error=np.full(len(data),np.inf,np.float32)
    best=bound.copy()
    for r in (.65,.73,.80,.86,.91,.96,1.,1.05):
        guess=bound*np.float32(r)
        q=np.clip(np.rint(data/guess[:,None]),-8,7)
        norm=np.maximum((q*q).sum(1),1.)
        scale=np.maximum((data*q).sum(1)/norm,floor).astype("<f2").astype(np.float32)
        rounded=np.clip(np.rint(data/scale[:,None]),-8,7)
        mse=((data-rounded*scale[:,None])**2).sum(1)
        better=mse<error
        best[better]=scale[better]
        error[better]=mse[better]
    values=np.clip(np.rint(data/best[:,None]),-8,7).astype(np.int8)
    return best.astype("<f2"),values


def pack4(values):
    """Low nibble first, biased by eight. Input and output run along each row."""
    codes=(values+8).astype(np.uint8)
    return codes[:,::2]|(codes[:,1::2]<<4)
