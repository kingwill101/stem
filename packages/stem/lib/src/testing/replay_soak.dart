import 'dart:async';

import 'package:collection/collection.dart';
import 'package:stem/src/bootstrap/factories.dart';
import 'package:stem/src/bootstrap/stem_workflow_handle.dart';
import 'package:stem/src/bootstrap/workflow_app.dart';
import 'package:stem/src/memory/workflow/store/in_memory_workflow_store.dart';
import 'package:stem/src/workflow/core/workflow_status.dart';

/// Raised when a replay-soaked workflow diverges from its reference run.
///
/// The [message] names every diverging step with both values, so a failure
/// points at the exact checkpoint whose recorded value changed across the
/// restart instead of a bare "runs differ" (the silent-miss failure mode of
/// positional name-only checks in other engines).
class ReplaySoakDivergenceError implements Exception {
  /// Creates a divergence error with a human-readable [message].
  ReplaySoakDivergenceError(this.message);

  /// Which step(s) diverged, with reference and soaked values.
  final String message;

  @override
  String toString() => 'ReplaySoakDivergenceError: $message';
}

/// Replay-soak for closure workflows defined with
/// `StemWorkflowApp.workflow`.
///
/// Runs [body] twice over separate in-memory stores:
///
/// 1. **Reference** — the body runs to completion (signals are emitted in a
///    loop until it resolves, because events are not buffered).
/// 2. **Soak** — the body runs until it suspends on
///    `ctx.waitSignal(signalTopic)`, the app is closed ("restart"), a fresh
///    app opens the *same* workflow store, and the signal resumes it.
///
/// Afterwards the persisted checkpoints (step names in order, with values)
/// and the final results of both runs are compared. Any difference throws
/// [ReplaySoakDivergenceError] naming the diverging steps. This catches the
/// practical nondeterminism class for the step-ID memoisation model: impure
/// step bodies (timestamps, randoms, counters, external reads) whose values
/// change when the pre-suspension prefix is replayed after a restart.
///
/// Limitations, stated plainly:
///
/// * Only the first signal suspension is soaked; bodies must suspend by
///   waiting on [signalTopic] with a signal type `S`.
/// * Re-execution of a completed step body whose *value* is unchanged is
///   not detected. Count executions in your own closure if that matters
///   (see `stem_workflow_handle_test.dart`, "replay soak").
/// * Code outside `ctx.step` may re-run on resume by design; keep it
///   deterministic.
Future<R> replaySoakWorkflow<I, S, R>({
  required String name,
  required Future<R> Function(StemWorkflowContext ctx, I input) body,
  required I input,
  required String signalTopic,
  required S signalValue,
  Duration timeout = const Duration(seconds: 30),
}) async {
  final deadline = DateTime.now().add(timeout);

  Future<StemWorkflowApp> appOver(WorkflowStoreFactory factory) {
    return StemWorkflowApp.create(storeFactory: factory);
  }

  WorkflowStoreFactory factoryFor(InMemoryWorkflowStore store) {
    return WorkflowStoreFactory(create: () async => store);
  }

  Future<R> emitUntilDone(StemWorkflowApp app, Future<R> completion) async {
    while (DateTime.now().isBefore(deadline)) {
      await app.emitSignal<S>(signalTopic, signalValue);
      try {
        return await completion.timeout(const Duration(milliseconds: 300));
      } on TimeoutException {
        // Not resolved yet (watcher not registered, or still resuming).
      }
    }
    throw StateError(
      'replaySoakWorkflow("$name") did not complete within '
      '${timeout.inMilliseconds}ms.',
    );
  }

  // ---- Reference run -----------------------------------------------------
  final referenceStore = InMemoryWorkflowStore();
  final referenceApp = await appOver(factoryFor(referenceStore));
  String? referenceRunId;
  final referenceHandle = referenceApp.workflow<I, R>(name, (ctx, input) async {
    referenceRunId = ctx.runId;
    return body(ctx, input);
  });
  late final R expected;
  late final Map<String, Object?> expectedSteps;
  try {
    expected = await emitUntilDone(
      referenceApp,
      referenceHandle.run(input),
    );
    expectedSteps = await _stepValues(referenceStore, referenceRunId!);
  } finally {
    await referenceHandle.close();
    await referenceApp.close();
  }

  // ---- Soak run: suspend, restart over the same store, resume ----------
  final soakStore = InMemoryWorkflowStore();
  String? soakRunId;
  Future<R> soakBody(StemWorkflowContext ctx, I value) async {
    soakRunId = ctx.runId;
    return body(ctx, value);
  }

  final firstApp = await appOver(factoryFor(soakStore));
  final firstHandle = firstApp.workflow<I, R>(name, soakBody);
  final abandoned = firstHandle.run(input);
  unawaited(abandoned.then((_) {}, onError: (_) {}));
  try {
    while (soakRunId == null && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    final runId = soakRunId;
    if (runId == null) {
      throw StateError(
        'replaySoakWorkflow("$name") never started; the body did not reach '
        'its first step within ${timeout.inMilliseconds}ms.',
      );
    }
    while (DateTime.now().isBefore(deadline)) {
      final state = await soakStore.get(runId);
      if (state?.status == WorkflowStatus.suspended) break;
      if (state?.status == WorkflowStatus.completed ||
          state?.status == WorkflowStatus.failed) {
        throw StateError(
          'replaySoakWorkflow("$name") run $runId ${state?.status} before '
          'suspending on "$signalTopic"; the body must waitSignal that topic '
          'so the soak can restart it mid-run.',
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  } finally {
    await firstHandle.close();
    await firstApp.close();
  }

  final runId = soakRunId!;
  final secondApp = await appOver(factoryFor(soakStore));
  final secondHandle = secondApp.workflow<I, R>(name, soakBody);
  late final R actual;
  late final Map<String, Object?> actualSteps;
  try {
    actual = await emitUntilDone(
      secondApp,
      (await secondHandle.observe(runId)).result,
    );
    actualSteps = await _stepValues(soakStore, runId);
  } finally {
    await secondHandle.close();
    await secondApp.close();
  }

  // ---- Compare, naming every divergence ----------------------------------
  final problems = <String>[];
  const equality = DeepCollectionEquality();
  final expectedNames = expectedSteps.keys.toList();
  final actualNames = actualSteps.keys.toList();
  if (!equality.equals(expectedNames, actualNames)) {
    problems.add(
      'step sequence diverged: reference=$expectedNames soak=$actualNames',
    );
  }
  for (final stepName in expectedNames) {
    if (!actualSteps.containsKey(stepName)) continue;
    final expectedValue = expectedSteps[stepName];
    final actualValue = actualSteps[stepName];
    if (!equality.equals(expectedValue, actualValue)) {
      problems.add(
        'step "$stepName": reference=$expectedValue soak=$actualValue',
      );
    }
  }
  if (actual != expected) {
    problems.add('final result: reference=$expected soak=$actual');
  }
  if (problems.isNotEmpty) {
    throw ReplaySoakDivergenceError(
      'workflow "$name" diverged across restart:\n'
      '${problems.map((problem) => '  - $problem').join('\n')}',
    );
  }
  return actual;
}

Future<Map<String, Object?>> _stepValues(
  InMemoryWorkflowStore store,
  String runId,
) async {
  final steps = await store.listSteps(runId);
  return {for (final step in steps) step.name: step.value};
}
