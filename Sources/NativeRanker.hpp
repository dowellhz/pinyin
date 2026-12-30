#pragma once
#include <TargetConditionals.h>
#import <Accelerate/Accelerate.h>
#import <CommonCrypto/CommonDigest.h>
#include "CandidateTree.hpp"
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstring>
#include <memory>
#include <stdexcept>
#include <string>
#include <vector>
#include <unordered_map>

// Standalone Apple Silicon runtime supporting both v1 character LMs
// (QPCAUS01/QPCAUS04) and v2 joint Pinyin+Hanzi LMs (QPCAUS02/QPCAUS05).
namespace qp_native {
using Half = _Float16;
using Floats = std::vector<float>;
using Halves = std::vector<Half>;
using Tree = CandidateTree;
constexpr size_t baseVocab = 12288, jointVocab = 12352, beamVocab = 6016;
constexpr size_t basePositions = 32, modernPositions = 64, jointPositions = 128;
constexpr size_t context = 20, modernContext = 32, layers = 6, modernLayers = 8, maxLayers = 12;
constexpr size_t head = 64, modernHead = 32, group = 64;
constexpr double eosLengthAlpha = 0.15;

inline double v1EosBeta() {
#ifdef QP_V1_NO_EOS
    return 0.0;
#else
    static const double val = []() {
        const char *s = getenv("QP_EOS_BETA");
        return s ? std::clamp(std::atof(s), 0.0, 2.0) : 0.30;
    }();
    return val;
#endif
}

struct Packed4 {
    std::vector<uint8_t> values;
    Floats scales;
    float value(size_t i) const {
        int code = (values[i / 2] >> (4 * (i & 1))) & 15;
        return (code - 8) * scales[i / group];
    }
};

inline NSString *checksum(NSData *data) {
    if (!data || data.length > UINT32_MAX) return nil;
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, static_cast<CC_LONG>(data.length), digest);
    char hex[2 * CC_SHA256_DIGEST_LENGTH + 1]{};
    for (size_t i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        hex[2 * i] = "0123456789abcdef"[digest[i] >> 4];
        hex[2 * i + 1] = "0123456789abcdef"[digest[i] & 15];
    }
    return [NSString stringWithUTF8String:hex];
}

struct Reader {
    const unsigned char *data;
    size_t left;
    bool four = false;
    explicit Reader(NSData *file) : data(static_cast<const unsigned char *>(file.bytes)), left(file.length) {}
    void get(void *dest, size_t bytes) {
        if (bytes > left) throw std::runtime_error("Truncated QingPin model");
        std::memcpy(dest, data, bytes);
        data += bytes;
        left -= bytes;
    }
    Floats numbers(size_t count) {
        Floats v(count);
        get(v.data(), count * sizeof(float));
        for (float x : v)
            if (!std::isfinite(x) || std::abs(x) > 1024.f) throw std::runtime_error("Invalid model data");
        return v;
    }
    Packed4 read4(size_t count) {
        if (count % group) throw std::runtime_error("Incomplete quantization group");
        Halves input(count / group);
        get(input.data(), input.size() * sizeof(Half));
        Packed4 result;
        result.scales.assign(input.begin(), input.end());
        for (float scale : result.scales)
            if (!(scale > 0.f && scale <= 1024.f)) throw std::runtime_error("Invalid group scale");
        result.values.resize(count / 2);
        get(result.values.data(), result.values.size());
        return result;
    }
};

static constexpr size_t bnnsPad = 4096;

struct Buffer {
    Floats state, state0, attention, fa, fb, fw;
    Halves a, b, v0, qkv, out, up, down, beamIn, beamOut;
    std::vector<uint8_t> work;
    bool forceFp32MatMul = false;
    void reserve(size_t count, size_t d, size_t h) {
        const size_t width = std::max({h, 2 * h, 3 * d});
        const size_t active = count * width;
#if TARGET_OS_OSX
        // Beam steps alternate small and large batches. Keep workspace at its
        // high-water mark, while zeroing the BNNS guard at each active end.
        if (state.size() >= count * d && b.size() >= active + bnnsPad) {
            std::memset(a.data() + active, 0, bnnsPad * sizeof(Half));
            std::memset(b.data() + active, 0, bnnsPad * sizeof(Half));
            return;
        }
#endif
        state.resize(count * d);
        state0.resize(count * d);
        attention.resize(count * d);
        v0.resize(count * std::max<size_t>(64, d / 2));
        fa.resize(active);
        fb.resize(active);
        a.resize(active + bnnsPad);
        b.resize(active + bnnsPad);
        std::memset(a.data() + active, 0, bnnsPad * sizeof(Half));
        std::memset(b.data() + active, 0, bnnsPad * sizeof(Half));
    }
    void *scratch(ssize_t bytes) {
        if (bytes < 0 || bytes > 64 * 1024 * 1024) throw std::runtime_error("Unsupported matrix layout");
        const size_t total = size_t(bytes) + 64 + bnnsPad * sizeof(Half);
        if (work.size() < total) work.resize(total);
        return reinterpret_cast<void *>((reinterpret_cast<uintptr_t>(work.data()) + 63) & ~uintptr_t(63));
    }
};

struct Projection4 {
    std::vector<uint8_t> packed;
    Halves scales;

    void read(Reader &src, size_t in, size_t out) {
        if (in % group || out % 32) throw std::runtime_error("Invalid projection shape");
        const auto weight = src.read4(in * out);
        packed.resize(in * out / 2);
        scales.resize(in * out / group);
        for (size_t first = 0; first < in; first += group) {
            for (size_t j = 0; j < out; j++)
                scales[(first / group) * out + j] = weight.scales[(j * in + first) / group];
            for (size_t tile = 0; tile < out; tile += 32) {
                for (size_t k = 0; k < 16; k++) {
                    const auto *lo = weight.values.data() + ((tile + k) * in + first) / 2;
                    const auto *hi = lo + 8 * in;
                    for (size_t i = 0; i < group; i++) {
                        unsigned shift = 4 * (i & 1);
                        packed[((first + i) * out + tile) / 2 + k] = uint8_t(
                            ((lo[i / 2] >> shift) & 15) | ((hi[i / 2] >> shift) << 4));
                    }
                }
            }
        }
    }

    void expand(Half *dest, size_t in, size_t out) const {
        using Bytes = uint8_t __attribute__((ext_vector_type(16)));
        using Signed = int8_t __attribute__((ext_vector_type(16)));
        using Values = Half __attribute__((ext_vector_type(16)));
        const auto *codes = packed.data();
        const Half *scale = scales.data();
        for (size_t first = 0; first < in; first += group, scale += out) {
            for (size_t i = 0; i < group; i++) {
                for (size_t j = 0; j < out; j += 32, codes += 16, dest += 32) {
                    Bytes x;
                    Values a, b;
                    std::memcpy(&x, codes, sizeof(x));
                    std::memcpy(&a, scale + j, sizeof(a));
                    std::memcpy(&b, scale + j + 16, sizeof(b));
                    Values lo = __builtin_convertvector(Signed((x & 15) - 8), Values) * a;
                    Values hi = __builtin_convertvector(Signed((x >> 4) - 8), Values) * b;
                    std::memcpy(dest, &lo, sizeof(lo));
                    std::memcpy(dest + 16, &hi, sizeof(hi));
                }
            }
        }
    }
};

struct Projection {
    size_t input = 0, output = 0;
    std::vector<int8_t> codes;
    Halves scales;
    Projection4 compact;
    Floats bias;
    void read(Reader &src, size_t in, size_t out) {
        input = in;
        output = out;
        if (src.four) {
            compact.read(src, in, out);
        } else {
            auto scale = src.numbers(out);
            for (float s : scale)
                if (!(s > 0.f && s < 512.f)) throw std::runtime_error("Invalid projection scale");
            scales.assign(scale.begin(), scale.end());
            codes.resize(in * out);
            src.get(codes.data(), codes.size());
        }
        bias = src.numbers(out);
    }
    void readNoBias(Reader &src, size_t in, size_t out) {
        input = in;
        output = out;
        if (src.four) {
            compact.read(src, in, out);
        } else {
            auto scale = src.numbers(out);
            for (float s : scale)
                if (!(s > 0.f && s < 512.f)) throw std::runtime_error("Invalid projection scale");
            scales.assign(scale.begin(), scale.end());
            codes.resize(in * out);
            src.get(codes.data(), codes.size());
        }
        bias.assign(out, 0.f);
    }
    void releaseQuantized() {
        std::vector<int8_t>().swap(codes);
        Halves().swap(scales);
        std::vector<uint8_t>().swap(compact.packed);
        Halves().swap(compact.scales);
    }
    void expand8(Half *dest) const {
        using Signed = int8_t __attribute__((ext_vector_type(16)));
        using Values = Half __attribute__((ext_vector_type(16)));
        const auto *p = codes.data();
        for (size_t i = 0; i < input; i++) {
            for (size_t j = 0; j < output; j += 16, p += 16, dest += 16) {
                Signed q;
                Values scale;
                std::memcpy(&q, p, sizeof(q));
                std::memcpy(&scale, scales.data() + j, sizeof(scale));
                Values v = __builtin_convertvector(q, Values) * scale;
                std::memcpy(dest, &v, sizeof(v));
            }
        }
    }
    static BNNSNDArrayDescriptor matrix(Half *x, size_t rows, size_t cols) {
        BNNSNDArrayDescriptor m{};
        m.layout = BNNSDataLayoutRowMajorMatrix;
        m.size[0] = cols;
        m.size[1] = rows;
        m.data_type = BNNSDataTypeFloat16;
        m.data = x;
        return m;
    }
    static void rawBnnsMatMul(size_t rows, size_t in, size_t out, Half *x, Half *w, Half *y, Buffer &buf) {
        auto a = matrix(x, rows, in);
        auto b = matrix(w, in, out);
        auto c = matrix(y, rows, out);
        BNNSFilterParameters params{};
        params.n_threads = 1;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        ssize_t need = BNNSMatMulWorkspaceSize(false, false, 1.f, &a, &b, &c, &params);
        if (BNNSMatMul(false, false, 1.f, &a, &b, &c, buf.scratch(need), &params))
            throw std::runtime_error("QingPin matrix multiplication failed");
#pragma clang diagnostic pop
    }
    static void fp32GemmFromHalf(size_t rows, size_t in, size_t out,
                                 const Half *xHalf, const Half *wHalf, Half *yHalf, Buffer &buf) {
        using VecF16 = Half __attribute__((ext_vector_type(16)));
        using VecF32 = float __attribute__((ext_vector_type(16)));
        const size_t xCount = rows * in;
        const size_t wCount = in * out;
        const size_t yCount = rows * out;
        if (buf.fa.size() < xCount) buf.fa.resize(xCount);
        if (buf.fw.size() < wCount) buf.fw.resize(wCount);
        if (buf.fb.size() < yCount) buf.fb.resize(yCount);

        size_t i = 0;
        for (; i + 16 <= xCount; i += 16) {
            VecF16 hv;
            std::memcpy(&hv, xHalf + i, sizeof(hv));
            VecF32 fv = __builtin_convertvector(hv, VecF32);
            std::memcpy(buf.fa.data() + i, &fv, sizeof(fv));
        }
        for (; i < xCount; ++i) buf.fa[i] = float(xHalf[i]);

        i = 0;
        for (; i + 16 <= wCount; i += 16) {
            VecF16 hv;
            std::memcpy(&hv, wHalf + i, sizeof(hv));
            VecF32 fv = __builtin_convertvector(hv, VecF32);
            std::memcpy(buf.fw.data() + i, &fv, sizeof(fv));
        }
        for (; i < wCount; ++i) buf.fw[i] = float(wHalf[i]);

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasNoTrans,
                    int(rows), int(out), int(in), 1.0f,
                    buf.fa.data(), int(in), buf.fw.data(), int(out),
                    0.0f, buf.fb.data(), int(out));
#pragma clang diagnostic pop

