#ifndef LUMEN_RAW_BAYER_PIPELINE
#define LUMEN_RAW_BAYER_PIPELINE
#include <metal_stdlib>
using namespace metal;

namespace bayer {
static constant float3 p3Luma = float3(0.2289746f, 0.6917385f, 0.0792869f);
inline float high(float3 v) { return max(v.r, max(v.g, v.b)); }
inline float low(float3 v) { return min(v.r, min(v.g, v.b)); }
inline uint site(int2 p) { return uint((p.x & 1) | ((p.y & 1) << 1)); }

// Reflect without duplicating the boundary pixel, preserving CFA parity.
inline uint2 reflectSite(int2 p, int2 last) {
    return uint2(last - int2(abs(last - int2(abs(p)))));
}

struct Stencil {
    float center;
    float4 cross1; // left, right, up, down
    float4 corners; // NW, SE, NE, SW
    float4 cross2;
};

// Use measured sensor codes only. Opposing support keeps an adjacent
// specular reflection from bleaching the unlit side of an edge.
inline float largestTap(float4 a) { return max(max(a.x,a.y),max(a.z,a.w)); }
inline float supported(float4 a) { return max(min(a.x,a.y), min(a.z,a.w)); }
inline float evidence(Stencil s) { return max(s.center, max(supported(s.cross1), supported(s.corners))); }

// Malvar-He-Cutler 5x5. Condition each tap by its CFA gain so the
// Laplacian corrections transfer detail in the same units across colors.
// All thirteen taps remain signed, including the negative filter lobes.
inline float3 mhc(Stencil s, uint channel, float3 wb) {
    bool green = channel == 1u || channel == 2u;
    float own = green ? wb.g : (channel == 0u ? wb.r : wb.b);
    float other = green ? wb.g : (channel == 0u ? wb.b : wb.r);
    float h = green ? (channel == 1u ? wb.r : wb.b) : wb.g;
    float v = green ? (channel == 1u ? wb.b : wb.r) : wb.g;
    float c = s.center * own;
    float4 a = s.cross1 * float4(h,h,v,v);
    float4 b = s.cross2 * own;
    float4 d = s.corners * other;
    float hx = a.x+a.y, vy = a.z+a.w;
    float xx = b.x+b.y, yy = b.z+b.w;
    float diag = (d.x+d.y)+(d.z+d.w);
    float3 rgb;
    if (green) {
        float horizontal = (5*c + 4*hx - xx - diag + 0.5f*yy) * 0.125f;
        float vertical = (5*c + 4*vy - yy - diag + 0.5f*xx) * 0.125f;
        rgb = channel == 1u ? float3(horizontal,c,vertical) : float3(vertical,c,horizontal);
    } else {
        float g = (4*c + 2*(hx+vy) - (xx+yy)) * 0.125f;
        float opposite = (6*c + 2*diag - 1.5f*(xx+yy)) * 0.125f;
        rgb = channel == 0u ? float3(c,g,opposite) : float3(opposite,g,c);
    }
    // On a steep neutral edge, alternating filter phases can produce a
    // colored zipper. Trust the central measurement only where the nearest
    // pair along the edge agrees with it and the same-color gradient is large.
    float gradient = max(abs(b.x-b.y), abs(b.z-b.w));
    float agreement = min(max(abs(a.x-c),abs(a.y-c)), max(abs(a.z-c),abs(a.w-c)));
    // For a slanted step neither axis need be flat. Accept a two-level
    // edge only when the same-color gradient is real and all intervening
    // samples (including the opposite CFA color) agree with those levels.
    float lo = min(c,-largestTap(-b)), hi = max(c,largestTap(b));
    float stepError = max(largestTap(min(abs(a-lo),abs(a-hi))),
                          largestTap(min(abs(d-lo),abs(d-hi))));
    stepError = max(stepError,min(abs(c-lo),abs(c-hi)));
    float strength = smoothstep(0.025f,0.12f,gradient) *
                     (1.0f-smoothstep(0.015f,0.075f,min(agreement,stepError)/max(gradient,0.001f)));
    // Fine neutral lines can have little two-pixel gradient at their
    // extrema. Check three parallel runs for matching phase across colors
    // before trusting the center at lower contrast.
    float4 deviation = abs(a-float4(c,c,c,c));
    float4 vertical = abs(d-a.xyyx);
    float4 horizontal = abs(d-a.zwzw);
    float vError = max(max(deviation.z,deviation.w),largestTap(vertical));
    float hError = max(max(deviation.x,deviation.y),largestTap(horizontal));
    float contrast = largestTap(deviation);
    float line = smoothstep(0.0005f,0.002f,contrast) *
                 (1.0f-smoothstep(0.04f,0.16f,min(vError,hError)/max(contrast,0.001f)));
    return mix(rgb,float3(c),max(strength,line));
}

// Reconstruct the unreliable chroma at constant P3 luminance. Fade most
// chroma before the measured safety knee, including WB-amplified near misses.
// A second, independent guard handles high post-matrix peaks and additive sums.
inline float3 recover(float3 rgb, float measured, float2 limits) {
    float y = dot(rgb,p3Luma);
    float sensor = smoothstep(0.76f*limits.x,0.99f*limits.x,measured);
    float clipped = smoothstep(limits.x,limits.y,measured);
    float keep = (1.0f-0.99f*sensor)*(1.0f-clipped);
    keep *= 1.0f-smoothstep(0.54f,0.91f,y);
    keep *= 1.0f-smoothstep(0.82f,1.32f,high(rgb));
    return y + (rgb-y)*keep;
}

// Unit slope at the join. Keep distinct tones past the measured
// 1.751 / 0.83354 normalized window peak for both PRO profiles.
inline float shoulder(float y, float knee) {
    if (y <= knee) return y;
    if (y >= 2.20f) return 1.0f;
    float room = 1.0f-knee;
    float x = y-knee;
    return knee + room*x/(room + (1.0f-room/(2.20f-knee))*x);
}

inline float naturalY(float y, float noiseToe) {
    float toe = min(0.015f, max(0.010f, 4.0f*noiseToe));
    float gain = 0.64f + 0.36f*smoothstep(0.0f,toe,y)
               + 0.32f*smoothstep(0.015f,0.06f,y)*(1.0f-smoothstep(0.28f,0.65f,y));
    if (y <= 0.65f) return y*gain;
    return shoulder(y,0.65f);
}

// Compress only the outlying chroma, along a constant-luminance line.
// The rational join has unit slope and approaches the gamut limit smoothly.
inline float3 gamut(float3 rgb, float y, float mapped, bool natural) {
    if (y <= 0.0f || mapped <= 0.0f) return float3(0);
    if (mapped >= 1.0f) return float3(1);
    float saturation = (high(rgb)-low(rgb))/max(high(rgb),1e-7f);
    float vibrance = natural ? 1.0f + 0.22f*saturate(1.0f-saturation) : 1.0f;
    float keep = smoothstep(0.0f,0.015f,y)*(1.0f-smoothstep(0.56f,0.93f,y));
    float3 chroma = (rgb-y)*(keep*vibrance*mapped/y);
    float extent = max(high(chroma)/(1.0f-mapped),-low(chroma)/mapped);
    float scale = extent > 0.8f ? (1.0f-0.04f/(extent-0.6f))/extent : 1.0f;
    return saturate(mapped+chroma*scale);
}

inline float3 proDisplay(float3 rgb, bool natural, float toe) {
    float y = dot(rgb,p3Luma);
    return gamut(rgb,y,natural ? naturalY(y,toe) : shoulder(y,0.78f),natural);
}

inline float3 longDisplay(float3 rgb) {
    float y = dot(rgb,p3Luma);
    // Integrations have no finite sensor white. Retain their extended
    // luminance in the snapshot and roll off only the display branch.
    float mapped = y <= 0.65f ? y : 1.0f-0.1225f/(y-0.30f);
    return gamut(rgb,y,mapped,false);
}

inline float3 encodeP3(float3 linear) {
    return select(1.055f*pow(max(linear,0.0f),float3(1.0f/2.4f))-0.055f,
                  12.92f*linear,linear <= 0.0031308f);
}
}
#endif
