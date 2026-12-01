let streamShader = """
#include <metal_stdlib>
using namespace metal;
struct Vertex { float4 position [[position]]; float2 uv; };
struct Uniforms { float4 rect; float2 maskScale; float hasVideo; float linearSampling; };
vertex Vertex vertexMain(uint id [[vertex_id]], constant Uniforms &u [[buffer(0)]]) {
    float2 corner = float2(id & 1, id >> 1);
    Vertex out;
    out.position = float4(u.rect.xy + corner * u.rect.zw, 0, 1);
    out.uv = float2(corner.x, 1 - corner.y);
    return out;
}
fragment float4 fragmentMain(Vertex in [[stage_in]], constant Uniforms &u [[buffer(0)]],
                             texture2d<float> exact [[texture(0)]], texture2d<float> mask [[texture(1)]],
                             texture2d<float> luma [[texture(2)]], texture2d<float> chroma [[texture(3)]],
                             sampler s [[sampler(0)]], sampler nearest [[sampler(1)]]) {
    bool video = false;
    bool seam = false;
    if (u.hasVideo > 0.5) {
        float2 maskUV = in.uv * u.maskScale;
        video = mask.sample(nearest, maskUV).r > 0.5;
        if (u.linearSampling > 0.5) {
            // The other layer can hold stale or missing pixels. Switch to the nearest pixel
            // only where a bilinear sample would touch a cell owned by the other layer.
            float2 maskSize = float2(mask.get_width(), mask.get_height());
            float2 halfPixel = 0.5 * u.maskScale / float2(exact.get_width(), exact.get_height());
            float2 offset = fract(maskUV * maskSize) - 0.5;
            bool2 edge = abs(offset) > 0.5 - halfPixel * maskSize;
            float2 across = sign(offset) * halfPixel;
            seam = (edge.x && (mask.sample(nearest, maskUV + float2(across.x, 0)).r > 0.5) != video)
                || (edge.y && (mask.sample(nearest, maskUV + float2(0, across.y)).r > 0.5) != video)
                || (all(edge) && (mask.sample(nearest, maskUV + across).r > 0.5) != video);
        }
    }
    if (video) {
        // Full-range BT.709, as the host encodes it.
        float y = (seam ? luma.sample(nearest, in.uv) : luma.sample(s, in.uv)).r;
        float2 c = (seam ? chroma.sample(nearest, in.uv) : chroma.sample(s, in.uv)).rg - (128.0 / 255.0);
        return float4(y + 1.5748 * c.y, y - 0.1873 * c.x - 0.4681 * c.y, y + 1.8556 * c.x, 1);
    }
    return seam ? exact.sample(nearest, in.uv) : exact.sample(s, in.uv);
}
"""
