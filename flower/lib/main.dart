// 3D particle rose for Flutter (v2): no packages needed, just replace lib/main.dart.
//
// What it is
//  * A real 3D point cloud: 20 curved petal surfaces in a golden-angle spiral, two serrated
//    leaves with veins, a curved stem and thorns. Every particle has a surface normal.
//  * Lighting: orbiting light (diffuse), rim light, depth fade and a moving specular glint,
//    plus random sparkles, so petals look layered, glossy and alive.
//  * Particles near the camera are drawn bigger than far ones (depth-sized points).
//  * Drawn in brightness buckets with additive blending (BlendMode.plus) for the glow.
//  * Intro: particles fly in with a swirl (4.5 s). After that it never stops: auto-rotation,
//    breathing, wind sway, twinkle, floating dust, drifting bokeh lights and petals
//    that detach from the bloom and tumble down.
//  * Touch: the particles scatter away from your finger and spring back.
//  * Drag = rotate / tilt.  Double-tap = replay the intro.

import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

// ----------------------------- tweak these -----------------------------
const double kQuality = 1.0;     // 0.5 = half the particles (use on slow devices / debug sim)
const double kBrightness = 0.95; // overall glow strength
const int kIntroMs = 4500;       // intro duration
const int kLevels = 12;          // brightness buckets per material
// -----------------------------------------------------------------------

void main() => runApp(const MaterialApp(
      debugShowCheckedModeBanner: false,
      home: RoseScreen(),
    ));

// ============================== math helpers ==============================

double _c01(double v) => v < 0 ? 0.0 : (v > 1 ? 1.0 : v);
double _clamp(double v, double lo, double hi) => v < lo ? lo : (v > hi ? hi : v);
double _pw(double a, double b) => math.pow(a, b).toDouble();

class V3 {
  final double x, y, z;
  const V3(this.x, this.y, this.z);
  V3 operator +(V3 o) => V3(x + o.x, y + o.y, z + o.z);
  V3 operator -(V3 o) => V3(x - o.x, y - o.y, z - o.z);
  V3 operator *(double s) => V3(x * s, y * s, z * s);
  V3 cross(V3 o) => V3(y * o.z - z * o.y, z * o.x - x * o.z, x * o.y - y * o.x);
  V3 get unit {
    final l = math.sqrt(x * x + y * y + z * z);
    return l < 1e-9 ? const V3(0, 1, 0) : V3(x / l, y / l, z / l);
  }
}

typedef Surf = V3 Function(double u, double v);

V3 _normal(Surf f, double u, double v) {
  const e = 1e-3;
  final pu = f(u + e, v) - f(u - e, v);
  final pv = f(u, v + e) - f(u, v - e);
  return pu.cross(pv).unit;
}

// ============================== plant geometry ==============================

/// One rose petal. k = 0 is the outermost petal, k = total-1 the innermost bud petal.
/// u runs base -> tip (0..1), v runs across the petal (-1..1).
Surf _petal(int k, int total) {
  final t = k / (total - 1);
  final a0 = k * 2.399963; // golden angle
  final height = 0.85 - 0.45 * t;
  final wid = 1.25 - 0.25 * t;
  final yb = -0.12 + 0.50 * t;
  final bulge = 0.36 * _pw(1 - t, 1.1) + 0.05;
  return (double u, double v) {
    final up = _c01(u);
    final lip = _c01((up - 0.75) / 0.25);
    final lip2 = _c01((up - 0.7) / 0.3);
    var rho = 0.06 +
        bulge * _pw(math.sin(0.5 * math.pi * _pw(up, 0.6)), 1.2) -
        0.10 * (1 - t) * up * up * up +
        0.10 * (1 - t) * lip * lip;
    rho = math.max(rho - 0.05 * t * up * up, 0.03);
    final c = _clamp(up + 0.12, 0.0, 1.12);
    final wp = math.sin(math.pi * 0.5 * _pw(c, 0.55));
    final ang = a0 + v * wid * wp * (0.55 + 0.45 * up);
    final y = yb +
        height * up -
        0.12 * (1 - t) * lip2 * lip2 +
        0.05 * math.sin(v * math.pi * 2) * up * (1 - t) -
        0.08 * v * v * up * up;
    return V3(rho * math.cos(ang), y, rho * math.sin(ang));
  };
}

