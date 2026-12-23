// Renders the app icon's images with a small GPU path tracer: a red aluminium
// volume knob and the shadow it casts, on a light panel and on a dark one, and a
// silver knob with a dark line for the clear and tinted looks. (macOS colors
// those by brightness, and red is too dark.)
// Usage: swiftc -O scripts/render-icon.swift -o /tmp/ri && /tmp/ri Resources/AppIcon.icon/Assets [samples]
//
// The scene is built from signed distance functions: x right, y up, z towards
// the viewer, with the icon spanning -1…1. The panel itself is the background
// in icon.json, so macOS can swap it for glass in the clear and tinted looks.
import AppKit
import Metal

let shader = #"""
#include <metal_stdlib>
using namespace metal;
struct U { uint n, frame, spp, look; };
enum { LIGHT = 0, DARK, MONO };

constant float KNOB_R = .650f;      // the knob
constant float RING_R = .715f;      // the groove around it
constant float SLOT_ANGLE = -.62f;  // where the line points

static uint pcg(thread uint &s) {
    s = s * 747796405u + 2891336453u;
    uint w = ((s >> ((s >> 28u) + 4u)) ^ s) * 277803737u;
    return (w >> 22u) ^ w;
}
static float rnd(thread uint &s) { return float(pcg(s)) * 2.3283064e-10f; }
static float hash(float p) { p = fract(p * .1031f); p *= p + 33.33f; p *= p + p; return fract(p); }
static float2 rot(float2 p, float a) { float c = cos(a), s = sin(a); return float2(c * p.x - s * p.y, s * p.x + c * p.y); }

// A 2D shape pulled up from lo to hi, with rounded edges.
static float extrude(float d, float z, float lo, float hi, float r) {
    float2 w = float2(d, abs(z - (lo + hi) * .5f) - (hi - lo) * .5f) + r;
    return min(max(w.x, w.y), 0.f) + length(max(w, 0.f)) - r;
}
static float box(float2 p, float2 b, float r) {
    float2 q = abs(p) - b + r;
    return length(max(q, 0.f)) + min(max(q.x, q.y), 0.f) - r;
}

enum { PANEL = 1, KNOB, LINE };
static void add(thread float2 &r, float d, int id) { if (d < r.x) r = float2(d, id); }

static float2 map(float3 p) {
    float2 r = float2(1e5, 0);
    float rr = length(p.xy);
    float groove = extrude(abs(rr - RING_R) - .030f, p.z, -.05f, .2f, .004f);
    add(r, max(p.z, -groove) * .95f, PANEL);

    // The top is a shallow dish inside a narrow rim.
    float knob = extrude(rr - KNOB_R, p.z, -.05f, .30f, .022f);
    float dish = max(length(p - float3(0, 0, 5.262f)) - 5.f, rr - (KNOB_R - .050f));
    knob = max(knob, -dish);
    float slot = box(rot(p.xy, SLOT_ANGLE) - float2(0, .430f), float2(.028f, .115f), .028f);
    add(r, max(knob, -max(slot, .22f - p.z)) * .9f, KNOB);
    add(r, extrude(slot + .0015f, p.z, .1f, .2585f, .003f), LINE);
    return r;
}
static float3 normal(float3 p) {
    const float e = 4e-4f; float2 k = float2(1, -1);
    return normalize(k.xyy * map(p + k.xyy * e).x + k.yyx * map(p + k.yyx * e).x
                   + k.yxy * map(p + k.yxy * e).x + k.xxx * map(p + k.xxx * e).x);
}

// The studio: softboxes in the dark.
static float softbox(float3 d, float3 at, float inner, float outer) {
    return smoothstep(cos(outer), cos(inner), dot(d, normalize(at)));
}
static float3 studio(float3 d) {
    float3 c = float3(.10f, .105f, .115f) * (.55f + .45f * d.z);
    c += float3(1.f, .975f, .94f) * 5.2f * softbox(d, float3(-.30f, .80f, .55f), .16f, .62f);
    c += float3(.80f, .88f, 1.f) * 2.0f * softbox(d, float3(.95f, .10f, .42f), .08f, .40f);
    c += float3(1.f, .93f, .86f) * .75f * softbox(d, float3(.20f, -.90f, .50f), .05f, .55f);
    c += .55f * softbox(d, float3(-.1f, .25f, 1.f), .05f, .55f);
    return c;
}