        i = 0;
        for (; i + 16 <= yCount; i += 16) {
            VecF32 fv;
            std::memcpy(&fv, buf.fb.data() + i, sizeof(fv));
            VecF16 hv = __builtin_convertvector(fv, VecF16);
            std::memcpy(yHalf + i, &hv, sizeof(hv));
        }
        for (; i < yCount; ++i) yHalf[i] = Half(buf.fb[i]);
    }
    // Bare-metal Apple Silicon dispatches `BNNSMatMul` to AMX with FP32 accumulation (row-invariant across M),
    // whereas virtualized runners without AMX (e.g. GitHub Actions `macos-15` VMs) fall back to NEON FP16 kernels
    // whose precision and tiling vary with M, drifting incremental KV-cache reuse against full-tree passes.
    static bool bnnsHasDeterministicFp32Accum() {
        static const bool ok = []() -> bool {
            try {
                if (@available(macOS 15.0, iOS 18.0, *)) {
                    BLASSetThreading(BLAS_THREADING_SINGLE_THREADED);
                }
                Buffer probeBuf;
                constexpr size_t kMMax = 125, kUlpK = 256, kMixK = 560, kOut = 32;
                const size_t batchSizes[] = {1, 2, 3, 4, 8, 11, 64, 124, 125};

                // 1) ULP-absorption test: 32.0 + 255 * 2^-10 == 32.2490234375 -> Half(32.25) under FP32 accumulation,
                //    but collapses to < 32.25 under any FP16 accumulator (ULP(32.0) = 0.03125).
                Halves xUlp(kMMax * kUlpK + bnnsPad, Half(0.f));
                Halves wUlp(kUlpK * kOut + bnnsPad, Half(0.f));
                Halves yUlp(kMMax * kOut + bnnsPad, Half(0.f));
                for (size_t k = 0; k < kUlpK; ++k) {
                    const Half xv = (k == 0) ? Half(32.0f) : Half(0.125f);
                    const Half wv = (k == 0) ? Half(1.0f) : Half(0.0078125f);
                    for (size_t m = 0; m < kMMax; ++m) xUlp[m * kUlpK + k] = xv;
                    for (size_t n = 0; n < kOut; ++n) wUlp[k * kOut + n] = wv;
                }
                const Half expectedUlp = Half(32.25f);
                for (size_t m : batchSizes) {
                    std::fill_n(yUlp.data(), m * kOut, Half(0.f));
                    rawBnnsMatMul(m, kUlpK, kOut, xUlp.data(), wUlp.data(), yUlp.data(), probeBuf);
                    for (size_t i = 0; i < m * kOut; ++i) {
                        if (yUlp[i] != expectedUlp) return false;
                    }
                }

                // 2) Batch-slice invariance test at SwiGLU width K = 560: sub-slices [kMMax - m, kMMax) must
                //    match the full M = 125 pass identically so incremental prefix-cache reuse has zero M-drift.
                Halves xMix(kMMax * kMixK + bnnsPad, Half(0.f));
                Halves wMix(kMixK * kOut + bnnsPad, Half(0.f));
                Halves yFull(kMMax * kOut + bnnsPad, Half(0.f));
                Halves ySub(kMMax * kOut + bnnsPad, Half(0.f));
                uint32_t seed = 0x9e3779b9u;
                auto nextHalf = [&]() -> Half {
                    seed ^= seed << 13;
                    seed ^= seed >> 17;
                    seed ^= seed << 5;
                    const float val = (float(int32_t(seed & 0xffffu) - 32768) / 32768.0f) * 0.75f;
                    return Half(val);
                };
                for (size_t i = 0; i < kMMax * kMixK; ++i) xMix[i] = nextHalf();
                for (size_t i = 0; i < kMixK * kOut; ++i) wMix[i] = nextHalf();
                rawBnnsMatMul(kMMax, kMixK, kOut, xMix.data(), wMix.data(), yFull.data(), probeBuf);
                for (size_t m : batchSizes) {
                    const size_t off = kMMax - m;
                    std::fill_n(ySub.data(), m * kOut, Half(0.f));
                    rawBnnsMatMul(m, kMixK, kOut, xMix.data() + off * kMixK, wMix.data(), ySub.data(), probeBuf);
                    for (size_t i = 0; i < m * kOut; ++i) {
                        if (ySub[i] != yFull[off * kOut + i]) return false;
                    }
                }
                return true;
            } catch (...) {
                return false;
            }
        }();
        return ok;
    }
    static void multiplyHalf(size_t rows, size_t in, size_t out, Half *x, Half *w, Half *y, Buffer &buf) {
        if (!rows) return;
        if (!buf.forceFp32MatMul && bnnsHasDeterministicFp32Accum()) {
            rawBnnsMatMul(rows, in, out, x, w, y, buf);
        } else {
            fp32GemmFromHalf(rows, in, out, x, w, y, buf);
        }
    }
    void unpack(Half *coefficients) const noexcept {
        if (codes.empty()) compact.expand(coefficients, input, output);
        else expand8(coefficients);
    }
    void multiply(size_t n, Half *x, Half *coefficients, Half *y, Buffer &buf) const {
        multiplyHalf(n, input, output, x, coefficients, y, buf);
    }
    void residual(size_t n, Half *x, Half *coefficients, Buffer &buf) const {
        multiply(n, x, coefficients, buf.b.data(), buf);
        using VecF16 = Half __attribute__((ext_vector_type(16)));
        using VecF32 = float __attribute__((ext_vector_type(16)));
        for (size_t i = 0; i < n; i++) {
            float *dst = buf.state.data() + i * output;
            const Half *row = buf.b.data() + i * output;
            size_t j = 0;
            for (; j + 16 <= output; j += 16) {
                VecF32 dVec, bVec;
                VecF16 rVec;
                std::memcpy(&dVec, dst + j, sizeof(dVec));
                std::memcpy(&bVec, bias.data() + j, sizeof(bVec));
                std::memcpy(&rVec, row + j, sizeof(rVec));
                dVec += __builtin_convertvector(rVec, VecF32) + bVec;
                std::memcpy(dst + j, &dVec, sizeof(dVec));
            }
            for (; j < output; j++) dst[j] += float(row[j]) + bias[j];
        }
    }
    void residualNoBias(size_t n, Half *x, Half *coefficients, Buffer &buf) const {
        multiply(n, x, coefficients, buf.b.data(), buf);
        using VecF16 = Half __attribute__((ext_vector_type(16)));
        using VecF32 = float __attribute__((ext_vector_type(16)));
        for (size_t i = 0; i < n; i++) {
            float *dst = buf.state.data() + i * output;
            const Half *row = buf.b.data() + i * output;
            size_t j = 0;
            for (; j + 16 <= output; j += 16) {
                VecF32 dVec;
                VecF16 rVec;
                std::memcpy(&dVec, dst + j, sizeof(dVec));
                std::memcpy(&rVec, row + j, sizeof(rVec));
                dVec += __builtin_convertvector(rVec, VecF32);
                std::memcpy(dst + j, &dVec, sizeof(dVec));
            }
            for (; j < output; j++) dst[j] += float(row[j]);
        }
    }
};

struct Decode {
    using Clock = std::chrono::steady_clock;
    Clock::time_point &resume;
    dispatch_group_t pending = nullptr;
    bool active = false;
    explicit Decode(Clock::time_point &time) : resume(time) {
        if (Clock::now() >= resume) pending = dispatch_group_create();
    }
    void begin(const Projection *a, Half *dst, const Projection *b, Half *next) {
        if (!pending) {
            a->unpack(dst);
            if (b) b->unpack(next);
            return;
        }
        active = true;
        dispatch_group_async(pending, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            a->unpack(dst);
            if (b) b->unpack(next);
        });
    }
    void join() {
        if (!active) return;
        const auto start = Clock::now();
        dispatch_group_wait(pending, DISPATCH_TIME_FOREVER);
        active = false;
        const auto stop = Clock::now();
        if (stop - start > std::chrono::microseconds(200)) {
            pending = nullptr;
            resume = stop + std::chrono::milliseconds(100);
        }
    }
    ~Decode() { join(); }
};

struct Norm {
    Floats gain, offset;
    bool rmsOnly = false;
    void read(Reader &src, size_t d) {
        gain = src.numbers(d);
        offset = src.numbers(d);
        rmsOnly = false;
    }
    void readRms(Reader &src, size_t d) {
        gain = src.numbers(d);
        offset.clear();
        rmsOnly = true;
    }
    using VecF32x16 = float __attribute__((ext_vector_type(16)));
    void applyRms32(VecF32x16 &lo, VecF32x16 &hi) const {
        using VecF32 = VecF32x16;
        VecF32 vsq = lo * lo + hi * hi;
        auto q8 = vsq.lo + vsq.hi;
        auto q4 = q8.lo + q8.hi;
        auto q2 = q4.lo + q4.hi;
        const float inv = 1.f / std::sqrt((q2.x + q2.y) * (1.f / 32.f) + 1e-5f);
        VecF32 glo, ghi;
        std::memcpy(&glo, gain.data(), sizeof(glo));
        std::memcpy(&ghi, gain.data() + 16, sizeof(ghi));
        lo = lo * inv * glo;
        hi = hi * inv * ghi;
    }
    template<typename Value> void apply(size_t n, const float *x, Value *y) const {
#pragma clang fp reassociate(on)
        const size_t d = gain.size();
        if (rmsOnly) {
            if constexpr (std::is_same_v<Value, float>) {
                if ((d & 15) == 0) {
                    using VecF32 = float __attribute__((ext_vector_type(16)));
                    for (size_t i = 0; i < n; i++, x += d, y += d) {
                        VecF32 vsq{};
                        for (size_t j = 0; j < d; j += 16) {
                            VecF32 xv;
                            std::memcpy(&xv, x + j, sizeof(xv));
                            vsq += xv * xv;
                        }
                        auto q8 = vsq.lo + vsq.hi; auto q4 = q8.lo + q8.hi; auto q2 = q4.lo + q4.hi;
                        const VecF32 vinv = VecF32(1.f / std::sqrt((q2.x + q2.y) / float(d) + 1e-5f));
                        for (size_t j = 0; j < d; j += 16) {
                            VecF32 xv, gv;
                            std::memcpy(&xv, x + j, sizeof(xv));
                            std::memcpy(&gv, gain.data() + j, sizeof(gv));
                            VecF32 out = xv * vinv * gv;
                            std::memcpy(y + j, &out, sizeof(out));
                        }
                    }
                    return;
                }
            } else if constexpr (std::is_same_v<Value, Half>) {
                if ((d & 15) == 0) {
                    using VecF32 = float __attribute__((ext_vector_type(16)));
                    using VecF16 = Half __attribute__((ext_vector_type(16)));
                    for (size_t i = 0; i < n; i++, x += d, y += d) {
                        VecF32 vsq{};
                        for (size_t j = 0; j < d; j += 16) {
                            VecF32 xv;
                            std::memcpy(&xv, x + j, sizeof(xv));
                            vsq += xv * xv;
                        }
                        auto q8 = vsq.lo + vsq.hi; auto q4 = q8.lo + q8.hi; auto q2 = q4.lo + q4.hi;
                        const VecF32 vinv = VecF32(1.f / std::sqrt((q2.x + q2.y) / float(d) + 1e-5f));
                        for (size_t j = 0; j < d; j += 16) {
                            VecF32 xv, gv;
                            std::memcpy(&xv, x + j, sizeof(xv));
                            std::memcpy(&gv, gain.data() + j, sizeof(gv));
                            VecF16 out = __builtin_convertvector(xv * vinv * gv, VecF16);
                            std::memcpy(y + j, &out, sizeof(out));
                        }
                    }
                    return;
                }
            }
            for (size_t i = 0; i < n; i++, x += d, y += d) {
                float squares = 0.f;
                for (size_t j = 0; j < d; j++) squares += x[j] * x[j];
                const float inv = 1.f / std::sqrt(squares / float(d) + 1e-5f);
                for (size_t j = 0; j < d; j++) y[j] = Value(x[j] * inv * gain[j]);
            }
            return;
        }
            if constexpr (std::is_same_v<Value, float>) {
                if ((d & 15) == 0) {
                    using VecF32 = float __attribute__((ext_vector_type(16)));
                    for (size_t i = 0; i < n; i++, x += d, y += d) {
                        VecF32 vsum{}, vsq{};
                        for (size_t j = 0; j < d; j += 16) {
                            VecF32 xv;
                            std::memcpy(&xv, x + j, sizeof(xv));
                            vsum += xv;
                            vsq += xv * xv;
                        }
                        auto a8 = vsum.lo + vsum.hi; auto a4 = a8.lo + a8.hi; auto a2 = a4.lo + a4.hi;
                        auto q8 = vsq.lo + vsq.hi;   auto q4 = q8.lo + q8.hi;   auto q2 = q4.lo + q4.hi;
                        const float mu = (a2.x + a2.y) / float(d);
                        const float inv = 1.f / std::sqrt(std::max(0.f, (q2.x + q2.y) / float(d) - mu * mu) + 1e-5f);
                        const VecF32 vmu = VecF32(mu), vinv = VecF32(inv);
                        for (size_t j = 0; j < d; j += 16) {
                            VecF32 xv, gv, ov;
                            std::memcpy(&xv, x + j, sizeof(xv));
                            std::memcpy(&gv, gain.data() + j, sizeof(gv));
                            std::memcpy(&ov, offset.data() + j, sizeof(ov));
                            VecF32 out = (xv - vmu) * vinv * gv + ov;
                            std::memcpy(y + j, &out, sizeof(out));
                        }
                    }
                    return;
                }
            } else if constexpr (std::is_same_v<Value, Half>) {
                if ((d & 15) == 0) {
                    using VecF32 = float __attribute__((ext_vector_type(16)));
                    using VecF16 = Half __attribute__((ext_vector_type(16)));
                    for (size_t i = 0; i < n; i++, x += d, y += d) {
                        VecF32 vsum{}, vsq{};
                        for (size_t j = 0; j < d; j += 16) {
                            VecF32 xv;
                            std::memcpy(&xv, x + j, sizeof(xv));
                            vsum += xv;
                            vsq += xv * xv;
                        }
                        auto a8 = vsum.lo + vsum.hi; auto a4 = a8.lo + a8.hi; auto a2 = a4.lo + a4.hi;
                        auto q8 = vsq.lo + vsq.hi;   auto q4 = q8.lo + q8.hi;   auto q2 = q4.lo + q4.hi;
                        const float mu = (a2.x + a2.y) / float(d);
                        const float inv = 1.f / std::sqrt(std::max(0.f, (q2.x + q2.y) / float(d) - mu * mu) + 1e-5f);
                        const VecF32 vmu = VecF32(mu), vinv = VecF32(inv);
                        for (size_t j = 0; j < d; j += 16) {
                            VecF32 xv, gv, ov;
                            std::memcpy(&xv, x + j, sizeof(xv));
                            std::memcpy(&gv, gain.data() + j, sizeof(gv));
                            std::memcpy(&ov, offset.data() + j, sizeof(ov));
                            VecF16 out = __builtin_convertvector((xv - vmu) * vinv * gv + ov, VecF16);
                            std::memcpy(y + j, &out, sizeof(out));
                        }
                    }
                    return;
                }
            }
        for (size_t i = 0; i < n; i++, x += d, y += d) {
            float sum = 0.f, squares = 0.f;
            for (size_t j = 0; j < d; j++) {
                sum += x[j];
                squares += x[j] * x[j];
            }
            const float mu = sum / d;
            const float inv = 1.f / std::sqrt(std::max(0.f, squares / d - mu * mu) + 1e-5f);
            for (size_t j = 0; j < d; j++) y[j] = (x[j] - mu) * inv * gain[j] + offset[j];
        }
    }
};

