// Canvas group example for documentation.
// ignore_for_file: avoid_print

import 'dart:async';

import 'package:stem/stem.dart';

// #region canvas-group
Future<void> main() async {
  final app = await StemApp.memory();

  final square = app.task<int, int>('square', (value) async {
    await Future<void>.delayed(const Duration(milliseconds: 50));
    return value * value;
  });

  final dispatch = await app.group(square, [2, 3, 4]);
  final values = await dispatch.results
      .map((result) => result.value)
      .toList()
      .timeout(const Duration(seconds: 10));
  await dispatch.dispose();

  print('Group results: $values');

  await app.close();
}

// #endregion canvas-group