V3 _stemC(double t) => V3(
      0.07 * math.sin(t * 3.0) + 0.03 * t,
      -0.10 - 2.6 * t,
      0.06 * math.sin(t * 2.2 + 0.6),
    );

/// A folded, serrated, drooping leaf attached at [base].
Surf _leaf(V3 base, double yaw) {
  const L = 0.85, W = 0.26, droop = 0.26, lift = 0.38;
  final cy = math.cos(yaw), sy = math.sin(yaw);
  return (double u, double v) {
    final uu = _c01(u);
    final prof = math.max(0.0, math.sin(math.pi * _pw(uu, 0.7)));
    final w = W * _pw(prof, 0.85) * (1 + 0.05 * math.sin(uu * 70));
    final along = L * uu;
    final up = lift * math.sin(math.pi * uu * 0.6) - droop * uu * uu;
    final fold = 0.35 * v.abs() * w;
    final lx = along, ly = up + fold, lz = v * w;
    return V3(base.x + lx * cy - lz * sy, base.y + ly, base.z + lx * sy + lz * cy);
  };
}

// ============================== particle builder ==============================

class _Builder {
  final math.Random rng;
  final List<double> tx = [], ty = [], tz = [], nx = [], ny = [], nz = [], sh = [], dl = [];
  final List<int> mt = [];
  _Builder(this.rng);

  void add(V3 p, V3 n, double shade, int mat, double delay) {
    tx.add(p.x);
    ty.add(p.y);
    tz.add(p.z);
    nx.add(n.x);
    ny.add(n.y);
    nz.add(n.z);
    sh.add(shade);
    mt.add(mat);
    dl.add(delay);
  }

  void surface(
    Surf f,
    int count,
    int mat,
    double delay,
    double Function(double u, double v) shadeFn, {
    double u0 = 0,
    double u1 = 1,
    double v0 = -1,
    double v1 = 1,
    double uPow = 1,
    bool outward = false,
  }) {
    for (int i = 0; i < count; i++) {
      final u = u0 + (u1 - u0) * _pw(rng.nextDouble(), uPow);
      final v = v0 + (v1 - v0) * rng.nextDouble();
      final p = f(u, v);
      var n = _normal(f, u, v);
      if (outward && (n.x * p.x + n.z * p.z) < 0) n = n * -1.0;
      add(p, n, shadeFn(u, v), mat, delay + rng.nextDouble() * 0.1);
    }
  }
}

// ============================== engine ==============================

class RoseEngine {
  static const int kFallPetals = 7;
  static const int kFallPts = 90;
  static const int kBokeh = 22;

  // particle data (material: 0 = petal, 1 = leaf/stem, 2 = intro swirl)
  late final int n;
  late final Float32List tx, ty, tz, nx, ny, nz, shade, phase, delay, stx, sty, stz;
  late final Uint8List mat;
  late final Float32List offx, offy; // touch displacement (screen space)

  // floating dust
  late final int dn;
  late final Float32List dx0, dy0, dz0, dph, dsp;

  // falling petals (shared local shape + per-petal parameters)
  late final Float32List fpx, fpy, fpz;
  late final Float32List fOff, fX, fZ, fPh;

  // bokeh lights
  late final Float32List bkx, bky, bkz, bkph;

  // render buffers
  late final List<List<Color>> _pal;
  late final List<Float32List> _bufs;
  late final Int32List _counts;
  late final List<Float32List> _dustBufs;
  final Int32List _dustCounts = Int32List(3);
  final List<Color> _dustCols = const [
    Color.fromARGB(255, 255, 70, 95),
    Color.fromARGB(255, 255, 120, 135),
    Color.fromARGB(255, 255, 215, 220),
  ];

  // state
  double time = 0, intro = 0, yaw = 0.4, yawVel = 0.28, pitch = 0.30;
  bool dragging = false;
  bool touching = false;
  double touchX = 0, touchY = 0;
  double _dt = 0.016;

  final Paint _core = Paint()
    ..style = PaintingStyle.stroke
    ..strokeCap = StrokeCap.round
    ..blendMode = BlendMode.plus;
  final Paint _glow = Paint()
    ..style = PaintingStyle.stroke
    ..strokeCap = StrokeCap.round
    ..blendMode = BlendMode.plus;
  final Paint _bk = Paint()
    ..style = PaintingStyle.fill
    ..blendMode = BlendMode.plus;

