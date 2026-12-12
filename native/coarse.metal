// Eight-, sixteen- and 128-pixel min/max depth reductions adapted from mcopt-shade's
// water.metal at dd32304 (Copyright 2026 mcopt-shade contributors, Apache-2.0).
#include <metal_stdlib>
using namespace metal;

vertex float4 hz_coarse_vs(uint i [[vertex_id]]) {
    return float4(i == 1 ? 3.0 : -1.0, i == 2 ? 3.0 : -1.0, 0.0, 1.0);
}

fragment float4 hz_pyramid_fine(float4 pos [[position]], depth2d<float> depth [[texture(0)]]) {
    constexpr sampler point(coord::normalized, filter::nearest, address::clamp_to_edge);
    int2 size = int2(depth.get_width(), depth.get_height());
    int2 lo = int2(pos.xy) * 8;
    int2 hi = min(lo + 7, size - 1);
    float2 pixel = 1.0 / float2(size);
    float nearest = 0.0, farthest = 1.0;
    for (int y = lo.y; y <= hi.y; y += 2) {
        for (int x = lo.x; x <= hi.x; x += 2) {
            int2 base = min(int2(x, y), max(size - 2, int2(0)));
            float4 z = depth.gather(point, (float2(base) + 1.0) * pixel);
            nearest = max(nearest, max(max(z.x, z.y), max(z.z, z.w)));
            farthest = min(farthest, min(min(z.x, z.y), min(z.z, z.w)));
        }
    }
    // Round outwards before the RG16F store so the ray never skips a real overlap.
    return float4(nearest > 0.0 ? nearest * (1.0 + 1.0 / 1024.0) + 6.0e-8 : 0.0,
                  max(farthest * (1.0 - 1.0 / 1024.0) - 6.0e-8, 0.0), 0.0, 0.0);
}

static float4 hzPyramidRange(int2 tile, int block, int dilation, texture2d<float> source) {
    int2 last = int2(source.get_width(), source.get_height()) - 1;
    int2 lo = clamp(tile * block - dilation, int2(0), last);
    int2 hi = clamp(tile * block + block - 1 + dilation, int2(0), last);
    float2 range = float2(0.0, 1.0);
    for (int y = lo.y; y <= hi.y; ++y) {
        for (int x = lo.x; x <= hi.x; ++x) {
            float2 z = source.read(uint2(x, y)).xy;
            range = float2(max(range.x, z.x), min(range.y, z.y));
        }
    }
    return float4(range, 0.0, 0.0);
}

fragment float4 hz_pyramid_middle(float4 pos [[position]], texture2d<float> source [[texture(0)]]) {
    return hzPyramidRange(int2(pos.xy), 2, 1, source);
}

fragment float4 hz_pyramid_far(float4 pos [[position]], texture2d<float> source [[texture(0)]]) {
    return hzPyramidRange(int2(pos.xy) - int2(0, source.get_height()), 8, 4, source);
}
