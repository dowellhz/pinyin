#pragma once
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

// Standalone Apple Silicon runtime supporting both v1 character LMs
// (QPCAUS01/QPCAUS04) and v2 joint Pinyin+Hanzi LMs (QPCAUS02/QPCAUS05).
namespace qp_native {
using Half = _Float16;
using Floats = std::vector<float>;
using Halves = std::vector<Half>;
using Tree = CandidateTree;
constexpr size_t baseVocab = 12288, jointVocab = 12352, beamVocab = 6016;
constexpr size_t basePositions = 32, jointPositions = 128;
constexpr size_t context = 20, layers = 6, head = 64, group = 64;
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

struct Buffer {
    Floats state, attention, fa, fb;
    Halves a, b, qkv, out, up, down, beamIn, beamOut;
    std::vector<uint8_t> work;
    void reserve(size_t count, size_t d, size_t h) {
        state.resize(count * d);
        attention.resize(count * d);
        const size_t width = std::max(h, 3 * d);
        fa.resize(count * width);
        fb.resize(count * width);
        a.resize(count * width);
        b.resize(count * width);
    }
    void *scratch(ssize_t bytes) {
        if (bytes < 0 || bytes > 64 * 1024 * 1024) throw std::runtime_error("Unsupported matrix layout");
        if (work.size() < size_t(bytes) + 64) work.resize(bytes + 64);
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
    void unpack(Half *coefficients) const noexcept {
        if (codes.empty()) compact.expand(coefficients, input, output);
        else expand8(coefficients);
    }
    void multiply(size_t n, Half *x, Half *coefficients, Half *y, Buffer &buf) const {
        auto a = matrix(x, n, input);
        auto b = matrix(coefficients, input, output);
        auto c = matrix(y, n, output);
        BNNSFilterParameters params{};
        params.n_threads = 1;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        ssize_t need = BNNSMatMulWorkspaceSize(false, false, 1.f, &a, &b, &c, &params);
        if (BNNSMatMul(false, false, 1.f, &a, &b, &c, buf.scratch(need), &params))
            throw std::runtime_error("QingPin matrix multiplication failed");
#pragma clang diagnostic pop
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
    void read(Reader &src, size_t d) {
        gain = src.numbers(d);
        offset = src.numbers(d);
    }
    template<typename Value> void apply(size_t n, const float *x, Value *y) const {
#pragma clang fp reassociate(on)
        const size_t d = gain.size();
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

// Incremental prefix KV cache across keystrokes (96 nodes fits 20 context + 63 key + <sep>).
struct Prefix {
    static constexpr size_t limit = 96;
    std::array<int64_t, limit> ids{}, parents{}, positions{};
    size_t count = 0;
    std::array<Halves, layers> kv;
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
    Norm attnNorm, ffNorm;
    Projection qkv, out, up, down;
    Floats fQkv, fOut, fUp, fDown;
    void read(Reader &src, size_t d, size_t f) {
        attnNorm.read(src, d);
        qkv.read(src, d, 3 * d);
        out.read(src, d, d);
        ffNorm.read(src, d);
        up.read(src, d, f);
        down.read(src, f, d);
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
};

struct Model {
    std::array<int64_t, 65536> ids;
    std::array<unichar, baseVocab> idToChar{};
    size_t d = 0, f = 0, vocabSize = baseVocab, posSize = basePositions;
    std::vector<int8_t> tokens;
    Packed4 packed;
    bool four = false, joint = false;
    Floats scales, pos, bias;
    float maxHanziBias = 0.f;
    Norm finalNorm;
    std::array<Layer, layers> blocks;
    Halves gelu, hanziHalf;
    Floats embFloat;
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
        if (!(v1_8 || v1_4 || v2_8 || v2_4))
            throw std::runtime_error("Unknown QingPin weight magic");
        src.four = four = (v1_4 || v2_4);
        joint = (v2_8 || v2_4);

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
        for (auto &block : blocks) block.read(src, d, f);
        finalNorm.read(src, d);
        if (src.left) throw std::runtime_error("Unexpected trailing bytes");
        temp.qkv.resize(3 * d * d);
        temp.out.resize(d * d);
        temp.up.resize(d * f);
        temp.down.resize(f * d);
        gelu.resize(65536);
        for (size_t i = 0; i < gelu.size(); i++) {
            uint16_t bits = i;
            Half x;
            std::memcpy(&x, &bits, sizeof(bits));
            float v = x;
            gelu[i] = std::isfinite(v) ? .5f * v * (1.f + std::erf(v * .7071067812f)) : v;
        }
        if (joint) {
            // Critical: prevent macOS Accelerate BLAS from spawning GCD worker threads on small n=1..64 matmuls!
            if (@available(macOS 15.0, *)) {
                BLASSetThreading(BLAS_THREADING_SINGLE_THREADED);
            }
            for (auto &block : blocks) block.cacheWeights();
            maxHanziBias = -1e30f;
            for (size_t tok = 4; tok < beamVocab; ++tok)
                maxHanziBias = std::max(maxHanziBias, bias[tok]);
            // Pre-unpack row-major [vocabSize, d] FP32 embeddings for O(1) NEON tokenScore & lookup,
            // and pre-transpose [beamVocab, d] -> [d, beamVocab] FP16 for fast beam BNNSMatMul.
            embFloat.resize(vocabSize * d);
            hanziHalf.resize(d * beamVocab);
            if (four) {
                for (size_t tok = 0; tok < vocabSize; ++tok) {
                    for (size_t k = 0; k < d; ++k) {
                        float val = packed.value(tok * d + k);
                        embFloat[tok * d + k] = val;
                        if (tok < beamVocab) hanziHalf[k * beamVocab + tok] = Half(val);
                    }
                }
            } else {
                for (size_t tok = 0; tok < vocabSize; ++tok) {
                    const float sc = scales[tok];
                    const int8_t *row = tokens.data() + tok * d;
                    for (size_t k = 0; k < d; ++k) {
                        float val = float(row[k]) * sc;
                        embFloat[tok * d + k] = val;
                        if (tok < beamVocab) hanziHalf[k * beamVocab + tok] = Half(val);
                    }
                }
            }
        }
    }

    float tokenScore(size_t node, size_t token) const {
#pragma clang fp reassociate(on)
        const float *h = temp.attention.data() + node * d;
        float logit = 0.f;
        if (!embFloat.empty()) {
            using VecF32 = float __attribute__((ext_vector_type(16)));
            const float *e = embFloat.data() + token * d;
            VecF32 acc{};
            for (size_t k = 0; k < d; k += 16) {
                VecF32 hv, ev;
                std::memcpy(&hv, h + k, sizeof(hv));
                std::memcpy(&ev, e + k, sizeof(ev));
                acc += hv * ev;
            }
            auto s8 = acc.lo + acc.hi;
            auto s4 = s8.lo + s8.hi;
            auto s2 = s4.lo + s4.hi;
            logit = s2.x + s2.y;
            return logit + bias[token] - 12.f;
        }
        if (four) {
            for (size_t k = 0; k < d; k++) logit += h[k] * packed.value(token * d + k);
        } else {
            const int8_t *emb = tokens.data() + token * d;
            for (size_t k = 0; k < d; k++) logit += h[k] * emb[k];
            logit *= scales[token];
        }
        return logit + bias[token] - 12.f;
    }

    // Batch top-6016 vocabulary [rows, d] x [d, beamVocab] FP16 matmul for beam generation.
    void projectVocab(size_t startNode, size_t rows) {
        temp.beamIn.resize(rows * d);
        temp.beamOut.resize(rows * beamVocab);
        const float *src = temp.attention.data() + startNode * d;
        for (size_t i = 0; i < rows * d; ++i) temp.beamIn[i] = Half(src[i]);
        auto a = Projection::matrix(temp.beamIn.data(), rows, d);
        auto b = Projection::matrix(hanziHalf.data(), d, beamVocab);
        auto c = Projection::matrix(temp.beamOut.data(), rows, beamVocab);
        BNNSFilterParameters params{};
        params.n_threads = 1;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        ssize_t need = BNNSMatMulWorkspaceSize(false, false, 1.f, &a, &b, &c, &params);
        if (BNNSMatMul(false, false, 1.f, &a, &b, &c, temp.scratch(need), &params))
            throw std::runtime_error("Beam projection matmul failed");
#pragma clang diagnostic pop
    }

    NSArray *scores(NSArray<NSString *> *words, NSString *ctx, NSString *key = nil, bool includeEos = false) {
        Tree tree;
        const bool useEos = joint ? includeEos : (includeEos && v1EosBeta() > 0.0);
        if (!tree.packJoint(words, ctx, context, joint ? key : nil, ids, useEos)) return @[];
        return scores(tree);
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

    bool update(const Tree &tree, size_t offset, std::array<Halves, layers> *search = nullptr) {
#pragma clang fp reassociate(on)
        static thread_local bool blasSingle = false;
        if (!blasSingle) {
            if (@available(macOS 15.0, *)) {
                BLASSetThreading(BLAS_THREADING_SINGLE_THREADED);
            }
            blasSingle = true;
        }
        const size_t n = tree.nodes.size();
        for (size_t i = offset; i < n; i++) {
            auto tok = tree.nodes[i];
            auto position = std::min(size_t(tree.positions[i]), posSize - 1);
            if (!embFloat.empty()) {
                const float *e = embFloat.data() + tok * d;
                for (size_t j = 0; j < d; j++)
                    temp.state[(i - offset) * d + j] = e[j] + pos[position * d + j];
            } else if (four) {
                for (size_t j = 0; j < d; j++)
                    temp.state[(i - offset) * d + j] = packed.value(tok * d + j) + pos[position * d + j];
            } else {
                const float scale = scales[tok];
                for (size_t j = 0; j < d; j++)
                    temp.state[(i - offset) * d + j] = tokens[tok * d + j] * scale + pos[position * d + j];
            }
        }
        const bool cached = !blocks.front().fQkv.empty();
        Decode job(resume);
        if (cached) job.pending = nullptr;
        else blocks.front().qkv.unpack(temp.qkv.data());
        for (size_t i = 0; i < layers; i++) {
            if (prefix && prefix->abandoned.load(std::memory_order_relaxed)) return false;
            auto *cache = search ? search : (prefix ? &prefix->kv : nullptr);
            blocks[i].apply(tree, temp, gelu, job, i + 1 < layers ? &blocks[i + 1] : nullptr,
                            offset, cache ? &(*cache)[i] : nullptr, search ? n : Prefix::limit);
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
                const float eosPen = std::min(0.0f, eosSc + 3.65f);
                [result addObject:@((double(charSum) + v1Beta * double(eosPen)) / double(charLen))];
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
                                      options:NSDataReadingMappedIfSafe error:nil];
    };
    auto json = [](NSData *file) -> NSDictionary * {
        id obj = file ? [NSJSONSerialization JSONObjectWithData:file options:0 error:nil] : nil;
        return [obj isKindOfClass:NSDictionary.class] ? obj : nil;
    };
    NSDictionary *meta = json(data(@"model.json"));
    NSData *vocab = data(@"vocab.json"), *weights = data(@"lm.qpc");
    const BOOL isV1 = [meta[@"format"] isEqual:@"qingpin-native-v1"] && [meta[@"version"] isEqual:@1];
    const BOOL isV2 = [meta[@"format"] isEqual:@"qingpin-joint-v2"] && [meta[@"version"] isEqual:@2];
    if ((!isV1 && !isV2) || ![meta[@"context_chars"] isEqual:@20] ||
        weights.length > 24 * 1024 * 1024 || vocab.length > 512 * 1024 ||
        ![meta[@"graph"] isEqual:qp_native::checksum(weights)] ||
        ![meta[@"vocabulary"] isEqual:qp_native::checksum(vocab)]) return nil;
    NSArray *tokens = json(vocab)[@"tokens"];
    try {
        _runner = std::make_unique<qp_native::Model>(weights);
        if (![tokens isKindOfClass:NSArray.class] || tokens.count != _runner->vocabSize ||
            ![tokens[2] isEqual:@"<bos>"] || (_runner->joint != (bool)isV2)) return nil;
        if (![meta[@"size"] isEqual:(_runner->d == 256 ? @"8m" : @"16m")]) return nil;
        if (![meta[@"quantization"] isEqual:(_runner->four ? @"int4-block64-fp16-matmul" :
                                                             @"int8-weights-fp16-matmul")]) return nil;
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
    NSData *pairs = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
    if (pairs.length == 992940 && [qp_native::checksum(pairs) isEqual:
        @"51319f77bd3dba6455c4972f62bb66bb904aec23a37e0dff45ed2fd4c5d4ee5d"]) {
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
    try { return _runner->scores(words, ctx, key, includeEos); }
    catch (const std::exception &) { return @[]; }
}
- (NSArray<NSNumber *> *)scores:(NSArray<NSString *> *)words context:(NSString *)ctx tree:(const CandidateTree *)tree {
    try { return tree ? _runner->scores(*tree) : _runner->scores(words, ctx); }
    catch (const std::exception &) { return @[]; }
}
@end
