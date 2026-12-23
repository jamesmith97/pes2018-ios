#version 450
// FXAA: a post-process anti-aliasing pass in the spirit of Timothy Lottes' FXAA 3.11
// (quality preset, 12 edge-search steps), written fresh for this port. It smooths the
// edges multisampling leaves -- alpha-tested goal nets and hair, thin pitch lines,
// shader-made edges -- on the finished frame.
//
// Interface (upscaler.cpp): set 0, binding 0 the frame, binding 1 a linear clamp sampler;
// push constants at 16: 1/source size, 1/output size. The pass may draw at another size
// than the source: it samples by normalised coordinates.
//
// Build: glslangValidator -V --vn fxaa_ps -o ../fxaa_ps.h fxaa_ps.frag
layout(set = 0, binding = 0) uniform texture2D frame;
layout(set = 0, binding = 1) uniform sampler linearClamp;
layout(push_constant) uniform Constants
{
    layout(offset = 16) vec2 rcpSource;
    layout(offset = 24) vec2 rcpOutput;
} c;
layout(location = 0) out vec4 colour;

const float kEdgeThreshold = 0.125;    // minimum local contrast to count as an edge
const float kEdgeThresholdMin = 0.0312; // below this luma range, a dark area is left alone
const float kSubpix = 0.35;            // how much sub-pixel aliasing is removed (0.75 smeared shirt numbers)
const int kSteps = 12;
const float kStepSize[12] = float[](1.0, 1.0, 1.0, 1.0, 1.0, 1.5, 2.0, 2.0, 2.0, 2.0, 4.0, 8.0);

vec3 Fetch(vec2 uv) { return textureLod(sampler2D(frame, linearClamp), uv, 0.0).rgb; }
float Luma(vec3 rgb) { return sqrt(dot(rgb, vec3(0.299, 0.587, 0.114))); }
float LumaAt(vec2 uv) { return Luma(Fetch(uv)); }

void main()
{
    const vec2 uv = gl_FragCoord.xy * c.rcpOutput;
    const vec2 px = c.rcpSource;
    const vec3 centre = Fetch(uv);
    const float lumaM = Luma(centre);
    const float lumaN = LumaAt(uv + vec2(0.0, -px.y));
    const float lumaS = LumaAt(uv + vec2(0.0, px.y));
    const float lumaW = LumaAt(uv + vec2(-px.x, 0.0));
    const float lumaE = LumaAt(uv + vec2(px.x, 0.0));
    const float maxLuma = max(lumaM, max(max(lumaN, lumaS), max(lumaW, lumaE)));
    const float minLuma = min(lumaM, min(min(lumaN, lumaS), min(lumaW, lumaE)));
    const float range = maxLuma - minLuma;
    if (range < max(kEdgeThresholdMin, maxLuma * kEdgeThreshold))
    {
        colour = vec4(centre, 1.0);
        return;
    }

    const float lumaNW = LumaAt(uv + vec2(-px.x, -px.y));
    const float lumaNE = LumaAt(uv + vec2(px.x, -px.y));
    const float lumaSW = LumaAt(uv + vec2(-px.x, px.y));
    const float lumaSE = LumaAt(uv + vec2(px.x, px.y));

    // Sub-pixel blend: how far the centre sits from its neighbourhood's average.
    const float average = (2.0 * (lumaN + lumaS + lumaW + lumaE) + lumaNW + lumaNE + lumaSW + lumaSE) / 12.0;
    float subpix = clamp(abs(average - lumaM) / range, 0.0, 1.0);
    subpix = (-2.0 * subpix + 3.0) * subpix * subpix;
    subpix = subpix * subpix * kSubpix;

    // Horizontal or vertical edge.
    const float edgeH = abs(lumaNW - 2.0 * lumaW + lumaSW) + 2.0 * abs(lumaN - 2.0 * lumaM + lumaS) +
                        abs(lumaNE - 2.0 * lumaE + lumaSE);
    const float edgeV = abs(lumaNW - 2.0 * lumaN + lumaNE) + 2.0 * abs(lumaW - 2.0 * lumaM + lumaE) +
                        abs(lumaSW - 2.0 * lumaS + lumaSE);
    const bool horizontal = edgeV >= edgeH;   // the edge runs along x: step across it in y

    float luma1 = horizontal ? lumaN : lumaW;
    float luma2 = horizontal ? lumaS : lumaE;
    const float gradient1 = abs(luma1 - lumaM);
    const float gradient2 = abs(luma2 - lumaM);
    const bool steeper1 = gradient1 >= gradient2;
    const float gradientScaled = 0.25 * max(gradient1, gradient2);
    float stepLength = horizontal ? px.y : px.x;
    float lumaLocal;
    if (steeper1) { stepLength = -stepLength; lumaLocal = 0.5 * (luma1 + lumaM); }
    else lumaLocal = 0.5 * (luma2 + lumaM);

    // Walk along the edge both ways, half a texel off it, until its end.
    vec2 edgeUv = uv;
    if (horizontal) edgeUv.y += stepLength * 0.5; else edgeUv.x += stepLength * 0.5;
    const vec2 along = horizontal ? vec2(px.x, 0.0) : vec2(0.0, px.y);
    vec2 uv1 = edgeUv - along * kStepSize[0];
    vec2 uv2 = edgeUv + along * kStepSize[0];
    float end1 = LumaAt(uv1) - lumaLocal;
    float end2 = LumaAt(uv2) - lumaLocal;
    bool done1 = abs(end1) >= gradientScaled;
    bool done2 = abs(end2) >= gradientScaled;
    for (int i = 1; i < kSteps && !(done1 && done2); i++)
    {
        if (!done1) { uv1 -= along * kStepSize[i]; end1 = LumaAt(uv1) - lumaLocal; done1 = abs(end1) >= gradientScaled; }
        if (!done2) { uv2 += along * kStepSize[i]; end2 = LumaAt(uv2) - lumaLocal; done2 = abs(end2) >= gradientScaled; }
    }

    const float distance1 = horizontal ? (uv.x - uv1.x) : (uv.y - uv1.y);
    const float distance2 = horizontal ? (uv2.x - uv.x) : (uv2.y - uv.y);
    const bool nearer1 = distance1 < distance2;
    const float distanceNear = min(distance1, distance2);
    const float edgeLength = distance1 + distance2;
    const float pixelOffset = -distanceNear / edgeLength + 0.5;
    // Only blend when the centre is on the side of the edge the nearer end says it is.
    const bool centreSmaller = lumaM < lumaLocal;
    const bool correct = ((nearer1 ? end1 : end2) < 0.0) != centreSmaller;
    const float edgeOffset = correct ? pixelOffset : 0.0;
    const float offset = max(edgeOffset, subpix);

    vec2 finalUv = uv;
    if (horizontal) finalUv.y += offset * stepLength; else finalUv.x += offset * stepLength;
    colour = vec4(Fetch(finalUv), 1.0);
}