  RoseEngine() {
    _build();
  }

  static Color _grad(List<Color> stops, double t) {
    final x = _c01(t) * (stops.length - 1);
    final i = math.min(x.floor(), stops.length - 2);
    return Color.lerp(stops[i], stops[i + 1], x - i)!;
  }

  void _build() {
    final rng = math.Random(11);
    final bd = _Builder(rng);
    int q(int base) => (base * kQuality).round();

    // ---- petals: 20 layers, outer ones appear first, bud last ----
    const np = 20;
    for (int k = 0; k < np; k++) {
      final f = _petal(k, np);
      final t = k / (np - 1);
      final d = 0.22 + 0.38 * t;
      bd.surface(f, q((520 * (1.15 - 0.45 * t)).round()), 0, d,
          (u, v) => 0.50 + 0.35 * u + 0.15 * rng.nextDouble(),
          uPow: 0.8, outward: true);
      bd.surface(f, q(130), 0, d, (u, v) => 0.95, u0: 0.82, outward: true); // top lip
      bd.surface(f, q(40), 0, d, (u, v) => 0.90, v0: 0.95, outward: true); // side edges
      bd.surface(f, q(40), 0, d, (u, v) => 0.90, v1: -0.95, outward: true);
    }

    // ---- stem ----
    for (int i = 0; i < q(1600); i++) {
      final t = rng.nextDouble();
      final c = _stemC(t);
      final tan = (_stemC(t + 1e-3) - _stemC(t - 1e-3)).unit;
      final b1 = tan.cross(const V3(0, 0, 1)).unit;
      final b2 = tan.cross(b1).unit;
      final a = rng.nextDouble() * 2 * math.pi;
      final off = b1 * math.cos(a) + b2 * math.sin(a);
      final rad = 0.032 * (1 - 0.3 * t);
      bd.add(c + off * rad, off, 0.55 + 0.35 * rng.nextDouble(), 1, 0.05 + 0.25 * rng.nextDouble());
    }

    // ---- thorns ----
    for (final tt in const [0.16, 0.34, 0.50, 0.70, 0.85]) {
      final c = _stemC(tt);
      final a = tt * 17;
      final dir = V3(math.cos(a), 0.5, math.sin(a)).unit;
      for (int j = 0; j < 16; j++) {
        final s = j / 15;
        bd.add(c + dir * (0.03 + 0.07 * s), dir, 0.9, 1, 0.30);
      }
    }

    // ---- leaves ----
    for (final spec in const [
      [0.30, 0.20],
      [0.58, 2.84],
    ]) {
      final f = _leaf(_stemC(spec[0]), spec[1]);
      bd.surface(f, q(1500), 1, 0.18,
          (u, v) => 0.45 + 0.35 * (1 - v.abs()) + 0.2 * rng.nextDouble());
      bd.surface(f, q(175), 1, 0.18, (u, v) => 0.95, u0: 0.02, u1: 0.98, v0: 0.96, v1: 1.0);
      bd.surface(f, q(175), 1, 0.18, (u, v) => 0.95, u0: 0.02, u1: 0.98, v0: -1.0, v1: -0.96);
      bd.surface(f, q(200), 1, 0.18, (u, v) => 1.0, v0: -0.03, v1: 0.03); // midrib
      for (int i = 0; i < q(350); i++) {
        // side veins
        final s = rng.nextDouble();
        final k = 1 + rng.nextInt(6);
        final u = _c01(0.12 * k + s * 0.18);
        final v = (rng.nextBool() ? 1.0 : -1.0) * s;
        bd.add(f(u, v), _normal(f, u, v), 0.9, 1, 0.18 + rng.nextDouble() * 0.1);
      }
    }

    // ---- intro swirl (green helix around the stem, fades out) ----
    for (int j = 0; j < q(450); j++) {
      final s = j / 450.0;
      final ang = s * math.pi * 6;
      final rad = 0.16 * (1 - 0.4 * s);
      final p = V3(rad * math.cos(ang), -0.3 - 2.0 * s, rad * math.sin(ang));
      bd.add(p, V3(math.cos(ang), 0, math.sin(ang)), 1.0, 2, 0.02 + 0.2 * rng.nextDouble());
    }

    // ---- pack into typed arrays ----
    n = bd.tx.length;
    tx = Float32List.fromList(bd.tx);
    ty = Float32List.fromList(bd.ty);
    tz = Float32List.fromList(bd.tz);
    nx = Float32List.fromList(bd.nx);
    ny = Float32List.fromList(bd.ny);
    nz = Float32List.fromList(bd.nz);
    shade = Float32List.fromList(bd.sh);
    delay = Float32List.fromList(bd.dl);
    mat = Uint8List.fromList(bd.mt);
    phase = Float32List(n);
    stx = Float32List(n);
    sty = Float32List(n);
    stz = Float32List(n);
    offx = Float32List(n);
    offy = Float32List(n);
    for (int i = 0; i < n; i++) {
      phase[i] = rng.nextDouble();
      stx[i] = (rng.nextDouble() * 2 - 1) * 2.2;
      sty[i] = -3.0 + rng.nextDouble() * 5.0;
      stz[i] = (rng.nextDouble() * 2 - 1) * 2.0;
    }

    // ---- dust ----
    dn = q(260);
    dx0 = Float32List(dn);
    dy0 = Float32List(dn);
    dz0 = Float32List(dn);
    dph = Float32List(dn);
    dsp = Float32List(dn);
    for (int j = 0; j < dn; j++) {
      dx0[j] = (rng.nextDouble() * 2 - 1) * 1.3;
      dy0[j] = rng.nextDouble() * 3.8;
      dz0[j] = (rng.nextDouble() * 2 - 1) * 1.2;
      dph[j] = rng.nextDouble();
      dsp[j] = 0.05 + rng.nextDouble() * 0.12;
    }

    // ---- falling petals: one small cupped petal shape reused by all ----
    fpx = Float32List(kFallPts);
    fpy = Float32List(kFallPts);
    fpz = Float32List(kFallPts);
    for (int j = 0; j < kFallPts; j++) {
      final u = rng.nextDouble();
      var v = rng.nextDouble() * 2 - 1;
      if (j % 3 == 0) v = v < 0 ? -1.0 : 1.0; // outline
      final wd = 0.075 * _pw(math.max(0.0, math.sin(math.pi * _pw(u, 0.7))), 0.85);
      fpx[j] = v * wd;
      fpy[j] = (u - 0.5) * 0.17;
      fpz[j] = 0.035 * v * v;
    }
    fOff = Float32List(kFallPetals);
    fX = Float32List(kFallPetals);
    fZ = Float32List(kFallPetals);
    fPh = Float32List(kFallPetals);
    for (int p = 0; p < kFallPetals; p++) {
      fOff[p] = p / kFallPetals + rng.nextDouble() * 0.05;
      fX[p] = (rng.nextDouble() * 2 - 1) * 0.5;
      fZ[p] = (rng.nextDouble() * 2 - 1) * 0.5;
      fPh[p] = rng.nextDouble();
    }

    // ---- bokeh ----
    bkx = Float32List(kBokeh);
    bky = Float32List(kBokeh);
    bkz = Float32List(kBokeh);
    bkph = Float32List(kBokeh);
    for (int j = 0; j < kBokeh; j++) {
      bkx[j] = (rng.nextDouble() * 2 - 1) * 1.6;
      bky[j] = -2.6 + rng.nextDouble() * 3.6;
      bkz[j] = (rng.nextDouble() * 2 - 1) * 1.8;
      bkph[j] = rng.nextDouble();
    }

    // ---- palettes and buffers ----
    const petalStops = [
      Color.fromARGB(255, 40, 0, 12),
      Color.fromARGB(255, 150, 10, 35),
      Color.fromARGB(255, 255, 45, 70),
      Color.fromARGB(255, 255, 190, 200),
    ];
    const greenStops = [
      Color.fromARGB(255, 4, 40, 14),
      Color.fromARGB(255, 25, 150, 50),
      Color.fromARGB(255, 100, 255, 130),
      Color.fromARGB(255, 220, 255, 225),
    ];
    _pal = [
      List.generate(kLevels, (l) => _grad(petalStops, l / (kLevels - 1))),
      List.generate(kLevels, (l) => _grad(greenStops, l / (kLevels - 1))),
    ];
    // buckets: (material 0/1) x (far/near) x brightness level
    final cap = (n + kFallPetals * kFallPts) * 2;
    _bufs = List.generate(4 * kLevels, (_) => Float32List(cap));
    _counts = Int32List(4 * kLevels);
    _dustBufs = List.generate(3, (_) => Float32List(dn * 2));
  }

