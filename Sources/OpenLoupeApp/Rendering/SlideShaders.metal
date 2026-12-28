#include <metal_stdlib>
using namespace metal;

struct TileVertexUniforms {
    float4 tileRect;      // x0, y0, x1, y1 in viewport pixels (top-left origin; shared edges bit-identical)
    float4 uvRect;        // u0, v0, uWidth, vHeight in normalized [0, 1] texture coords
    float2 viewportSize;  // width, height in viewport pixels
};

struct BrightfieldUniforms {
    float4 uvBounds;      // minU, minV, maxU, maxV valid region inside texture
    float texelScale;     // screen physical pixels per source texel (>1.0 = magnifying)
    float brightness;     // additive offset in [-0.5, 0.5]
    float contrast;       // multiplier around 0.5 in [0.5, 2.0]
    float invGamma;       // 1.0 / max(gamma, 0.05)
    float saturation;     // Rec. 709 saturation multiplier in [0.0, 2.0]
    float _pad0;
    float _pad1;
    float _pad2;
};

struct FluorescenceUniforms {
    float4 uvBounds;      // minU, minV, maxU, maxV valid region inside texture
    float4 colorRGB;      // xyz = channel RGB tint
    float minLevel;
    float invRange;
    float invGamma;
    float texelScale;     // screen physical pixels per source texel (>1.0 = magnifying)
    int componentIndex;   // 0=R, 1=G, 2=B, 3=A (for single-channel textures use 0)
    int _pad0;
    int _pad1;
    int _pad2;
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

static inline float4 sampleSharpTile(
    texture2d<float> tileTex,
    sampler tileSampler,
    float2 uv,
    float4 uvBounds,
    float texelScale
) {
    float2 texSize = float2(tileTex.get_width(), tileTex.get_height());
    float2 invTexSize = 1.0 / max(texSize, float2(1.0));
    float2 minUV = uvBounds.xy + 0.5 * invTexSize;
    float2 maxUV = max(minUV, uvBounds.zw - 0.5 * invTexSize);

    if (texelScale > 1.02) {
        // Monotonic sharp-bilinear magnification: crisp anti-aliased edges over ~1 screen pixel
        // without negative-lobe ringing or padding bleed past uvBounds.
        float2 p = uv * texSize - 0.5;
        float2 i = floor(p);
        float2 f = p - i;
        float sharpness = clamp(texelScale, 1.0, 4.0);
        float2 fSharp = clamp((f - 0.5) * sharpness + 0.5, 0.0, 1.0);
        float2 uvSharp = clamp((i + fSharp + 0.5) * invTexSize, minUV, maxUV);
        return tileTex.sample(tileSampler, uvSharp, level(0.0));
    }

    // Crisp hardware-mipmapped anisotropic trilinear sampling with subtle negative LOD bias.
    float2 clampedUV = clamp(uv, minUV, maxUV);
    return tileTex.sample(tileSampler, clampedUV, bias(-0.25));
}

fragment float4 brightfieldTileFragment(
    VertexOut in [[stage_in]],
    texture2d<float> tileTex [[texture(0)]],
    sampler tileSampler [[sampler(0)]],
    constant BrightfieldUniforms &u [[buffer(0)]]
) {
    float3 rgb = sampleSharpTile(tileTex, tileSampler, in.uv, u.uvBounds, u.texelScale).rgb;
    if (abs(u.brightness) >= 1e-4 || abs(u.contrast - 1.0) >= 1e-4) {
        rgb = clamp((rgb - 0.5) * u.contrast + 0.5 + u.brightness, 0.0, 1.0);
    }
    if (abs(u.invGamma - 1.0) >= 0.001) {
        rgb = pow(max(rgb, float3(0.0)), float3(u.invGamma));
    }
    if (abs(u.saturation - 1.0) >= 0.001) {
        float luma = dot(rgb, float3(0.2126, 0.7152, 0.0722));
        rgb = clamp(mix(float3(luma), rgb, u.saturation), 0.0, 1.0);
    }
    return float4(rgb, 1.0);
}

fragment float4 fluorescenceTileFragment(
    VertexOut in [[stage_in]],
    texture2d<float> tileTex [[texture(0)]],
    sampler tileSampler [[sampler(0)]],
    constant FluorescenceUniforms &u [[buffer(0)]]
) {
    float4 sampled = sampleSharpTile(tileTex, tileSampler, in.uv, u.uvBounds, u.texelScale);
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
    return float4(val * u.colorRGB.xyz, 1.0);
}

struct SolidColorUniforms {
    float4 color;
};

fragment float4 solidColorFragment(
    VertexOut in [[stage_in]],
    constant SolidColorUniforms &u [[buffer(0)]]
) {
    return u.color;
}
