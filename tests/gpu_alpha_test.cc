// Portable checks for CUDA straight-alpha unpremultiply and premultiplied popup
// composition math matching linux_cuda_frame.cc and gstcefalpha.h.
//   c++ -std=c++14 -O2 -Wall -Wextra -Werror -I. tests/gpu_alpha_test.cc -o gpu-alpha-test
#include "gpu_alpha_blend.h"
#include "gstcefalpha.h"

#include <cmath>
#include <cstdio>
#include <cstdlib>

using namespace cef_gpu;

static int failures = 0;

#define CHECK(cond, ...)                           \
  do {                                             \
    if (!(cond)) {                                 \
      std::fprintf(stderr, "FAIL: " __VA_ARGS__);  \
      std::fprintf(stderr, "\n");                  \
      failures++;                                  \
    }                                              \
  } while (0)

// cudacompositor / compositor "over": dst' = src * a + dst * (1 - a).
static double straight_over(double src, double a, double dst) {
  return src * a + dst * (1.0 - a);
}

static void test_unpremultiply_matches_cpu_and_compositor() {
  const double backgrounds[] = {0, 64, 128, 200, 255};
  int max_cpu_diff = 0;
  for (int a = 0; a < 256; ++a) {
    for (int p = 0; p <= a; ++p) {
      const BgraPixel in{static_cast<uint8_t>(p), static_cast<uint8_t>(p),
                         static_cast<uint8_t>(p), static_cast<uint8_t>(a)};
      const BgraPixel gpu = unpremultiply_bgra_unorm8(in);
      const uint8_t raw_in[4] = {in.b, in.g, in.r, in.a};
      uint8_t cpu[4] = {};
      gst_cef_unpremultiply_bgra(cpu, raw_in, 1);

      CHECK(gpu.a == a, "alpha changed a=%d got=%u", a, gpu.a);
      const int diff = std::abs(static_cast<int>(gpu.b) - static_cast<int>(cpu[0]));
      if (diff > max_cpu_diff) max_cpu_diff = diff;
      CHECK(diff <= 1, "gpu vs cpu diff > 1 for a=%d p=%d: gpu=%u cpu=%u", a, p, gpu.b, cpu[0]);

      const double af = a / 255.0;
      for (double bg : backgrounds) {
        const double got = straight_over(gpu.b / 255.0, af, bg / 255.0) * 255.0;
        const double want = p + bg * (1.0 - af);
        CHECK(std::fabs(got - want) <= 0.5,
              "unpremul composite a=%d p=%d bg=%.0f got=%.3f want=%.3f", a, p, bg, got, want);
      }
    }
  }
  CHECK(max_cpu_diff <= 1, "max_cpu_diff=%d", max_cpu_diff);
}

static void test_named_unpremultiply_cases() {
  // Opaque pixel preserves BGRA channel order.
  {
    const BgraPixel out = unpremultiply_bgra_unorm8({10, 20, 30, 255});
    CHECK(out.b == 10 && out.g == 20 && out.r == 30 && out.a == 255,
          "opaque got %u %u %u %u", out.b, out.g, out.r, out.a);
  }
  // Transparent pixel (even with dirty RGB) clears to zero.
  {
    const BgraPixel out = unpremultiply_bgra_unorm8({50, 60, 70, 0});
    CHECK(out.b == 0 && out.g == 0 && out.r == 0 && out.a == 0,
          "transparent got %u %u %u %u", out.b, out.g, out.r, out.a);
  }
  // 50% translucent white (128,128,128,128) -> (255,255,255,128).
  {
    const BgraPixel out = unpremultiply_bgra_unorm8({128, 128, 128, 128});
    CHECK(out.b == 255 && out.g == 255 && out.r == 255 && out.a == 128,
          "50pct white got %u %u %u %u", out.b, out.g, out.r, out.a);
  }
  // 50% translucent orange BGRA (0,82,128,128) -> (0,163,255,128).
  {
    const BgraPixel out = unpremultiply_bgra_unorm8({0, 82, 128, 128});
    CHECK(out.b == 0 && out.g == 163 && out.r == 255 && out.a == 128,
          "50pct orange got %u %u %u %u", out.b, out.g, out.r, out.a);
  }
  // Out-of-range premultiplied channel clamps cleanly to 255.
  {
    const BgraPixel out = unpremultiply_bgra_unorm8({200, 200, 200, 100});
    CHECK(out.b == 255 && out.g == 255 && out.r == 255 && out.a == 100,
          "clamp got %u %u %u %u", out.b, out.g, out.r, out.a);
  }
}

