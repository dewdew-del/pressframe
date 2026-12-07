import 'dart:async';
import 'dart:math' as math;
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';
import 'package:pressframe/engine/decode.dart';
import 'package:pressframe/engine/renderer.dart';
import 'package:pressframe/models/edit_params.dart';
import 'package:pressframe/models/template.dart';

const _w = 3000, _h = 2000;
const _red = Color(0xFFE00000), _green = Color(0xFF00C000);
const _blue = Color(0xFF0000E0), _yellow = Color(0xFFE0E000);

/// Smooth gradients, hard-edged blocks, and a different solid color in each corner.
/// Re-uploads a drawn image as an ordinary texture, like a decoded photo.
/// On Impeller (Android) a shader samples a drawn image (Picture.toImage) upside down, so
/// shader sources must always come from the codec or from pixels. See RenderJob.source.
Future<ui.Image> regular(ui.Image drawn) async {
  final pixels = await rgba(drawn);
  final done = Completer<ui.Image>();
  ui.decodeImageFromPixels(pixels, drawn.width, drawn.height, ui.PixelFormat.rgba8888, done.complete);
  return done.future;
}

Future<ui.Image> syntheticImage() async {
  final rec = ui.PictureRecorder();
  final c = Canvas(rec);
  const full = Rect.fromLTWH(0, 0, 3000, 2000);
  c.drawRect(
    full,
    Paint()
      ..shader = const LinearGradient(
        colors: [Color(0xFF203040), Color(0xFFD0A060), Color(0xFF60C0E0)],
      ).createShader(full),
  );
  c.drawRect(
    full,
    Paint()
      ..blendMode = BlendMode.plus
      ..shader = const LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [Color(0x00000000), Color(0x40204020)],
      ).createShader(full),
  );
  for (var i = 0; i < 6; i++) {
    c.drawRect(
      Rect.fromLTWH(500.0 + i * 350, 700.0 + (i.isEven ? 0 : 250), 200, 300),
      Paint()..color = [_red, _green, _blue, _yellow, const Color(0xFFFFFFFF), const Color(0xFF000000)][i],
    );
  }
  c.drawRect(const Rect.fromLTWH(0, 0, 300, 300), Paint()..color = _red); // top left
  c.drawRect(const Rect.fromLTWH(2700, 0, 300, 300), Paint()..color = _green); // top right
  c.drawRect(const Rect.fromLTWH(0, 1700, 300, 300), Paint()..color = _blue); // bottom left
  c.drawRect(const Rect.fromLTWH(2700, 1700, 300, 300), Paint()..color = _yellow); // bottom right
  return regular(await rec.endRecording().toImage(_w, _h));
}

Future<ui.Image> scaled(ui.Image src, int w, int h) async {
  final rec = ui.PictureRecorder();
  Canvas(rec).drawImageRect(
    src,
    Rect.fromLTWH(0, 0, src.width.toDouble(), src.height.toDouble()),
    Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()),
    Paint()..filterQuality = FilterQuality.medium,
  );
  return regular(await rec.endRecording().toImage(w, h));
}