struct RopeTable {
    float cos[modernPositions][16]{};
    float sin[modernPositions][16]{};
};

#if TARGET_OS_OSX
// Each causal row depends only on the complete parent chain, token and
// position. Keep this index in the composition, never on the shared model.
struct RowCache {
    static constexpr size_t limit = 1024;
    static constexpr size_t missing = SIZE_MAX;
    std::unordered_map<uint64_t, size_t> ids;
    std::array<Halves, maxLayers> kv;
    Floats hidden;

    template<class Compute>
    bool update(const Tree &tree, size_t offset, size_t d, size_t stride, size_t depth,
                Floats &states, std::array<Halves, maxLayers> &saved, Compute compute, bool preparedRoot = false) {
        const size_t n = tree.nodes.size();
        // A one-row matrix can use a different accumulation order. Keep
        // singleton work separate from batched rows, including the prepared BOS.
        if (n > Tree::maxNodes || n - offset == 1 || (preparedRoot && !offset)) return compute(tree, offset);
        if (ids.size() == limit && !offset) clear();
        // Parent IDs are local to this index. Both remaining fields fit in 16 bits.
        static_assert(jointVocab <= UINT16_MAX && Tree::maxNodes <= UINT16_MAX);
        std::array<size_t, Tree::maxNodes> rows, order;
        auto key = [&](size_t i) {
            const auto parent = tree.parents[i];
            const size_t chain = parent < 0 ? 0 : rows[size_t(parent)] + 1;
            return (uint64_t(chain) << 32) | (uint64_t(tree.positions[i]) << 16) | uint64_t(tree.nodes[i]);
        };
        size_t hits = offset, lastHit = 0;
        if (preparedRoot) {
            rows[0] = limit; // Reserved parent ID for the channel's one-row BOS.
            order[0] = 0;
        }
        for (size_t i = preparedRoot ? 1 : 0; i < n; ++i) {
            const auto parent = tree.parents[i];
            if (parent < 0 || rows[size_t(parent)] != missing) {
                auto it = ids.find(key(i));
                if (it != ids.end()) {
                    // The caller may have extended its own tree a row at a
                    // time. Never mix descendants of differently rounded KV.
                    if (i < offset) for (size_t l = 0; l < depth; ++l) {
                        if (std::memcmp(kv[l].data() + it->second * stride, saved[l].data() + i * stride,
                                        stride * sizeof(Half))) return compute(tree, offset);
                    }
                    rows[i] = it->second;
                    order[i] = i < offset ? i : hits++;
                    lastHit = i;
                    continue;
                }
            }
            if (i < offset) return compute(tree, offset);
            rows[i] = missing;
        }
        if (n - hits == 1) {
            rows[lastHit] = missing;
            --hits;
        }
        if (hits > offset) for (size_t l = 0; l < depth; ++l) {
            if (saved[l].size() < hits * stride) saved[l].resize(hits * stride);
            for (size_t i = offset; i < n; ++i) if (rows[i] != missing)
                std::copy_n(kv[l].data() + rows[i] * stride, stride, saved[l].data() + order[i] * stride);
        }
        if (hits < n) {
            // Move hits before misses, preserving the topological order of both.
            size_t next = hits;
            bool moved = false;
            for (size_t i = offset; i < n; ++i) if (rows[i] == missing) {
                order[i] = next++;
                moved |= order[i] != i;
            }
            if (!moved) {
                if (!compute(tree, hits)) return false;
            } else {
                Tree packed;
                packed.nodes.resize(n);
                packed.parents.resize(n);
                packed.positions.resize(n);
                for (size_t i = 0; i < n; ++i) {
                    packed.nodes[order[i]] = tree.nodes[i];
                    packed.positions[order[i]] = tree.positions[i];
                    const auto p = tree.parents[i];
                    packed.parents[order[i]] = p < 0 ? -1 : Tree::Id(order[size_t(p)]);
                }
                if (!compute(packed, hits)) return false;
            }
        }
        if (ids.empty()) {
            hidden.reserve(limit * d);
            for (size_t l = 0; l < depth; ++l) kv[l].reserve(limit * stride);
        }
        // Misses move left or stay put. Restoring in input order cannot
        // overwrite an unread miss. Hits always come from the separate cache.
        for (size_t i = offset; i < n; ++i) {
            const bool cached = rows[i] != missing;
            const size_t src = cached ? rows[i] : order[i];
            if (cached || order[i] != i)
                std::copy_n((cached ? hidden : states).data() + src * d, d, states.data() + i * d);
            if (order[i] != i) for (size_t l = 0; l < depth; ++l)
                std::copy_n((cached ? kv[l] : saved[l]).data() + src * stride, stride, saved[l].data() + i * stride);
            if (cached || ids.size() == limit) continue;
            auto [it, added] = ids.emplace(key(i), ids.size());
            rows[i] = it->second;
            if (!added) continue;
            hidden.insert(hidden.end(), states.data() + i * d, states.data() + (i + 1) * d);
            for (size_t l = 0; l < depth; ++l) {
                kv[l].insert(kv[l].end(), saved[l].data() + i * stride, saved[l].data() + (i + 1) * stride);
            }
        }
        return true;
    }

    void clear() {
        ids.clear();
        hidden.clear();
        for (auto &layer : kv) layer.clear();
    }
};
#endif

// Incremental prefix KV cache across keystrokes (96 nodes fits 32 context + 63 key + <sep>).
struct Prefix {
#if TARGET_OS_OSX
    RowCache rows;
#endif
    static constexpr size_t limit = 96;
    std::array<int64_t, limit> ids{}, parents{}, positions{};
    size_t count = 0;
    std::array<Halves, maxLayers> kv;
    Floats hidden;
    std::atomic_bool abandoned{false};

    size_t shared(const Tree &tree) const {
        const size_t size = tree.nodes.size();
        if ((count == 1) != (size == 1)) return 0;
        size_t n = std::min(count, size), i = 0;
        while (i < n && ids[i] == tree.nodes[i] && parents[i] == tree.parents[i] &&
               positions[i] == tree.positions[i]) ++i;
        return i && i + 1 == size ? i - 1 : i;
    }
    void remember(const Tree &tree, const Floats &states, size_t d) {
        const auto kept = std::min(limit, tree.nodes.size());
        std::copy_n(tree.nodes.begin(), kept, ids.begin());
        std::copy_n(tree.parents.begin(), kept, parents.begin());
        std::copy_n(tree.positions.begin(), kept, positions.begin());
        hidden.reserve(limit * d);
        hidden.assign(states.begin(), states.begin() + kept * d);
        count = kept;
    }
};

