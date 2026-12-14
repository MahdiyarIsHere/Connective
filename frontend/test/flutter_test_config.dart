import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';

/// Golden comparator with a small diff budget (bug48): exact-byte
/// comparison made goldens flaky across rasterizer/fontconfig
/// versions (AA + BackdropFilter blur variance alone produced
/// ~1.7% pixel diffs on shared headers). 2% absorbs that jitter
/// while still catching structural/text changes (which produced
/// 16–30% diffs when real). Goldens are still regenerated ONLY in
/// the pinned CI environment (ubuntu-24.04 + pinned Flutter from
/// .github/versions.env) — never baked from a dev workstation,
/// whose rasterizer differs.
class _TolerantComparator extends LocalFileComparator {
  _TolerantComparator(super.testFile);

  static const double _tolerance = 0.02;

  @override
  Future<bool> compare(Uint8List imageBytes, Uri golden) async {
    final result = await GoldenFileComparator.compareLists(
      imageBytes,
      await getGoldenBytes(golden),
    );
    final passed = result.passed || result.diffPercent <= _tolerance;
    if (passed) {
      result.dispose();
      return true;
    }
    final error = await generateFailureOutput(result, golden, basedir);
    result.dispose();
    throw FlutterError(error);
  }
}

/// Loads the bundled colour-emoji face for every widget test.
///
/// `flutter test` only exposes the test fonts, so without this the ⭐/♾
/// markers in server names render as tofu in goldens. Noto Color Emoji has
/// no Latin coverage, so loading it does not alter ordinary text metrics.
Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  TestWidgetsFlutterBinding.ensureInitialized();
  // Globally (was only android_design_test): google_fonts must never
  // fetch at test runtime — it made unprotected tests depend on
  // network/cache state and produced environment-flaky metrics.
  // Offline fallback fonts are deterministic in this harness.
  GoogleFonts.config.allowRuntimeFetching = false;
  goldenFileComparator = _TolerantComparator(
    Uri.file('test/flutter_test_config.dart'),
  );
  await _load('Noto Color Emoji', 'assets/fonts/NotoColorEmoji.ttf');
  await testMain();
}

Future<void> _load(String family, String path) async {
  final bytes = await File(path).readAsBytes();
  final loader = FontLoader(family)
    ..addFont(Future.value(bytes.buffer.asByteData()));
  await loader.load();
}
