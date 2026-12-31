// Copyright (C) 2023-2026  Lightpanda (Selecy SAS)
//
// Francis Bouvier <francis@lightpanda.io>
// Pierre Tachoire <pierre@lightpanda.io>
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU Affero General Public License as
// published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU Affero General Public License for more details.
//
// You should have received a copy of the GNU Affero General Public License
// along with this program.  If not, see <https://www.gnu.org/licenses/>.

//! Real-world shaders (FingerprintJS, Shadertoy, three.js and friends) that
//! Chrome compiles without errors: they must compile, link and run here.

const std = @import("std");
const glsl = @import("../glsl.zig");

const testing = std.testing;

const Pair = struct { name: []const u8, vs: []const u8, fs: []const u8, opts: glsl.Options = .{} };

const pairs = [_]Pair{
    .{
        .name = "fingerprintjs",
        .vs =
        \\attribute vec2 attrVertex;varying vec2 varyinTexCoordinate;uniform vec2 uniformOffset;void main(){varyinTexCoordinate=attrVertex+uniformOffset;gl_Position=vec4(attrVertex,0,1);}
        ,
        .fs =
        \\precision mediump float;varying vec2 varyinTexCoordinate;void main() {gl_FragColor=vec4(varyinTexCoordinate,0,1);}
        ,
    },
    .{
        .name = "shadertoy raymarcher",
        .vs =
        \\attribute vec4 p;
        \\void main() { gl_Position = p; }
        ,
        .fs =
        \\precision highp float;
        \\uniform vec3 iResolution;
        \\uniform float iTime;
        \\uniform vec4 iMouse;
        \\#define PI 3.14159265359
        \\#define TAU (2.0*PI)
        \\#define ROT(a) mat2(cos(a), sin(a), -sin(a), cos(a))
        \\#define saturate(x) clamp(x, 0.0, 1.0)
        \\
        \\float hash21(vec2 p) {
        \\  p = fract(p * vec2(123.34, 456.21));
        \\  p += dot(p, p + 45.32);
        \\  return fract(p.x * p.y);
        \\}
        \\
        \\float sdBox(in vec3 p, in vec3 b) {
        \\  vec3 q = abs(p) - b;
        \\  return length(max(q, 0.0)) + min(max(q.x, max(q.y, q.z)), 0.0);
        \\}
        \\
        \\float map(vec3 p) {
        \\  p.xz *= ROT(iTime * 0.3);
        \\  p.xy = ROT(0.5) * p.xy;
        \\  float d = sdBox(p, vec3(0.5));
        \\  d = min(d, length(p - vec3(0.0, 1.0, 0.0)) - 0.25);
        \\  return d;
        \\}
        \\
        \\vec3 calcNormal(vec3 p) {
        \\  const vec2 e = vec2(0.001, 0.0);
        \\  return normalize(vec3(map(p + e.xyy) - map(p - e.xyy),
        \\                        map(p + e.yxy) - map(p - e.yxy),
        \\                        map(p + e.yyx) - map(p - e.yyx)));
        \\}
        \\
        \\void mainImage(out vec4 fragColor, in vec2 fragCoord) {
        \\  vec2 uv = (fragCoord - 0.5 * iResolution.xy) / iResolution.y;
        \\  vec3 ro = vec3(0.0, 0.0, -3.0);
        \\  vec3 rd = normalize(vec3(uv, 1.5));
        \\  float t = 0.0;
        \\  vec3 col = vec3(0.0);
        \\  for (int i = 0; i < 64; i++) {
        \\    vec3 p = ro + rd * t;
        \\    float d = map(p);
        \\    if (d < 0.001) {
        \\      vec3 n = calcNormal(p);
        \\      float diff = saturate(dot(n, normalize(vec3(1.0, 2.0, -1.0))));
        \\      col = vec3(0.2, 0.4, 0.8) * diff + 0.1;
        \\      break;
        \\    }
        \\    t += d;
        \\    if (t > 20.0) break;
        \\  }
        \\  col += hash21(fragCoord) * 0.02;
        \\  col = pow(col, vec3(0.4545));
        \\  fragColor = vec4(col, 1.0);
        \\}
        \\
        \\void main() {
        \\  mainImage(gl_FragColor, gl_FragCoord.xy);
        \\}
        \\
        ,
    },
    .{
        .name = "three.js basic material",
        .vs =
        \\#version 300 es
        \\#define attribute in
        \\#define varying out
        \\#define texture2D texture
        \\precision highp float;
        \\precision highp int;
        \\precision highp sampler2D;
        \\precision highp samplerCube;
        \\precision highp sampler3D;
        \\precision highp sampler2DArray;
        \\precision highp sampler2DShadow;
        \\precision highp samplerCubeShadow;
        \\precision highp sampler2DArrayShadow;
        \\precision highp isampler2D;
        \\precision highp isampler3D;
        \\precision highp isamplerCube;
        \\precision highp isampler2DArray;
        \\precision highp usampler2D;
        \\precision highp usampler3D;
        \\precision highp usamplerCube;
        \\precision highp usampler2DArray;
        \\#define HIGH_PRECISION
        \\#define SHADER_TYPE MeshBasicMaterial
        \\#define SHADER_NAME MeshBasicMaterial
        \\#define USE_MAP
        \\uniform mat4 modelMatrix;
        \\uniform mat4 modelViewMatrix;
        \\uniform mat4 projectionMatrix;
        \\uniform mat4 viewMatrix;
        \\uniform mat3 normalMatrix;
        \\uniform vec3 cameraPosition;
        \\uniform bool isOrthographic;
        \\#ifdef USE_INSTANCING
        \\  attribute mat4 instanceMatrix;
        \\#endif
        \\attribute vec3 position;
        \\attribute vec3 normal;
        \\attribute vec2 uv;
        \\#define PI 3.141592653589793
        \\#define PI2 6.283185307179586
        \\#define RECIPROCAL_PI 0.3183098861837907
        \\#define EPSILON 1e-6
        \\#ifndef saturate
        \\#define saturate( a ) clamp( a, 0.0, 1.0 )
        \\#endif
        \\#define whiteComplement( a ) ( 1.0 - saturate( a ) )
        \\float pow2( const in float x ) { return x*x; }
        \\vec3 pow2( const in vec3 x ) { return x*x; }
        \\float average( const in vec3 v ) { return dot( v, vec3( 0.3333333 ) ); }
        \\highp float rand( const in vec2 uv ) {
        \\  const highp float a = 12.9898, b = 78.233, c = 43758.5453;
        \\  highp float dt = dot( uv.xy, vec2( a,b ) ), sn = mod( dt, PI );
        \\  return fract( sin( sn ) * c );
        \\}
        \\struct IncidentLight {
        \\  vec3 color;
        \\  vec3 direction;
        \\  bool visible;
        \\};
        \\vec3 transformDirection( in vec3 dir, in mat4 matrix ) {
        \\  return normalize( ( matrix * vec4( dir, 0.0 ) ).xyz );
        \\}
        \\mat3 transposeMat3( const in mat3 m ) {
        \\  mat3 tmp;
        \\  tmp[ 0 ] = vec3( m[ 0 ].x, m[ 1 ].x, m[ 2 ].x );
        \\  tmp[ 1 ] = vec3( m[ 0 ].y, m[ 1 ].y, m[ 2 ].y );
        \\  tmp[ 2 ] = vec3( m[ 0 ].z, m[ 1 ].z, m[ 2 ].z );
        \\  return tmp;
        \\}
        \\#ifdef USE_MAP
        \\  varying vec2 vMapUv;
        \\  uniform mat3 mapTransform;
        \\#endif
        \\void main() {
        \\#ifdef USE_MAP
        \\  vMapUv = ( mapTransform * vec3( uv, 1 ) ).xy;
        \\#endif
        \\  vec3 transformed = vec3( position );
        \\  vec4 mvPosition = vec4( transformed, 1.0 );
        \\  #ifdef USE_INSTANCING
        \\    mvPosition = instanceMatrix * mvPosition;
        \\  #endif
        \\  mvPosition = modelViewMatrix * mvPosition;
        \\  gl_Position = projectionMatrix * mvPosition;
        \\  vec3 objectNormal = vec3( normal );
        \\  #pragma unroll_loop_start
        \\  for ( int i = 0; i < 2; i ++ ) {
        \\    objectNormal += 0.0 * float( i );
        \\  }
        \\  #pragma unroll_loop_end
        \\}
        \\
        ,
        .fs =
        \\#version 300 es
        \\#define varying in
        \\layout(location = 0) out highp vec4 pc_fragColor;
        \\#define gl_FragColor pc_fragColor
        \\#define gl_FragDepthEXT gl_FragDepth
        \\#define texture2D texture
        \\#define textureCube texture
        \\#define texture2DProj textureProj
        \\#define texture2DLodEXT textureLod
        \\#define texture2DProjLodEXT textureProjLod
        \\#define textureCubeLodEXT textureLod
        \\#define texture2DGradEXT textureGrad
        \\#define texture2DProjGradEXT textureProjGrad
        \\#define textureCubeGradEXT textureGrad
        \\precision highp float;
        \\precision highp int;
        \\precision highp sampler2D;
        \\#define HIGH_PRECISION
        \\#define USE_MAP
        \\uniform mat4 viewMatrix;
        \\uniform vec3 cameraPosition;
        \\uniform bool isOrthographic;
        \\#define OPAQUE
        \\vec4 LinearTransferOETF( in vec4 value ) {
        \\  return value;
        \\}
        \\vec4 sRGBTransferOETF( in vec4 value ) {
        \\  return vec4( mix( pow( value.rgb, vec3( 0.41666 ) ) * 1.055 - vec3( 0.055 ), value.rgb * 12.92, vec3( lessThanEqual( value.rgb, vec3( 0.0031308 ) ) ) ), value.a );
        \\}
        \\vec4 linearToOutputTexel( vec4 value ) { return sRGBTransferOETF( value ); }
        \\uniform vec3 diffuse;
        \\uniform float opacity;
        \\#define PI 3.141592653589793
        \\#define saturate( a ) clamp( a, 0.0, 1.0 )
        \\#ifdef USE_MAP
        \\  uniform sampler2D map;
        \\  varying vec2 vMapUv;
        \\#endif
        \\struct ReflectedLight {
        \\  vec3 directDiffuse;
        \\  vec3 directSpecular;
        \\  vec3 indirectDiffuse;
        \\  vec3 indirectSpecular;
        \\};
        \\void main() {
        \\  vec4 diffuseColor = vec4( diffuse, opacity );
        \\  #ifdef USE_MAP
        \\    vec4 sampledDiffuseColor = texture2D( map, vMapUv );
        \\    diffuseColor *= sampledDiffuseColor;
        \\  #endif
        \\  ReflectedLight reflectedLight = ReflectedLight( vec3( 0.0 ), vec3( 0.0 ), vec3( 0.0 ), vec3( 0.0 ) );
        \\  reflectedLight.indirectDiffuse += vec3( 1.0 );
        \\  reflectedLight.indirectDiffuse *= diffuseColor.rgb;
        \\  vec3 outgoingLight = reflectedLight.indirectDiffuse;
        \\  #ifdef OPAQUE
        \\  diffuseColor.a = 1.0;
        \\  #endif
        \\  gl_FragColor = vec4( outgoingLight, diffuseColor.a );
        \\  gl_FragColor = linearToOutputTexel( gl_FragColor );
        \\}
        \\
        ,
        .opts = .{ .webgl2 = true },
    },
    .{
        .name = "points",
        .vs =
        \\attribute vec3 position;
        \\attribute float size;
        \\uniform mat4 mvp;
        \\varying float vAlpha;
        \\void main() {
        \\  vAlpha = clamp(size / 10.0, 0.0, 1.0);
        \\  gl_PointSize = size;
        \\  gl_Position = mvp * vec4(position, 1.0);
        \\}
        ,
        .fs =
        \\precision mediump float;
        \\varying float vAlpha;
        \\uniform sampler2D sprite;
        \\void main() {
        \\  vec2 c = gl_PointCoord - vec2(0.5);
        \\  if (dot(c, c) > 0.25) discard;
        \\  gl_FragColor = texture2D(sprite, gl_PointCoord) * vAlpha;
        \\}
        ,
    },
    .{
        .name = "essl3 features",
        .vs =
        \\#version 300 es
        \\layout(location = 0) in vec2 pos;
        \\in uint vid;
        \\flat out uint id;
        \\out vec2 uv;
        \\uniform mat3 xf;
        \\void main() {
        \\  id = vid + uint(gl_VertexID) + uint(gl_InstanceID);
        \\  uv = pos * 0.5 + 0.5;
        \\  mat3 m = transpose(inverse(xf));
        \\  gl_Position = vec4((m * vec3(pos, 1.0)).xy, 0.0, 1.0);
        \\}
        ,
        .fs =
        \\#version 300 es
        \\precision highp float;
        \\precision highp int;
        \\uniform highp usampler2D data;
        \\uniform highp isampler2D idata;
        \\uniform sampler2D img;
        \\uniform int mode;
        \\flat in uint id;
        \\in vec2 uv;
        \\layout(location = 0) out vec4 color;
        \\layout(location = 1) out uvec4 extra;
        \\const float weights[3] = float[3](0.25, 0.5, 0.25);
        \\struct Item { vec3 c; int k; };
        \\uint hash(uint x) {
        \\  x ^= x >> 16u;
        \\  x *= 0x7feb352du;
        \\  x ^= x >> 15u;
        \\  x *= 0x846ca68bu;
        \\  x ^= x >> 16u;
        \\  return x;
        \\}
        \\void main() {
        \\  ivec2 sz = textureSize(img, 0);
        \\  uvec4 d = texelFetch(data, ivec2(uv * vec2(sz)), 0);
        \\  ivec4 e = texelFetch(idata, ivec2(0, 0), 0);
        \\  vec3 acc = vec3(0.0);
        \\  for (int i = 0; i < weights.length(); ++i) {
        \\    acc += weights[i] * textureLod(img, uv + vec2(float(i - 1) / float(sz.x), 0.0), 0.0).rgb;
        \\  }
        \\  Item items[2];
        \\  items[0] = Item(vec3(1.0, 0.0, 0.0), 1);
        \\  items[1] = Item(vec3(0.0, 1.0, 0.0), 2);
        \\  int k = 0;
        \\  do { k++; } while (k < 3);
        \\  switch (mode) {
        \\    case 0: acc *= items[0].c; break;
        \\    case 1:
        \\    case 2: acc *= items[1].c; break;
        \\    default: acc = vec3(float(hash(id) & 255u) / 255.0);
        \\  }
        \\  uint bits = floatBitsToUint(acc.r) | uint(e.x << 2);
        \\  color = vec4(acc, float(k) / 3.0);
        \\  extra = uvec4(d.x, hash(bits), uint(sz.x) % 7u, ~d.w);
        \\}
        ,
        .opts = .{ .webgl2 = true },
    },
    .{
        .name = "derivatives",
        .vs =
        \\attribute vec2 p;
        \\varying vec2 vUv;
        \\void main() { vUv = p; gl_Position = vec4(p, 0.0, 1.0); }
        ,
        .fs =
        \\#extension GL_OES_standard_derivatives : enable
        \\precision mediump float;
        \\varying vec2 vUv;
        \\float grid(vec2 p) {
        \\  vec2 g = abs(fract(p - 0.5) - 0.5) / fwidth(p);
        \\  return 1.0 - min(min(g.x, g.y), 1.0);
        \\}
        \\void main() {
        \\  gl_FragColor = vec4(vec3(grid(vUv * 10.0)), 1.0);
        \\}
        ,
        .opts = .{ .derivatives = true },
    },
    .{
        .name = "matrices",
        .vs =
        \\attribute vec3 p;
        \\varying vec3 vN;
        \\void main() { vN = p; gl_Position = vec4(p, 1.0); }
        ,
        .fs =
        \\precision highp float;
        \\uniform mat4 m4;
        \\uniform mat3 m3;
        \\varying vec3 vN;
        \\mat3 cofactorInverse(mat3 m) {
        \\  float a00 = m[0][0], a01 = m[0][1], a02 = m[0][2];
        \\  float a10 = m[1][0], a11 = m[1][1], a12 = m[1][2];
        \\  float a20 = m[2][0], a21 = m[2][1], a22 = m[2][2];
        \\  float b01 = a22 * a11 - a12 * a21;
        \\  float b11 = -a22 * a10 + a12 * a20;
        \\  float b21 = a21 * a10 - a11 * a20;
        \\  float det = a00 * b01 + a01 * b11 + a02 * b21;
        \\  return mat3(b01, (-a22 * a01 + a02 * a21), (a12 * a01 - a02 * a11),
        \\              b11, (a22 * a00 - a02 * a20), (-a12 * a00 + a02 * a10),
        \\              b21, (-a21 * a00 + a01 * a20), (a11 * a00 - a01 * a10)) / det;
        \\}
        \\void main() {
        \\  mat3 n = mat3(m4);
        \\  mat4 big = mat4(m3);
        \\  mat2 small = mat2(m3);
        \\  vec3 r = cofactorInverse(n) * vN + (big * vec4(vN, 1.0)).xyz + vec3(small * vN.xy, 0.0);
        \\  r = matrixCompMult(n, m3) * r;
        \\  gl_FragColor = vec4(normalize(r) * 0.5 + 0.5, 1.0);
        \\}
        ,
    },
    .{
        .name = "misc",
        .vs =
        \\invariant gl_Position;
        \\attribute vec4 a_pos;
        \\uniform float u_scale;
        \\uniform vec4 u_arr[3];
        \\struct Inner { vec2 a; float b; };
        \\struct Outer { Inner in1; Inner in2[2]; vec3 c; };
        \\uniform Outer u_outer;
        \\varying vec4 v_color;
        \\float g_scale = u_scale * 2.0;
        \\const int N = 3;
        \\highp vec4 sumArr(const in vec4 arr[3]) {
        \\  vec4 s = vec4(0.0);
        \\  for (int i = 0; i < N; i++) s += arr[i];
        \\  return s;
        \\}
        \\void swap(inout float a, inout float b) { float t = a; a = b; b = t; }
        \\void main() {
        \\  float x = 1.0, y = 2.0;
        \\  swap(x, y);
        \\  vec4 p = a_pos;
        \\  p.xy *= g_scale;
        \\  p.zw = p.wz;
        \\  int k = 2;
        \\  k += k++ + --k;
        \\  bool ok = x > y && !(y == 0.0) || k != 3;
        \\  v_color = ok ? sumArr(u_arr) : vec4(u_outer.in1.a, u_outer.in2[1].b, u_outer.c.x);
        \\  v_color = (x += 1.0, v_color * x);
        \\  gl_Position = p;
        \\  gl_PointSize = 1.0;
        \\}
        ,
        .fs =
        \\precision mediump float;
        \\varying vec4 v_color;
        \\void main() { gl_FragColor = v_color; }
        ,
    },
    .{
        .name = "builtins essl1",
        .vs =
        \\void main() {
        \\  vec4 v = vec4(0.3, -0.7, 2.0, 0.0);
        \\  vec4 r = radians(v) + degrees(v) + sin(v) + cos(v) + tan(v) + asin(clamp(v, -1.0, 1.0)) + acos(clamp(v, -1.0, 1.0)) + atan(v) + atan(v, v + 1.0);
        \\  r += pow(abs(v), vec4(2.0)) + exp(v) + log(abs(v) + 1.0) + exp2(v) + log2(abs(v) + 1.0) + sqrt(abs(v)) + inversesqrt(abs(v) + 1.0);
        \\  r += abs(v) + sign(v) + floor(v) + ceil(v) + fract(v) + mod(v, 0.5) + mod(v, vec4(0.25)) + min(v, 0.1) + max(v, v.yxwz) + clamp(v, 0.0, 1.0);
        \\  r += mix(v, v * 2.0, 0.5) + step(0.5, v) + step(v, vec4(0.5)) + smoothstep(0.0, 1.0, v) + smoothstep(vec4(0.0), vec4(1.0), v);
        \\  r.x += length(v) + distance(v, -v) + dot(v, v);
        \\  r.xyz += cross(v.xyz, v.zyx) + normalize(v.xyz) + faceforward(v.xyz, v.zyx, v.xyz) + reflect(v.xyz, normalize(v.zyx)) + refract(normalize(v.xyz), normalize(v.zyx), 0.5);
        \\  bvec4 b = lessThan(v, vec4(0.5));
        \\  r += vec4(any(b) ? 1.0 : 0.0, all(not(b)) ? 1.0 : 0.0, float(equal(ivec2(1), ivec2(1)).x), float(notEqual(bvec2(true), bvec2(false)).y));
        \\  gl_Position = r;
        \\}
        ,
        .fs =
        \\precision mediump float;
        \\void main() { gl_FragColor = vec4(1.0); }
        ,
    },
    .{
        .name = "builtins essl3",
        .vs =
        \\#version 300 es
        \\void main() {
        \\  vec4 v = vec4(1.5, -2.5, 0.5, 3.0);
        \\  vec4 r = vec4(0.0);
        \\  r += sinh(v) + cosh(v) + tanh(v) + asinh(v) + atanh(clamp(v, -0.5, 0.5)) + acosh(abs(v) + 1.0);
        \\  r += trunc(v) + round(v) + roundEven(v) + vec4(isnan(v)) + vec4(isinf(v));
        \\  vec4 ip; r += modf(v, ip) + ip;
        \\  ivec4 iv = ivec4(v); r += vec4(abs(iv)) + vec4(sign(iv)) + vec4(min(iv, 1)) + vec4(clamp(iv, -1, 1));
        \\  uvec4 uv = uvec4(3u, 5u, 7u, 9u); r += vec4(max(uv, 4u));
        \\  r += vec4(intBitsToFloat(floatBitsToInt(v.x)), uintBitsToFloat(floatBitsToUint(v.y)), 0.0, 0.0);
        \\  r.xy += unpackSnorm2x16(packSnorm2x16(v.xy)) + unpackUnorm2x16(packUnorm2x16(v.zw)) + unpackHalf2x16(packHalf2x16(v.xy));
        \\  mat2x3 m = outerProduct(v.xyz, v.xy);
        \\  mat3x2 mt = transpose(m);
        \\  r.x += determinant(mat2(1.0, 2.0, 3.0, 4.0)) + mt[0][0] + m[1][2];
        \\  r += mix(v, -v, bvec4(true, false, true, false));
        \\  gl_Position = r;
        \\}
        ,
        .fs =
        \\#version 300 es
        \\precision mediump float;
        \\out vec4 o;
        \\void main() { o = vec4(1.0); }
        ,
        .opts = .{ .webgl2 = true },
    },
    .{
        .name = "textures",
        .vs =
        \\attribute vec4 p;
        \\void main() { gl_Position = p; }
        ,
        .fs =
        \\precision mediump float;
        \\uniform sampler2D t;
        \\void main() { gl_FragColor = texture2D(t, vec2(0.5), 1.0) + texture2DProj(t, vec3(0.5, 0.5, 2.0)) + texture2DProj(t, vec4(0.5, 0.5, 0.0, 2.0)); }
        ,
    },
    .{
        .name = "shadow and arrays",
        .vs =
        \\#version 300 es
        \\in vec4 p;
        \\void main() { gl_Position = p; }
        ,
        .fs =
        \\#version 300 es
        \\precision mediump float;
        \\uniform mediump sampler2DShadow s;
        \\uniform mediump sampler2DArray arr;
        \\uniform mediump sampler3D vol;
        \\out vec4 o;
        \\void main() { o = vec4(texture(s, vec3(0.5, 0.5, 0.3))) + texture(arr, vec3(0.5, 0.5, 1.0)) + texture(vol, vec3(0.5)) + textureOffset(arr, vec3(0.5), ivec2(1, 0)); }
        ,
        .opts = .{ .webgl2 = true },
    },
};

