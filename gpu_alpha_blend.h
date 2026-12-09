#pragma once
#include <algorithm>
#include <cmath>
#include <cstdint>

namespace cef_gpu {

// Memory-order BGRA pixel matching GStreamer video/x-raw(memory:CUDAMemory),format=BGRA
// and the GL_RGBA8 staging textures written with .bgra swizzle in linux_cuda_frame.cc.
struct BgraPixel {
  uint8_t b, g, r, a;
};

inline float clamp01(float v) {
  return std::min(1.0f, std::max(0.0f, v));
}

// OpenGL 3.3 fixed-point UNORM8 conversion (spec section 2.1.5).
inline uint8_t float_to_unorm8(float v) {
  return static_cast<uint8_t>(std::floor(clamp01(v) * 255.0f + 0.5f));
}

// Models linux_cuda_frame.cc's view import fragment shader (unpremultiply != 0):
//   vec4 c = texelFetch(frame, ivec2(gl_FragCoord.xy) + origin, 0).bgra;
//   c = c.a > 0.0 ? vec4(clamp(c.rgb / c.a, 0.0, 1.0), c.a) : vec4(0.0);
inline BgraPixel unpremultiply_bgra_unorm8(const BgraPixel& premul) {
  const float a = premul.a / 255.0f;
  if (a <= 0.0f) return {0, 0, 0, 0};
  return {
      float_to_unorm8(clamp01((premul.b / 255.0f) / a)),
      float_to_unorm8(clamp01((premul.g / 255.0f) / a)),
      float_to_unorm8(clamp01((premul.r / 255.0f) / a)),
      premul.a,
  };
}

// Models linux_cuda_frame.cc's popup composite fragment shader inside popup bounds:
//   base_frame stores straight BGRA; popup_frame stores premultiplied BGRA.
//   if (a.a > 0.0) {
//     vec4 b_premul = vec4(b.rgb * b.a, b.a);
//     vec4 out_premul = a + b_premul * (1.0 - a.a);
//     color = vec4(clamp(out_premul.rgb / out_premul.a, 0.0, 1.0), out_premul.a);
//   }
inline BgraPixel composite_popup_over_straight_base_unorm8(
    const BgraPixel& base_straight, const BgraPixel& popup_premul) {
  const float pop_a = popup_premul.a / 255.0f;
  if (pop_a <= 0.0f) return base_straight;
  const float base_a = base_straight.a / 255.0f;
  const float inv_pop_a = 1.0f - pop_a;
  const float out_a = pop_a + base_a * inv_pop_a;
  const float out_b = (popup_premul.b / 255.0f) + (base_straight.b / 255.0f) * base_a * inv_pop_a;
  const float out_g = (popup_premul.g / 255.0f) + (base_straight.g / 255.0f) * base_a * inv_pop_a;
  const float out_r = (popup_premul.r / 255.0f) + (base_straight.r / 255.0f) * base_a * inv_pop_a;
  return {
      float_to_unorm8(clamp01(out_b / out_a)),
      float_to_unorm8(clamp01(out_g / out_a)),
      float_to_unorm8(clamp01(out_r / out_a)),
      float_to_unorm8(clamp01(out_a)),
  };
}

}  // namespace cef_gpu
