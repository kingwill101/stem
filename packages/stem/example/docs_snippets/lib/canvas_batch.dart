// Canvas batch examples for documentation.
// ignore_for_file: avoid_print

import 'dart:async';

import 'package:stem/stem.dart';

// #region canvas-batch
Future<void> main() async {
  final app = await StemApp.memory();

  final doubleIt = app.task<int, int>(
    'batch.double',
    (value) async => value * 2,
  );

  final submission = await app.batch(doubleIt, [1, 2, 3]);

  // Batches may still be running immediately after submission.
  BatchStatus? status;
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (DateTime.now().isBefore(deadline)) {
    status = await app.inspectBatch(submission.batchId);
    if (status?.isTerminal ?? false) break;
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
  print(
    'Batch ${submission.batchId} state=${status?.state} '
    'completed=${status?.succeededCount}/${submission.taskIds.length}',
  );

  await app.close();
}

// #endregion canvas-batch
