// Renders the images of Now Playing's cassette player with a small GPU path tracer.
// Usage: swiftc -O scripts/render-cassette.swift -o /tmp/rc && /tmp/rc Resources/Cassette [samples] [only]
//
// The player is built in its own units (x right, y down its length, z out of
// its face; the face is 464 × 700, 150 deep), lying on its back on a table,
// and seen from 45° above and a quarter turn to the side with a parallel
// projection, as described by CassetteGeometry. Only run this to change how
// the player or the tapes look.
//
// The parts that never move (the player, the earphones and their shadow on the
// table) are one picture of the stage. The parts that move are pictures of
// their own plane, which Core Animation shows with the same projection.
import AppKit
import ImageIO
import Metal
import simd
import UniformTypeIdentifiers

let shader = #"""
#include <metal_stdlib>
using namespace metal;

#define UA constant U &u, texture2d<float> tx, texture2d<float> ky, constant float4 *caps, constant uint *cells
#define UU u, tx, ky, caps, cells
struct U {
    uint w, h, mode, frame;
    float2 origin; float scale; float plane;
    float4 r0, r1, r2;       // the camera: across, down and towards it, in the player's units
    float4 center;           // the point at the stage's centre; w: the stage's zoom
    float4 stage;            // xy: the stage's centre
    float4 budA, budB;       // the earphones: centre (xyz) and turn
    float4 budA2, budB2;     // their tilt down the stem, sideways tilt, which way up, the arm's lean
    float4 grid;             // the cord's grid: origin, cell size, columns
    uint rows, view, pad0, pad1;
};
constant uint CAP = 24;      // cord pieces per grid cell

// Geometry shared with CassetteGeometry.
constant float2 LIDC = float2(486, 430), LIDH = float2(204, 288);   // lid centre and half size
constant float2 WINC = float2(514, 430), WINH = float2(134, 226);   // its window
constant float2 TC = float2(486, 430);     // tape centre
constant float TS = 0.85;                  // tape scale in the player
constant float2 HUB = float2(20, 131);     // hubs, from the tape's centre
constant float STRIP = 128;                // where the silver band ends
constant float SIDE = 732;                 // the right side
constant float TABLE = -150;               // the table, under the player's back

enum { SATIN = 1, BEZEL, CHAMFER, WELL, SIDEFACE, LID, LOGO, KEY, GLYPH, RING, EJECT, KNOB, POST, HEAD, ROLLER, SHELL, COLLAR, SCREW, LABEL, HUBW, SPIN, SPINTOP, LEDRING, SLOT, JACK, RUBBER, MESH, GRILLE, CHROME, GLOSS, CORD, DESK };
constant float BS = 1.0;    // the earphones' scale
constant float4 LOGO_AREA = float4(292, 48, 260, 60);   // x, y, width, height
constant float4 KEY_AREA = float4(688, 190, 46, 380);

static uint pcg(thread uint &s) { s = s * 747796405u + 2891336453u; uint w = ((s >> ((s >> 28u) + 4u)) ^ s) * 277803737u; return (w >> 22u) ^ w; }
static float rnd(thread uint &s) { return float(pcg(s)) * 2.3283064e-10f; }
static float hash(float2 p) { p = fract(p * float2(0.1031, 0.1030)); p += dot(p, p.yx + 33.33); return fract((p.x + p.y) * p.x); }
static float2 rot(float2 p, float a) { float c = cos(a), s = sin(a); return float2(c * p.x - s * p.y, s * p.x + c * p.y); }

static float sdBox2(float2 p, float2 b, float r) { float2 q = abs(p) - b + r; return length(max(q, 0.0f)) + min(max(q.x, q.y), 0.0f) - r; }
static float sdBox3(float3 p, float3 b) { float3 q = abs(p) - b; return length(max(q, 0.0f)) + min(max(q.x, max(q.y, q.z)), 0.0f); }
static float extrude(float d, float z, float lo, float hi, float round) {
    float2 w = float2(d, abs(z - (lo + hi) * 0.5f) - (hi - lo) * 0.5f) + round;
    return min(max(w.x, w.y), 0.0f) + length(max(w, 0.0f)) - round;
}
// 45° chamfer on the top edge.
static float extrudeChamfer(float d, float z, float lo, float hi, float c) {
    return max(max(d, abs(z - (lo + hi) * 0.5f) - (hi - lo) * 0.5f), (d + z - hi + c) * 0.70710678f);
}
static float capsule(float3 p, float3 a, float3 b, float r) { float3 pa = p - a, ba = b - a; return length(pa - ba * clamp(dot(pa, ba) / dot(ba, ba), 0.0f, 1.0f)) - r; }
// A capsule that tapers.
static float taper(float3 p, float3 a, float3 b, float ra, float rb) {
    float3 pa = p - a, ba = b - a; float h = clamp(dot(pa, ba) / dot(ba, ba), 0.0f, 1.0f);
    return length(pa - ba * h) - mix(ra, rb, h);
}
static float smin(float a, float b, float k) { float h = max(k - abs(a - b), 0.0f) / k; return min(a, b) - h * h * k * 0.25f; }
static void add(thread float2 &r, float d, int id) { if (d < r.x) r = float2(d, id); }

// MARK: - The player