struct Layer {
    Norm attnNorm, ffNorm, qNorm, kNorm;
    Projection qkv, out, up, down;
    Floats v0Mix, headGate;
    Floats fQkv, fOut, fUp, fDown;
    Halves hQkv, hOut, hUp, hDown;
    void read(Reader &src, size_t d, size_t f) {
        attnNorm.read(src, d);
        qkv.read(src, d, 3 * d);
        out.read(src, d, d);
        ffNorm.read(src, d);
        up.read(src, d, f);
        down.read(src, f, d);
    }
    void readModern(Reader &src, size_t d, size_t f, bool v2 = false) {
        const size_t nHeads = d / modernHead;
        const size_t nKvHeads = nHeads / 4;
        const size_t kvDim = nKvHeads * modernHead;
        attnNorm.readRms(src, d);
        qkv.readNoBias(src, d, d + 2 * kvDim);
        qNorm.readRms(src, modernHead);
        kNorm.readRms(src, modernHead);
        if (v2) {
            v0Mix = src.numbers(nKvHeads);
            for (float a : v0Mix)
                if (!(a >= 0.f && a <= 1.f)) throw std::runtime_error("Invalid QPCAUS09 v0Mix");
            headGate = src.numbers(nHeads);
        } else {
            v0Mix.clear();
            headGate.clear();
        }
        out.readNoBias(src, d, d);
        ffNorm.readRms(src, d);
        up.readNoBias(src, d, 2 * f);
        down.readNoBias(src, f, d);
    }
    static void unpackToFloat(const Projection &p, Floats &dst) {
        Halves tmp(p.input * p.output);
        p.unpack(tmp.data());
        dst.resize(tmp.size());
        for (size_t i = 0; i < tmp.size(); ++i) dst[i] = float(tmp[i]);
    }
    void cacheWeights() {
        unpackToFloat(qkv, fQkv);
        unpackToFloat(out, fOut);
        unpackToFloat(up, fUp);
        unpackToFloat(down, fDown);
        qkv.releaseQuantized();
        out.releaseQuantized();
        up.releaseQuantized();
        down.releaseQuantized();
    }
    void cacheHalfWeights() {
        hQkv.assign(qkv.input * qkv.output + bnnsPad, Half(0.f));
        qkv.unpack(hQkv.data());
        qkv.releaseQuantized();
        hOut.assign(out.input * out.output + bnnsPad, Half(0.f));
        out.unpack(hOut.data());
        out.releaseQuantized();
        hUp.assign(up.input * up.output + bnnsPad, Half(0.f));
        up.unpack(hUp.data());
        up.releaseQuantized();
        hDown.assign(down.input * down.output + bnnsPad, Half(0.f));
        down.unpack(hDown.data());
        down.releaseQuantized();
    }
    void attendFloat(const Tree &tree, Buffer &buf, size_t offset, Halves *savedKV, size_t keep) const {
#pragma clang fp reassociate(on)
        using VecF16 = Half __attribute__((ext_vector_type(16)));
        using VecF32 = float __attribute__((ext_vector_type(16)));
        const size_t n = tree.nodes.size(), m = n - offset, d = out.input;
        attnNorm.apply(m, buf.state.data(), buf.fa.data());
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasNoTrans,
                    int(m), int(3 * d), int(d), 1.0f,
                    buf.fa.data(), int(d), fQkv.data(), int(3 * d),
                    0.0f, buf.fb.data() + 3 * d * offset, int(3 * d));
#pragma clang diagnostic pop
        if (savedKV) {
            const size_t kept = std::min(keep, n);
            savedKV->reserve(2 * d * std::max(Prefix::limit, keep));
            if (savedKV->size() < 2 * d * kept) savedKV->resize(2 * d * kept);
            for (size_t i = 0; i < kept; i++) {
                float *kv = buf.fb.data() + (3 * i + 1) * d;
                Half *saved = savedKV->data() + 2 * i * d;
                if (i < offset) {
                    for (size_t j = 0; j < 2 * d; j += 16) {
                        VecF16 hv;
                        std::memcpy(&hv, saved + j, sizeof(hv));
                        VecF32 fv = __builtin_convertvector(hv, VecF32);
                        std::memcpy(kv + j, &fv, sizeof(fv));
                    }
                } else {
                    for (size_t j = 0; j < 2 * d; j += 16) {
                        VecF32 fv;
                        std::memcpy(&fv, kv + j, sizeof(fv));
                        VecF16 hv = __builtin_convertvector(fv, VecF16);
                        std::memcpy(saved + j, &hv, sizeof(hv));
                    }
                }
            }
        }
        for (size_t i = offset; i < n; i++) {
            size_t ancestor[192], k = 0;
            for (int64_t j = i; j >= 0 && k < 192; j = tree.parents[j]) ancestor[k++] = size_t(j);
            for (size_t h = 0; h < d; h += head) {
                const float *query = buf.fb.data() + i * 3 * d + h;
                VecF32 q0, q1, q2, q3, qb0, qb1, qb2, qb3;
                std::memcpy(&q0, query, sizeof(q0));
                std::memcpy(&q1, query + 16, sizeof(q1));
                std::memcpy(&q2, query + 32, sizeof(q2));
                std::memcpy(&q3, query + 48, sizeof(q3));
                std::memcpy(&qb0, qkv.bias.data() + h, sizeof(qb0));
                std::memcpy(&qb1, qkv.bias.data() + h + 16, sizeof(qb1));
                std::memcpy(&qb2, qkv.bias.data() + h + 32, sizeof(qb2));
                std::memcpy(&qb3, qkv.bias.data() + h + 48, sizeof(qb3));
                q0 += qb0; q1 += qb1; q2 += qb2; q3 += qb3;

                float logits[192];
                float maximum = -INFINITY;
                for (size_t p = 0; p < k; p++) {
                    const float *key = buf.fb.data() + ancestor[p] * 3 * d + d + h;
                    VecF32 k0, k1, k2, k3;
                    std::memcpy(&k0, key, sizeof(k0));
                    std::memcpy(&k1, key + 16, sizeof(k1));
                    std::memcpy(&k2, key + 32, sizeof(k2));
                    std::memcpy(&k3, key + 48, sizeof(k3));
                    VecF32 prod = q0 * k0 + q1 * k1 + q2 * k2 + q3 * k3;
                    auto s8 = prod.lo + prod.hi;
                    auto s4 = s8.lo + s8.hi;
                    auto s2 = s4.lo + s4.hi;
                    logits[p] = (s2.x + s2.y) * .125f;
                    maximum = std::max(maximum, logits[p]);
                }
                float total = 0.f;
                for (size_t p = 0; p < k; p++) {
                    logits[p] = std::exp(logits[p] - maximum);
                    total += logits[p];
                }
                const float invTotal = 1.f / total;
                VecF32 w0{}, w1{}, w2{}, w3{};
                for (size_t p = 0; p < k; p++) {
                    const float *v = buf.fb.data() + ancestor[p] * 3 * d + 2 * d + h;
                    const float prob = logits[p] * invTotal;
                    VecF32 v0, v1, v2, v3;
                    std::memcpy(&v0, v, sizeof(v0));
                    std::memcpy(&v1, v + 16, sizeof(v1));
                    std::memcpy(&v2, v + 32, sizeof(v2));
                    std::memcpy(&v3, v + 48, sizeof(v3));
                    w0 += prob * v0;
                    w1 += prob * v1;
                    w2 += prob * v2;
                    w3 += prob * v3;
                }
                VecF32 vb0, vb1, vb2, vb3;
                std::memcpy(&vb0, qkv.bias.data() + 2 * d + h, sizeof(vb0));
                std::memcpy(&vb1, qkv.bias.data() + 2 * d + h + 16, sizeof(vb1));
                std::memcpy(&vb2, qkv.bias.data() + 2 * d + h + 32, sizeof(vb2));
                std::memcpy(&vb3, qkv.bias.data() + 2 * d + h + 48, sizeof(vb3));
                w0 += vb0; w1 += vb1; w2 += vb2; w3 += vb3;
                float *outPtr = buf.fa.data() + (i - offset) * d + h;
                std::memcpy(outPtr, &w0, sizeof(w0));
                std::memcpy(outPtr + 16, &w1, sizeof(w1));
                std::memcpy(outPtr + 32, &w2, sizeof(w2));
                std::memcpy(outPtr + 48, &w3, sizeof(w3));
            }
        }
    }
    void attend(const Tree &tree, Buffer &buf, Half *qkvWeights, size_t offset, Halves *savedKV, size_t keep) {
#pragma clang fp reassociate(on)
        size_t n = tree.nodes.size(), d = out.input;
        attnNorm.apply(n - offset, buf.state.data(), buf.a.data());
        qkv.multiply(n - offset, buf.a.data(), qkvWeights, buf.b.data() + 3 * d * offset, buf);
        if (savedKV) {
            size_t kept = std::min(keep, n);
            savedKV->reserve(2 * d * std::max(Prefix::limit, keep));
            if (savedKV->size() < 2 * d * kept) savedKV->resize(2 * d * kept);
            for (size_t i = 0; i < kept; i++) {
                Half *kv = buf.b.data() + (3 * i + 1) * d;
                Half *saved = savedKV->data() + 2 * i * d;
                if (i < offset) std::copy_n(saved, 2 * d, kv);
                else std::copy_n(kv, 2 * d, saved);
            }
        }
        using VecF16 = Half __attribute__((ext_vector_type(16)));
        using VecF32 = float __attribute__((ext_vector_type(16)));
        for (size_t i = offset; i < n; i++) {
            size_t ancestor[192], k = 0;
            for (int64_t j = i; j >= 0 && k < 192; j = tree.parents[j]) ancestor[k++] = size_t(j);
            for (size_t h = 0; h < d; h += head) {
                const Half *query = buf.b.data() + i * 3 * d + h;
                VecF16 qh0, qh1, qh2, qh3;
                VecF32 qb0, qb1, qb2, qb3;
                std::memcpy(&qh0, query, sizeof(qh0));
                std::memcpy(&qh1, query + 16, sizeof(qh1));
                std::memcpy(&qh2, query + 32, sizeof(qh2));
                std::memcpy(&qh3, query + 48, sizeof(qh3));
                std::memcpy(&qb0, qkv.bias.data() + h, sizeof(qb0));
                std::memcpy(&qb1, qkv.bias.data() + h + 16, sizeof(qb1));
                std::memcpy(&qb2, qkv.bias.data() + h + 32, sizeof(qb2));
                std::memcpy(&qb3, qkv.bias.data() + h + 48, sizeof(qb3));
                const VecF32 q0 = __builtin_convertvector(qh0, VecF32) + qb0;
                const VecF32 q1 = __builtin_convertvector(qh1, VecF32) + qb1;
                const VecF32 q2 = __builtin_convertvector(qh2, VecF32) + qb2;
                const VecF32 q3 = __builtin_convertvector(qh3, VecF32) + qb3;

                float logits[192];
                float maximum = -INFINITY;
                for (size_t p = 0; p < k; p++) {
                    const Half *key = buf.b.data() + ancestor[p] * 3 * d + d + h;
                    VecF16 kh0, kh1, kh2, kh3;
                    std::memcpy(&kh0, key, sizeof(kh0));
                    std::memcpy(&kh1, key + 16, sizeof(kh1));
                    std::memcpy(&kh2, key + 32, sizeof(kh2));
                    std::memcpy(&kh3, key + 48, sizeof(kh3));
                    VecF32 prod = q0 * __builtin_convertvector(kh0, VecF32)
                                + q1 * __builtin_convertvector(kh1, VecF32)
                                + q2 * __builtin_convertvector(kh2, VecF32)
                                + q3 * __builtin_convertvector(kh3, VecF32);
                    auto s8 = prod.lo + prod.hi;
                    auto s4 = s8.lo + s8.hi;
                    auto s2 = s4.lo + s4.hi;
                    float dot = s2.x + s2.y;
                    logits[p] = dot * .125f;
                    maximum = std::max(maximum, logits[p]);
                }
                float total = 0.f;
                for (size_t p = 0; p < k; p++) {
                    logits[p] = std::exp(logits[p] - maximum);
                    total += logits[p];
                }
                const float invTotal = 1.f / total;
                VecF32 w0{}, w1{}, w2{}, w3{};
                for (size_t p = 0; p < k; p++) {
                    const Half *v = buf.b.data() + ancestor[p] * 3 * d + 2 * d + h;
                    const float prob = logits[p] * invTotal;
                    VecF16 vh0, vh1, vh2, vh3;
                    std::memcpy(&vh0, v, sizeof(vh0));
                    std::memcpy(&vh1, v + 16, sizeof(vh1));
                    std::memcpy(&vh2, v + 32, sizeof(vh2));
                    std::memcpy(&vh3, v + 48, sizeof(vh3));
                    w0 += prob * __builtin_convertvector(vh0, VecF32);
                    w1 += prob * __builtin_convertvector(vh1, VecF32);
                    w2 += prob * __builtin_convertvector(vh2, VecF32);
                    w3 += prob * __builtin_convertvector(vh3, VecF32);
                }
                VecF32 vb0, vb1, vb2, vb3;
                std::memcpy(&vb0, qkv.bias.data() + 2 * d + h, sizeof(vb0));
                std::memcpy(&vb1, qkv.bias.data() + 2 * d + h + 16, sizeof(vb1));
                std::memcpy(&vb2, qkv.bias.data() + 2 * d + h + 32, sizeof(vb2));
                std::memcpy(&vb3, qkv.bias.data() + 2 * d + h + 48, sizeof(vb3));
                VecF16 o0 = __builtin_convertvector(w0 + vb0, VecF16);
                VecF16 o1 = __builtin_convertvector(w1 + vb1, VecF16);
                VecF16 o2 = __builtin_convertvector(w2 + vb2, VecF16);
                VecF16 o3 = __builtin_convertvector(w3 + vb3, VecF16);
                Half *outPtr = buf.a.data() + (i - offset) * d + h;
                std::memcpy(outPtr, &o0, sizeof(o0));
                std::memcpy(outPtr + 16, &o1, sizeof(o1));
                std::memcpy(outPtr + 32, &o2, sizeof(o2));
                std::memcpy(outPtr + 48, &o3, sizeof(o3));
            }
        }
    }
    void apply(const Tree &tree, Buffer &buf, const Halves &gelu, Decode &job, const Layer *next,
               size_t offset, Halves *savedKV, size_t keep) {
        const size_t n = tree.nodes.size() - offset;
        if (!fQkv.empty()) {
            using VecF32 = float __attribute__((ext_vector_type(16)));
            const size_t d = out.output, f = up.output;
            attendFloat(tree, buf, offset, savedKV, keep);
            for (size_t i = 0; i < n; ++i) {
                float *st = buf.state.data() + i * d;
                for (size_t j = 0; j < d; j += 16) {
                    VecF32 sv, bv;
                    std::memcpy(&sv, st + j, sizeof(sv));
                    std::memcpy(&bv, out.bias.data() + j, sizeof(bv));
                    sv += bv;
                    std::memcpy(st + j, &sv, sizeof(sv));
                }
            }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasNoTrans,
                        int(n), int(d), int(d), 1.0f,
                        buf.fa.data(), int(d), fOut.data(), int(d),
                        1.0f, buf.state.data(), int(d));
            ffNorm.apply(n, buf.state.data(), buf.fa.data());
            cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasNoTrans,
                        int(n), int(f), int(d), 1.0f,
                        buf.fa.data(), int(d), fUp.data(), int(f),
                        0.0f, buf.fb.data(), int(f));