Future<Uint8List> rgba(ui.Image image) async =>
    (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!.buffer.asUint8List();

/// Mean absolute difference of the RGB channels, 0..255.
double meanDiff(Uint8List a, Uint8List b) {
  expect(a.length, b.length);
  var sum = 0;
  for (var i = 0; i < a.length; i += 4) {
    sum += (a[i] - b[i]).abs() + (a[i + 1] - b[i + 1]).abs() + (a[i + 2] - b[i + 2]).abs();
  }
  return sum / (a.length / 4 * 3);
}

double meanLuma(Uint8List p) {
  var sum = 0.0;
  for (var i = 0; i < p.length; i += 4) {
    sum += 0.2126 * p[i] + 0.7152 * p[i + 1] + 0.0722 * p[i + 2];
  }
  return sum / (p.length / 4);
}

Color pixel(Uint8List p, int width, int x, int y) {
  final i = (y * width + x) * 4;
  return Color.fromARGB(255, p[i], p[i + 1], p[i + 2]);
}

void expectColor(Color actual, Color expected, [double tolerance = 6]) {
  for (final (a, e) in [(actual.r, expected.r), (actual.g, expected.g), (actual.b, expected.b)]) {
    expect(a * 255, closeTo(e * 255, tolerance), reason: '$actual vs $expected');
  }
}

RenderJob job(
  ui.Image source,
  int w,
  int h, {
  EditParams edit = EditParams.neutral,
  int quarterTurns = 0,
  Rect crop = const Rect.fromLTWH(0, 0, 1, 1),
}) => RenderJob(
  source: source,
  edit: edit,
  quarterTurns: quarterTurns,
  straighten: 0,
  crop: crop,
  outputSize: Size(w.toDouble(), h.toDouble()),
  template: null,
  assets: const {},
  creditText: null,
  credit: const CreditStyle(),
);

const strong = EditParams(
  exposure: 0.7,
  contrast: 0.3,
  highlights: -0.4,
  shadows: 0.4,
  temperature: 0.3,
  tint: -0.2,
  saturation: 0.2,
  vibrance: 0.3,
  sharpen: 0.5,
  whites: 0.3,
  blacks: -0.3,
  texture: 0.4,
  clarity: 0.4,
);

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  late Renderer renderer;
  late ui.Image source;
  setUpAll(() async {
    renderer = await Renderer.load();
    source = await syntheticImage();
  });

  testWidgets('neutral edit is identity', (tester) async {
    final out = await renderer.renderRgba(job(source, _w, _h));
    expect(meanDiff(out, await rgba(source)), lessThan(1.0));
  });

  testWidgets('preview equals export', (tester) async {
    final small = await scaled(source, 768, 512);
    final a = await renderer.renderRgba(job(small, 768, 512, edit: strong));
    final big = await renderer.render(job(source, _w, _h, edit: strong));
    final b = await rgba(await scaled(big, 768, 512));
    final diff = meanDiff(a, b);
    // ignore: avoid_print
    print('preview vs export mean difference: ${diff.toStringAsFixed(3)}');
    expect(diff, lessThan(2.0));
  });

  testWidgets('exposure brightens', (tester) async {
    final neutral = await renderer.renderRgba(job(source, 768, 512));
    final brighter = await renderer.renderRgba(
      job(source, 768, 512, edit: const EditParams(exposure: 1)),
    );
    expect(meanLuma(brighter), greaterThan(meanLuma(neutral) + 10));
  });

  testWidgets('whites, blacks, texture and clarity each change the picture', (tester) async {
    final neutral = await renderer.renderRgba(job(source, 768, 512));
    for (final (name, edit) in const [
      ('whites', EditParams(whites: 1)),
      ('blacks', EditParams(blacks: -1)),
      ('texture', EditParams(texture: 1)),
      ('clarity', EditParams(clarity: 1)),
    ]) {
      final out = await renderer.renderRgba(job(source, 768, 512, edit: edit));
      expect(meanDiff(out, neutral), greaterThan(0.05), reason: name);
    }
    final whites = await renderer.renderRgba(
      job(source, 768, 512, edit: const EditParams(whites: 1)),
    );
    final blacks = await renderer.renderRgba(
      job(source, 768, 512, edit: const EditParams(blacks: -1)),
    );
    expect(meanLuma(whites), greaterThan(meanLuma(neutral)), reason: 'whites up brightens');
    expect(meanLuma(blacks), lessThan(meanLuma(neutral)), reason: 'blacks down darkens');
  });

  testWidgets('noise reduction smooths grain but keeps a hard edge', (tester) async {
    // Left half dark gray, right half light gray, both with strong random grain.
    const w = 512, h = 256;
    final rnd = math.Random(7);
    final px = Uint8List(w * h * 4);
    for (var y = 0; y < h; y++) {
      for (var x = 0; x < w; x++) {
        final v = ((x < w ~/ 2 ? 60 : 190) + rnd.nextInt(41) - 20).clamp(0, 255);
        final i = (y * w + x) * 4;
        px[i] = px[i + 1] = px[i + 2] = v;
        px[i + 3] = 255;
      }
    }
    final done = Completer<ui.Image>();
    ui.decodeImageFromPixels(px, w, h, ui.PixelFormat.rgba8888, done.complete);
    final noisy = await done.future;

    // Grain = average jump between horizontal neighbours inside the left half.
    double grain(Uint8List p) {
      var sum = 0, n = 0;
      for (var y = 10; y < h - 10; y++) {
        for (var x = 10; x < w ~/ 2 - 10; x++) {
          sum += (p[(y * w + x) * 4] - p[(y * w + x + 1) * 4]).abs();
          n++;
        }
      }
      return sum / n;
    }

    final before = await renderer.renderRgba(job(noisy, w, h));
    final after = await renderer.renderRgba(job(noisy, w, h, edit: const EditParams(denoise: 1)));
    expect(grain(after), lessThan(grain(before) * 0.6), reason: 'grain drops');
    final y = h ~/ 2;
    final edge = pixel(after, w, w ~/ 2 + 4, y).r * 255 - pixel(after, w, w ~/ 2 - 5, y).r * 255;
    expect(edge, greaterThan(100), reason: 'the dark/light edge stays sharp');
  });

  testWidgets('output is the right way up', (tester) async {
    final out = await renderer.renderRgba(job(source, 600, 400));
    expectColor(pixel(out, 600, 5, 5), _red);
    expectColor(pixel(out, 600, 594, 5), _green);
    expectColor(pixel(out, 600, 5, 394), _blue);
    expectColor(pixel(out, 600, 594, 394), _yellow);
  });

  testWidgets('one quarter turn rotates clockwise', (tester) async {
    final out = await renderer.renderRgba(job(source, 400, 600, quarterTurns: 1));
    expectColor(pixel(out, 400, 5, 5), _blue); // bottom left moves to top left
    expectColor(pixel(out, 400, 394, 5), _red);
    expectColor(pixel(out, 400, 394, 594), _green);
    expectColor(pixel(out, 400, 5, 594), _yellow);
  });

  testWidgets('crop shows only the chosen part', (tester) async {
    final out = await renderer.renderRgba(
      job(source, 300, 200, crop: const Rect.fromLTWH(0.5, 0, 0.5, 0.5)),
    );
    expectColor(pixel(out, 300, 294, 5), _green); // top right quadrant keeps its corner
  });

  // Review Focus 1 on the real GPU: a RAW whose container says "rotate 90" must come out
  // upright after going through the shader, not mirrored or upside down.
  testWidgets('sideways RAW renders upright through the shader', (tester) async {
    final im = img.Image(width: 64, height: 48);
    for (final p in im) {
      final c = p.y < 24 ? (p.x < 32 ? _red : _green) : (p.x < 32 ? _blue : _yellow);
      p.setRgb(c.r * 255, c.g * 255, c.b * 255);
    }
    final tiff = [
      0x49, 0x49, 0x2A, 0x00, 0x08, 0x00, 0x00, 0x00, 0x01, 0x00, //
      0x12, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x06, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    ];
    final dir = Directory.systemTemp.createTempSync('pf_engine');
    final file = File('${dir.path}/fake.cr2')
      ..writeAsBytesSync([...tiff, ...List.filled(40, 0x11), ...img.encodeJpg(im, quality: 100)]);
    final image = await decodeImage(file.path, maxLongEdge: 2048);
    expect((image.width, image.height), (48, 64));
    final out = await renderer.renderRgba(job(image, 48, 64));
    dir.deleteSync(recursive: true);
    // Stored corners: red green / blue yellow. Rotated 90 degrees clockwise:
    expectColor(pixel(out, 48, 6, 6), _blue, 40);
    expectColor(pixel(out, 48, 41, 6), _red, 40);
    expectColor(pixel(out, 48, 41, 57), _green, 40);
    expectColor(pixel(out, 48, 6, 57), _yellow, 40);
  });

  // The preview paints through the widget tree, which scales and offsets the canvas.
  testWidgets('paintJob follows the canvas transform', (tester) async {
    final small = await scaled(source, 768, 512);
    final j = job(small, 768, 512, edit: strong);

    final rec = ui.PictureRecorder();
    final c = Canvas(rec);
    c.drawColor(const Color(0xFF000000), BlendMode.src);
    c.translate(100, 50);
    c.scale(0.5);
    renderer.paintJob(c, j);
    final actual = await rgba(await rec.endRecording().toImage(600, 400));

    final rec2 = ui.PictureRecorder();
    final c2 = Canvas(rec2);
    c2.drawColor(const Color(0xFF000000), BlendMode.src);
    c2.drawImageRect(
      await renderer.render(j),
      const Rect.fromLTWH(0, 0, 768, 512),
      const Rect.fromLTWH(100, 50, 384, 256),
      Paint()..filterQuality = FilterQuality.medium,
    );
    final expected = await rgba(await rec2.endRecording().toImage(600, 400));
    final diff = meanDiff(actual, expected);
    // ignore: avoid_print
    print('transformed paint mean difference: ${diff.toStringAsFixed(3)}');
    expect(diff, lessThan(4.0));
  });
}