static void bodyParts(float3 p, thread float2 &r, UA) {
    // Far away: only how far.
    float bound = sdBox3(p - float3(500, 380, -70), float3(250, 368, 92));
    if (bound > 24) { add(r, bound, SATIN); return; }
    constexpr sampler sm(filter::linear, address::clamp_to_edge);
    float body = sdBox2(p.xy - float2(500, 380), float2(232, 350), 30);
    float d = extrude(body, p.z, -150, 0, 9);
    bool front = p.z > -0.6f;
    int id = front ? SATIN : SIDEFACE;
    // The joint below the top section, and the shell's own seam.
    float joint = abs(p.y - STRIP) - 1.1f;
    d = max(d, -max(joint, max(-body - 2.2f, -1e5f)));
    d = max(d, -max(max(joint, -p.z - 2.2f), -1e5f));
    float seam = max(abs(p.z + 88) - 0.9f, -body - 2.0f);
    d = max(d, -seam);
    // The rebate the lid closes into, and the tape compartment under it.
    float reb = sdBox2(p.xy - LIDC, LIDH + 1.5f, 19.5);
    float well = sdBox2(p.xy - TC, float2(176, 272), 14);
    d = max(d, -max(reb, -12 - p.z));
    d = max(d, -extrude(well, p.z, -80, 40, 2));
    d = max(d, -max((reb - (p.z + 1.4f)) * 0.70710678f, -(p.z + 2)));
    if (reb < 2.0f && p.z < -0.12f && p.z > -86) id = p.z > -1.55f && reb > -0.5f ? CHAMFER : WELL;
    // Volume slot.
    float vs = sdBox2(p.xy - float2(711, 648), float2(5, 54), 5);
    d = max(d, -max(vs, -10 - p.z));
    d = max(d, -max((vs - (p.z + 1.2f)) * 0.70710678f, -(p.z + 2)));
    if (vs < 1.6f && p.z < -0.12f && p.z > -12) id = p.z > -1.3f && vs > -0.4f ? CHAMFER : SLOT;
    // The eject button's hole.
    float eb = length(p.xy - float2(690, 79));
    d = max(d, -max(eb - 20.5f, -9 - p.z));
    d = max(d, -max((eb - 20.5f - (p.z + 1.2f)) * 0.70710678f, -(p.z + 2)));
    if (eb < 22 && p.z < -0.12f) id = p.z > -1.3f && eb > 20.2f ? CHAMFER : SLOT;
    // Slot for the keys in the side.
    float ks = sdBox2(p.yz - float2(380, -76), float2(192, 42), 10);
    d = max(d, -max(ks, SIDE - 9 - p.x));
    if (ks < 0.2f && p.x > SIDE - 10 && p.x < SIDE - 0.3f) id = SLOT;
    // Two headphone jacks in the top end.
    for (int i = 0; i < 2; i++) {
        float j = length(p.xz - float2(360 + i * 64, -74));
        d = max(d, -max(j - 13, p.y - 60));
        if (j < 13.2f && p.y > 30.2f && p.y < 62) id = SLOT;
    }
    add(r, d, id);
    for (int i = 0; i < 2; i++) {
        float j = length(p.xz - float2(360 + i * 64, -74));
        add(r, extrude(abs(j - 16) - 3.5f, p.y, 26.5, 34, 1.2), JACK);
    }
    // Painted marks beside the keys.
    float2 g = p.xy - KEY_AREA.xy;
    if (front && all(g > 0.0f) && all(g < KEY_AREA.zw) && r.x < 0.5f) {
        float e = ky.sample(sm, g / KEY_AREA.zw, level(0)).r;
        if (e < 0 && reb > 3) r.y = GLYPH;
    }
    // The light.
    add(r, extrude(abs(length(p.xy - float2(632, 79)) - 7.5f) - 1.5f, p.z, -2, 1.3, 0.8), LEDRING);
    // The name, raised on the band.
    float2 l = p.xy - LOGO_AREA.xy;
    if (all(l > 0.0f) && all(l < LOGO_AREA.zw) && p.z < 6) {
        float e = tx.sample(sm, l / LOGO_AREA.zw, level(0)).r;
        add(r, extrudeChamfer(e, p.z, -2, 1.6, 0.3) * 0.85f, LOGO);
    }

    // The compartment: spindles, guide posts, the tape head and roller.
    if (well < 20 && p.z < 10) {
        float2 c = (p.xy - TC) / TS;   // in the tape's frame
        for (int s = -1; s <= 1; s += 2) {
            float cr = length(c - float2(HUB.x, s * HUB.y)) * TS;
            add(r, extrude(cr - 46, p.z, -82, -75, 2), WELL);
            add(r, extrude(abs(cr - 39) - 2, p.z, -82, -73, 1), RING);
            add(r, extrude(cr - 27, p.z, -82, -70, 2), RING);
            // The drive: a splined shaft with a rounded tip.
            float2 hc = TC + TS * float2(HUB.x, s * HUB.y), q = p.xy - hc;
            float a = atan2(q.y, q.x) + M_PI_F / 6, st = M_PI_F / 3; a = fract(a / st + 0.5f) * st - st * 0.5f;
            float2 t = cr * float2(cos(a), sin(a));
            add(r, extrude(cr - 10.5f, p.z, -82, -27, 3), SPIN);
            add(r, extrude(sdBox2(t - float2(12, 0), float2(5, 2.3), 1.2), p.z, -76, -34, 1.6), SPIN);
            add(r, length(p - float3(hc, -29)) - 7.4f, SPINTOP);
            float2 gp = TC + TS * float2(-120, s * 226); float gr = length(p.xy - gp);
            add(r, extrude(gr - 11, p.z, -82, -64, 2), WELL);
            add(r, min(extrude(gr - 4.7f, p.z, -82, -24, 1), length(p - float3(gp, -25)) - 4.6f), POST);
            add(r, extrude(sdBox2(p.xy - TC - float2(128, s * 226), float2(8, 28), 4), p.z, -82, -62, 2), WELL);
        }
        float3 h = p - float3(TC + float2(-148, 0), 0);
        add(r, extrude(sdBox2(h.xy, float2(15, 102), 4), h.z, -82, -66, 2), POST);
        add(r, extrude(sdBox2(h.xy - float2(5, 0), float2(14, 26), 7), h.z, -72, -34, 2.5), HEAD);
        add(r, extrude(sdBox2(h.xy - float2(2, 66), float2(11, 14), 4), h.z, -72, -40, 2), HEAD);
        float pr = length(h.xy - float2(6, -78));
        add(r, extrude(pr - 18, h.z, -66, -36, 2), ROLLER);
        add(r, extrude(pr - 6, h.z, -66, -32, 1), POST);
        add(r, extrude(length(h.xy - float2(34, -78)) - 4, h.z, -82, -28, 1), POST);
        for (int i = 0; i < 2; i++) {
            float2 k = h.xy - float2(-2, i ? 140 : -152);
            float sd = extrude(length(k) - 8, p.z, -82, -73, 1.4);
            float gr = min(sdBox2(rot(k, 0.4f + i), float2(6, 1), 0.1), sdBox2(rot(k, 0.4f + i), float2(1, 6), 0.1));
            add(r, max(sd, -max(gr, -75.0f - p.z)), SCREW);
        }
    }
}

static void lidParts(float3 p, thread float2 &r) {
    float pl = sdBox2(p.xy - LIDC, LIDH, 20);
    float win = sdBox2(p.xy - WINC, WINH, 30);
    float d = extrude(pl, p.z, -11, 5, 4.5);
    d = max(d, -(win - 8));
    add(r, d, p.z < -6 ? WELL : LID);
    // A glossy frame holds the glass.
    add(r, extrude(abs(win - 6.5f) - 6.5f, p.z, -4, 7.5f, 4.2f), BEZEL);
}

static void keyParts(float3 p, thread float2 &r) {
    // Four keys along the right side.
    float y = p.y - 380, k = clamp(round(y / 92 + 0.5f) - 0.5f, -1.5f, 1.5f);
    float3 q = p - float3(SIDE, 380 + k * 92, -76);
    float b = sdBox2(q.yz, float2(38, 36), 9);
    float top = 15 - 1.8f * exp(-(q.y * q.y) / 700);
    float d = extrude(b, q.x - (top - 15), -20, 15, 3.5) * 0.9f;
    // Grip lines.
    if (abs(q.y) < 18 && abs(q.z) < 26) d = max(d, -max(abs(fract(q.y / 6) - 0.5f) * 6 - 0.9f, 12.2f - q.x));
    add(r, d, KEY);
}

static void shellParts(float3 p, thread float2 &r) {
    float2 c_ = p.xy - TC; float2 q = float2(c_.y, -c_.x);   // the tape lies along the player
    float shell = extrude(sdBox2(q, float2(310, 197), 15), p.z, -74, 0, 3);
    float lab = sdBox2(q - float2(0, -38), float2(274, 132), 11);
    float hubs = min(length(q - float2(-131, -20)), length(q - float2(131, -20)));
    float win = sdBox2(q - float2(0, -20), float2(86, 42), 12);
    shell = max(shell, -max(lab, -1.8f - p.z));
    shell = max(shell, -(hubs - 35)); shell = max(shell, -win);
    // Grip lines beside the raised part.
    float rib = abs(fract((q.y - 112) / 9) - 0.5f) * 9 - 2.6f;
    if (abs(q.x) > 232 && q.y > 112 && q.y < 160 && abs(q.x) < 284) shell = max(shell, -max(max(-rib, sdBox2(float2(abs(q.x) - 258, q.y - 135), float2(26, 22), 4)), -1.2f - p.z));
    int id = (lab < -0.2f && p.z < -0.6f) ? LABEL : SHELL;
    add(r, shell, id);
    add(r, extrude(abs(hubs - 38.5f) - 3.2f, p.z, -4, 1.6, 1.4), COLLAR);
    add(r, extrude(abs(win) - 2.4f, p.z, -4, 0.8, 1.2), COLLAR);
    // The raised part over the tape path, with its holes.
    float trap = max((abs(q.x) - 208 - 0.28f * (q.y - 150)) * 0.963f, abs(q.y - 153) - 41);
    float tr = extrude(trap + 7, p.z, -6, 9, 7);
    tr = min(tr, extrude(trap, p.z, -6, 8, 3.5));
    for (int s = -1; s <= 1; s += 2) {
        tr = max(tr, -(length(q - float2(s * 112, 160)) - 17));
        tr = max(tr, -(sdBox2(q - float2(s * 58, 164), float2(9, 9), 2.5)));
        tr = max(tr, -(length(q - float2(s * 172, 156)) - 8));
    }
    add(r, tr, SHELL);
    if (id == SHELL) {   // holes go into the dark inside
        for (int s = -1; s <= 1; s += 2) {
            float hole = min(length(q - float2(s * 112, 160)) - 17, sdBox2(q - float2(s * 58, 164), float2(9, 9), 2.5));
            hole = min(hole, length(q - float2(s * 172, 156)) - 8);
            r.x = max(r.x, -max(hole, -40 - p.z));
        }
    }
    for (int i = 0; i < 5; i++) {
        float2 c = i == 4 ? float2(0, 150) : float2(i & 1 ? 290 : -290, i & 2 ? 177 : -177);
        float2 k = q - c; float kr = length(k);
        if (kr > 24) { add(r, kr - 16, SCREW); continue; }
        float zt = i == 4 ? 9 : 0;
        r.x = max(r.x, -max(kr - 11.5f, zt - 3 - p.z));
        float sd = extrude(kr - 10, p.z, -6, zt + 0.4f, 1.6);
        float2 g = rot(k, 0.5f + i * 1.3f);
        float gr = min(sdBox2(g, float2(6.4, 1.2), 0.2), sdBox2(g, float2(1.2, 6.4), 0.2));
        add(r, max(sd, -max(gr, zt - 2.2f - p.z)), SCREW);
    }
}

