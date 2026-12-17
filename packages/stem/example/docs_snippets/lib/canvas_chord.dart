// Canvas chord example for documentation.
// ignore_for_file: avoid_print

import 'dart:async';

import 'package:stem/stem.dart';

// #region canvas-chord
Future<void> main() async {
  final app = await StemApp.memory();

  final fetchMetric = app.task<int, int>('fetch.metric', (value) async {
    await Future<void>.delayed(const Duration(milliseconds: 40));
    return value;
  });
  final aggregate = app.task<Map<String, Object?>, Object?>(
    'aggregate.metric',
    (args) async {
      print('Chord callback fired after the header group completed');
      return null;
    },
  );

  final result = await app
      .chord(fetchMetric, [5, 7, 11], aggregate, const {})
      .timeout(const Duration(seconds: 10));

  print('Chord values: ${result.values}');

  await app.close();
}

// #endregion canvas-chord
