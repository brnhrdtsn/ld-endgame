// LaserDisc AC-3 RF Reed-Solomon FEC: GF(2^8), poly 0x187, alpha=2, FCR=120.
// Supports systematic encoding and closed-form errors+erasures decoding for
// C1 = RS(37, 33) and C2 = RS(36, 32) (4 parity bytes, d_min = 5).
#pragma once

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstring>

namespace ac3_rf {

class Gf256 {
    static constexpr uint16_t kPoly = 0x187; // x^8 + x^7 + x^2 + x + 1
    std::array<uint8_t, 512> exp_{};
    std::array<uint8_t, 256> log_{};

public:
    constexpr Gf256() {
        uint16_t x = 1;
        for (int i = 0; i < 255; ++i) {
            exp_[i] = uint8_t(x);
            exp_[i + 255] = uint8_t(x);
            log_[x] = uint8_t(i);
            x <<= 1;
            if (x & 0x100) x ^= kPoly;
        }
        exp_[510] = exp_[0];
        exp_[511] = exp_[1];
        log_[0] = 0;
    }

    constexpr uint8_t exp(int p) const {
        p %= 255;
        if (p < 0) p += 255;
        return exp_[p];
    }

    constexpr uint8_t log(uint8_t a) const { return log_[a]; }

    constexpr uint8_t mul(uint8_t a, uint8_t b) const {
        if (!a || !b) return 0;
        return exp_[int(log_[a]) + int(log_[b])];
    }

    constexpr uint8_t div(uint8_t a, uint8_t b) const {
        if (!a) return 0;
        return exp_[int(log_[a]) + 255 - int(log_[b])];
    }

    constexpr uint8_t inv(uint8_t a) const {
        return exp_[255 - int(log_[a])];
    }

    constexpr uint8_t pow(uint8_t a, int e) const {
        if (e == 0) return 1;
        if (!a) return 0;
        int p = (int(log_[a]) * e) % 255;
        if (p < 0) p += 255;
        return exp_[p];
    }
};

inline constexpr Gf256 kGf{};

struct RsStats {
    uint64_t words = 0;
    uint64_t clean = 0;
    uint64_t corrected_1err = 0;
    uint64_t corrected_2err = 0;
    uint64_t corrected_eras = 0;
    uint64_t corrected_mixed = 0;
    uint64_t uncorrectable = 0;
    uint64_t symbols_corrected = 0;
};

// Systematic RS(N, K) with N - K == 4, FCR = 120, MSB-first codeword layout:
// data[0..K-1] = message (highest degree first), data[K..N-1] = parity.
template <int N, int K>
class RsCodec4 {
    static_assert(N - K == 4, "RsCodec4 requires exactly 4 parity symbols");
    static_assert(N <= 255 && K > 0, "Invalid RS dimensions");

    static constexpr int kFcr = 120;
    // Generator g(x) = prod_{j=0..3} (x + alpha^(FCR + j)) = x^4 + g[3]x^3 + g[2]x^2 + g[1]x + g[0]
    static constexpr std::array<uint8_t, 5> make_gen() {
        std::array<uint8_t, 5> g{1, 0, 0, 0, 0};
        for (int j = 0; j < 4; ++j) {
            uint8_t root = kGf.exp(kFcr + j);
            for (int d = j + 1; d >= 1; --d) {
                g[d] = uint8_t(g[d - 1] ^ kGf.mul(g[d], root));
            }
            g[0] = kGf.mul(g[0], root);
        }
        return g;
    }

    static constexpr std::array<uint8_t, 5> kGen = make_gen();

    static void syndromes(const uint8_t* data, std::array<uint8_t, 4>& s) {
        for (int j = 0; j < 4; ++j) {
            uint8_t r = kGf.exp(kFcr + j);
            uint8_t acc = 0;
            for (int i = 0; i < N; ++i) {
                acc = uint8_t(kGf.mul(acc, r) ^ data[i]);
            }
            s[j] = acc;
        }
    }

    static bool all_zero(const std::array<uint8_t, 4>& s) {
        return (s[0] | s[1] | s[2] | s[3]) == 0;
    }

