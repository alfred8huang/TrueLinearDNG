// SPDX-License-Identifier: MIT
// Direct offline Vulkan vs CPU pixel-accuracy & performance verifier (runs via MoltenVK on macOS
// or native Vulkan on Linux/Android).
#include "pipeline.hpp"
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <iomanip>
#include <iostream>
#include <string>
#include <vector>

using namespace tl;

namespace {
uint16_t halfBits(_Float16 h) {
    uint16_t u = 0;
    std::memcpy(&u, &h, 2);
    return u;
}

int halfUlpDiff(_Float16 a, _Float16 b) {
    auto toOrdered = [](uint16_t u) -> int {
        return (u & 0x8000u) ? (0x8000 - int(u & 0x7fffu)) : (0x8000 + int(u));
    };
    return std::abs(toOrdered(halfBits(a)) - toOrdered(halfBits(b)));
}

void compareCase(const std::string& label, const Source& src, const Look& look,
                 int mp, Stage stage, bool optical) {
    Settings cpuCfg;
    cpuCfg.mp = mp;
    cpuCfg.backend = Backend::Cpu;
    if (!optical) cpuCfg.diffusion = cpuCfg.glow = cpuCfg.halation = 0.f;

    Settings vkCfg = cpuCfg;
    vkCfg.backend = Backend::Vulkan;

    auto t0 = std::chrono::steady_clock::now();
    Pipeline vkPipe(src, look, vkCfg);
    require(vkPipe.activeBackend() == Backend::Vulkan, "Expected Vulkan backend");
    const Size s = vkPipe.sensorSize();
    std::vector<Half4> vkBuf(s.n());
    vkPipe.bands(stage, false, [&](int y, const Half4* rows, int h) {
        std::memcpy(vkBuf.data() + size_t(y) * s.w, rows, size_t(h) * s.w * sizeof(Half4));
    });
    auto t1 = std::chrono::steady_clock::now();

    Pipeline cpuPipe(src, look, cpuCfg);
    require(cpuPipe.activeBackend() == Backend::Cpu, "Expected CPU backend");
    std::vector<Half4> cpuBuf(s.n());
    cpuPipe.bands(stage, false, [&](int y, const Half4* rows, int h) {
        std::memcpy(cpuBuf.data() + size_t(y) * s.w, rows, size_t(h) * s.w * sizeof(Half4));
    });
    auto t2 = std::chrono::steady_clock::now();

    double vkMs = std::chrono::duration<double, std::milli>(t1 - t0).count();
    double cpuMs = std::chrono::duration<double, std::milli>(t2 - t1).count();

    size_t samples = 0, diffCount = 0, gt1Ulp = 0;
    int maxUlp = 0;
    double l1 = 0.0, maxAbs = 0.0;
    for (size_t i = 0; i < s.n(); ++i) {
        const Half4& a = vkBuf[i];
        const Half4& b = cpuBuf[i];
        require(a.a == _Float16(1.f) && b.a == _Float16(1.f), "Alpha mismatch");
        _Float16 ac[3] = {a.r, a.g, a.b};
        _Float16 bc[3] = {b.r, b.g, b.b};
        for (int c = 0; c < 3; ++c) {
            float fa = float(ac[c]), fb = float(bc[c]);
            require(std::isfinite(fa) && std::isfinite(fb), "Non-finite output");
            int ulp = halfUlpDiff(ac[c], bc[c]);
            double d = std::abs(double(fa) - double(fb));
            ++samples;
            if (ulp > 0) ++diffCount;
            if (ulp > 1) ++gt1Ulp;
            maxUlp = std::max(maxUlp, ulp);
            maxAbs = std::max(maxAbs, d);
            l1 += d;
        }
    }
    std::cout << "PASS " << label
              << " | " << s.w << "x" << s.h
              << " | vk=" << std::fixed << std::setprecision(1) << vkMs << "ms"
              << " cpu=" << cpuMs << "ms"
              << " (" << std::setprecision(2) << (cpuMs / std::max(0.1, vkMs)) << "x)"
              << " | samples=" << samples
              << " diff=" << diffCount
              << " gt1ULP=" << gt1Ulp
              << " maxULP=" << maxUlp
              << " MAE=" << std::scientific << std::setprecision(3) << (l1 / samples)
              << " maxAbs=" << maxAbs << "\n";
    // Scene stage is within <=2 FP16 ULP; chained nonlinear shoulder + 33^3 sRGB LUT + gamma 2.4
    // stays within <=4 FP16 ULP and <1e-3 maxAbs (sub-LSB at 10-bit Display P3 HEIF precision).
    const int ulpLimit = (stage == Stage::Scene) ? 2 : 4;
    require(maxUlp <= ulpLimit && gt1Ulp < samples / 1000 && maxAbs < 1e-3,
            "Vulkan vs CPU accuracy exceeded threshold");
}
} // namespace

int main(int argc, char** argv) {
    try {
        require(argc >= 4, "Usage: vk_verify <proraw.dng> <indigo.dng> <srgb.cube>");
        std::cout << "Vulkan available: " << (vulkanAvailable() ? "YES" : "NO")
                  << " | device: " << vulkanDeviceName() << "\n";
        require(vulkanAvailable(), "Vulkan GPU unavailable on host");

        Source proraw = decode(argv[1]);
        Source indigo = decode(argv[2]);
        Look look(argv[3], true);

        // Verify Backend::Auto selects Vulkan automatically
        {
            Settings autoCfg;
            autoCfg.mp = 24;
            autoCfg.backend = Backend::Auto;
            Pipeline p(proraw, look, autoCfg);
            require(p.activeBackend() == Backend::Vulkan, "Backend::Auto should choose Vulkan when available");
        }

        compareCase("proraw-24-scene", proraw, look, 24, Stage::Scene, true);
        compareCase("proraw-24-grade-srgb33", proraw, look, 24, Stage::Graded, true);
        compareCase("indigo-24-grade-srgb33", indigo, look, 24, Stage::Graded, true);
        compareCase("proraw-48-grade-srgb33", proraw, look, 48, Stage::Graded, true);
        compareCase("indigo-48-grade-srgb33", indigo, look, 48, Stage::Graded, true);
        std::cout << "ALL VULKAN VERIFICATION CASES PASSED\n";
        return 0;
    } catch (const std::exception& e) {
        std::cerr << "FAIL: " << e.what() << "\n";
        return 1;
    }
}
