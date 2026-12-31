#version 440

layout(location = 0) in vec2 position;
layout(location = 1) in vec2 texcoord;

layout(location = 0) out vec2 v_uv;

layout(std140, binding = 0) uniform buf {
    vec4 rectScaleOffset; // xy = scale, zw = offset in NDC
} ubuf;

out gl_PerVertex {
    vec4 gl_Position;
};

void main() {
    v_uv = texcoord;
    vec2 ndc = position * ubuf.rectScaleOffset.xy + ubuf.rectScaleOffset.zw;
    gl_Position = vec4(ndc, 0.0, 1.0);
}
