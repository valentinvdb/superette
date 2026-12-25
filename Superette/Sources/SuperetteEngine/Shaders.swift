// Metal shaders, compiled at run time (keeps the package buildable with plain `swift build`).
let shaderSource = #"""
#include <metal_stdlib>
using namespace metal;

struct Params {
    float4 m0;       // output picture -> scan: x = m0.x * u + m0.y * v + m0.z
    float4 m1;       //                         y = m1.x * u + m1.y * v + m1.z
    float4 bounds;   // scan pixels that may be sampled: x0, y0, x1, y1 (inclusive)
    float2 offset;   // output pixel -> picture coordinates (final trim)
    float gain;      // deflicker gain of this frame
    float saturation;
    uint useColor;
    uint pad0, pad1, pad2;
};

constexpr sampler pixelLinear(coord::pixel, filter::linear, address::clamp_to_edge);

// The scans are untagged; like OpenCV/FFmpeg, read them as BT.601 limited range.
static float3 scanRGB(texture2d<float> Y, texture2d<float> C, float2 p) {
    float y = Y.sample(pixelLinear, p + 0.5).r;
    float2 c = C.sample(pixelLinear, (p + 0.5) * 0.5).rg;
    float yy = (y * 255.0 - 16.0) / 219.0;
    float cb = (c.x * 255.0 - 128.0) / 224.0;
    float cr = (c.y * 255.0 - 128.0) / 224.0;
    float3 rgb = float3(yy + 1.402 * cr, yy - 0.344136 * cb - 0.714136 * cr, yy + 1.772 * cb);
    return clamp(rgb, 0.0, 1.0);
}

// One resample: sprocket registration, stabilization and crop are all in the matrix.
static float3 restore(texture2d<float> Y, texture2d<float> C, texture2d<float> lut, constant Params &P, float2 q) {
    float3 u = float3(q + P.offset, 1.0);
    float2 p = float2(dot(P.m0.xyz, u), dot(P.m1.xyz, u));
    p = clamp(p, P.bounds.xy, P.bounds.zw);  // beyond the picture: repeat its edge pixels
    float3 rgb = scanRGB(Y, C, p);
    if (P.useColor != 0) {
        float3 i = rgb * 255.0 + 0.5;  // LUT texel centres
        rgb = float3(lut.sample(pixelLinear, float2(i.r, 0.5)).r,
                     lut.sample(pixelLinear, float2(i.g, 0.5)).g,
                     lut.sample(pixelLinear, float2(i.b, 0.5)).b);
        rgb = clamp(rgb * P.gain, 0.0, 1.0);
        float g = dot(rgb, float3(0.299, 0.587, 0.114));
        rgb = clamp(g + (rgb - g) * P.saturation, 0.0, 1.0);
    }
    return rgb;
}

kernel void renderRGB(texture2d<float> Y [[texture(0)]],
                      texture2d<float> C [[texture(1)]],
                      texture2d<float> lut [[texture(2)]],
                      texture2d<float, access::write> out [[texture(3)]],
                      constant Params &P [[buffer(0)]],
                      uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;
    out.write(float4(restore(Y, C, lut, P, float2(gid)), 1.0), gid);
}

// Output: Rec.709 limited-range 4:2:0. One thread per 2x2 block.
// `scale` turns 8-bit code values into the texture's normalized value
// (1/255 for 8-bit planes, 256/65535 for 10-bit values in 16-bit containers).
kernel void renderYUV(texture2d<float> Y [[texture(0)]],
                      texture2d<float> C [[texture(1)]],
                      texture2d<float> lut [[texture(2)]],
                      texture2d<float, access::write> outY [[texture(3)]],
                      texture2d<float, access::write> outC [[texture(4)]],
                      constant Params &P [[buffer(0)]],
                      constant float &scale [[buffer(1)]],
                      uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= outC.get_width() || gid.y >= outC.get_height()) return;
    const float3 k = float3(0.2126, 0.7152, 0.0722);
    float3 sum = 0.0;
    for (uint dy = 0; dy < 2; dy++) {
        for (uint dx = 0; dx < 2; dx++) {
            uint2 q = gid * 2 + uint2(dx, dy);
            float3 rgb = restore(Y, C, lut, P, float2(q));
            sum += rgb;
            outY.write(float4((16.0 + 219.0 * dot(rgb, k)) * scale), q);
        }
    }
    float3 m = sum * 0.25;
    float ym = dot(m, k);
    float cb = 128.0 + 224.0 * (m.b - ym) / 1.8556;
    float cr = 128.0 + 224.0 * (m.r - ym) / 1.5748;
    outC.write(float4(cb * scale, cr * scale, 0.0, 0.0), gid);
}

struct VOut {
    float4 pos [[position]];
    float2 uv;
};

vertex VOut displayVertex(uint vid [[vertex_id]], constant float4 &rect [[buffer(0)]]) {
    // rect: centre x, y and half size in normalized device coordinates
    float2 c = float2((vid & 1) ? 1.0 : -1.0, (vid & 2) ? -1.0 : 1.0);
    VOut o;
    o.pos = float4(rect.xy + c * rect.zw, 0.0, 1.0);
    o.uv = float2(c.x * 0.5 + 0.5, 0.5 - c.y * 0.5);
    return o;
}

fragment float4 displayFragment(VOut in [[stage_in]], texture2d<float> tex [[texture(0)]]) {
    constexpr sampler s(filter::linear, mip_filter::linear, address::clamp_to_edge);
    return float4(tex.sample(s, in.uv).rgb, 1.0);
}

// Crop marks: a frame around the picture's edges, drawn over the scan.
struct CropOut {
    float4 pos [[position]];
    float2 q;  // output pixel (edges at 0 and size)
};

struct CropParams {
    float4 corners[4];  // normalized device coordinates, in triangle strip order
    float4 size;        // output size in pixels, drawable pixels per output pixel, line width in drawable pixels
};

vertex CropOut cropVertex(uint vid [[vertex_id]], constant CropParams &P [[buffer(0)]]) {
    // a little larger than the picture, so that the outer half of the line fits
    float2 t = float2(vid & 1, vid >> 1);
    float2 m = (P.size.w + 2.0) / (P.size.z * P.size.xy);
    float2 e = t * (1.0 + 2.0 * m) - m;
    float2 o = P.corners[0].xy, dx = P.corners[1].xy - o, dy = P.corners[2].xy - o;
    CropOut v;
    v.pos = float4(o + dx * e.x + dy * e.y, 0.0, 1.0);
    v.q = e * P.size.xy;
    return v;
}

fragment float4 cropFragment(CropOut in [[stage_in]], constant CropParams &P [[buffer(0)]]) {
    // distance to the frame, in drawable pixels
    float2 d2 = abs(in.q - P.size.xy * 0.5) - P.size.xy * 0.5;
    float d = abs(max(d2.x, d2.y)) * P.size.z;
    float half_ = P.size.w * 0.5;
    float line = clamp(half_ - d + 0.5, 0.0, 1.0);
    float edge = clamp(half_ + 1.0 - d + 0.5, 0.0, 1.0) * 0.5;  // dark rim: visible on bright film too
    float a = max(line, edge);
    if (a <= 0.0) discard_fragment();
    return float4(float3(line), a);  // premultiplied
}
"""#