#pragma clang diagnostic pop
            const VecF32 c1 = VecF32(0.7978845608f), c2 = VecF32(0.044715f);
            const VecF32 halfV = VecF32(0.5f), oneV = VecF32(1.0f);
            const VecF32 loClamp = VecF32(-4.97f), hiClamp = VecF32(4.97f);
            const VecF32 n0 = VecF32(135135.f), n1 = VecF32(17325.f), n2 = VecF32(378.f);
            const VecF32 d0 = VecF32(135135.f), d1 = VecF32(62370.f), d2 = VecF32(3150.f), d3 = VecF32(28.f);
            for (size_t i = 0; i < n; ++i) {
                const float *xb = buf.fb.data() + i * f;
                float *xa = buf.fa.data() + i * f;
                for (size_t j = 0; j < f; j += 16) {
                    VecF32 xv, bv;
                    std::memcpy(&xv, xb + j, sizeof(xv));
                    std::memcpy(&bv, up.bias.data() + j, sizeof(bv));
                    xv += bv;
                    VecF32 z = c1 * (xv + c2 * xv * xv * xv);
                    z = __builtin_elementwise_max(loClamp, __builtin_elementwise_min(hiClamp, z));
                    VecF32 z2 = z * z;
                    VecF32 num = z * (n0 + z2 * (n1 + z2 * (n2 + z2)));
                    VecF32 den = d0 + z2 * (d1 + z2 * (d2 + d3 * z2));
                    VecF32 yv = halfV * xv * (oneV + num / den);
                    std::memcpy(xa + j, &yv, sizeof(yv));
                }
            }
            for (size_t i = 0; i < n; ++i) {
                float *st = buf.state.data() + i * d;
                for (size_t j = 0; j < d; j += 16) {
                    VecF32 sv, bv;
                    std::memcpy(&sv, st + j, sizeof(sv));
                    std::memcpy(&bv, down.bias.data() + j, sizeof(bv));
                    sv += bv;
                    std::memcpy(st + j, &sv, sizeof(sv));
                }
            }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasNoTrans,
                        int(n), int(d), int(f), 1.0f,
                        buf.fa.data(), int(f), fDown.data(), int(d),
                        1.0f, buf.state.data(), int(d));
#pragma clang diagnostic pop
            return;
        }
        if (!hQkv.empty()) {
            attend(tree, buf, hQkv.data(), offset, savedKV, keep);
            out.residual(n, buf.a.data(), hOut.data(), buf);
            ffNorm.apply(n, buf.state.data(), buf.a.data());
            up.multiply(n, buf.a.data(), hUp.data(), buf.b.data(), buf);
            for (size_t i = 0; i < n; i++) {
                const Half *src = buf.b.data() + i * up.output;
                Half *dst = buf.a.data() + i * up.output;
                for (size_t j = 0; j < up.output; j++) {
                    Half x = float(src[j]) + up.bias[j];
                    uint16_t index;
                    std::memcpy(&index, &x, sizeof(index));
                    dst[j] = gelu[index];
                }
            }
            down.residual(n, buf.a.data(), hDown.data(), buf);
            return;
        }
        job.begin(&out, buf.out.data(), &up, buf.up.data());
        attend(tree, buf, buf.qkv.data(), offset, savedKV, keep);
        job.join();
        job.begin(&down, buf.down.data(), next ? &next->qkv : nullptr, buf.qkv.data());
        out.residual(n, buf.a.data(), buf.out.data(), buf);
        ffNorm.apply(n, buf.state.data(), buf.a.data());
        up.multiply(n, buf.a.data(), buf.up.data(), buf.b.data(), buf);
        for (size_t i = 0; i < n; i++) {
            const Half *src = buf.b.data() + i * up.output;
            Half *dst = buf.a.data() + i * up.output;
            for (size_t j = 0; j < up.output; j++) {
                Half x = float(src[j]) + up.bias[j];
                uint16_t index;
                std::memcpy(&index, &x, sizeof(index));
                dst[j] = gelu[index];
            }
        }
        job.join();
        down.residual(n, buf.a.data(), buf.down.data(), buf);
    }
    void attendModern(const Tree &tree, Buffer &buf, Half *qkvWeights, const RopeTable &rope,
                      size_t offset, Halves *savedKV, size_t keep, size_t layerIdx = 0) const {
#pragma clang fp reassociate(on)
        using VecF16 = Half __attribute__((ext_vector_type(16)));
        using VecF32 = float __attribute__((ext_vector_type(16)));
        const size_t n = tree.nodes.size(), d = out.input;
        const size_t nHeads = d / modernHead;
        const size_t nKvHeads = nHeads / 4;
        const size_t kvDim = nKvHeads * modernHead;
        const size_t qkvRow = d + 2 * kvDim;
        const size_t kvStride = 2 * kvDim;

        attnNorm.apply(n - offset, buf.state.data(), buf.a.data());
        qkv.multiply(n - offset, buf.a.data(), qkvWeights, buf.b.data() + qkvRow * offset, buf);

        // First-layer Value Residual (QPCAUS09): record V_0 on layer 0 for new nodes [offset, n),
        // and blend V_l = (1 - alpha) * V_l + alpha * V_0 on layer l >= 1 BEFORE saving savedKV!
        if (!v0Mix.empty()) {
            if (layerIdx == 0) {
                for (size_t i = offset; i < n; ++i) {
                    const Half *vSrc = buf.b.data() + i * qkvRow + d + kvDim;
                    std::copy_n(vSrc, kvDim, buf.v0.data() + (i - offset) * kvDim);
                }
            } else {
                for (size_t i = offset; i < n; ++i) {
                    Half *vBase = buf.b.data() + i * qkvRow + d + kvDim;
                    const Half *v0Base = buf.v0.data() + (i - offset) * kvDim;
                    for (size_t kh = 0; kh < nKvHeads; ++kh) {
                        const float alpha = v0Mix[kh];
                        if (alpha == 0.f) continue;
                        const VecF32 wCur = VecF32(1.f - alpha), wV0 = VecF32(alpha);
                        Half *vp = vBase + kh * modernHead;
                        const Half *v0p = v0Base + kh * modernHead;
                        VecF16 vlo, vhi, v0lo, v0hi;
                        std::memcpy(&vlo, vp, sizeof(vlo));
                        std::memcpy(&vhi, vp + 16, sizeof(vhi));
                        std::memcpy(&v0lo, v0p, sizeof(v0lo));
                        std::memcpy(&v0hi, v0p + 16, sizeof(v0hi));
                        VecF16 mlo = __builtin_convertvector(wCur * __builtin_convertvector(vlo, VecF32) +
                                                             wV0 * __builtin_convertvector(v0lo, VecF32), VecF16);
                        VecF16 mhi = __builtin_convertvector(wCur * __builtin_convertvector(vhi, VecF32) +
                                                             wV0 * __builtin_convertvector(v0hi, VecF32), VecF16);
                        std::memcpy(vp, &mlo, sizeof(mlo));
                        std::memcpy(vp + 16, &mhi, sizeof(mhi));
                    }
                }
            }
        }

        // Apply kNorm + half-split RoPE in-place to newly computed keys so savedKV stores rotated K + V!
        for (size_t i = offset; i < n; ++i) {
            const size_t pos = std::min<size_t>(size_t(tree.positions[i]), modernPositions - 1);
            VecF32 cosV, sinV;
            std::memcpy(&cosV, rope.cos[pos], sizeof(cosV));
            std::memcpy(&sinV, rope.sin[pos], sizeof(sinV));
            Half *kBase = buf.b.data() + i * qkvRow + d;
            for (size_t kh = 0; kh < nKvHeads; ++kh) {
                Half *kp = kBase + kh * modernHead;
                VecF16 kh_lo, kh_hi;
                std::memcpy(&kh_lo, kp, sizeof(kh_lo));
                std::memcpy(&kh_hi, kp + 16, sizeof(kh_hi));
                VecF32 klo = __builtin_convertvector(kh_lo, VecF32);
                VecF32 khi = __builtin_convertvector(kh_hi, VecF32);
                kNorm.applyRms32(klo, khi);
                VecF32 rlo = klo * cosV - khi * sinV;
                VecF32 rhi = khi * cosV + klo * sinV;
                VecF16 olo = __builtin_convertvector(rlo, VecF16);
                VecF16 ohi = __builtin_convertvector(rhi, VecF16);
                std::memcpy(kp, &olo, sizeof(olo));
                std::memcpy(kp + 16, &ohi, sizeof(ohi));
            }
        }

        if (savedKV) {
            const size_t kept = std::min(keep, n);
            savedKV->reserve(kvStride * std::max(Prefix::limit, keep));
            if (savedKV->size() < kvStride * kept) savedKV->resize(kvStride * kept);
            for (size_t i = 0; i < kept; ++i) {
                Half *kv = buf.b.data() + i * qkvRow + d;
                Half *saved = savedKV->data() + i * kvStride;
                if (i < offset) std::copy_n(saved, kvStride, kv);
                else std::copy_n(kv, kvStride, saved);
            }
        }

        constexpr float attnScale = 0.1767766953f; // 1.0 / sqrt(32)
        for (size_t i = offset; i < n; ++i) {
            size_t ancestor[192], k = 0;
            for (int64_t j = i; j >= 0 && k < 192; j = tree.parents[j]) ancestor[k++] = size_t(j);
            const size_t pos = std::min<size_t>(size_t(tree.positions[i]), modernPositions - 1);
            VecF32 cosV, sinV;
            std::memcpy(&cosV, rope.cos[pos], sizeof(cosV));
            std::memcpy(&sinV, rope.sin[pos], sizeof(sinV));

            for (size_t qh = 0; qh < nHeads; ++qh) {
                const size_t kvh = qh >> 2; // GQA 4:1 (heads 0..3 -> kv 0, heads 4..7 -> kv 1)
                const Half *query = buf.b.data() + i * qkvRow + qh * modernHead;
                VecF16 qh_lo, qh_hi;
                std::memcpy(&qh_lo, query, sizeof(qh_lo));
                std::memcpy(&qh_hi, query + 16, sizeof(qh_hi));
                VecF32 qlo = __builtin_convertvector(qh_lo, VecF32);
                VecF32 qhi = __builtin_convertvector(qh_hi, VecF32);
                qNorm.applyRms32(qlo, qhi);
                VecF32 rlo = (qlo * cosV - qhi * sinV) * attnScale;
                VecF32 rhi = (qhi * cosV + qlo * sinV) * attnScale;

                float logits[192];
                float maximum = -INFINITY;
                for (size_t p = 0; p < k; ++p) {
                    const Half *key = buf.b.data() + ancestor[p] * qkvRow + d + kvh * modernHead;
                    VecF16 kh_lo, kh_hi;
                    std::memcpy(&kh_lo, key, sizeof(kh_lo));
                    std::memcpy(&kh_hi, key + 16, sizeof(kh_hi));
                    VecF32 prod = rlo * __builtin_convertvector(kh_lo, VecF32)
                                + rhi * __builtin_convertvector(kh_hi, VecF32);
                    auto s8 = prod.lo + prod.hi;
                    auto s4 = s8.lo + s8.hi;
                    auto s2 = s4.lo + s4.hi;
                    logits[p] = s2.x + s2.y;
                    maximum = std::max(maximum, logits[p]);
                }
                float total = 0.f;
                for (size_t p = 0; p < k; ++p) {
                    logits[p] = std::exp(logits[p] - maximum);
                    total += logits[p];
                }
                const float invTotal = 1.f / total;
                VecF32 wlo{}, whi{};
                for (size_t p = 0; p < k; ++p) {
                    const Half *v = buf.b.data() + ancestor[p] * qkvRow + d + kvDim + kvh * modernHead;
                    const float prob = logits[p] * invTotal;
                    VecF16 vh_lo, vh_hi;
                    std::memcpy(&vh_lo, v, sizeof(vh_lo));
                    std::memcpy(&vh_hi, v + 16, sizeof(vh_hi));
                    wlo += prob * __builtin_convertvector(vh_lo, VecF32);
                    whi += prob * __builtin_convertvector(vh_hi, VecF32);
                }
                if (!headGate.empty()) {
                    const VecF32 g = VecF32(headGate[qh]);
                    wlo *= g;
                    whi *= g;
                }
                VecF16 olo = __builtin_convertvector(wlo, VecF16);
                VecF16 ohi = __builtin_convertvector(whi, VecF16);
                Half *outPtr = buf.a.data() + (i - offset) * d + qh * modernHead;
                std::memcpy(outPtr, &olo, sizeof(olo));
                std::memcpy(outPtr + 16, &ohi, sizeof(ohi));
            }
        }
    }
    static inline void applySwiGluSimd(const Half *bRow, Half *dstRow, size_t n, size_t f) {
        using VecF16 = Half __attribute__((ext_vector_type(16)));
        using VecF32 = float __attribute__((ext_vector_type(16)));
        using VecI32 = int32_t __attribute__((ext_vector_type(16)));
        const VecF32 loClamp = VecF32(-87.3f), hiClamp = VecF32(87.3f);
        const VecF32 log2e = VecF32(1.44269504089f);
        const VecF32 ln2Hi = VecF32(0.69314575195f), ln2Lo = VecF32(1.42860676533e-6f);
        const VecF32 c1 = VecF32(1.0f), c2 = VecF32(0.5f), c3 = VecF32(0.16666667163f);
        const VecF32 c4 = VecF32(0.04166666791f), c5 = VecF32(0.00833333377f);
        for (size_t i = 0; i < n; ++i) {
            const Half *gateSrc = bRow + i * 2 * f;
            const Half *upSrc = gateSrc + f;
            Half *dst = dstRow + i * f;
            size_t j = 0;
            for (; j + 16 <= f; j += 16) {
                VecF16 gh, uh;
                std::memcpy(&gh, gateSrc + j, sizeof(gh));
                std::memcpy(&uh, upSrc + j, sizeof(uh));
                VecF32 g = __builtin_convertvector(gh, VecF32);
                VecF32 u = __builtin_convertvector(uh, VecF32);
                VecF32 z = __builtin_elementwise_max(loClamp, __builtin_elementwise_min(hiClamp, -g));
                VecF32 kf = __builtin_elementwise_rint(z * log2e);
                VecF32 r = (z - kf * ln2Hi) - kf * ln2Lo;
                VecF32 p = c1 + r * (c1 + r * (c2 + r * (c3 + r * (c4 + r * c5))));
                VecI32 ki = __builtin_convertvector(kf, VecI32);
                VecI32 bits = (ki + VecI32(127)) << 23;
                VecF32 scale;
                std::memcpy(&scale, &bits, sizeof(scale));
                VecF32 expNeg = p * scale;
                VecF16 out = __builtin_convertvector((g / (c1 + expNeg)) * u, VecF16);
                std::memcpy(dst + j, &out, sizeof(out));
            }
            for (; j < f; ++j) {
                float gv = float(gateSrc[j]);
                float sig = 1.0f / (1.0f + std::exp(-gv));
                dst[j] = Half(gv * sig * float(upSrc[j]));
            }
        }
    }
    void applyModern(const Tree &tree, Buffer &buf, const Floats &silu, const RopeTable &rope,
                     Decode &job, const Layer *next, size_t offset, Halves *savedKV, size_t keep,
                     size_t layerIdx = 0) {
        (void)silu;
        const size_t n = tree.nodes.size() - offset;
        const size_t f = down.input;
        if (!hQkv.empty()) {
            attendModern(tree, buf, hQkv.data(), rope, offset, savedKV, keep, layerIdx);
            out.residualNoBias(n, buf.a.data(), hOut.data(), buf);
            ffNorm.apply(n, buf.state.data(), buf.a.data());
            up.multiply(n, buf.a.data(), hUp.data(), buf.b.data(), buf);
            applySwiGluSimd(buf.b.data(), buf.a.data(), n, f);
            down.residualNoBias(n, buf.a.data(), hDown.data(), buf);
            return;
        }
        job.begin(&out, buf.out.data(), &up, buf.up.data());
        attendModern(tree, buf, buf.qkv.data(), rope, offset, savedKV, keep, layerIdx);
        job.join();
        job.begin(&down, buf.down.data(), next ? &next->qkv : nullptr, buf.qkv.data());
        out.residualNoBias(n, buf.a.data(), buf.out.data(), buf);
        ffNorm.apply(n, buf.state.data(), buf.a.data());
        up.multiply(n, buf.a.data(), buf.up.data(), buf.b.data(), buf);
        applySwiGluSimd(buf.b.data(), buf.a.data(), n, f);
        job.join();
        down.residualNoBias(n, buf.a.data(), buf.down.data(), buf);
    }
};

