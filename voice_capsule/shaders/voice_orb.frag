#version 460 core
// 液态金属圆点，移植自 docs/superpowers/specs/2026-12-06-voice-orb-prototype.html 的 B 风格。
// 输出预乘 alpha。随时间变化的标量在 OrbMotion 里算好，这里只负责画。
precision highp float;

#include <flutter/runtime_effect.glsl>

uniform float uSize;   // 画布边长 (逻辑像素)
uniform float uPixel;  // 一个物理像素对应的逻辑像素
uniform float uTime;
uniform float uLevel;  // 音量 0-1
uniform float uScale;  // 圆点缩放，含就绪弹跳
uniform float uWaves;  // 向外光波强度
uniform float uArcs;   // 向内弧线强度
uniform float uBurst;  // 就绪光波进度，1 表示没有
uniform float uBoost;  // 小尺寸提亮 0-1
uniform vec3 uA;       // 主色
uniform vec3 uB;       // 亮色

out vec4 fragColor;

float sq(float x) { return x * x; }

// cs: 绕 y 轴旋转角的余弦和正弦，每像素只算一次
float blob(vec3 p, vec2 cs) {
  float x = p.x * cs.x - p.z * cs.y;
  float z = p.x * cs.y + p.z * cs.x;
  float d = sin(x * 3.1 + uTime * 1.7) * sin(p.y * 2.7 + uTime * 1.3) * sin(z * 2.9 - uTime * 1.1);
  return length(p) - 0.66 - (0.05 + 0.17 * uLevel) * d - 0.06 * uLevel;
}

vec3 env(vec3 r) {
  float k = smoothstep(-0.7, 0.9, r.y);
  vec3 c = mix(uA * mix(0.34, 0.80, uBoost), mix(uA, uB, mix(0.35, 0.45, uBoost)), k);
  c += vec3(smoothstep(0.80, 0.97, dot(r, normalize(vec3(-0.5, 0.75, 0.55)))));
  c += uB * 0.8 * smoothstep(0.55, 1.0, dot(r, normalize(vec3(0.8, -0.35, 0.35))));
  return c;
}

// 圆点窗口高 120，画布高 150，窗口上下边缘在半径 1.36 处。
// 下面三种光波的行程都在它以内走完，淡出时仍是完整的一圈。

// 向外扩散的光波，f 是进度
float wave(float d, float f) {
  return exp(-sq((d - mix(0.72, 1.24, f)) / mix(0.035, 0.07, f))) * sq(1.0 - f);
}

// 向内聚拢的断开弧线，e 是进度
float arc(float d, float e, float angle) {
  return exp(-sq((d - mix(1.24, 0.62, e * e)) / 0.03)) * sin(e * 3.1416) *
         smoothstep(0.1, 0.9, 0.5 + 0.5 * cos(angle));
}

float halo(vec2 p, float d) {
  float g = 0.0;
  if (uWaves > 0.0) {
    float f = uTime * 0.42;
    float side = 0.65 + 0.35 * dot(p / max(d, 1e-4), normalize(vec2(-0.5, 0.8)));
    g += (wave(d, fract(f)) + wave(d, fract(f + 0.5))) * (0.28 + 0.75 * uLevel) * uWaves * side;
  }
  // 弧线不会进到 0.4 以内，跳过中心也避开 atan(0, 0)
  if (uArcs > 0.0 && d > 0.4) {
    float e = uTime * 0.95;
    float angle = atan(p.y, p.x) * 3.0 + uTime * 2.6;
    g += (arc(d, fract(e), angle) + arc(d, fract(e + 0.5), angle + 1.6)) * 0.75 * uArcs;
  }
  if (uBurst < 1.0) {
    float v = 1.0 - sq(1.0 - uBurst);
    g += exp(-sq((d - mix(0.62, 1.22, v)) / mix(0.05, 0.08, v))) * (1.0 - uBurst) * 0.95;
  }
  // 光波外缘的余光在窗口边缘之前归零
  return clamp(g * (1.0 - smoothstep(1.20, 1.35, d)), 0.0, 1.0);
}

vec3 shade(vec3 q, vec2 cs) {
  // 四面体采样求法线，比中心差分少两次求值
  vec2 e = vec2(0.004, -0.004);
  vec3 n = normalize(e.xyy * blob(q + e.xyy, cs) + e.yyx * blob(q + e.yyx, cs) +
                     e.yxy * blob(q + e.yxy, cs) + e.xxx * blob(q + e.xxx, cs));
  vec3 c = env(reflect(vec3(0.0, 0.0, -1.0), n));
  c *= 0.75 + 0.25 * max(dot(n, normalize(vec3(-0.45, 0.7, 0.6))), 0.0);
  float rim = 1.0 - max(n.z, 0.0);
  c = mix(c, mix(uB, vec3(1.0), 0.5), rim * rim * rim * 0.5);
  return min(c, vec3(1.0));
}

vec4 metal(vec2 p, float aa) {
  vec4 o = vec4(0.0);
  // 包围球之外直接跳过，球内从球面开始步进
  float bound = 0.71 + 0.23 * uLevel + aa;
  float h = bound * bound - dot(p, p);
  if (h > 0.0) {
    h = sqrt(h);
    vec2 cs = vec2(cos(uTime * 0.5), sin(uTime * 0.5));
    // xyz 是离表面最近的位置，w 是那里的距离
    vec4 near = vec4(p, h, 9.0);
    float z = h;
    // 最多 80 步：多数像素约 10 步命中，擦过轮廓的视线收敛慢，步数不够轮廓会缺口。
    // 命中或穿出后跳过剩余步数，分两层是为了一次跳过 8 步；
    // 不用 break，否则 GLES 2 版本会变成它不支持的无限循环
    for (int i = 0; i < 10; i++) {
      if (near.w >= 0.002 && z > -h) {
        for (int j = 0; j < 8; j++) {
          if (near.w >= 0.002 && z > -h) {
            float s = blob(vec3(p, z), cs);
            near = s < near.w ? vec4(p, z, s) : near;
            z -= s * 0.75;
          }
        }
      }
    }
    float m = 1.0 - smoothstep(0.002, aa, near.w);
    if (m > 0.0) o = vec4(shade(near.xyz, cs) * m, m);
  }
  return o;
}

void main() {
  vec2 p = (FlutterFragCoord().xy * 2.0 - uSize) / uSize * 1.7;
  p.y = -p.y;  // Flutter 的 y 轴向下，与 WebGL 相反
  float g = halo(p, length(p));
  vec4 o = metal(p / uScale, uPixel * 3.4 / uSize / uScale * 1.92);
  fragColor = o + vec4(uA * g, g) * (1.0 - o.a);
}