fn sample(_: *anyopaque, _: u32, _: glsl.SamplerDim, coord: [3]f32, _: ?f32, _: f32, _: ?f32) [4]u32 {
    return @bitCast([4]f32{ coord[0], coord[1], 0.5, 1 });
}

fn fetch(_: *anyopaque, _: u32, _: glsl.SamplerDim, coord: [3]i32, _: i32) [4]u32 {
    return .{ @bitCast(coord[0]), @bitCast(coord[1]), 7, 1 };
}

fn size(_: *anyopaque, _: u32, _: glsl.SamplerDim, _: i32) [3]i32 {
    return .{ 16, 8, 1 };
}

test "glsl: real-world shaders compile, link and run" {
    const gpa = testing.allocator;
    var ctx: u8 = 0;
    const sampler: glsl.Sampler = .{ .ctx = &ctx, .sample = sample, .fetch = fetch, .size = size };
    for (pairs) |pair| {
        errdefer std.debug.print("shader pair: {s}\n", .{pair.name});
        var opts = pair.opts;
        if (opts.webgl2) opts.max_draw_buffers = 8;
        const vr = try glsl.compile(gpa, .vertex, pair.vs, opts);
        defer gpa.free(vr.log);
        const vs = vr.shader orelse {
            std.debug.print("{s}\n", .{vr.log});
            return error.TestUnexpectedResult;
        };
        defer vs.deinit();
        const fr = try glsl.compile(gpa, .fragment, pair.fs, opts);
        defer gpa.free(fr.log);
        const fs = fr.shader orelse {
            std.debug.print("{s}\n", .{fr.log});
            return error.TestUnexpectedResult;
        };
        defer fs.deinit();
        const lr = try glsl.link(gpa, vs, fs, .{ .max_vertex_attribs = 16 });
        defer gpa.free(lr.log);
        const program = lr.program orelse {
            std.debug.print("{s}\n", .{lr.log});
            return error.TestUnexpectedResult;
        };
        defer program.deinit();

        // Plausible uniforms: identity matrices, 0.5 elsewhere, unit 0.
        const uniforms = try gpa.alloc(u32, program.uniform_slots);
        defer gpa.free(uniforms);
        for (program.uniforms) |u| {
            const n = u.type.components();
            for (0..@max(u.array_len, 1)) |e| {
                const at = uniforms[u.offset + e * n ..][0..n];
                switch (u.type.base()) {
                    .float => for (at, 0..) |*x, k| {
                        const v: f32 = if (u.type.columns() > 1) (if (k / u.type.rows() == k % u.type.rows()) 1 else 0) else 0.5;
                        x.* = @bitCast(v);
                    },
                    .int, .uint, .bool => @memset(at, 1),
                    .sampler => @memset(at, 0),
                }
            }
        }
        var exec = try glsl.Exec.init(gpa, program, sampler);
        defer exec.deinit();
        const attrib: [4]u32 = @bitCast([4]f32{ 0.5, 0.25, 0.75, 1 });
        const attribs: [16][4]u32 = @splat(attrib);
        const varyings = try gpa.alloc(u32, program.varying_slots);
        defer gpa.free(varyings);
        var vout: glsl.VertexOut = .{ .position = undefined, .point_size = 0, .varyings = varyings };
        exec.runVertex(&.{ .attribs = &attribs, .uniforms = uniforms }, &vout);
        for (vout.position) |x| try testing.expect(std.math.isFinite(x));
        var fout: glsl.FragmentOut = .{};
        _ = exec.runFragment(&.{ .varyings = varyings, .frag_coord = .{ 10.5, 20.5, 0.5, 1 }, .uniforms = uniforms }, &fout);
    }
}