struct Model {
    std::array<int64_t, 65536> ids;
    std::array<unichar, baseVocab> idToChar{};
    size_t d = 0, f = 0, vocabSize = baseVocab, posSize = basePositions;
    size_t numLayers = layers, contextLimit = context, kvStride = 0;
    std::vector<int8_t> tokens;
    Packed4 packed;
    bool four = false, mix4 = false, int8v2 = false, joint = false, modern = false;
    Floats scales, pos, bias, embSkip, silu;
    RopeTable rope{};
    float maxHanziBias = 0.f;
    Norm finalNorm;
    std::array<Layer, maxLayers> blocks;
    Halves gelu, hanziHalf, embHalf;
    Buffer temp;
    Prefix *prefix = nullptr;
    Decode::Clock::time_point resume{};

    explicit Model(NSData *bytes) {
        ids.fill(1);
        Reader src(bytes);
        char name[8];
        uint32_t config[6];
        src.get(name, sizeof(name));
        src.get(config, sizeof(config));
        d = config[0];
        f = config[1];
        posSize = config[3];
        vocabSize = config[4];

        const bool v1_8 = !std::memcmp(name, "QPCAUS01", 8);
        const bool v1_4 = !std::memcmp(name, "QPCAUS04", 8);
        const bool v2_8 = !std::memcmp(name, "QPCAUS02", 8);
        const bool v2_4 = !std::memcmp(name, "QPCAUS05", 8);
        const bool v6_8 = !std::memcmp(name, "QPCAUS06", 8);
        const bool v7_8 = !std::memcmp(name, "QPCAUS07", 8);
        const bool v8_4 = !std::memcmp(name, "QPCAUS08", 8);
        const bool v9_4 = !std::memcmp(name, "QPCAUS09", 8);
        const bool v10_8 = !std::memcmp(name, "QPCAUS10", 8);
        if (!(v1_8 || v1_4 || v2_8 || v2_4 || v6_8 || v7_8 || v8_4 || v9_4 || v10_8))
            throw std::runtime_error("Unknown QingPin weight magic");
        src.four = four = (v1_4 || v2_4 || v8_4);
        mix4 = v9_4;
        int8v2 = v10_8;
        joint = (v2_8 || v2_4);
        modern = (v6_8 || v7_8 || v8_4 || v9_4 || v10_8);

        if (modern) {
            numLayers = config[2];
            contextLimit = modernContext;
            const size_t nKvHeads = (d / modernHead) / 4;
            kvStride = 2 * nKvHeads * modernHead;
            if (v6_8) {
                if (d != 256 || f != 560 || numLayers != modernLayers ||
                    posSize != modernPositions || vocabSize != baseVocab || config[5] != modernContext)
                    throw std::runtime_error("Invalid QPCAUS06 modern 8M dimensions");
                scales = src.numbers(vocabSize);
                tokens.resize(vocabSize * d);
                src.get(tokens.data(), tokens.size());
            } else if (v9_4 || v10_8) {
                const size_t align = v9_4 ? group : 16;
                if (d != 256 || f < 256 || f > 2048 || (f % align) != 0 ||
                    numLayers < 4 || numLayers > maxLayers ||
                    posSize != modernPositions || vocabSize != baseVocab || config[5] != modernContext)
                    throw std::runtime_error("Invalid QPCAUS09/10 modern dimensions");
                scales = src.numbers(vocabSize);
                tokens.resize(vocabSize * d);
                src.get(tokens.data(), tokens.size());
            } else {
                uint32_t embRank32 = 0;
                src.get(&embRank32, sizeof(embRank32));
                const size_t embRank = size_t(embRank32);
                const bool fullRankInt4 = (v8_4 && embRank == 0);
                if (!((d == 256 || d == 384) && f >= 256 && f <= 2048 && (f & 15) == 0) ||
                    numLayers < 4 || numLayers > maxLayers || (!fullRankInt4 && (embRank < 32 || embRank > d)) ||
                    posSize != modernPositions || vocabSize != baseVocab || config[5] != modernContext)
                    throw std::runtime_error("Invalid QPCAUS07/08 modern dimensions");
                if (v8_4 && ((d % group) != 0 || (f % group) != 0))
                    throw std::runtime_error("Invalid QPCAUS08 INT4 group dimensions");
                if (fullRankInt4) {
                    packed = src.read4(vocabSize * d);
                    embHalf.resize(vocabSize * d);
                    for (size_t idx = 0; idx < vocabSize * d; ++idx)
                        embHalf[idx] = Half(packed.value(idx));
                    packed = {};
                } else {
                    if (@available(macOS 15.0, iOS 18.0, *)) {
                        BLASSetThreading(BLAS_THREADING_SINGLE_THREADED);
                    }
                    Floats uScales = src.numbers(vocabSize);
                    for (float s : uScales)
                        if (!(s > 0.f && s < 512.f)) throw std::runtime_error("Invalid emb_u scale");
                    std::vector<int8_t> uCodes(vocabSize * embRank);
                    src.get(uCodes.data(), uCodes.size());
                    Floats embV = src.numbers(embRank * d);
                    embHalf.resize(vocabSize * d);
                    constexpr size_t kTile = 512;
                    Floats uTile(kTile * embRank);
                    Floats eTile(kTile * d);
                    using VecF32 = float __attribute__((ext_vector_type(16)));
                    using VecF16 = Half __attribute__((ext_vector_type(16)));
                    for (size_t base = 0; base < vocabSize; base += kTile) {
                        const size_t rows = std::min(kTile, vocabSize - base);
                        for (size_t r0 = 0; r0 < rows; ++r0) {
                            const size_t tok = base + r0;
                            const float sc = uScales[tok];
                            const int8_t *ur = uCodes.data() + tok * embRank;
                            float *uf = uTile.data() + r0 * embRank;
                            for (size_t r = 0; r < embRank; ++r) uf[r] = float(ur[r]) * sc;
                        }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
                        cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasNoTrans,
                                    int(rows), int(d), int(embRank), 1.0f,
                                    uTile.data(), int(embRank), embV.data(), int(d),
                                    0.0f, eTile.data(), int(d));
#pragma clang diagnostic pop
                        const size_t elems = rows * d;
                        Half *dst = embHalf.data() + base * d;
                        size_t idx = 0;
                        for (; idx + 16 <= elems; idx += 16) {
                            VecF32 fv;
                            std::memcpy(&fv, eTile.data() + idx, sizeof(fv));
                            VecF16 hv = __builtin_convertvector(fv, VecF16);
                            std::memcpy(dst + idx, &hv, sizeof(hv));
                        }
                        for (; idx < elems; ++idx) dst[idx] = Half(eTile[idx]);
                    }
                }
            }
            bias = src.numbers(vocabSize);
            if (v9_4 || v10_8) {
                embSkip = src.numbers(d);
                if (v9_4) src.four = true;
            }
            for (size_t l = 0; l < numLayers; ++l) blocks[l].readModern(src, d, f, v9_4 || v10_8);
            finalNorm.readRms(src, d);
            if (src.left) throw std::runtime_error("Unexpected trailing bytes in QPCAUS06/07/08/09/10");
            for (size_t l = 0; l < numLayers; ++l) blocks[l].cacheHalfWeights();
            for (size_t j = 0; j < 16; ++j) {
                const float invFreq = 1.0f / std::pow(10000.0f, float(j) / 32.0f);
                for (size_t p = 0; p < modernPositions; ++p) {
                    rope.cos[p][j] = std::cos(float(p) * invFreq);
                    rope.sin[p][j] = std::sin(float(p) * invFreq);
                }
            }
            return;
        }