static void hubParts(float3 p, thread float2 &r) {
    // A reel's hub: a ring with six teeth.
    float2 q = p.xy - TC - float2(HUB.x, -HUB.y); float qr = length(q);
    float a = atan2(q.y, q.x), st = M_PI_F / 3; a = fract(a / st + 0.5f) * st - st * 0.5f;
    float2 t = qr * float2(cos(a), sin(a));
    float d = max(qr - 60, -(qr - 28.5f));
    d = min(d, sdBox2(t - float2(26, 0), float2(6.5, 3.1), 1.6));
    add(r, extrude(d, p.z, -60, -14, 1.8), HUBW);
}

static void ejectParts(float3 p, thread float2 &r) {
    float3 q = p - float3(690, 79, 0); float qr = length(q.xy);
    add(r, extrude(qr - 18.5f, q.z + 2.0f * exp(-qr * qr / 90), -9, 8, 3), EJECT);
}

static void knobParts(float3 p, thread float2 &r) {
    float3 q = p - float3(711, 648, 0);
    float d = extrude(sdBox2(q.xy, float2(10.5, 13), 3.5), q.z, -8, 9, 2);
    if (abs(q.x) < 8) d = max(d, -max(abs(fract(q.y / 4.4f) - 0.5f) * 4.4f - 0.8f, 7.6f - q.z));
    add(r, d, KNOB);
}

// MARK: - The earphones

// The plug, all the way in: an angled body and a ribbed sleeve for the cord.
static void plugParts(float3 p, thread float2 &r) {
    float3 q = p - float3(360, 19.5, -74);
    float bound = length(q - float3(-40, -5, 0)) - 80;
    if (bound > 10) { add(r, bound, RUBBER); return; }
    float body = extrude(sdBox2(q.xz, float2(18.5, 18.5), 16), q.y, -24, 11, 3);
    float arm = extrude(length(q.yz - float2(-8, 0)) - 14.5f, q.x, -52, 2, 5);
    add(r, smin(body, arm, 8), RUBBER);
    float rib = 0.9f * smoothstep(-0.2f, 0.5f, cos(q.x * 0.75f));
    float sl = length(q.yz - float2(-8 + 0.0022f * (q.x + 52) * (q.x + 52), 0)) - mix(5.0f, 11.0f, smoothstep(-104.0f, -50.0f, q.x)) + rib;
    add(r, max(sl, max(q.x + 50, -104 - q.x)) * 0.75f, RUBBER);
}

struct Bud { float3 c; float turn, pitch, tilt, back, lean; };
static Bud bud(constant U &u, int i) {
    float4 a = i == 0 ? u.budA : u.budB, b = i == 0 ? u.budA2 : u.budB2;
    Bud B; B.c = a.xyz; B.turn = a.w; B.pitch = b.x; B.tilt = b.y; B.back = b.z; B.lean = b.w;
    return B;
}
// The bud's own frame: the stem along +y, its back along +z when it lies on its front.
static float3 stemFrame(float3 p, Bud b) {
    float3 q = p - b.c; q.xy = rot(q.xy, -b.turn);
    float c = cos(b.pitch), s = sin(b.pitch);
    q = float3(q.x, c * q.y - s * q.z, s * q.y + c * q.z);
    return q / BS;
}
// The driver's frame: turned a little about the stem.
static float3 budFrame(float3 p, Bud b) {
    float3 q = stemFrame(p, b);
    float c = cos(b.tilt), s = sin(b.tilt);
    return float3(c * q.x + s * q.z, q.y, -s * q.x + c * q.z);
}

static void budParts(float3 p, Bud B, thread float2 &out) {
    float3 k = stemFrame(p, B);
    float bound = length(k - float3(0, 98, 0)) - 156;
    if (bound > 8) { add(out, bound * BS * 0.85f, RUBBER); return; }
    float3 q = budFrame(p, B);
    float rad = length(q.xy);
    float z = B.back * q.z;   // z: out of the back of the driver
    float2 b = float2(1e5, 0);
    // The driver's rim, its mesh face, and the back with its ring of vents.
    add(b, extrude(rad - 42, z, -27, -6, 7), RUBBER);
    add(b, extrude(abs(rad - 37.5f) - 3.4f, z, -29.5f, -20, 1.6), RUBBER);
    add(b, length(float3(q.xy, z + 8)) - 44 > 0 && z > -20 ? 1e4f : max(length(float3(q.xy, (z - 66))) - 97.0f, max(rad - 34.5f, z + 10)), MESH);
    float cone = max((rad - mix(37.0f, 21.0f, saturate((z + 8) / 22))) * 0.8f, abs(z - 3) - 11);
    add(b, cone - 1.0f, GRILLE);
    add(b, extrude(rad - 21, z, 8, 18, 4), GLOSS);
    // The chrome ball and arm, then the soft stem.
    float back = B.back;
    float3 ball = float3(B.lean, -4, back * 21);
    float ch = smin(length(k - ball) - 13, taper(k, ball + float3(0, 14, back * -1), float3(0, 112, back * 8), 8.5, 9.5), 7);
    // The arm is flattened on the side you see.
    float flat_ = abs(k.z - mix(ball.z, back * 8.0f, saturate((k.y - 10) / 100))) - 8.2f;
    if (k.y > 16) ch = max(ch, flat_);
    ch = max(ch, k.y - 116);
    add(b, ch, CHROME);
    float st = taper(k, float3(0, 116, back * 8), float3(0, 238, 0), 10.4, 4.4);
    st = max(st, 110 - k.y);
    add(b, st, RUBBER);
    add(b, max(abs(length(k.xz - float2(0, back * 8)) - 9.6f) - 1.2f, abs(k.y - 113) - 1.6f), GLOSS);
    b.x *= BS * 0.85f;
    if (b.x < out.x) out = b;
}

// The cord: short capsules, found through a grid over the table.
static float cordDistance(float3 p, UA) {
    float cell = u.grid.z;
    int nx = int(u.grid.w), ny = int(u.rows);
    float2 g = (p.xy - u.grid.xy) / cell;
    int2 c = int2(floor(g));
    if (c.x < 0 || c.y < 0 || c.x >= nx || c.y >= ny) {
        float2 lo = u.grid.xy, hi = lo + float2(nx, ny) * cell;
        return max(length(max(max(lo - p.xy, p.xy - hi), 0.0f)), 0.6f);
    }
    float2 f = (g - float2(c)) * cell;
    // Nothing nearer than the cell's edge, plus the margin the pieces were filed with.
    float d = min(min(f.x, cell - f.x), min(f.y, cell - f.y)) + 0.6f;
    uint base = uint(c.y * nx + c.x) * (CAP + 1), n = cells[base];
    for (uint i = 0; i < n; i++) {
        uint k = cells[base + 1 + i];
        float4 a = caps[k * 2], b = caps[k * 2 + 1];
        d = min(d, taper(p, a.xyz, b.xyz, a.w, b.w));
    }
    return d;
}

static float2 map(float3 p, UA) {
    float2 r = float2(1e5, 0);
    switch (u.mode) {
    case 0:
        bodyParts(p, r, UU);
        plugParts(p, r);
        budParts(p, bud(u, 0), r);
        budParts(p, bud(u, 1), r);
        add(r, cordDistance(p, UU), CORD);
        add(r, p.z - TABLE, DESK);
        break;
    case 1: lidParts(p, r); break;
    case 2: bodyParts(p, r, UU); keyParts(p, r); break;
    case 3: shellParts(p, r); break;
    case 4: hubParts(p, r); break;
    case 6: bodyParts(p, r, UU); ejectParts(p, r); break;
    case 7: bodyParts(p, r, UU); knobParts(p, r); break;
    case 9: budParts(p, bud(u, 0), r); break;   // for measuring
    case 10: budParts(p, bud(u, 1), r); break;
    }
    return r;
}

static float3 normalAt(float3 p, UA) {
    const float e = 0.06; float3 n = 0;
    for (int i = 0; i < 4; i++) {
        float3 k = 0.5773f * (2.0f * float3(((i + 3) >> 1) & 1, (i >> 1) & 1, i & 1) - 1.0f);
        n += k * map(p + k * e, UU).x;
    }
    return normalize(n);
}

// MARK: - Light