// f0: mirror color, diff: diffuse color, at/ab: roughness along and across t.
struct Material { float3 f0, diff; float at, ab; float3 t; };
static Material material(int id, thread float3 &n, float3 p, uint look) {
    float rr = length(p.xy) + 1e-6f;
    Material m = { .04f, 0, .42f, .42f, float3(-p.y, p.x, 0) / rr };
    if (id == PANEL) {
        // The groove and the collar inside it are black on both panels.
        bool light = look == LIGHT && rr > RING_R + .030f - .002f && p.z > -.004f;
        m.diff = light ? float3(.80f, .775f, .735f) : float3(.016f, .016f, .018f);
    } else if (id == KNOB) {
        // Spun aluminium: fine rings, so light spreads across them.
        m.f0 = look == MONO ? float3(.92f) : float3(.93f, .105f, .072f); m.at = .10f; m.ab = .36f;
        if (n.z > .95f) n = normalize(n + float3(p.xy / rr, 0) * (hash(floor(rr * 900.f)) - .5f) * .035f);
        else if (n.z > .05f) m.ab = .14f;
    } else {
        // Over 1, to read as white paint from down in its slot.
        m.diff = look == MONO ? float3(.012f) : float3(1.5f, 1.46f, 1.40f); m.at = m.ab = .22f;
    }
    return m;
}

// GGX, sampled from the normals the viewer can see.
static float3 sampleNormal(float3 V, float ax, float ay, float2 u) {
    float3 Vh = normalize(float3(ax * V.x, ay * V.y, V.z));
    float l = Vh.x * Vh.x + Vh.y * Vh.y;
    float3 T1 = l > 0 ? float3(-Vh.y, Vh.x, 0) / sqrt(l) : float3(1, 0, 0), T2 = cross(Vh, T1);
    float r = sqrt(u.x), phi = 2 * M_PI_F * u.y, t1 = r * cos(phi), t2 = r * sin(phi), s = .5f * (1 + Vh.z);
    t2 = (1 - s) * sqrt(max(0.f, 1 - t1 * t1)) + s * t2;
    float3 N = t1 * T1 + t2 * T2 + sqrt(max(0.f, 1 - t1 * t1 - t2 * t2)) * Vh;
    return normalize(float3(ax * N.x, ay * N.y, max(0.f, N.z)));
}
static float shadowing(float3 v, float ax, float ay) {
    float z = max(v.z, 1e-4f);
    return 2 / (1 + sqrt(1 + (ax * ax * v.x * v.x + ay * ay * v.y * v.y) / (z * z)));
}
static float peak(float3 c) { return max(c.x, max(c.y, c.z)); }