static void test_popup_compositing_cases() {
  // Base 50% orange (premul BGRA 0,82,128,128) imported as straight (0,163,255,128).
  const BgraPixel base_premul{0, 82, 128, 128};
  const BgraPixel base_straight = unpremultiply_bgra_unorm8(base_premul);
  CHECK(base_straight.b == 0 && base_straight.g == 163 &&
            base_straight.r == 255 && base_straight.a == 128,
        "base straight unexpected");

  // 1. Transparent popup (even with non-zero RGB) leaves straight base untouched.
  {
    const BgraPixel out =
        composite_popup_over_straight_base_unorm8(base_straight, {99, 88, 77, 0});
    CHECK(out.b == base_straight.b && out.g == base_straight.g &&
              out.r == base_straight.r && out.a == base_straight.a,
          "transparent popup altered base: %u %u %u %u", out.b, out.g, out.r, out.a);
  }

  // 2. Opaque popup completely replaces translucent base.
  {
    const BgraPixel out =
        composite_popup_over_straight_base_unorm8(base_straight, {40, 80, 120, 255});
    CHECK(out.b == 40 && out.g == 80 && out.r == 120 && out.a == 255,
          "opaque popup got %u %u %u %u", out.b, out.g, out.r, out.a);
  }

  // 3. 50% white popup over transparent base yields straight white at 50% alpha.
  {
    const BgraPixel out =
        composite_popup_over_straight_base_unorm8({0, 0, 0, 0}, {128, 128, 128, 128});
    CHECK(out.b == 255 && out.g == 255 && out.r == 255 && out.a == 128,
          "popup over transparent got %u %u %u %u", out.b, out.g, out.r, out.a);
  }

  // 4. 50% white premul popup (128,128,128,128) over 50% orange base (0,82,128,128).
  // Exact premul source-over:
  //   a = 128/255 + (128/255)*(127/255) = 0.75196 (192/255)
  //   B = 128/255 -> straight ~ 170
  //   G = 128/255 + (82/255)*(127/255) = 0.66211 -> straight ~ 225 (224..225)
  //   R = 128/255 + (128/255)*(127/255) = 0.75196 -> straight = 255
  {
    const BgraPixel pop_premul{128, 128, 128, 128};
    const BgraPixel out =
        composite_popup_over_straight_base_unorm8(base_straight, pop_premul);
    CHECK(out.a == 192, "popup-over-translucent alpha got %u want 192", out.a);
    CHECK(std::abs(static_cast<int>(out.b) - 170) <= 1, "B got %u want 170", out.b);
    CHECK(std::abs(static_cast<int>(out.g) - 225) <= 1, "G got %u want 225", out.g);
    CHECK(out.r == 255, "R got %u want 255", out.r);

    // Downstream cudacompositor over grey 128 must match exact 2-layer premul composition.
    const double bg = 128.0;
    const double ba = base_premul.a / 255.0;
    const double pa = pop_premul.a / 255.0;
    const double oa = out.a / 255.0;
    const double want_b = pop_premul.b + (base_premul.b + bg * (1.0 - ba)) * (1.0 - pa);
    const double want_g = pop_premul.g + (base_premul.g + bg * (1.0 - ba)) * (1.0 - pa);
    const double want_r = pop_premul.r + (base_premul.r + bg * (1.0 - ba)) * (1.0 - pa);
    const double got_b = straight_over(out.b / 255.0, oa, bg / 255.0) * 255.0;
    const double got_g = straight_over(out.g / 255.0, oa, bg / 255.0) * 255.0;
    const double got_r = straight_over(out.r / 255.0, oa, bg / 255.0) * 255.0;
    CHECK(std::fabs(got_b - want_b) <= 1.0, "comp B got=%.2f want=%.2f", got_b, want_b);
    CHECK(std::fabs(got_g - want_g) <= 1.0, "comp G got=%.2f want=%.2f", got_g, want_g);
    CHECK(std::fabs(got_r - want_r) <= 1.0, "comp R got=%.2f want=%.2f", got_r, want_r);

    // Contrast: blending premul popup onto already-unpremultiplied base without
    // re-premultiplying base would corrupt G by > 20 LSBs.
    const double wrong_g_premul =
        (pop_premul.g / 255.0) + (base_straight.g / 255.0) * (1.0 - pa);
    const double wrong_g_straight = std::min(1.0, wrong_g_premul / oa) * 255.0;
    CHECK(std::fabs(wrong_g_straight - 225.0) > 20.0,
          "contrast check failed: wrong_g=%.2f", wrong_g_straight);
  }

  // 5. Out-of-range premultiplied popup channel clamps cleanly.
  {
    const BgraPixel out =
        composite_popup_over_straight_base_unorm8(base_straight, {200, 200, 200, 100});
    CHECK(out.b == 255 && out.g == 255 && out.r == 255,
          "popup clamp got %u %u %u %u", out.b, out.g, out.r, out.a);
  }
}