        numLayers = layers;
        contextLimit = context;
        kvStride = 2 * d;
        if (!((d == 256 && f == 1024) || (d == 384 && f == 1664)) || config[2] != layers || config[5] != context)
            throw std::runtime_error("Unsupported QingPin dimensions");
        if (!joint && (posSize != basePositions || vocabSize != baseVocab))
            throw std::runtime_error("Invalid v1 QingPin format");
        if (joint && (posSize != jointPositions || vocabSize != jointVocab))
            throw std::runtime_error("Invalid v2 Joint QingPin format");

        if (four) {
            packed = src.read4(vocabSize * d);
        } else {
            scales = src.numbers(vocabSize);
            tokens.resize(vocabSize * d);
            src.get(tokens.data(), tokens.size());
        }
        pos = src.numbers(posSize * d);
        bias = src.numbers(vocabSize);
        for (size_t l = 0; l < numLayers; ++l) blocks[l].read(src, d, f);
        finalNorm.read(src, d);
        if (src.left) throw std::runtime_error("Unexpected trailing bytes");
        if (!joint && !four && d == 256) {
            for (size_t l = 0; l < numLayers; ++l) blocks[l].cacheHalfWeights();
        } else {
            temp.qkv.assign(3 * d * d + bnnsPad, Half(0.f));
            temp.out.assign(d * d + bnnsPad, Half(0.f));
            temp.up.assign(d * f + bnnsPad, Half(0.f));
            temp.down.assign(f * d + bnnsPad, Half(0.f));
        }
        gelu.resize(65536);
        for (size_t i = 0; i < gelu.size(); i++) {
            uint16_t bits = i;
            Half x;
            std::memcpy(&x, &bits, sizeof(bits));
            float v = x;
            gelu[i] = std::isfinite(v) ? .5f * v * (1.f + std::erf(v * .7071067812f)) : v;
        }
        if (joint) {
            // Critical: prevent Accelerate BLAS from spawning GCD worker threads on small n=1..64 matmuls!
            if (@available(macOS 15.0, iOS 18.0, *)) {
                BLASSetThreading(BLAS_THREADING_SINGLE_THREADED);
            }
            for (size_t l = 0; l < numLayers; ++l) blocks[l].cacheWeights();
            maxHanziBias = -1e30f;
            for (size_t tok = 4; tok < beamVocab; ++tok)
                maxHanziBias = std::max(maxHanziBias, bias[tok]);
            // Pre-unpack row-major [vocabSize, d] FP16 embeddings for O(1) NEON tokenScore & lookup,
            // and pre-transpose [beamVocab, d] -> [d, beamVocab] FP16 for fast beam BNNSMatMul.
            embHalf.resize(vocabSize * d);
            hanziHalf.assign(d * beamVocab + bnnsPad, Half(0.f));
            if (four) {
                for (size_t tok = 0; tok < vocabSize; ++tok) {
                    for (size_t k = 0; k < d; ++k) {
                        Half val = Half(packed.value(tok * d + k));
                        embHalf[tok * d + k] = val;
                        if (tok < beamVocab) hanziHalf[k * beamVocab + tok] = val;
                    }
                }
                packed = {};
            } else {
                for (size_t tok = 0; tok < vocabSize; ++tok) {
                    const float sc = scales[tok];
                    const int8_t *row = tokens.data() + tok * d;
                    for (size_t k = 0; k < d; ++k) {
                        Half val = Half(float(row[k]) * sc);
                        embHalf[tok * d + k] = val;
                        if (tok < beamVocab) hanziHalf[k * beamVocab + tok] = val;
                    }
                }
                std::vector<int8_t>().swap(tokens);
                Floats().swap(scales);
            }
        }
    }

    float tokenScore(size_t node, size_t token) const {
#pragma clang fp reassociate(on)
        const float *h = temp.attention.data() + node * d;
        float logit = 0.f;
        if (!embHalf.empty()) {
            using VecF16 = Half __attribute__((ext_vector_type(16)));
            using VecF32 = float __attribute__((ext_vector_type(16)));
            const Half *e = embHalf.data() + token * d;
            VecF32 acc{};
            for (size_t k = 0; k < d; k += 16) {
                VecF32 hv;
                VecF16 eh;
                std::memcpy(&hv, h + k, sizeof(hv));
                std::memcpy(&eh, e + k, sizeof(eh));
                acc += hv * __builtin_convertvector(eh, VecF32);
            }
            auto s8 = acc.lo + acc.hi;
            auto s4 = s8.lo + s8.hi;
            auto s2 = s4.lo + s4.hi;
            logit = s2.x + s2.y;
            return logit + bias[token] - 12.f;
        }
        if (four) {
            for (size_t k = 0; k < d; k++) logit += h[k] * packed.value(token * d + k);
        } else if ((d & 15) == 0) {
            using Signed16 = int8_t __attribute__((ext_vector_type(16)));
            using VecF32 = float __attribute__((ext_vector_type(16)));
            const int8_t *emb = tokens.data() + token * d;
            VecF32 acc{};
            for (size_t k = 0; k < d; k += 16) {
                VecF32 hv;
                Signed16 qv;
                std::memcpy(&hv, h + k, sizeof(hv));
                std::memcpy(&qv, emb + k, sizeof(qv));
                acc += hv * __builtin_convertvector(qv, VecF32);
            }
            auto s8 = acc.lo + acc.hi;
            auto s4 = s8.lo + s8.hi;
            auto s2 = s4.lo + s4.hi;
            logit = (s2.x + s2.y) * scales[token];
        } else {
            const int8_t *emb = tokens.data() + token * d;
            for (size_t k = 0; k < d; k++) logit += h[k] * emb[k];
            logit *= scales[token];
        }
        return logit + bias[token] - 12.f;
    }

    // Batch top-6016 vocabulary [rows, d] x [d, beamVocab] FP16 matmul for beam generation.
    void projectVocab(size_t startNode, size_t rows) {
        const size_t inElems = rows * d;
        const size_t outElems = rows * beamVocab;
        temp.beamIn.resize(inElems + bnnsPad);
        temp.beamOut.resize(outElems + bnnsPad);
        std::memset(temp.beamIn.data() + inElems, 0, bnnsPad * sizeof(Half));
        std::memset(temp.beamOut.data() + outElems, 0, bnnsPad * sizeof(Half));
        const float *src = temp.attention.data() + startNode * d;
        for (size_t i = 0; i < rows * d; ++i) temp.beamIn[i] = Half(src[i]);
        Projection::multiplyHalf(rows, d, beamVocab, temp.beamIn.data(), hanziHalf.data(), temp.beamOut.data(), temp);
    }

    NSArray *scores(NSArray<NSString *> *words, NSString *ctx, NSString *key = nil, bool includeEos = false) {
        Tree tree;
        const bool useEos = joint ? includeEos : (includeEos && v1EosBeta() > 0.0);
        if (!tree.packJoint(words, ctx, contextLimit, joint ? key : nil, ids, useEos)) return @[];
        return scores(tree);
    }

    bool scoresWithParts(NSArray<NSString *> *words, NSString *ctx, bool includeEos,
                         Floats &outComb, Floats &outCharAvg, Floats &outEos) {
        Tree tree;
        const double v1Beta = (!joint && includeEos) ? v1EosBeta() : 0.0;
        const bool useEos = (!joint && v1Beta > 0.0);
        if (!tree.packJoint(words, ctx, contextLimit, nil, ids, useEos)) return false;
        const size_t n = tree.nodes.size();
        if (prefix && prefix->abandoned.load(std::memory_order_relaxed)) return false;
        const size_t offset = prefix ? prefix->shared(tree) : 0;
        temp.reserve(n, d, f);
        if (offset) std::copy_n(prefix->hidden.begin(), offset * d, temp.attention.begin());
        if (offset < n) {
            if (prefix) prefix->count = 0;
            if (!update(tree, offset)) return false;
            if (prefix) prefix->remember(tree, temp.attention, d);
        }
        outComb.resize(size_t(tree.batch));
        outCharAvg.resize(size_t(tree.batch));
        outEos.resize(size_t(tree.batch));
        for (int64_t i = 0; i < tree.batch; ++i) {
            if (useEos && tree.lengths[i] >= 2) {
                const int64_t charLen = tree.lengths[i] - 1;
                float charSum = 0.f;
                for (int64_t j = 0; j < charLen; ++j) {
                    auto cell = i * tree.width + j;
                    charSum += tokenScore(tree.steps[cell], tree.choices[cell]);
                }
                auto eosCell = i * tree.width + charLen;
                float eosSc = tokenScore(tree.steps[eosCell], tree.choices[eosCell]);
                if (!std::isfinite(charSum) || !std::isfinite(eosSc)) return false;
                outCharAvg[size_t(i)] = charSum / float(charLen);
                outEos[size_t(i)] = eosSc;
                outComb[size_t(i)] = float((double(charSum) + v1Beta * double(eosSc)) / (double(charLen) + v1Beta));
            } else {
                float sum = 0.f;
                for (int64_t j = 0; j < tree.lengths[i]; ++j) {
                    auto cell = i * tree.width + j;
                    sum += tokenScore(tree.steps[cell], tree.choices[cell]);
                }
                if (!std::isfinite(sum)) return false;
                float avg = sum / float(std::max<int64_t>(1, tree.lengths[i]));
                outCharAvg[size_t(i)] = avg;
                outEos[size_t(i)] = -2.2f;
                outComb[size_t(i)] = avg;
            }
        }
        return true;
    }

    NSArray *scores(const Tree &tree) {
#pragma clang fp reassociate(on)
        const size_t n = tree.nodes.size();
        if (prefix && prefix->abandoned.load(std::memory_order_relaxed)) return @[];
        const size_t offset = prefix ? prefix->shared(tree) : 0;
        temp.reserve(n, d, f);
        if (offset) std::copy_n(prefix->hidden.begin(), offset * d, temp.attention.begin());
        if (offset < n) {
            if (prefix) prefix->count = 0;
            if (!update(tree, offset)) return @[];
            if (prefix) prefix->remember(tree, temp.attention, d);
        }
        return scoreTokens(tree);
    }

    bool update(const Tree &tree, size_t offset, std::array<Halves, maxLayers> *search = nullptr,
                [[maybe_unused]] bool preparedRoot = false) {
#if TARGET_OS_OSX
        if (modern && prefix && (search || tree.nodes.size() <= Prefix::limit)) {
            if (prefix->abandoned.load(std::memory_order_relaxed)) return false;
            return prefix->rows.update(tree, offset, d, kvStride, numLayers, temp.attention,
                                       search ? *search : prefix->kv,
                                       [&](const Tree &batch, size_t start) { return updateRows(batch, start, search); }, preparedRoot);
        }
#endif
        return updateRows(tree, offset, search);
    }

    bool updateRows(const Tree &tree, size_t offset, std::array<Halves, maxLayers> *search) {
#pragma clang fp reassociate(on)
        static thread_local bool blasSingle = false;
        if (!blasSingle) {
            if (@available(macOS 15.0, iOS 18.0, *)) {
                BLASSetThreading(BLAS_THREADING_SINGLE_THREADED);
            }
            blasSingle = true;
        }
        const size_t n = tree.nodes.size();
        for (size_t i = offset; i < n; i++) {
            auto tok = tree.nodes[i];
            if (modern) {
                if (!embHalf.empty()) {
                    using VecF16 = Half __attribute__((ext_vector_type(16)));
                    using VecF32 = float __attribute__((ext_vector_type(16)));
                    const Half *srcRow = embHalf.data() + tok * d;
                    float *dstRow = temp.state.data() + (i - offset) * d;
                    for (size_t j = 0; j < d; j += 16) {
                        VecF16 eh;
                        std::memcpy(&eh, srcRow + j, sizeof(eh));
                        VecF32 fv = __builtin_convertvector(eh, VecF32);
                        std::memcpy(dstRow + j, &fv, sizeof(fv));
                    }
                    continue;
                }
                using Signed16 = int8_t __attribute__((ext_vector_type(16)));
                using VecF32 = float __attribute__((ext_vector_type(16)));
                const VecF32 vscale = VecF32(scales[tok]);
                const int8_t *srcRow = tokens.data() + tok * d;
                float *dstRow = temp.state.data() + (i - offset) * d;
                for (size_t j = 0; j < d; j += 16) {
                    Signed16 qv;
                    std::memcpy(&qv, srcRow + j, sizeof(qv));
                    VecF32 fv = __builtin_convertvector(qv, VecF32) * vscale;
                    std::memcpy(dstRow + j, &fv, sizeof(fv));
                }
                continue;
            }
            auto position = std::min(size_t(tree.positions[i]), posSize - 1);
            if (!embHalf.empty()) {
                const Half *e = embHalf.data() + tok * d;
                for (size_t j = 0; j < d; j++)
                    temp.state[(i - offset) * d + j] = float(e[j]) + pos[position * d + j];
            } else if (four) {
                for (size_t j = 0; j < d; j++)
                    temp.state[(i - offset) * d + j] = packed.value(tok * d + j) + pos[position * d + j];
            } else {
                const float scale = scales[tok];
                for (size_t j = 0; j < d; j++)
                    temp.state[(i - offset) * d + j] = tokens[tok * d + j] * scale + pos[position * d + j];
            }
        }
        if (!embSkip.empty()) {
            std::copy_n(temp.state.data(), (n - offset) * d, temp.state0.data());
        }
        const bool cached = !blocks.front().fQkv.empty() || !blocks.front().hQkv.empty();
        Decode job(resume);
        if (cached) job.pending = nullptr;
        else blocks.front().qkv.unpack(temp.qkv.data());
        for (size_t i = 0; i < numLayers; i++) {
            if (prefix && prefix->abandoned.load(std::memory_order_relaxed)) return false;
            auto *cache = search ? search : (prefix ? &prefix->kv : nullptr);
            const Layer *nxt = (i + 1 < numLayers) ? &blocks[i + 1] : nullptr;
            if (modern) {
                blocks[i].applyModern(tree, temp, silu, rope, job, nxt,
                                      offset, cache ? &(*cache)[i] : nullptr, search ? n : Prefix::limit, i);
            } else {
                blocks[i].apply(tree, temp, gelu, job, nxt,
                                offset, cache ? &(*cache)[i] : nullptr, search ? n : Prefix::limit);
            }
        }
        if (!embSkip.empty()) {
            using VecF32 = float __attribute__((ext_vector_type(16)));
            const size_t rows = n - offset;
            for (size_t r = 0; r < rows; ++r) {
                float *st = temp.state.data() + r * d;
                const float *s0 = temp.state0.data() + r * d;
                for (size_t j = 0; j < d; j += 16) {
                    VecF32 sv, v0, gv;
                    std::memcpy(&sv, st + j, sizeof(sv));
                    std::memcpy(&v0, s0 + j, sizeof(v0));
                    std::memcpy(&gv, embSkip.data() + j, sizeof(gv));
                    sv += gv * v0;
                    std::memcpy(st + j, &sv, sizeof(sv));
                }
            }
        }
        finalNorm.apply(n - offset, temp.state.data(), temp.attention.data() + offset * d);
        return true;
    }

    NSArray *scoreTokens(const Tree &tree) const {
#pragma clang fp reassociate(on)
        NSMutableArray *result = [NSMutableArray arrayWithCapacity:tree.batch];
        const double v1Beta = (!joint && tree.eosScored) ? v1EosBeta() : 0.0;
        for (int64_t i = 0; i < tree.batch; i++) {
            if (!joint && tree.eosScored && tree.lengths[i] >= 2) {
                const int64_t charLen = tree.lengths[i] - 1;
                float charSum = 0.f;
                for (int64_t j = 0; j < charLen; j++) {
                    auto cell = i * tree.width + j;
                    charSum += tokenScore(tree.steps[cell], tree.choices[cell]);
                }
                auto eosCell = i * tree.width + charLen;
                float eosSc = tokenScore(tree.steps[eosCell], tree.choices[eosCell]);
                if (!std::isfinite(charSum) || !std::isfinite(eosSc)) return @[];
                [result addObject:@((double(charSum) + v1Beta * double(eosSc)) / (double(charLen) + v1Beta))];
                continue;
            }
            float sum = 0.f;
            for (int64_t j = 0; j < tree.lengths[i]; j++) {
                auto cell = i * tree.width + j;
                sum += tokenScore(tree.steps[cell], tree.choices[cell]);
            }
            if (!std::isfinite(sum)) return @[];
            double denom = tree.eosScored
                               ? std::pow(double(tree.lengths[i]), eosLengthAlpha)
                               : double(tree.lengths[i]);
            [result addObject:@(double(sum) / denom)];
        }
        return result;
    }
};
} // namespace qp_native