    // Solve error/erasure magnitudes for a known list of 1..4 distinct codeword
    // indices using Forney's formula, apply to a scratch copy, and verify all 4
    // syndromes vanish before committing.
    static bool apply_forney(uint8_t* data, const std::array<uint8_t, 4>& s,
                             const int* idx, int count) {
        if (count <= 0 || count > 4) return false;
        std::array<uint8_t, 4> X{};
        for (int m = 0; m < count; ++m) {
            if (idx[m] < 0 || idx[m] >= N) return false;
            for (int q = 0; q < m; ++q) {
                if (idx[q] == idx[m]) return false;
            }
            X[m] = kGf.exp(N - 1 - idx[m]);
        }
        // Lambda(x) = prod_{m=0..count-1} (1 + X[m]*x)
        std::array<uint8_t, 5> lam{1, 0, 0, 0, 0};
        for (int m = 0; m < count; ++m) {
            for (int d = m + 1; d >= 1; --d) {
                lam[d] ^= kGf.mul(lam[d - 1], X[m]);
            }
        }
        // Omega(x) = S(x) * Lambda(x) mod x^4
        std::array<uint8_t, 4> om{};
        for (int i = 0; i < 4; ++i) {
            uint8_t acc = 0;
            for (int j = 0; j <= i; ++j) {
                acc ^= kGf.mul(s[j], lam[i - j]);
            }
            om[i] = acc;
        }
        // Evaluate Y_m = X_m^(-119) * Omega(X_m^-1) / Lambda'(X_m^-1)
        std::array<uint8_t, N> trial;
        std::memcpy(trial.data(), data, N);
        for (int m = 0; m < count; ++m) {
            uint8_t xinv = kGf.inv(X[m]);
            uint8_t num = 0;
            uint8_t xp = 1;
            for (int i = 0; i < 4; ++i) {
                num ^= kGf.mul(om[i], xp);
                xp = kGf.mul(xp, xinv);
            }
            // Formal derivative in GF(2^8): odd-degree terms only: lam[1] + lam[3]*x^2
            uint8_t den = uint8_t(lam[1] ^ kGf.mul(lam[3], kGf.mul(xinv, xinv)));
            if (!den) return false;
            uint8_t scale = kGf.pow(X[m], 255 - (kFcr - 1)); // X_m^-(FCR-1)
            uint8_t mag = kGf.mul(scale, kGf.div(num, den));
            trial[idx[m]] ^= mag;
        }
        std::array<uint8_t, 4> check{};
        syndromes(trial.data(), check);
        if (!all_zero(check)) return false;
        std::memcpy(data, trial.data(), N);
        return true;
    }

public:
    // Systematic encode: reads data[0..K-1], writes parity to data[K..N-1].
    static void encode(uint8_t* data) {
        std::array<uint8_t, 4> rem{};
        for (int i = 0; i < K; ++i) {
            uint8_t fb = uint8_t(data[i] ^ rem[3]);
            rem[3] = uint8_t(rem[2] ^ kGf.mul(fb, kGen[3]));
            rem[2] = uint8_t(rem[1] ^ kGf.mul(fb, kGen[2]));
            rem[1] = uint8_t(rem[0] ^ kGf.mul(fb, kGen[1]));
            rem[0] = kGf.mul(fb, kGen[0]);
        }
        data[K + 0] = rem[3];
        data[K + 1] = rem[2];
        data[K + 2] = rem[1];
        data[K + 3] = rem[0];
    }

    // Conservative C1 decode: corrects 0 or 1 error (verified across all 4
    // syndromes); flags all symbols as erased otherwise so C2 can recover.
    static bool decode_c1(uint8_t* data, bool* erased_out, RsStats* stats = nullptr) {
        if (stats) ++stats->words;
        std::array<uint8_t, 4> s{};
        syndromes(data, s);
        if (all_zero(s)) {
            if (erased_out) *erased_out = false;
            if (stats) ++stats->clean;
            return true;
        }
        // Single-error test: S0, S1, S2, S3 all nonzero and consecutive ratios equal X.
        if (s[0] && s[1] && s[2] && s[3]) {
            uint8_t x = kGf.div(s[1], s[0]);
            if (kGf.mul(s[1], x) == s[2] && kGf.mul(s[2], x) == s[3]) {
                int p = kGf.log(x);
                if (p < N) {
                    int pos = N - 1 - p;
                    if (apply_forney(data, s, &pos, 1)) {
                        if (erased_out) *erased_out = false;
                        if (stats) {
                            ++stats->corrected_1err;
                            stats->symbols_corrected += 1;
                        }
                        return true;
                    }
                }
            }
        }
        if (erased_out) *erased_out = true;
        if (stats) ++stats->uncorrectable;
        return false;
    }