  // ------------------------------ per-frame update ------------------------------

  void update(double dt) {
    if (dt > 0.0005) _dt = dt;
    time += dt;
    if (intro < 1.0) intro = math.min(1.0, intro + dt * 1000 / kIntroMs);
    if (!dragging) {
      yawVel += (0.28 - yawVel) * math.min(1.0, dt * 1.2);
      yaw += yawVel * dt;
    }
  }

  void _push(int bi, double px, double py) {
    final c = _counts[bi];
    final buf = _bufs[bi];
    buf[c * 2] = px;
    buf[c * 2 + 1] = py;
    _counts[bi] = c + 1;
  }

  // ------------------------------ rendering ------------------------------

  void paint(Canvas canvas, Size size) {
    final w = size.width, h = size.height;
    canvas.drawRect(Offset.zero & size, Paint()..color = Colors.black);

    final unit = math.min(h / 4.2, w / 2.3);
    final s = unit / 165.0;
    final cx = w / 2;
    final oy = h * 0.5 - 0.96 * unit;
    const cam = 6.0;

    final cyaw = math.cos(yaw), syaw = math.sin(yaw);
    final cpit = math.cos(pitch), spit = math.sin(pitch);

    // soft red halo behind the bloom
    final pulse = 0.85 + 0.15 * math.sin(time * 1.6);
    final gc = Offset(cx, oy - 0.3 * unit);
    final gr = unit * 1.8;
    canvas.drawCircle(
      gc,
      gr,
      Paint()
        ..shader = ui.Gradient.radial(gc, gr, [
          Color.fromARGB((46 * pulse * _c01(intro * 2)).round(), 255, 23, 68),
          const Color.fromARGB(0, 255, 23, 68),
        ]),
    );

    // bokeh lights (big soft discs drifting behind and in front)
    final bokehFade = _c01(intro * 1.5);
    if (bokehFade > 0.02) {
      for (int j = 0; j < kBokeh; j++) {
        final ph = bkph[j];
        final xx = bkx[j] + 0.25 * math.sin(time * 0.15 + ph * 6.2831853);
        final yy = bky[j] + 0.20 * math.cos(time * 0.12 + ph * 9.0);
        final zz = bkz[j];
        final x1 = xx * cyaw + zz * syaw;
        final z1 = -xx * syaw + zz * cyaw;
        final y2 = yy * cpit - z1 * spit;
        final z2 = yy * spit + z1 * cpit;
        final f = cam / (cam - z2);
        final r = (9 + 18 * ph) * s * f;
        final a = ((9 + 8 * math.sin(time * 0.8 + ph * 20.0)) * bokehFade).round();
        _bk.color = Color.fromARGB(a, 255, ph < 0.6 ? 50 : 150, ph < 0.6 ? 80 : 120);
        canvas.drawCircle(Offset(cx + x1 * unit * f, oy - y2 * unit * f), r, _bk);
      }
    }

    // orbiting light + half-vector for specular glints (view-space, camera looks down -z)
    final la = time * 0.45;
    var lx = 0.62 * math.cos(la), ly = 0.65, lz = 0.45 + 0.4 * math.sin(la);
    final ll = math.sqrt(lx * lx + ly * ly + lz * lz);
    lx /= ll;
    ly /= ll;
    lz /= ll;
    var hx = lx, hy = ly, hz = lz + 1.0;
    final hl = math.sqrt(hx * hx + hy * hy + hz * hz);
    hx /= hl;
    hy /= hl;
    hz /= hl;

    // touch ripple parameters
    final tR = 78.0 * s;
    final tR2 = tR * tR;
    final push = 22.0 * s * math.min(2.0, _dt * 60);
    final decay = math.exp(-_dt * 4.0);

    final breathe = 1 + 0.012 * math.sin(time * 1.6);
    final swayX = math.sin(time * 0.9) * 0.05 + math.sin(time * 1.7 + 1.3) * 0.02;
    final swayZ = math.cos(time * 0.7) * 0.03;
    final swirlFade = 1 - _c01((intro - 0.5) / 0.45);
    final lv1 = kLevels - 1;
    _counts.fillRange(0, _counts.length, 0);

    // ---------------- main particle loop ----------------
    for (int i = 0; i < n; i++) {
      final m = mat[i];
      if (m == 2 && swirlFade <= 0.01) continue;

      double x = tx[i], y = ty[i], z = tz[i];

      // intro: fly in from scattered positions with a swirl
      double e = 1.0;
      if (intro < 1.0) {
        final d = delay[i];
        final l = _c01((intro - d) / (1.0 - d));
        final k = 1.0 - l;
        e = 1.0 - k * k * k;
        if (e < 1.0) {
          x = stx[i] + (x - stx[i]) * e;
          y = sty[i] + (y - sty[i]) * e;
          z = stz[i] + (z - stz[i]) * e;
          final a = k * 2.4;
          final ca = math.cos(a), sa = math.sin(a);
          final xr = x * ca + z * sa;
          z = -x * sa + z * ca;
          x = xr;
        }
      }

      // idle motion: shimmer, breathing, wind sway
      final wv = math.sin(time * 2.2 + phase[i] * 6.2831853);
      x += wv * 0.005 * e;
      y += wv * 0.004 * e;
      x *= breathe;
      z *= breathe;
      final hg = _c01((y + 2.7) / 3.5);
      final hh = hg * hg;
      x += swayX * hh * 2.0;
      z += swayZ * hh * 1.5;

      // rotate (yaw then pitch) and project
      final x1 = x * cyaw + z * syaw;
      final z1 = -x * syaw + z * cyaw;
      final y2 = y * cpit - z1 * spit;
      final z2 = y * spit + z1 * cpit;
      final f = cam / (cam - z2);
      final px = cx + x1 * unit * f;
      final py = oy - y2 * unit * f;

      // touch: push particles away from the finger, then spring back
      double ox = offx[i], oy2 = offy[i];
      if (touching) {
        final ddx = px + ox - touchX, ddy = py + oy2 - touchY;
        final d2 = ddx * ddx + ddy * ddy;
        if (d2 < tR2 && d2 > 1.0) {
          final dd = math.sqrt(d2);
          final kk = 1.0 - dd / tR;
          final pf = kk * kk * push;
          ox += ddx / dd * pf;
          oy2 += ddy / dd * pf;
        }
      }
      ox *= decay;
      oy2 *= decay;
      offx[i] = ox;
      offy[i] = oy2;
      final fx = px + ox, fy = py + oy2;
      if (fx < -8 || fx > w + 8 || fy < -8 || fy > h + 8) continue;

      // lighting from the rotated surface normal
      final nxv = nx[i], nyv = ny[i], nzv = nz[i];
      final n1x = nxv * cyaw + nzv * syaw;
      final n1z = -nxv * syaw + nzv * cyaw;
      final n2y = nyv * cpit - n1z * spit;
      final n2z = nyv * spit + n1z * cpit;
      final dl = n1x * lx + n2y * ly + n2z * lz;
      final diffuse = m == 0 ? 0.5 + 0.5 * dl : 0.35 + 0.65 * dl.abs();
      final rr = 1.0 - n2z.abs();
      final rim = rr * rr;
      double depth = 0.62 + 0.5 * z2;
      if (depth < 0.3) {
        depth = 0.3;
      } else if (depth > 1.2) {
        depth = 1.2;
      }

      // specular glint (moving highlight) + random sparkle, petals only
      double spec = 0.0;
      if (m == 0) {
        final na = (n1x * hx + n2y * hy + n2z * hz).abs();
        if (na > 0.75) {
          final s2 = na * na;
          final s4 = s2 * s2;
          final s8 = s4 * s4;
          spec = s8 * s8 * 0.8;
        }
        if (wv > 0.993) spec += (wv - 0.993) * 42.0;
      }

      double b = shade[i] *
              (0.30 + 0.80 * diffuse + 0.35 * rim) *
              depth *
              (0.88 + 0.12 * wv) *
              (0.3 + 0.7 * e) *
              kBrightness +
          spec * e * kBrightness;
      if (m == 2) b *= swirlFade * 1.1;

      int lvl = (b * lv1 + 0.5).toInt();
      if (lvl <= 0) continue;
      if (lvl > lv1) lvl = lv1;

      final near = z2 > 0.05 ? 1 : 0;
      _push(((m == 0 ? 0 : 1) * 2 + near) * kLevels + lvl, fx, fy);
    }

    // ---------------- falling petals ----------------
    final fpFade = _c01((intro - 0.85) / 0.15);
    if (fpFade > 0.01) {
      for (int p = 0; p < kFallPetals; p++) {
        final t = (time * 0.07 + fOff[p]) % 1.0;
        final life = math.min(1.0, t * 8) * math.min(1.0, (1 - t) * 6) * fpFade;
        if (life < 0.02) continue;
        final ph = fPh[p] * 6.2831853;
        final cxw = fX[p] * (0.3 + 2.0 * t) + 0.12 * math.sin(time * 0.9 + ph);
        final czw = fZ[p] * (0.3 + 2.0 * t) + 0.12 * math.cos(time * 0.8 + ph);
        final cyw = 0.55 - 3.0 * t;
        final ax = time * 1.1 + ph, ay = time * 0.8 + ph * 0.5, az = ph + time * 0.5;
        final cax = math.cos(ax), sax = math.sin(ax);
        final cay = math.cos(ay), say = math.sin(ay);
        final caz = math.cos(az), saz = math.sin(az);

        // petal normal after the tumble, then into view space for lighting
        final nxw = cax * say, nyw = -sax, nzw = cax * cay;
        final n1x = nxw * cyaw + nzw * syaw;
        final n1z = -nxw * syaw + nzw * cyaw;
        final n2y = nyw * cpit - n1z * spit;
        final n2z = nyw * spit + n1z * cpit;
        final dl = (n1x * lx + n2y * ly + n2z * lz).abs();

        for (int j = 0; j < kFallPts; j++) {
          final l0x = fpx[j], l0y = fpy[j], l0z = fpz[j];
          final sx0 = l0x * caz - l0y * saz;
          final sy0 = l0x * saz + l0y * caz;
          final y1 = sy0 * cax - l0z * sax;
          final zz1 = sy0 * sax + l0z * cax;
          final x2 = sx0 * cay + zz1 * say;
          final z2l = -sx0 * say + zz1 * cay;
          final wx = cxw + x2, wy = cyw + y1, wz = czw + z2l;

          final x1 = wx * cyaw + wz * syaw;
          final z1 = -wx * syaw + wz * cyaw;
          final y2 = wy * cpit - z1 * spit;
          final z2 = wy * spit + z1 * cpit;
          final f = cam / (cam - z2);
          final px = cx + x1 * unit * f;
          final py = oy - y2 * unit * f;
          if (px < -8 || px > w + 8 || py < -8 || py > h + 8) continue;

          double depth = 0.62 + 0.5 * z2;
          if (depth < 0.3) {
            depth = 0.3;
          } else if (depth > 1.2) {
            depth = 1.2;
          }
          final b = (0.35 + 0.8 * dl) * 0.9 * life * depth * kBrightness;
          int lvl = (b * lv1 + 0.5).toInt();
          if (lvl <= 0) continue;
          if (lvl > lv1) lvl = lv1;
          _push(((z2 > 0.05 ? 1 : 0)) * kLevels + lvl, px, py);
        }
      }
    }

    // ---------------- floating dust ----------------
    _dustCounts.fillRange(0, 3, 0);
    final dustFade = _c01(intro * 1.5);
    if (dustFade > 0.05) {
      for (int j = 0; j < dn; j++) {
        final ph = dph[j];
        final yy = ((dy0[j] + time * dsp[j]) % 3.8) - 2.4;
        final ey = (yy + 2.4) / 3.8;
        if (ey < 0.08 || ey > 0.92) continue;
        final xx = dx0[j] + 0.12 * math.sin(time * 0.6 + ph * 6.2831853);
        final zz = dz0[j] + 0.12 * math.cos(time * 0.5 + ph * 6.2831853);
        final x1 = xx * cyaw + zz * syaw;
        final z1 = -xx * syaw + zz * cyaw;
        final y2 = yy * cpit - z1 * spit;
        final z2 = yy * spit + z1 * cpit;
        final f = cam / (cam - z2);
        final px = cx + x1 * unit * f;
        final py = oy - y2 * unit * f;
        if (px < -8 || px > w + 8 || py < -8 || py > h + 8) continue;
        final tw = 0.5 + 0.5 * math.sin(time * 3.0 + ph * 40.0);
        final lvl = (tw * 2.99).toInt();
        final c = _dustCounts[lvl];
        final buf = _dustBufs[lvl];
        buf[c * 2] = px;
        buf[c * 2 + 1] = py;
        _dustCounts[lvl] = c + 1;
      }
    }

    // ---------------- draw plant buckets (soft glow + sharp core) ----------------
    for (int mi = 0; mi < 2; mi++) {
      for (int nr = 0; nr < 2; nr++) {
        final coreW = (nr == 0 ? 1.15 : 1.9) * s;
        final glowW = (nr == 0 ? 4.0 : 5.8) * s;
        for (int l = 1; l < kLevels; l++) {
          final bi = (mi * 2 + nr) * kLevels + l;
          final c = _counts[bi];
          if (c == 0) continue;
          final pts = Float32List.sublistView(_bufs[bi], 0, c * 2);
          final col = _pal[mi][l];
          _glow
            ..color = col.withAlpha(16)
            ..strokeWidth = glowW;
          canvas.drawRawPoints(ui.PointMode.points, pts, _glow);
          _core
            ..color = col.withAlpha(215)
            ..strokeWidth = coreW;
          canvas.drawRawPoints(ui.PointMode.points, pts, _core);
        }
      }
    }

    // ---------------- draw dust ----------------
    const dustAlpha = [70, 130, 210];
    for (int l = 0; l < 3; l++) {
      final c = _dustCounts[l];
      if (c == 0) continue;
      final pts = Float32List.sublistView(_dustBufs[l], 0, c * 2);
      _core
        ..color = _dustCols[l].withAlpha((dustAlpha[l] * dustFade).round())
        ..strokeWidth = 1.4 * s;
      canvas.drawRawPoints(ui.PointMode.points, pts, _core);
    }
  }
}