// Softboxes: centre, half-axes, radiance. They are placed around the camera,
// in a frame of its own (x right, y down, z towards it) centred on (500, 380, 0).
struct Light { float3 c, a, b; float3 e; };
static float3 studio(float3 o, float3 d) {
    Light L[4] = {
        { float3(-420, -620, 820), float3(520, -260, 60), float3(150, 330, 330), float3(1.0, 0.985, 0.96) * 12.5 },
        { float3(1420, 1240, 760), float3(-420, 330, 40), float3(60, 120, 260), float3(0.93, 0.97, 1.0) * 9.5 },
        { float3(420, -160, 1250), float3(620, 0, 0), float3(0, 210, 0), float3(1, 1, 1) * 0.9 },
        { float3(380, 1250, 520), float3(640, 0, 0), float3(0, 30, 120), float3(1, 0.98, 0.95) * 1.3 },
    };
    float best = 1e9; float3 res = mix(float3(0.016), float3(0.06), saturate(d.z * 0.5f + 0.5f));
    // A bright wall low down behind the light, for the polished edges.
    float2 hz = d.xy / max(length(d.xy), 1e-4f);
    res += float3(1.0, 0.99, 0.97) * 2.1f * pow(saturate(dot(hz, normalize(float2(-0.5, -0.86))) * 0.5f + 0.5f), 3.0f) * smoothstep(0.75f, 0.0f, abs(d.z - 0.05f));
    // And a dimmer one opposite.
    res += float3(0.95, 0.98, 1.0) * 0.8f * pow(saturate(dot(hz, normalize(float2(0.6, 0.8)))), 4.0f) * smoothstep(0.9f, 0.1f, abs(d.z - 0.3f));
    // A soft one on the right, for the keys.
    res += float3(0.96, 0.98, 1.0) * 1.5f * pow(saturate(dot(hz, normalize(float2(0.94, 0.25)))), 2.0f) * smoothstep(1.0f, 0.2f, abs(d.z - 0.25f));
    for (int i = 0; i < 4; i++) {
        float3 n = cross(L[i].a, L[i].b);
        float t = dot(L[i].c - o, n) / dot(d, n);
        if (t < 1 || t > best) continue;
        float3 h = o + d * t - L[i].c;
        float s = dot(h, L[i].a) / dot(L[i].a, L[i].a), v = dot(h, L[i].b) / dot(L[i].b, L[i].b);
        if (abs(s) > 1 || abs(v) > 1) continue;
        best = t;
        float f = smoothstep(1.0f, 0.45f, abs(s)) * smoothstep(1.0f, 0.5f, abs(v)) * (0.72f + 0.28f * (1 - s * s) * (1 - v * v));
        res = mix(res, L[i].e, f);
    }
    return res;
}
static float3 viewDir(float3 d, constant U &u) { return float3(dot(d, u.r0.xyz), dot(d, u.r1.xyz), dot(d, u.r2.xyz)); }
static float3 sky(float3 o, float3 d, constant U &u) {
    return studio(float3(500, 380, 0) + viewDir(o - u.center.xyz, u), viewDir(d, u));
}

struct Mat { float3 f0, diff; float ax, ay; float3 t; float bump; };

static Mat material(int id, thread float3 &p, thread float3 &n) {
    Mat m; m.f0 = 0.04; m.diff = 0.02; m.ax = m.ay = 0.3; m.t = float3(1, 0, 0); m.bump = 0;
    switch (id) {
    case SATIN: case LID: case SIDEFACE: m.f0 = float3(0.052, 0.052, 0.055); m.diff = 0.008; m.ax = m.ay = 0.30; m.bump = 0.010; break;
    case BEZEL: m.f0 = 0.075; m.diff = 0.002; m.ax = m.ay = 0.06; break;
    case CHAMFER: m.f0 = float3(0.20, 0.20, 0.21); m.diff = 0; m.ax = m.ay = 0.22; break;
    case WELL: m.f0 = 0.04; m.diff = 0.018; m.ax = m.ay = 0.42; m.bump = 0.02; break;
    case SLOT: m.f0 = 0.05; m.diff = 0.002; m.ax = m.ay = 0.10; break;
    case KEY: m.f0 = float3(0.82, 0.82, 0.83); m.diff = 0; m.ax = m.ay = 0.24; break;
    case GLYPH: m.f0 = 0.03; m.diff = 0.50; m.ax = m.ay = 0.5; break;
    case EJECT: m.f0 = float3(0.82, 0.82, 0.83); m.diff = 0; m.ax = m.ay = 0.24; break;
    case RING: m.f0 = float3(0.5, 0.5, 0.52); m.diff = 0; m.ax = m.ay = 0.16; break;
    case KNOB: m.f0 = float3(0.82, 0.82, 0.83); m.diff = 0; m.ax = m.ay = 0.24; break;
    case JACK: m.f0 = float3(0.45, 0.45, 0.46); m.diff = 0; m.ax = m.ay = 0.17; break;
    case POST: m.f0 = float3(0.7, 0.7, 0.71); m.diff = 0; m.ax = m.ay = 0.14; break;
    case HEAD: m.f0 = float3(0.8, 0.79, 0.77); m.diff = 0; m.ax = m.ay = 0.10; break;
    case ROLLER: m.f0 = 0.035; m.diff = 0.02; m.ax = m.ay = 0.5; break;
    case RUBBER: m.f0 = 0.042; m.diff = 0.012; m.ax = m.ay = 0.30; break;
    case CORD: m.f0 = 0.04; m.diff = 0.014; m.ax = m.ay = 0.36; break;
    case GLOSS: m.f0 = 0.06; m.diff = 0.003; m.ax = m.ay = 0.08; break;
    case CHROME: m.f0 = float3(0.86, 0.87, 0.89); m.diff = 0; m.ax = m.ay = 0.07; break;
    case LOGO: m.f0 = float3(0.78, 0.78, 0.79); m.diff = 0; m.ax = m.ay = 0.22; break;
    case SHELL: m.f0 = 0.045; m.diff = float3(0.013, 0.013, 0.0145); m.ax = m.ay = 0.27; m.bump = 0.022; break;
    case COLLAR: m.f0 = 0.045; m.diff = float3(0.016, 0.016, 0.018); m.ax = m.ay = 0.16; break;
    case SCREW: m.f0 = float3(0.72, 0.72, 0.73); m.diff = 0; m.ax = m.ay = 0.18; break;
    case HUBW: m.f0 = 0.045; m.diff = float3(0.80, 0.79, 0.76); m.ax = m.ay = 0.28; break;
    case SPIN: m.f0 = 0.05; m.diff = 0.03; m.ax = m.ay = 0.22; break;
    case SPINTOP: m.f0 = float3(0.75, 0.75, 0.76); m.diff = 0; m.ax = m.ay = 0.12; break;
    case LEDRING: m.f0 = float3(0.4); m.diff = 0; m.ax = m.ay = 0.15; break;
    case DESK: m.f0 = 0.03; m.diff = 0.025; m.ax = m.ay = 0.6; break;
    }
    return m;
}

static bool march(float3 o, float3 d, float tmax, UA, thread float &t, thread int &id) {
    t = 0;
    for (int i = 0; i < 220; i++) {
        float3 p = o + d * t;
        if (p.z > 140 && d.z > 0) return false;
        if (p.z < -170 || t > tmax) return false;
        float2 h = map(p, UU);
        if (h.x < 0.012f) { id = int(h.y); return true; }
        t += h.x * 0.92f;
    }
    id = 0;
    return false;
}

static float3 sampleVNDF(float3 v, float ax, float ay, float2 x) {
    float3 vh = normalize(float3(ax * v.x, ay * v.y, v.z));
    float l = vh.x * vh.x + vh.y * vh.y;
    float3 t1 = l > 0 ? float3(-vh.y, vh.x, 0) / sqrt(l) : float3(1, 0, 0);
    float3 t2 = cross(vh, t1);
    float r = sqrt(x.x), phi = 2 * M_PI_F * x.y, a = r * cos(phi), b = r * sin(phi), s = 0.5f * (1 + vh.z);
    b = (1 - s) * sqrt(max(0.0f, 1 - a * a)) + s * b;
    float3 nh = a * t1 + b * t2 + sqrt(max(0.0f, 1 - a * a - b * b)) * vh;
    return normalize(float3(ax * nh.x, ay * nh.y, max(0.0f, nh.z)));
}
static float G1(float3 w, float ax, float ay) {
    float t = (ax * ax * w.x * w.x + ay * ay * w.y * w.y) / max(w.z * w.z, 1e-6f);
    return 2 / (1 + sqrt(1 + t));
}