@interface QPNativeRank : NSObject
- (instancetype)initWithFolder:(NSString *)folder;
- (NSArray<NSNumber *> *)scores:(NSArray<NSString *> *)words context:(NSString *)ctx;
- (NSArray<NSNumber *> *)scores:(NSArray<NSString *> *)words context:(NSString *)ctx key:(NSString *)key includeEos:(BOOL)includeEos;
- (NSArray<NSNumber *> *)scores:(NSArray<NSString *> *)words context:(NSString *)ctx tree:(const CandidateTree *)tree;
@property(nonatomic, readonly) qp_native::Model *network;
@property(nonatomic, readonly) NSData *pairs;
@property(nonatomic, readonly) NSMutableDictionary<NSString *, NSData *> *syllableCache;
@end

@implementation QPNativeRank {
    std::unique_ptr<qp_native::Model> _runner;
}
- (instancetype)initWithFolder:(NSString *)folder {
    if (!(self = [super init])) return nil;
    auto data = [&](NSString *name) {
        return [NSData dataWithContentsOfFile:[folder stringByAppendingPathComponent:name]
                                      options:NSDataReadingMappedAlways error:nil];
    };
    auto json = [](NSData *file) -> NSDictionary * {
        id obj = file ? [NSJSONSerialization JSONObjectWithData:file options:0 error:nil] : nil;
        return [obj isKindOfClass:NSDictionary.class] ? obj : nil;
    };
    NSDictionary *meta = json(data(@"model.json"));
    NSData *vocab = data(@"vocab.json"), *weights = data(@"lm.qpc");
    const BOOL isV1 = [meta[@"format"] isEqual:@"qingpin-native-v1"] && [meta[@"version"] isEqual:@1];
    const BOOL isV2 = [meta[@"format"] isEqual:@"qingpin-joint-v2"] && [meta[@"version"] isEqual:@2];
#if TARGET_OS_IOS
    // iOS app/extension bundles are kernel-verified immutable APFS signed containers;
    // skip 9 MB full-file SHA-256 scans on every extension cold-start while validating structure & size.
    const BOOL hashesValid = (weights.length > 64 && vocab.length > 64 &&
                              [meta[@"graph"] isKindOfClass:NSString.class] &&
                              [meta[@"vocabulary"] isKindOfClass:NSString.class]);
#else
    const BOOL hashesValid = [meta[@"graph"] isEqual:qp_native::checksum(weights)] &&
                             [meta[@"vocabulary"] isEqual:qp_native::checksum(vocab)];
#endif
    if ((!isV1 && !isV2) || !([meta[@"context_chars"] isEqual:@20] || [meta[@"context_chars"] isEqual:@32]) ||
        weights.length > 24 * 1024 * 1024 || vocab.length > 512 * 1024 || !hashesValid) return nil;
    NSArray *tokens = json(vocab)[@"tokens"];
    try {
        _runner = std::make_unique<qp_native::Model>(weights);
        if (![meta[@"context_chars"] isEqual:@(_runner->contextLimit)]) return nil;
        if (![tokens isKindOfClass:NSArray.class] || tokens.count != _runner->vocabSize ||
            ![tokens[2] isEqual:@"<bos>"] || (_runner->joint != (bool)isV2)) return nil;
        if (![meta[@"size"] isEqual:(_runner->d == 256 ? @"8m" : @"16m")]) return nil;
        NSString *expectedQuant = _runner->mix4 ? @"int8-emb-int4-block64-fp16-matmul"
                                                : (_runner->int8v2 ? @"int8-v2-weights-fp16-matmul"
                                                                   : (_runner->four ? @"int4-block64-fp16-matmul"
                                                                                    : @"int8-weights-fp16-matmul"));
        if (![meta[@"quantization"] isEqual:expectedQuant]) return nil;
        for (size_t i = 4; i < qp_native::baseVocab; i++) {
            NSString *c = tokens[i];
            if (![c isKindOfClass:NSString.class] || c.length != 1) return nil;
            unichar code = [c characterAtIndex:0];
            if (code < 0x4e00 || code > 0x9fff || _runner->ids[code] != 1) return nil;
            _runner->ids[code] = i;
            _runner->idToChar[i] = code;
        }
    } catch (const std::exception &) { return nil; }

    NSString *path = [folder.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"pairs.qpl"];
    NSData *pairs = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedAlways error:nil];
#if TARGET_OS_IOS
    const BOOL pairsOk = (pairs.length == 992940);
#else
    const BOOL pairsOk = (pairs.length == 992940 && [qp_native::checksum(pairs) isEqual:
        @"51319f77bd3dba6455c4972f62bb66bb904aec23a37e0dff45ed2fd4c5d4ee5d"]);
#endif
    if (pairsOk) {
        _pairs = pairs;
        _syllableCache = [NSMutableDictionary dictionary];
    }
    return self;
}
- (qp_native::Model *)network { return _runner.get(); }
- (NSArray<NSNumber *> *)scores:(NSArray<NSString *> *)words context:(NSString *)ctx {
    return [self scores:words context:ctx key:nil includeEos:NO];
}
- (NSArray<NSNumber *> *)scores:(NSArray<NSString *> *)words context:(NSString *)ctx key:(NSString *)key includeEos:(BOOL)includeEos {
    if (!_runner) return @[];
    try { return _runner->scores(words, ctx, key, includeEos); }
    catch (const std::exception &) { return @[]; }
}
- (NSArray<NSNumber *> *)scores:(NSArray<NSString *> *)words context:(NSString *)ctx tree:(const CandidateTree *)tree {
    if (!_runner) return @[];
    try { return tree ? _runner->scores(*tree) : _runner->scores(words, ctx); }
    catch (const std::exception &) { return @[]; }
}
@end