// ============================== widgets ==============================

class RosePainter extends CustomPainter {
  final RoseEngine engine;
  RosePainter(this.engine, Listenable repaint) : super(repaint: repaint);

  @override
  void paint(Canvas canvas, Size size) => engine.paint(canvas, size);

  @override
  bool shouldRepaint(covariant RosePainter old) => false;
}

class RoseScreen extends StatefulWidget {
  const RoseScreen({super.key});
  @override
  State<RoseScreen> createState() => _RoseScreenState();
}

class _RoseScreenState extends State<RoseScreen> with SingleTickerProviderStateMixin {
  final RoseEngine _engine = RoseEngine();
  final ValueNotifier<int> _frame = ValueNotifier<int>(0);
  late final Ticker _ticker;
  Duration _last = Duration.zero;

  @override
  void initState() {
    super.initState();
    _ticker = createTicker((elapsed) {
      final dt = ((elapsed - _last).inMicroseconds / 1e6).clamp(0.0, 0.05).toDouble();
      _last = elapsed;
      _engine.update(dt);
      _frame.value++;
    })..start();
  }

  @override
  void dispose() {
    _ticker.dispose();
    _frame.dispose();
    super.dispose();
  }

  void _touch(Offset p) {
    _engine.touching = true;
    _engine.touchX = p.dx;
    _engine.touchY = p.dy;
  }

  void _release() {
    _engine.dragging = false;
    _engine.touching = false;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onDoubleTap: () => _engine.intro = 0, // replay the intro
        onPanDown: (d) => _touch(d.localPosition),
        onPanStart: (_) => _engine.dragging = true,
        onPanUpdate: (d) {
          _touch(d.localPosition);
          _engine.yaw += d.delta.dx * 0.01;
          _engine.yawVel = (d.delta.dx * 0.6).clamp(-5.0, 5.0).toDouble();
          _engine.pitch = (_engine.pitch - d.delta.dy * 0.004).clamp(0.0, 0.8).toDouble();
        },
        onPanEnd: (_) => _release(),
        onPanCancel: _release,
        child: Stack(
          children: [
            Positioned.fill(
              child: RepaintBoundary(
                child: CustomPaint(painter: RosePainter(_engine, _frame)),
              ),
            ),
            const Positioned(
              left: 0,
              right: 0,
              bottom: 36,
              child: IgnorePointer(
                child: Text(
                  'Drag to rotate  ·  Touch to disturb  ·  Double-tap to replay',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: Colors.white24, fontSize: 11, letterSpacing: 1.1),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}