static Bud nearestBud(float3 p, constant U &u) {
    Bud a = bud(u, 0), b = bud(u, 1);
    return length(p - a.c) < length(p - b.c) ? a : b;
}

/// The light along a ray. A first hit on the table instead measures the
/// table's shadow: the light it gets (x) and the part of it that's blocked (y).
static float3 trace(float3 o, float3 d, float3 view, int bounces, UA, thread uint &s, thread int &first, thread float3 &firstP, thread float2 &shade) {
    float3 thr = 1, res = 0;
    for (int b = 0; b < bounces; b++) {
        float t; int id;
        if (!march(o, d, 3000, UU, t, id)) { if (b == 0) { first = 0; return 0; } return res + thr * min(sky(o, d, u), 12.0f); }
        float3 p = o + d * t;
        if (b == 0) { first = id; firstP = p; }
        float3 n = normalAt(p, UU);
        if (b == 0 && id == DESK) {
            float r = sqrt(rnd(s)), phi = 2 * M_PI_F * rnd(s);
            float3 ld = float3(r * cos(phi), r * sin(phi), sqrt(max(0.0f, 1 - r * r)));
            float3 o2 = p + float3(0, 0, 0.4);
            float e = dot(min(sky(o2, ld, u), 12.0f), float3(0.2126, 0.7152, 0.0722));
            float t2; int id2;
            shade = float2(e, march(o2, ld, 3000, UU, t2, id2) ? e : 0.0f);
            return 0;
        }
        // A reflector card for the lettering, as in product photography: flat
        // metal here would only mirror the dark studio.
        if (id == LOGO && n.z > 0.9f) res += thr * float3(0.97, 0.985, 1.0) * (0.20f + 0.14f * exp(-pow((p.x - 350 + 0.5f * (p.y - 80)) / 40, 2.0f)));
        Mat m = material(id, p, n);
        if (id == MESH || id == GRILLE) {
            // Punched metal.
            Bud B = nearestBud(p, u);
            float3 q = budFrame(p, B);
            m.f0 = id == MESH ? float3(0.30, 0.30, 0.31) : float3(0.52, 0.52, 0.54); m.diff = 0; m.ax = m.ay = 0.22;
            float2 g;
            if (id == MESH) {
                float row = floor(q.y / 4.0f + 0.5f);
                g = float2(fract(q.x / 4.6f + 0.5f * fmod(abs(row), 2.0f)) * 4.6f - 2.3f, q.y - row * 4.0f);
            } else {
                float rw = floor(length(q.xy) / 4.2f), cnt = 44;
                float a = atan2(q.y, q.x) / (2 * M_PI_F) * cnt + 0.5f * fmod(rw, 2.0f);
                g = float2((fract(a) - 0.5f) * 2 * M_PI_F * length(q.xy) / cnt, (fract(length(q.xy) / 4.2f) - 0.5f) * 4.2f);
            }
            if (length(g) < 1.25f) { m.f0 = 0.01; m.diff = 0.002; m.ax = m.ay = 0.5; }
        }
        if (m.bump > 0) {
            float2 k = floor(p.xy * 1.3f);
            n = normalize(n + float3(hash(k) - 0.5f, hash(k + 71.3f) - 0.5f, 0) * m.bump * 2);
        }
        // The projection is parallel, but light reflects towards a camera at a
        // finite distance; otherwise flat surfaces would be one flat colour.
        float3 v = (b == 0 && u.view != 2) ? normalize(view - p) : -d;
        if (abs(dot(m.t, n)) > 0.99f) m.t = float3(0, 1, 0);
        float3 T = normalize(m.t - n * dot(m.t, n)); float3 B = cross(n, T);
        float3 lv = float3(dot(v, T), dot(v, B), dot(v, n));
        if (lv.z < 0.02f) lv = normalize(float3(lv.xy, 0.02));
        float3 fr = m.f0 + (1 - m.f0) * pow(1 - lv.z, 5.0f);
        float ps = clamp(max(fr.x, max(fr.y, fr.z)) / (max(fr.x, max(fr.y, fr.z)) + max(m.diff.x, max(m.diff.y, m.diff.z)) + 1e-5f), 0.15f, 0.97f);
        if (max(m.diff.x, max(m.diff.y, m.diff.z)) <= 0) ps = 1;
        float3 ld;
        if (rnd(s) < ps) {
            float3 h = sampleVNDF(lv, m.ax, m.ay, float2(rnd(s), rnd(s)));
            ld = reflect(-lv, h);
            if (ld.z <= 0) return res;
            float3 F = m.f0 + (1 - m.f0) * pow(1 - saturate(dot(lv, h)), 5.0f);
            thr *= F * G1(ld, m.ax, m.ay) / ps;
        } else {
            float r = sqrt(rnd(s)), phi = 2 * M_PI_F * rnd(s);
            ld = float3(r * cos(phi), r * sin(phi), sqrt(max(0.0f, 1 - r * r)));
            thr *= m.diff * (1 - fr) / (1 - ps);
        }
        d = normalize(T * ld.x + B * ld.y + n * ld.z);
        o = p + n * 0.06f;
        if (b > 1) { float q = max(thr.x, max(thr.y, thr.z)); if (rnd(s) > q) return res; thr /= min(q, 1.0f); }
    }
    return res;
}

static bool belongs(int id, uint mode, float3 p, constant U &u) {
    switch (mode) {
    case 0: return id != 0 && id != DESK;
    // Only what's above the face: the rest is down in the rebate.
    case 1: return id != 0 && p.z > -0.3f;
    case 2: return id == KEY && (u.plane < 0 || abs(clamp(round((p.y - 380) / 92 + 0.5f) - 0.5f, -1.5f, 1.5f) + 1.5f - u.plane) < 0.5f);
    case 3: {
        // Not the shell's sides: they're down in the player.
        float2 c_ = p.xy - TC; float2 q = float2(c_.y, -c_.x);
        return id != 0 && id != LABEL && !(p.z < -2.0f && sdBox2(q, float2(310, 197), 15) > -2.5f);
    }
    case 4: return id == HUBW;
    case 6: return id == EJECT;
    case 7: return id == KNOB;
    }
    return false;
}

kernel void render(texture2d<float, access::read_write> acc [[texture(0)]], texture2d<float> tx [[texture(1)]], texture2d<float> ky [[texture(2)]],
                   texture2d<float, access::read_write> sh [[texture(3)]], constant U &u [[buffer(0)]],
                   constant float4 *caps [[buffer(1)]], constant uint *cells [[buffer(2)]], uint2 g [[thread_position_in_grid]]) {
    uint s = (g.x * 1973u + g.y * 9277u + u.frame * 26699u) | 1u; pcg(s); pcg(s);
    float4 c = u.frame == 0 ? float4(0) : acc.read(g);
    float4 shadow = u.frame == 0 ? float4(0) : sh.read(g);
    float3 d = u.view == 2 ? float3(0, 0, -1) : -u.r2.xyz;
    for (int k = 0; k < 4; k++) {
        float2 px = u.origin + (float2(g) + float2(rnd(s), rnd(s))) / u.scale;
        float3 o;
        if (u.view == 0) {
            // A point on the stage.
            float2 st = (px - u.stage.xy) / u.center.w;
            o = u.center.xyz + st.x * u.r0.xyz + st.y * u.r1.xyz;
            o += d * ((130 - o.z) / d.z);
        } else {
            // A point on the plane z = plane.
            o = float3(px, u.plane);
            o += d * (120 / d.z);
        }
        int id = 0; float3 fp = 0; float2 shade = 0;
        float3 l = trace(o, d, u.center.xyz + u.r2.xyz * 2600, 5, UU, s, id, fp, shade);
        if (belongs(id, u.mode, fp, u) && all(l >= 0.0f) && all(l < 1e4f)) c += float4(l, 1);
        if (id == DESK) shadow += float4(shade, 1, 0);
    }
    acc.write(c, g);
    sh.write(shadow, g);
}