static void test_popup_grid_matches_exact_two_layer_over() {
  const int alphas[] = {0, 1, 16, 64, 128, 192, 254, 255};
  const double backgrounds[] = {0, 128, 255};

  for (int ba : alphas) {
    for (int bp_step = 0; bp_step <= 4; ++bp_step) {
      const int bp = (ba * bp_step) / 4;
      const BgraPixel base_premul{
          static_cast<uint8_t>(bp), static_cast<uint8_t>(bp),
          static_cast<uint8_t>(bp), static_cast<uint8_t>(ba)};
      const BgraPixel base_straight = unpremultiply_bgra_unorm8(base_premul);

      for (int pa : alphas) {
        for (int pp_step = 0; pp_step <= 4; ++pp_step) {
          const int pp = (pa * pp_step) / 4;
          const BgraPixel pop_premul{
              static_cast<uint8_t>(pp), static_cast<uint8_t>(pp),
              static_cast<uint8_t>(pp), static_cast<uint8_t>(pa)};
          const BgraPixel out =
              composite_popup_over_straight_base_unorm8(base_straight, pop_premul);

          const double baf = ba / 255.0;
          const double paf = pa / 255.0;
          const double oaf = out.a / 255.0;
          const double want_a = (paf + baf * (1.0 - paf)) * 255.0;
          CHECK(std::fabs(static_cast<double>(out.a) - want_a) <= 0.51,
                "grid alpha ba=%d pa=%d got=%u want=%.3f", ba, pa, out.a, want_a);

          for (double bg : backgrounds) {
            const double got = straight_over(out.b / 255.0, oaf, bg / 255.0) * 255.0;
            const double want = pp + (bp + bg * (1.0 - baf)) * (1.0 - paf);
            CHECK(std::fabs(got - want) <= 1.0,
                  "grid ba=%d bp=%d pa=%d pp=%d bg=%.0f got=%.3f want=%.3f",
                  ba, bp, pa, pp, bg, got, want);
          }
        }
      }
    }
  }
}

int main() {
  test_unpremultiply_matches_cpu_and_compositor();
  test_named_unpremultiply_cases();
  test_popup_compositing_cases();
  test_popup_grid_matches_exact_two_layer_over();
  if (failures) {
    std::fprintf(stderr, "%d failure(s)\n", failures);
    return 1;
  }
  std::printf("gpu_alpha_test: ok\n");
  return 0;
}