// knob and panel each get the samples whose first hit is theirs; w counts them.
kernel void render(texture2d<float, access::read_write> knob [[texture(0)]],
                   texture2d<float, access::read_write> panel [[texture(1)]],
                   constant U &u [[buffer(0)]], uint2 g [[thread_position_in_grid]]) {
    uint s = g.x * 1973u + g.y * 9277u + u.frame * 26699u + 1u; pcg(s); pcg(s);
    float4 sums[2] = { 0, 0 };
    for (uint k = 0; k < u.spp; k++) {
        float2 jitter = float2(rnd(s) + rnd(s), rnd(s) + rnd(s)) - 1.f;
        float2 px = (float2(g) + .5f + jitter * .85f) / float(u.n) * 2 - 1; px.y = -px.y;
        float3 o = float3(px, 1.2f), d = float3(0, 0, -1), T = 1, L = 0;
        int first = PANEL;
        for (int bounce = 0; bounce < 6; bounce++) {
            float t = 0; float2 h = 0; bool hit = false;
            for (int i = 0; i < 160; i++) {
                float3 p = o + d * t; h = map(p);
                if (h.x < 2e-4f) { hit = true; break; }
                t += h.x;
                if ((p.z > 1.3f && d.z > 0) || t > 6) break;
            }
            if (!hit) { L += T * studio(d); break; }
            if (bounce == 0) first = int(h.y);
            float3 p = o + d * t, ng = normal(p);
            if (dot(ng, d) > 0) ng = -ng;
            float3 n = ng;
            Material m = material(int(h.y), n, p, u.look);
            float3 X = normalize(m.t - n * dot(m.t, n) + 1e-6f), Y = cross(n, X);
            float3 V = normalize(float3(dot(-d, X), dot(-d, Y), max(dot(-d, n), 1e-3f)));
            float3 F0 = m.f0 + (1 - m.f0) * pow(1 - V.z, 5.f);
            float mirror = peak(m.diff) <= 0 ? 1.f : clamp(peak(F0) / (peak(F0) + peak(m.diff)), .15f, .9f);
            float3 l;
            if (rnd(s) < mirror) {
                float2 q = float2(rnd(s), rnd(s));
                float3 H = sampleNormal(V, m.at, m.ab, q); l = reflect(-V, H);
                if (l.z <= 0) break;
                T *= (m.f0 + (1 - m.f0) * pow(1 - max(dot(V, H), 0.f), 5.f)) * shadowing(l, m.at, m.ab) / mirror;
            } else {
                float r = sqrt(rnd(s)), f = 2 * M_PI_F * rnd(s);
                l = float3(r * cos(f), r * sin(f), sqrt(max(0.f, 1 - r * r)));
                T *= m.diff * (1 - F0) / (1 - mirror);
            }
            d = normalize(X * l.x + Y * l.y + n * l.z);
            if (dot(d, ng) <= 0) break;
            o = p + ng * 1.2e-3f;
            if (bounce > 2) { float q = min(peak(T), .95f); if (rnd(s) > q) break; T /= q; }
        }
        sums[first == PANEL] += float4(min(L, float3(12)), 1);
    }
    knob.write(knob.read(g) + sums[0], g);
    panel.write(panel.read(g) + sums[1], g);
}
"""#

struct U { var n, frame, spp, look: UInt32 }
enum Look: UInt32 { case light, dark, mono }

let args = CommandLine.arguments
guard args.count >= 2 else { print("usage: render-icon <output folder> [samples]"); exit(1) }
let folder = URL(fileURLWithPath: args[1]), samples = args.count > 2 ? Int(args[2]) ?? 4000 : 4000
let n = 1024

let device = MTLCreateSystemDefaultDevice()!, queue = device.makeCommandQueue()!
let library = try device.makeLibrary(source: shader, options: nil)
let pipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "render")!)
let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: n, height: n, mipmapped: false)
descriptor.usage = [.shaderRead, .shaderWrite]
descriptor.storageMode = .shared

/// The knob's samples and the panel's.
func trace(_ look: Look) -> [[SIMD4<Float>]] {
    let textures = [device.makeTexture(descriptor: descriptor)!, device.makeTexture(descriptor: descriptor)!]
    for frame in 0..<max(samples / 8, 1) {
        var u = U(n: UInt32(n), frame: UInt32(frame), spp: 8, look: look.rawValue)
        let commands = queue.makeCommandBuffer()!, encoder = commands.makeComputeCommandEncoder()!
        encoder.setComputePipelineState(pipeline)
        encoder.setTextures(textures, range: 0..<2)
        encoder.setBytes(&u, length: MemoryLayout<U>.stride, index: 0)
        encoder.dispatchThreads(MTLSize(width: n, height: n, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        encoder.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        if let error = commands.error { print(error); exit(1) }
    }
    return textures.map(pixels)
}
func pixels(_ texture: MTLTexture) -> [SIMD4<Float>] {
    var px = [SIMD4<Float>](repeating: .zero, count: n * n)
    texture.getBytes(&px, bytesPerRow: n * 16, from: MTLRegionMake2D(0, 0, n, n), mipmapLevel: 0)
    return px
}
/// Film-like tone curve, then sRGB. 0…1.
func develop(_ x: Float) -> Float {
    let v = max(x, 0) * 0.62
    let c = min(max((v * (2.51 * v + 0.03)) / (v * (2.43 * v + 0.59) + 0.14), 0), 1)
    return c <= 0.0031308 ? c * 12.92 : 1.055 * pow(c, 1 / 2.4) - 0.055
}
func byte(_ v: Float) -> UInt8 { UInt8(min(max(v * 255 + .random(in: 0..<1), 0), 255)) }
func save(_ px: [UInt8], _ name: String) throws {
    var px = px
    let context = CGContext(data: &px, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let rep = NSBitmapImageRep(cgImage: context.makeImage()!)
    try rep.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent(name))
}

func color(_ p: SIMD4<Float>) -> SIMD3<Float> { SIMD3(develop(p.x / p.w), develop(p.y / p.w), develop(p.z / p.w)) }

/// A color that's already multiplied by its alpha.
func put(_ c: SIMD3<Float>, _ alpha: Float, in image: inout [UInt8], at i: Int) {
    let a = byte(alpha)
    for k in 0..<3 { image[i * 4 + k] = min(byte(c[k]), a) }
    image[i * 4 + 3] = a
}

for (look, knobName, shadowName) in [(Look.light, "Knob.png", "Shadow.png"), (.dark, "KnobDark.png", "ShadowDark.png"),
                                     (.mono, "KnobMono.png", nil)] {
    let traced = trace(look), knob = traced[0], panel = traced[1]
    var image = [UInt8](repeating: 0, count: n * n * 4)
    for i in 0..<(n * n) where knob[i].w > 0 {
        let alpha = knob[i].w / (knob[i].w + panel[i].w)
        put(color(knob[i]) * alpha, alpha, in: &image, at: i)
    }
    try save(image, knobName)
    guard let shadowName else { continue }

    // The panel in the open: the four corners, averaged over a small square each.
    var open = SIMD3<Float>.zero
    for y in 0..<24 { for x in 0..<24 {
        for (cx, cy) in [(x, y), (n - 1 - x, y), (x, n - 1 - y), (n - 1 - x, n - 1 - y)] { open += color(panel[cy * n + cx]) }
    } }
    open /= 24 * 24 * 4
    // What to lay over the open panel to get the traced one: mostly black, with
    // the knob's red where it lights the panel.
    var shadow = [UInt8](repeating: 0, count: n * n * 4)
    for i in 0..<(n * n) {
        guard panel[i].w > 0 else { shadow[i * 4 + 3] = 255; continue }
        let left = (color(panel[i]) / open + 0.004).clamped(lowerBound: .zero, upperBound: .one), alpha = 1 - left.min()
        put(open * (left - left.min()), alpha, in: &shadow, at: i)
    }
    try save(shadow, shadowName)
    print("\(look) panel in the open:", open)
}
