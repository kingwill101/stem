// Copyright (c) 2025 Glenford Williams <hey@glenfordwilliams.com>
// SPDX-License-Identifier: MIT

import 'dart:async';

import 'package:contextual/contextual.dart';
import 'package:stem/src/bootstrap/stem_app.dart';
import 'package:stem/src/observability/logging.dart';

/// A running local-development loop for a [StemApp].
///
/// Created by [runStemDev]. [done] completes when [stop] is called (app
/// shutdown from elsewhere is detected by embedders such as the CLI; see
/// `stem dev` in `stem_cli`).
final class StemDev {
  StemDev._(this.app);

  /// The app this dev loop owns.
  final StemApp app;

  final Completer<void> _done = Completer<void>();

  /// Completes when [stop] is called.
  Future<void> get done => _done.future;

  /// Whether [stop] has been called.
  bool get isStopped => _done.isCompleted;

  /// One-line startup summary for logs/banners.
  String get banner =>
      'Stem dev running (namespace: ${app.namespace}) — executing tasks '
      'and due schedules';

  /// Stops the dev loop and closes the owned app.
  Future<void> stop() async {
    if (!_done.isCompleted) _done.complete();
    await app.close();
  }
}

/// Starts [app] as a local development loop and keeps it executing work.
///
/// This is the library-level `stem dev`: the standalone CLI binary cannot
/// embed your task handlers, so the one-command local loop lives here, in
/// your own entrypoint:
///
/// ```dart
/// Future<void> main() async {
///   final app = await StemApp.memory(tasks: [...]);
///   final dev = await runStemDev(app);
///   await dev.done; // stays alive executing tasks + due schedules
/// }
/// ```
///
/// [StemApp.memory] already auto-starts the worker and the embedded
/// schedule runner (Beat) for the in-memory schedule store; this helper
/// adds the dev-loop lifecycle (banner log, [StemDev.done], graceful
/// [StemDev.stop]) around it. Definitions are pinned at registration:
/// changing a workflow/task body under the same name still fails loudly —
/// restart the process to pick up code changes (fast under `dart run`).
Future<StemDev> runStemDev(StemApp app) async {
  await app.start();
  final dev = StemDev._(app);
  stemLogger.info(dev.banner, Context({'namespace': app.namespace}));
  return dev;
}
