//
//  ScrcpyShaders.metal
//  AirSync
//
//  Created by Sameera Wijerathna on 2026-04-01.
//

#include <metal_stdlib>
using namespace metal;

struct VertexOut {
    float4 position [[position]];
    float2 texCoord;
};

vertex VertexOut video_vertex(uint vertexID [[vertex_id]]) {
    const float2 vertices[] = {
        {-1, -1}, {0, 1},
        { 1, -1}, {1, 1},
        {-1,  1}, {0, 0},
        { 1,  1}, {1, 0}
    };
    
    VertexOut out;
    out.position = float4(vertices[vertexID * 2], 0, 1);
    out.texCoord = vertices[vertexID * 2 + 1];
    return out;
}

fragment float4 video_fragment(VertexOut in [[stage_in]],
                              texture2d<float, access::sample> textureY [[texture(0)]],
                              texture2d<float, access::sample> textureUV [[texture(1)]],
                              constant bool &isBT601 [[buffer(0)]]) {

    sampler s(address::clamp_to_edge, filter::linear);

    float y = (textureY.sample(s, in.texCoord).r - 16.0 / 255.0) * (255.0 / 219.0);
    float2 uv = (textureUV.sample(s, in.texCoord).rg - 128.0 / 255.0) * (255.0 / 224.0);

    float4 k = isBT601 ? float4(1.402, 0.344136, 0.714136, 1.772)
                       : float4(1.5748, 0.1873, 0.4681, 1.8556);

    return float4(y + k.x * uv.y, y - k.y * uv.x - k.z * uv.y, y + k.w * uv.x, 1.0);
}
