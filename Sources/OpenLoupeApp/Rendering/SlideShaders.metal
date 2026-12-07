#include <metal_stdlib>
using namespace metal;

struct TileVertexUniforms {
    float4 tileRect;      // x0, y0, x1, y1 in viewport pixels (top-left origin; shared edges bit-identical)
    float4 uvRect;        // u0, v0, uWidth, vHeight in normalized [0, 1] texture coords
    float2 viewportSize;  // width, height in viewport pixels
};

struct FluorescenceUniforms {
    float3 colorRGB;
    float minLevel;
    float invRange;
    float invGamma;
    int componentIndex;   // 0=R, 1=G, 2=B, 3=A (for single-channel textures use 0)
    int _pad;
};

struct VertexOut {
    float4 position [[position]];
    float2 uv;
};

vertex VertexOut slideQuadVertex(
    uint vertexID [[vertex_id]],
    constant TileVertexUniforms &u [[buffer(0)]]
) {
    // Two triangles covering unit quad [0, 1] x [0, 1]
    constexpr float2 corners[6] = {
        float2(0.0, 0.0),
        float2(1.0, 0.0),
        float2(0.0, 1.0),
        float2(1.0, 0.0),
        float2(1.0, 1.0),
        float2(0.0, 1.0)
    };
    float2 c = corners[vertexID];
    float2 px = mix(u.tileRect.xy, u.tileRect.zw, c);

    // Convert top-left pixel coordinates to Metal NDC [-1, 1]
    float2 ndc;
    ndc.x = (px.x / max(u.viewportSize.x, 1.0)) * 2.0 - 1.0;
    ndc.y = 1.0 - (px.y / max(u.viewportSize.y, 1.0)) * 2.0;

    VertexOut out;
    out.position = float4(ndc, 0.0, 1.0);
    out.uv = u.uvRect.xy + c * u.uvRect.zw;
    return out;
}

fragment float4 brightfieldTileFragment(
    VertexOut in [[stage_in]],
    texture2d<float> tileTex [[texture(0)]],
    sampler tileSampler [[sampler(0)]]
) {
    float4 c = tileTex.sample(tileSampler, in.uv);
    return float4(c.rgb, 1.0);
}

fragment float4 fluorescenceTileFragment(
    VertexOut in [[stage_in]],
    texture2d<float> tileTex [[texture(0)]],
    sampler tileSampler [[sampler(0)]],
    constant FluorescenceUniforms &u [[buffer(0)]]
) {
    float4 sampled = tileTex.sample(tileSampler, in.uv);
    float raw = sampled.r;
    if (u.componentIndex == 1) {
        raw = sampled.g;
    } else if (u.componentIndex == 2) {
        raw = sampled.b;
    } else if (u.componentIndex == 3) {
        raw = sampled.a;
    }
    float norm = clamp((raw - u.minLevel) * u.invRange, 0.0, 1.0);
    float val = (abs(u.invGamma - 1.0) < 0.001) ? norm : pow(norm, u.invGamma);
    return float4(val * u.colorRGB, 1.0);
}