/// The lowest point of an earphone, found by filling space around it.
kernel void lowest(constant U &u [[buffer(0)]], texture2d<float> tx [[texture(1)]], texture2d<float> ky [[texture(2)]],
                   constant float4 *caps [[buffer(1)]], constant uint *cells [[buffer(2)]], device atomic_uint *out [[buffer(3)]], uint3 g [[thread_position_in_grid]]) {
    Bud B = bud(u, u.mode == 9 ? 0 : 1);
    float3 p = float3(B.c.xy + (float2(g.xy) - 160) * 1.5f, B.c.z - 90 + float(g.z) * 0.5f);
    if (map(p, UU).x < 0) atomic_fetch_min_explicit(out, uint((p.z + 1000) * 100), memory_order_relaxed);
}
"""#

// MARK: - Camera (the same numbers as CassetteGeometry)

let camTurn = 25.0 * Double.pi / 180, camElevation = 45.0 * Double.pi / 180
let camZoom = 0.92
let sceneCenter = SIMD3<Double>(362.8, 400.2, -75)
let stageHalf = SIMD2<Double>(500, 380)
let axisX = SIMD3<Double>(cos(camTurn), -sin(camTurn), 0)
let axisY = SIMD3<Double>(sin(camTurn) * sin(camElevation), cos(camTurn) * sin(camElevation), -cos(camElevation))
let axisZ = SIMD3<Double>(sin(camTurn) * cos(camElevation), cos(camTurn) * cos(camElevation), sin(camElevation))

func project(_ p: SIMD3<Double>) -> SIMD2<Double> {
    let q = p - sceneCenter
    return stageHalf + camZoom * SIMD2((q * axisX).sum(), (q * axisY).sum())
}

/// Where a box in the player's units lands on the stage.
func stageFrame(_ lo: SIMD3<Double>, _ hi: SIMD3<Double>, margin: Double = 6) -> CGRect {
    var a = SIMD2<Double>(repeating: .infinity), b = -a
    for i in 0..<8 {
        let p = SIMD3(i & 1 == 0 ? lo.x : hi.x, i & 2 == 0 ? lo.y : hi.y, i & 4 == 0 ? lo.z : hi.z)
        let s = project(p); a = simd_min(a, s); b = simd_max(b, s)
    }
    return CGRect(x: floor(a.x - margin), y: floor(a.y - margin), width: ceil(b.x - a.x + 2 * margin), height: ceil(b.y - a.y + 2 * margin))
}

func f4(_ v: SIMD3<Double>, _ w: Double = 0) -> SIMD4<Float> { SIMD4(Float(v.x), Float(v.y), Float(v.z), Float(w)) }

struct U {
    var w: UInt32 = 0, h: UInt32 = 0, mode: UInt32 = 0, frame: UInt32 = 0
    var origin = SIMD2<Float>(0, 0)
    var scale: Float = 1, plane: Float = 0
    var r0 = f4(axisX), r1 = f4(axisY), r2 = f4(axisZ)
    var center = f4(sceneCenter, camZoom)
    var stage = SIMD4<Float>(Float(stageHalf.x), Float(stageHalf.y), 0, 0)
    var budA = SIMD4<Float>(0, 0, 0, 0), budB = SIMD4<Float>(0, 0, 0, 0)
    var budA2 = SIMD4<Float>(0, 0, 0, 0), budB2 = SIMD4<Float>(0, 0, 0, 0)
    var grid = SIMD4<Float>(0, 0, 1, 0)
    var rows: UInt32 = 0, view: UInt32 = 0, pad0: UInt32 = 0, pad1: UInt32 = 0
}

let outDir = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Resources/Cassette")
let samples = CommandLine.arguments.count > 2 ? Int(CommandLine.arguments[2])! : 1200
let only = CommandLine.arguments.count > 3 ? Set(CommandLine.arguments[3].split(separator: ",").map(String.init)) : nil
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
let device = MTLCreateSystemDefaultDevice()!
let queue = device.makeCommandQueue()!
let library = try device.makeLibrary(source: shader, options: nil)
let pipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "render")!)
let lowestPipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "lowest")!)

/// A drawing as a signed distance field in scene units.
func distanceField(_ size: CGSize, _ draw: (CGContext) -> Void) -> MTLTexture {
    let k = 8, w = Int(size.width) * k, h = Int(size.height) * k
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
    ctx.scaleBy(x: CGFloat(k), y: CGFloat(k))
    ctx.setFillColor(gray: 1, alpha: 1)
    draw(ctx)
    let px = ctx.data!.assumingMemoryBound(to: UInt8.self), stride = ctx.bytesPerRow
    // Exact distance transform (Felzenszwalb), inside and outside.
    func edt(_ inside: Bool) -> [Float] {
        var f = [Float](repeating: 0, count: w * h)
        for y in 0..<h { for x in 0..<w { f[y * w + x] = ((px[y * stride + x] > 127) == inside) ? 0 : 1e10 } }
        func pass(_ n: Int, _ get: (Int) -> Float, _ put: (Int, Float) -> Void) {
            var v = [Int](repeating: 0, count: n), z = [Float](repeating: 0, count: n + 1), k = 0
            let g = (0..<n).map(get)
            z[0] = -.infinity; z[1] = .infinity
            for q in 1..<n {
                var s = ((g[q] + Float(q * q)) - (g[v[k]] + Float(v[k] * v[k]))) / Float(2 * q - 2 * v[k])
                while s <= z[k] { k -= 1; s = ((g[q] + Float(q * q)) - (g[v[k]] + Float(v[k] * v[k]))) / Float(2 * q - 2 * v[k]) }
                k += 1; v[k] = q; z[k] = s; z[k + 1] = .infinity
            }
            k = 0
            for q in 0..<n { while z[k + 1] < Float(q) { k += 1 }; put(q, Float((q - v[k]) * (q - v[k])) + g[v[k]]) }
        }
        for x in 0..<w { pass(h, { f[$0 * w + x] }, { f[$0 * w + x] = $1 }) }
        for y in 0..<h { pass(w, { f[y * w + $0] }, { f[y * w + $0] = $1 }) }
        return f
    }
    let toInk = edt(true), toPaper = edt(false)
    var sdf = [Float](repeating: 0, count: w * h)
    for i in 0..<(w * h) { sdf[i] = (toInk[i].squareRoot() - toPaper[i].squareRoot()) / Float(k) }
    let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float, width: w, height: h, mipmapped: false)
    d.usage = .shaderRead; d.storageMode = .shared
    let t = device.makeTexture(descriptor: d)!
    t.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: sdf, bytesPerRow: w * 4)
    return t
}

/// The name in heavy, wide capitals drawn from bars, with an A that has no
/// crossbar: a nod to the personal stereos of the eighties, not a copy of any
/// one maker's mark. Cap height 24, y up.
func wordmark(_ ctx: CGContext, _ word: String, at origin: CGPoint, gap: CGFloat) {
    let H: CGFloat = 24, v: CGFloat = 7.2, t: CGFloat = 6
    let ink = CGMutablePath(), holes = CGMutablePath()
    var x = origin.x
    for c in word {
        func box(_ x0: CGFloat, _ y0: CGFloat, _ x1: CGFloat, _ y1: CGFloat) { ink.addRect(CGRect(x: x + x0, y: y0, width: x1 - x0, height: y1 - y0)) }
        func poly(_ pts: [(CGFloat, CGFloat)]) {
            // Wound like the rectangles, so overlapping shapes add up.
            var q = pts.map { CGPoint(x: x + $0.0, y: $0.1) }
            var area: CGFloat = 0
            for i in q.indices { let a = q[i], b = q[(i + 1) % q.count]; area += a.x * b.y - b.x * a.y }
            if area < 0 { q.reverse() }
            ink.addLines(between: q); ink.closeSubpath()
        }
        let w: CGFloat
        switch c {
        case "L": w = 17; box(0, 0, v, H); box(0, 0, w, t)
        case "E": w = 17; box(0, 0, v, H); box(0, H - t, w, H); box(0, 9, 15.5, 15); box(0, 0, w, t)
        case "O":
            w = 25
            ink.addRoundedRect(in: CGRect(x: x, y: 0, width: w, height: H), cornerWidth: 10, cornerHeight: 10)
            holes.addRoundedRect(in: CGRect(x: x + v, y: t, width: w - 2 * v, height: H - 2 * t), cornerWidth: 3, cornerHeight: 3)
        case "M":
            w = 30; box(0, 0, v, H); box(w - v, 0, w, H)
            poly([(0, H), (v + 0.6, H), (w / 2, 9.5), (w - v - 0.6, H), (w, H), (w / 2 + 2.6, 2.6), (w / 2 - 2.6, 2.6)])
        case "A":
            w = 26; poly([(0, 0), (8.6, H), (w - 8.6, H), (w, 0), (w - 7.6, 0), (w / 2, 15.2), (7.6, 0)])
        case "N":
            w = 23; box(0, 0, v, H); box(w - v, 0, w, H); poly([(0, H), (v + 1.5, H), (w, 0), (w - v - 1.5, 0)])
        default: fatalError("no letter \(c)")
        }
        x += w + gap
    }
    ctx.saveGState(); ctx.translateBy(x: 0, y: origin.y)
    ctx.addPath(ink); ctx.fillPath()
    ctx.setFillColor(gray: 0, alpha: 1); ctx.addPath(holes); ctx.fillPath()
    ctx.restoreGState()
}

let logo = distanceField(CGSize(width: 260, height: 60)) { ctx in
    wordmark(ctx, "LEOMAN", at: CGPoint(x: 8, y: 25), gap: 2.2)
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: "STEREO CASSETTE PLAYER", attributes: [
        .font: NSFont.systemFont(ofSize: 8.6, weight: .bold, width: .expanded), .kern: 1.5, .foregroundColor: NSColor.white]))
    ctx.textPosition = CGPoint(x: 8, y: 8)
    CTLineDraw(line, ctx)
}

/// Play, stop, rewind and fast forward, beside their keys.
let glyphs = distanceField(CGSize(width: 46, height: 380)) { ctx in
    func triangle(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) {   // pointing right; negative w points left
        ctx.move(to: CGPoint(x: x, y: y - h / 2)); ctx.addLine(to: CGPoint(x: x, y: y + h / 2)); ctx.addLine(to: CGPoint(x: x + w, y: y)); ctx.closePath(); ctx.fillPath()
    }
    let x: CGFloat = 23
    func y(_ i: CGFloat) -> CGFloat { 190 + (1.5 - i) * 92 }   // y up
    triangle(x - 6, y(0), 13, 15)
    ctx.fill(CGRect(x: x - 6, y: y(1) - 6, width: 12, height: 12))
    triangle(x, y(2), -10, 13); triangle(x + 10, y(2), -10, 13)
    triangle(x, y(3), 10, 13); triangle(x - 10, y(3), 10, 13)
}

// MARK: - Earphones

/// Each bud: where it lies, its turn (the stem points along the turned +y),
/// how far its stem tips down, its turn about the stem, which side is up
/// (1: its back) and the lean of its chrome arm.
struct BudPose { var x, y, turn, pitch, tilt, back, lean: Double }
let buds = [
    BudPose(x: 52, y: 566, turn: -3.01, pitch: 0.12, tilt: 0.12, back: 1, lean: -8),
    BudPose(x: 192, y: 690, turn: 2.98, pitch: 0.12, tilt: -0.14, back: -1, lean: 7),
]
let budScale = 1.0

var u0 = U()
func setBuds(_ u: inout U, z: [Double]) {
    for (i, b) in buds.enumerated() {
        let a = SIMD4<Float>(Float(b.x), Float(b.y), Float(z[i]), Float(b.turn))
        let c = SIMD4<Float>(Float(b.pitch), Float(b.tilt), Float(b.back), Float(b.lean))
        if i == 0 { u.budA = a; u.budA2 = c } else { u.budB = a; u.budB2 = c }
    }
}

let emptyCaps = device.makeBuffer(length: 64, options: .storageModeShared)!
let emptyCells = device.makeBuffer(length: 64, options: .storageModeShared)!

/// Rests each bud on the table.
func restingHeights() -> [Double] {
    var u = U(); setBuds(&u, z: [0, 0])
    return (0..<2).map { i in
        u.mode = UInt32(9 + i)
        let out = device.makeBuffer(length: 4, options: .storageModeShared)!
        out.contents().storeBytes(of: UInt32.max, as: UInt32.self)
        let cb = queue.makeCommandBuffer()!, enc = cb.makeComputeCommandEncoder()!
        enc.setComputePipelineState(lowestPipeline)
        enc.setBytes(&u, length: MemoryLayout<U>.stride, index: 0)
        enc.setTexture(logo, index: 1); enc.setTexture(glyphs, index: 2)
        enc.setBuffer(emptyCaps, offset: 0, index: 1); enc.setBuffer(emptyCells, offset: 0, index: 2); enc.setBuffer(out, offset: 0, index: 3)
        enc.dispatchThreads(MTLSize(width: 320, height: 320, depth: 360), threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 4))
        enc.endEncoding(); cb.commit(); cb.waitUntilCompleted()
        let low = Double(out.contents().load(as: UInt32.self)) / 100 - 1000
        return -150 - low + 0.3
    }
}
let budZ = restingHeights()
setBuds(&u0, z: budZ)

/// The end of a bud's stem, and the way it points.
func stemEnd(_ i: Int) -> (SIMD3<Double>, SIMD3<Double>) {
    let b = buds[i], len = 238 * budScale
    let local = SIMD3(0, len * cos(b.pitch), -len * sin(b.pitch))
    func turned(_ v: SIMD3<Double>) -> SIMD3<Double> { SIMD3(v.x * cos(b.turn) - v.y * sin(b.turn), v.x * sin(b.turn) + v.y * cos(b.turn), v.z) }
    let dir = turned(SIMD3(0, cos(b.pitch), -sin(b.pitch)))
    return (SIMD3(b.x, b.y, budZ[i]) + turned(local), dir)
}

/// A smooth curve through points (Catmull-Rom), as points about `step` apart.
func spline(_ pts: [SIMD3<Double>], step: Double = 5) -> [SIMD3<Double>] {
    var out: [SIMD3<Double>] = []
    for i in 0..<(pts.count - 1) {
        let p0 = pts[max(i - 1, 0)], p1 = pts[i], p2 = pts[i + 1], p3 = pts[min(i + 2, pts.count - 1)]
        let n = max(2, Int((simd_length(p2 - p1) / step).rounded(.up)))
        for k in 0..<n {
            let t = Double(k) / Double(n), t2 = t * t, t3 = t2 * t
            let c1: SIMD3<Double> = (p2 - p0) * t
            let c2: SIMD3<Double> = (2 * p0 - 5 * p1 + 4 * p2 - p3) * t2
            let c3: SIMD3<Double> = (3 * p1 - p0 - 3 * p2 + p3) * t3
            out.append(0.5 * (2 * p1 + c1 + c2 + c3))
        }
    }
    out.append(pts.last!)
    return out
}

let cordR = 5.4, branchR = 4.4
func onTable(_ x: Double, _ y: Double, _ r: Double = cordR) -> SIMD3<Double> { SIMD3(x, y, -150 + r) }
let split = onTable(92, 252, 7)
// From the plug's sleeve, down to the table, round the far corner and down the side.
let mainCord = spline([
    SIMD3(256, 17.4, -74), SIMD3(236, 15, -79), SIMD3(214, 10, -100), SIMD3(196, 3, -128), onTable(176, -4),
    onTable(128, -14), onTable(70, 12), onTable(40, 80), onTable(52, 150), onTable(76, 206), SIMD3(split.x - 3, split.y - 13, -150 + cordR),
])
func branch(_ i: Int, via: [SIMD3<Double>]) -> [SIMD3<Double>] {
    let (end, dir) = stemEnd(i)
    let lift = end + dir * 14
    return spline([end - dir * 4, lift, SIMD3(lift.x + dir.x * 18, lift.y + dir.y * 18, -150 + branchR + 2)] + via + [SIMD3(split.x, split.y + 9, -150 + branchR)])
}
let branches = [
    branch(0, via: []),
    branch(1, via: [onTable(146, 392, branchR), onTable(124, 316, branchR)]),
]

/// The pieces, and a grid over the table saying which are near each cell.
func cordBuffers() -> (MTLBuffer, MTLBuffer, SIMD4<Float>, UInt32) {
    var pieces: [(SIMD3<Double>, Double, SIMD3<Double>, Double)] = []
    for (path, r) in [(mainCord, cordR)] + branches.map({ ($0, branchR) }) {
        for k in 0..<(path.count - 1) { pieces.append((path[k], r, path[k + 1], r)) }
    }
    // The slider where the cord splits.
    let along = simd_normalize(mainCord[mainCord.count - 1] - mainCord[mainCord.count - 4])
    pieces.append((split - along * 13, 6.5, split + along * 13, 6.0))
    let cell = 24.0, margin = 1.5
    var lo = SIMD2<Double>(repeating: .infinity), hi = -lo
    for p in pieces { for e in [p.0, p.2] { lo = simd_min(lo, SIMD2(e.x, e.y) - 12); hi = simd_max(hi, SIMD2(e.x, e.y) + 12) } }
    let nx = Int(((hi.x - lo.x) / cell).rounded(.up)), ny = Int(((hi.y - lo.y) / cell).rounded(.up))
    var cells = [[UInt32]](repeating: [], count: nx * ny)
    for (i, p) in pieces.enumerated() {
        let r = max(p.1, p.3) + margin
        let a = (simd_min(SIMD2(p.0.x, p.0.y), SIMD2(p.2.x, p.2.y)) - r - lo) / cell
        let b = (simd_max(SIMD2(p.0.x, p.0.y), SIMD2(p.2.x, p.2.y)) + r - lo) / cell
        for y in max(0, Int(a.y))...min(ny - 1, Int(b.y)) { for x in max(0, Int(a.x))...min(nx - 1, Int(b.x)) { cells[y * nx + x].append(UInt32(i)) } }
    }
    let cap = 24
    precondition(cells.allSatisfy { $0.count <= cap }, "too many cord pieces in a cell: \(cells.map(\.count).max()!)")
    var flat = [UInt32](repeating: 0, count: nx * ny * (cap + 1))
    for (i, c) in cells.enumerated() { flat[i * (cap + 1)] = UInt32(c.count); for (k, v) in c.enumerated() { flat[i * (cap + 1) + 1 + k] = v } }
    var caps: [SIMD4<Float>] = []
    for p in pieces { caps.append(f4(p.0, p.1)); caps.append(f4(p.2, p.3)) }
    let cb = device.makeBuffer(bytes: caps, length: caps.count * 16, options: .storageModeShared)!
    let gb = device.makeBuffer(bytes: flat, length: flat.count * 4, options: .storageModeShared)!
    return (cb, gb, SIMD4(Float(lo.x), Float(lo.y), Float(cell), Float(nx)), UInt32(ny))
}
let (capsBuffer, cellsBuffer, grid, gridRows) = cordBuffers()
u0.grid = grid; u0.rows = gridRows
print(String(format: "buds rest at z %.1f, %.1f; stem ends at z %.1f, %.1f", budZ[0], budZ[1], stemEnd(0).0.z, stemEnd(1).0.z))

// MARK: - Rendering

enum View: UInt32 { case stage = 0, plane = 1, faceOn = 2 }

/// Accumulated linear colour and sample count per pixel, and the table's shadow.
func render(mode: UInt32, view: View, origin: CGPoint, size: CGSize, scale: Double, plane: Double = 0) -> (px: [SIMD4<Float>], sh: [SIMD4<Float>], w: Int, h: Int) {
    let w = Int(size.width * scale), h = Int(size.height * scale)
    let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: w, height: h, mipmapped: false)
    desc.usage = [.shaderRead, .shaderWrite]; desc.storageMode = .shared
    let tex = device.makeTexture(descriptor: desc)!, shadow = device.makeTexture(descriptor: desc)!
    for frame in 0..<max(1, samples / 4) {
        var u = u0
        u.w = UInt32(w); u.h = UInt32(h); u.mode = mode; u.frame = UInt32(frame); u.view = view.rawValue
        u.origin = SIMD2(Float(origin.x), Float(origin.y)); u.scale = Float(scale); u.plane = Float(plane)
        let cb = queue.makeCommandBuffer()!, enc = cb.makeComputeCommandEncoder()!
        enc.setComputePipelineState(pipeline); enc.setTexture(tex, index: 0); enc.setTexture(logo, index: 1); enc.setTexture(glyphs, index: 2); enc.setTexture(shadow, index: 3)
        enc.setBytes(&u, length: MemoryLayout<U>.stride, index: 0)
        enc.setBuffer(capsBuffer, offset: 0, index: 1); enc.setBuffer(cellsBuffer, offset: 0, index: 2)
        enc.dispatchThreads(MTLSize(width: w, height: h, depth: 1), threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        enc.endEncoding(); cb.commit(); cb.waitUntilCompleted()
        if let e = cb.error { fatalError("\(e)") }
    }
    var px = [SIMD4<Float>](repeating: .zero, count: w * h), sh = px
    tex.getBytes(&px, bytesPerRow: w * 16, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
    shadow.getBytes(&sh, bytesPerRow: w * 16, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
    return (px, sh, w, h)
}

/// Filmic curve (Hable-like shoulder through ACES fit), sRGB, dithered.
func encode(_ x: Float, _ noise: Float) -> UInt8 {
    let v = max(0, x * 0.92)
    let m = min(1, (v * (2.51 * v + 0.03)) / (v * (2.43 * v + 0.59) + 0.14))
    let g = m <= 0.0031308 ? m * 12.92 : 1.055 * pow(m, 1 / 2.4) - 0.055
    return UInt8(max(0, min(255, g * 255 + noise)))
}

func image(_ r: (px: [SIMD4<Float>], sh: [SIMD4<Float>], w: Int, h: Int), total: Float) -> CGImage {
    // The table's shadow, softened a little: a few samples per pixel are noisy.
    var shade = [Float](repeating: 0, count: r.w * r.h)
    for i in 0..<(r.w * r.h) { let s = r.sh[i]; shade[i] = s.x > 0 ? s.y / s.x * s.z / total : 0 }
    var soft = shade
    for _ in 0..<2 {
        for y in 0..<r.h { for x in 1..<(r.w - 1) { let i = y * r.w + x; soft[i] = (shade[i - 1] + 2 * shade[i] + shade[i + 1]) / 4 } }
        for y in 1..<(r.h - 1) { for x in 0..<r.w { let i = y * r.w + x; shade[i] = (soft[i - r.w] + 2 * soft[i] + soft[i + r.w]) / 4 } }
    }
    var out = [UInt8](repeating: 0, count: r.w * r.h * 4)
    var rng = SystemRandomNumberGenerator()
    for i in 0..<(r.w * r.h) {
        let p = r.px[i]
        let a = min(1, p.w / total), n = Float.random(in: 0..<1, using: &rng)
        let s = min(max(shade[i] * 0.9, 0), 1 - a)
        if p.w > 0 {
            let c = SIMD3(Float(encode(p.x / p.w, n)), Float(encode(p.y / p.w, n)), Float(encode(p.z / p.w, n)))
            for k in 0..<3 { out[i * 4 + k] = UInt8(min(255, c[k] * a)) }
        }
        out[i * 4 + 3] = UInt8(min(255, (a + s) * 255 + n * 0.5))
    }
    return CGImage(width: r.w, height: r.h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: r.w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                   bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                   provider: CGDataProvider(data: Data(out) as CFData)!, decode: nil, shouldInterpolate: true, intent: .defaultIntent)!
}

func save(_ img: CGImage, _ name: String) {
    let url = outDir.appendingPathComponent("\(name).heic")
    let dst = CGImageDestinationCreateWithURL(url as CFURL, UTType.heic.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dst, img, [kCGImageDestinationLossyCompressionQuality: 0.86] as CFDictionary)
    guard CGImageDestinationFinalize(dst) else { fatalError("couldn't write \(name)") }
    print(name, img.width, img.height, (try! Data(contentsOf: url)).count / 1024, "KB")
}

// Names and frames match CassetteArt.
let total = Float(max(1, samples / 4) * 4)
let t0 = Date()
func shoot(_ name: String, _ mode: UInt32, _ view: View, _ frame: CGRect, scale: Double, plane: Double = 0) {
    if let only, !only.contains(name) { return }
    print(name, "frame", frame)
    save(image(render(mode: mode, view: view, origin: frame.origin, size: frame.size, scale: scale, plane: plane), total: total), name)
}
shoot("body", 0, .stage, CGRect(x: -80, y: -60, width: 1160, height: 880), scale: 1.8)
for i in 0..<4 {
    let y = 380 + (Double(i) - 1.5) * 92
    shoot("key\(i)", 2, .stage, stageFrame(SIMD3(712, y - 46, -122), SIMD3(762, y + 46, -30)), scale: 2.4, plane: Double(i))
}
shoot("eject", 6, .stage, stageFrame(SIMD3(668, 57, -6), SIMD3(712, 101, 10)), scale: 2.4)
shoot("knob", 7, .stage, stageFrame(SIMD3(698, 633, -2), SIMD3(724, 663, 10)), scale: 2.4)
shoot("lid", 1, .plane, CGRect(x: 262, y: 122, width: 448, height: 616), scale: 1.7)
shoot("shell", 3, .plane, CGRect(x: 269, y: 100, width: 434, height: 660), scale: 1.7)
shoot("hub", 4, .faceOn, CGRect(x: 444, y: 237, width: 124, height: 124), scale: 1.7)
print("done in", Int(Date().timeIntervalSince(t0)), "s")