    // Full C2 errors-and-erasures decode (2t + e <= 4).
    static bool decode_c2(uint8_t* data, const uint8_t* erasures, RsStats* stats = nullptr) {
        if (stats) ++stats->words;
        std::array<uint8_t, 4> s{};
        syndromes(data, s);
        if (all_zero(s)) {
            if (stats) ++stats->clean;
            return true;
        }

        int eras_idx[4]{};
        int e = 0;
        if (erasures) {
            for (int i = 0; i < N; ++i) {
                if (erasures[i]) {
                    if (e < 4) eras_idx[e] = i;
                    ++e;
                }
            }
        }

        // Case 1: pure erasures (1 <= e <= 4)
        if (e >= 1 && e <= 4) {
            if (apply_forney(data, s, eras_idx, e)) {
                if (stats) {
                    ++stats->corrected_eras;
                    stats->symbols_corrected += uint64_t(e);
                }
                return true;
            }
        }

        // Case 2: 1 unflagged error + e erasures (0 <= e <= 2)
        if (e <= 2) {
            std::array<uint8_t, 4> lam_e{1, 0, 0, 0};
            for (int m = 0; m < e; ++m) {
                uint8_t xm = kGf.exp(N - 1 - eras_idx[m]);
                for (int d = m + 1; d >= 1; --d) {
                    lam_e[d] ^= kGf.mul(lam_e[d - 1], xm);
                }
            }
            // Modified syndromes T(x) = S(x) * lam_e(x) mod x^4
            std::array<uint8_t, 4> t{};
            for (int i = 0; i < 4; ++i) {
                uint8_t acc = 0;
                for (int j = 0; j <= i; ++j) acc ^= kGf.mul(s[j], lam_e[i - j]);
                t[i] = acc;
            }
            if (t[e] && t[e + 1]) {
                uint8_t x = kGf.div(t[e + 1], t[e]);
                bool ratio_ok = (e == 2) || (kGf.mul(t[e + 1], x) == t[e + 2]);
                int p = kGf.log(x);
                if (ratio_ok && p < N) {
                    int pos = N - 1 - p;
                    bool dup = false;
                    for (int m = 0; m < e; ++m) {
                        if (eras_idx[m] == pos) dup = true;
                    }
                    if (!dup) {
                        int comb[4]{};
                        for (int m = 0; m < e; ++m) comb[m] = eras_idx[m];
                        comb[e] = pos;
                        if (apply_forney(data, s, comb, e + 1)) {
                            if (stats) {
                                if (e == 0) ++stats->corrected_1err;
                                else ++stats->corrected_mixed;
                                stats->symbols_corrected += uint64_t(e + 1);
                            }
                            return true;
                        }
                    }
                }
            }
        }

        // Case 3: 2 unflagged errors (e == 0)
        if (e == 0) {
            uint8_t det = uint8_t(kGf.mul(s[1], s[1]) ^ kGf.mul(s[0], s[2]));
            if (det) {
                uint8_t sig1 = kGf.div(uint8_t(kGf.mul(s[1], s[2]) ^ kGf.mul(s[0], s[3])), det);
                uint8_t sig2 = kGf.div(uint8_t(kGf.mul(s[2], s[2]) ^ kGf.mul(s[1], s[3])), det);
                int roots[2]{};
                int found = 0;
                for (int p = 0; p < N; ++p) {
                    uint8_t x = kGf.exp(p);
                    uint8_t val = uint8_t(kGf.mul(x, x) ^ kGf.mul(sig1, x) ^ sig2);
                    if (val == 0) {
                        if (found < 2) roots[found] = N - 1 - p;
                        ++found;
                    }
                }
                if (found == 2 && apply_forney(data, s, roots, 2)) {
                    if (stats) {
                        ++stats->corrected_2err;
                        stats->symbols_corrected += 2;
                    }
                    return true;
                }
            }
        }

        if (stats) ++stats->uncorrectable;
        return false;
    }
};

using RsC1 = RsCodec4<37, 33>;
using RsC2 = RsCodec4<36, 32>;

} // namespace ac3_rf
