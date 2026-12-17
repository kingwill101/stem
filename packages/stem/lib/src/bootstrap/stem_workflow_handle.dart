import 'dart:async';
import 'dart:convert';

import 'package:stem/src/bootstrap/stem_task_handle.dart';
import 'package:stem/src/bootstrap/workflow_app.dart';
import 'package:stem/src/core/clock.dart';
import 'package:stem/src/core/payload_codec.dart';
import 'package:stem/src/core/payload_codec_registry.dart';
import 'package:stem/src/workflow/core/workflow_event_ref.dart';
import 'package:stem/src/workflow/core/workflow_journal.dart';
import 'package:stem/src/workflow/core/workflow_ref.dart';
import 'package:stem/src/workflow/core/workflow_status.dart';
import 'package:stem/src/workflow/host/hosted_compensation.dart';
import 'package:stem/src/workflow/host/hosted_workflow.dart';
import 'package:stem/src/workflow/host/workflow_host.dart';
import 'package:stem/src/workflow/runtime/workflow_runtime.dart'
    show isWorkflowControlFlow;

/// Closure-first context handed to workflows created with
/// `StemWorkflowApp.workflow`.
///
/// Steps are named durable checkpoints: a completed step's result is
/// restored by name on resume instead of re-executing its body, while
/// code outside steps may run again. Keep step names stable across
/// deploys and never derive them from timestamps or inputs — renaming a
/// step makes the runtime treat it as new work.
///
/// Inline `compensate` callbacks run in reverse order when the body
/// throws, in the process that observed the failure. They are closures,
/// so they are not persisted; compensations that must survive process
/// death belong in registered `HostedCompensation` handlers (see
/// `HostedWorkflowContext.step` via the [hosted] passthrough).
final class StemWorkflowContext {
  StemWorkflowContext._(
    this._hosted, {
    Map<String, Object?> mockSteps = const {},
  }) : _mockSteps = mockSteps;

  final HostedWorkflowContext _hosted;

  /// Test-only step substitutions (see `StemWorkflowApp.workflow`).
  final Map<String, Object?> _mockSteps;
  final List<FutureOr<void> Function()> _compensations = [];
  int _counter = 0;

  /// Underlying hosted context for advanced durable APIs.
  HostedWorkflowContext get hosted => _hosted;

  /// Persisted run identifier.
  String get runId => _hosted.runId;

  /// Registered workflow name.
  String get workflow => _hosted.workflow;

  /// Executes or replays a named checkpoint.
  ///
  /// [compensate], when given, is remembered with the step's value and
  /// run (in reverse step order) if the workflow body later throws.
  /// Compensation errors are swallowed so every compensation is
  /// attempted and the original error still surfaces.
  Future<T> step<T>(
    String name,
    FutureOr<T> Function() body, {
    Codec<T, Object?>? codec,
    WorkflowRetryPolicy? retry,
    FutureOr<void> Function(T value)? compensate,
  }) async {
    if (_mockSteps.containsKey(name)) {
      // Test seam: the canned value is returned through the hosted step so
      // it is checkpointed like a real result, but [body] never executes.
      // A wrong override type fails as an ordinary step failure.
      final value = await _hosted.step<T>(name, () {
        try {
          return _mockSteps[name] as T;
        } on Object catch (error) {
          // Convert cast Errors (TypeError) into a named StateError so the
          // failure surfaces as an ordinary terminal step failure.
          throw StateError(
            'mockSteps["$name"] expected a $T value but got '
            '${_mockSteps[name].runtimeType}: $error',
          );
        }
      }, retry: retry);
      if (compensate != null) {
        _compensations.add(() => compensate(value));
      }
      return value;
    }
    final value = await _hosted.step<T>(
      name,
      body,
      codec: codec,
      retry: retry,
    );
    if (compensate != null) {
      _compensations.add(() => compensate(value));
    }
    return value;
  }

  /// Suspends durably for [duration], then continues when resumed.
  ///
  /// The checkpoint name is generated in call order (`sleep-0`,
  /// `sleep-1`, ...), so replay visits the same checkpoints. Pass
  /// [name] to pin a stable checkpoint identity explicitly.
  Future<void> sleep(Duration duration, {String? name}) {
    return _hosted.sleep(name ?? 'sleep-${_counter++}', duration);
  }

  /// Waits durably for a typed event on [topic].
  ///
  /// Events are not buffered: only watchers registered before the emit
  /// are woken, so register the wait before expecting the signal.
  /// Throws [TimeoutException] when [timeout]/[deadline] expires.
  ///
  /// Pair with `StemWorkflowApp.emitSignal`, which wraps scalar payloads
  /// the same way this wait unwraps them (workflow event transport is
  /// map-shaped). Plain `emitValue` only works here when [codec]
  /// encodes directly to a string-keyed map.
  Future<T> waitSignal<T>(
    String topic, {
    Duration? timeout,
    DateTime? deadline,
    Codec<T, Object?>? codec,
  }) {
    final selected = codec ?? PayloadCodecRegistry().codecFor<T>();
    final ref = WorkflowEventRef<T>(
      topic: topic,
      codec: _wrapSignalCodec(selected),
    );
    return _hosted.awaitEvent<T>(
      'wait-${_counter++}-$topic',
      ref,
      deadline:
          deadline ?? (timeout == null ? null : DateTime.now().add(timeout)),
    );
  }

  /// Enqueues a task through [handle] and waits for its typed result
  /// as one named checkpoint.
  ///
  /// The step is memoized by its generated name, so replay does not
  /// enqueue the task twice. Pass [codec] when the result type is not
  /// covered by the registry's JSON defaults.
  Future<TResult> triggerAndWait<TArgs, TResult>(
    StemTaskHandle<TArgs, TResult> handle,
    TArgs args, {
    Codec<TResult, Object?>? codec,
    Duration? timeout,
  }) {
    return step<TResult>(
      'trigger-${_counter++}:${handle.name}',
      () => handle.run(args, timeout: timeout),
      codec: codec,
    );
  }

  /// Enqueues [handle] for every entry in [argsList] and waits for all
  /// typed results as one named checkpoint, in argument order.
  Future<List<TResult>> batchTriggerAndWait<TArgs, TResult>(
    StemTaskHandle<TArgs, TResult> handle,
    List<TArgs> argsList, {
    Duration? timeout,
  }) {
    return step<List<TResult>>(
      'trigger-batch-${_counter++}:${handle.name}',
      () async {
        final ids = await Future.wait(argsList.map(handle.delay));
        return Future.wait(
          ids.map((id) => handle.wait(id, timeout: timeout)),
        );
      },
      codec: PayloadCodec<List<TResult>>(
        encode: (value) => value,
        decode: (payload) => (payload! as List).cast<TResult>(),
      ),
    );
  }

  Future<void> _runCompensations() async {
    for (final compensation in _compensations.reversed) {
      try {
        await compensation();
      } on Object {
        // Attempt every compensation; the body's original error wins.
      }
    }
    _compensations.clear();
  }
}

/// A handle to one workflow programme, however it was defined.
///
/// Closure programmes (`StemWorkflowApp.workflow`) are held locally as a
/// [HostedWorkflow] and executed through a lazily attached [WorkflowHost];
/// generated programmes are reached through a typed [WorkflowRef] against
/// definitions registered with the app. Both backings share one type and
/// one vocabulary — [name], [run], [submit], [observe] — so generated and
/// closure handles are interchangeable at call sites.
///
/// Executions are pinned to the definition registered at submit time:
/// re-registering the same name with a different body fails the attach
/// stable-id check instead of silently resuming old runs on new code.
/// Drain old runs before rolling a workflow body under the same name.
final class StemWorkflowHandle<I, R> {
  StemWorkflowHandle._closure(this._app, this.workflow, this._codecs)
    : ref = null;

  StemWorkflowHandle._ref(this._app, this.ref)
    : workflow = null,
      _codecs = null;

  final StemWorkflowApp _app;
  final PayloadCodecRegistry? _codecs;

  /// Underlying hosted definition (name, codecs, body) for closure-backed
  /// handles; null for ref-backed handles (see [ref]).
  final HostedWorkflow<I, R>? workflow;

  /// Typed reference for ref-backed handles; null for closure-backed
  /// handles (see [workflow]).
  final WorkflowRef<I, R>? ref;

  Future<WorkflowHost>? _host;

  /// Logical workflow name.
  String get name => workflow?.name ?? ref!.name;

  Future<WorkflowHost> _ensureHost() async {
    if (!_app.isStarted) {
      await _app.start();
    }
    final hosted = workflow!;
    final codecs = _codecs!;
    return _host ??= WorkflowHost.attach(
      app: _app,
      workflows: [hosted],
      codecs: codecs,
    );
  }

  /// Submits a run and waits for its typed terminal result.
  ///
  /// Throws [StateError] when the run fails, is cancelled, or [timeout]
  /// elapses before a terminal state is observed.
  Future<R> run(I input, {Duration? timeout}) async {
    final hosted = workflow;
    if (hosted != null && timeout == null) {
      final host = await _ensureHost();
      return host.execute(hosted, input);
    }
    final runId = await submit(input);
    return observe(runId, timeout: timeout);
  }

  /// Submits a run without waiting; returns the persisted run id.
  Future<String> submit(I input) async {
    final hosted = workflow;
    if (hosted != null) {
      final host = await _ensureHost();
      return (await host.submit(hosted, input)).id;
    }
    return _app.runtime.startWorkflowRef<I, R>(ref!, input);
  }

  /// Waits for a previously submitted run's typed terminal result.
  ///
  /// Throws [StateError] when the run fails, is cancelled, or [timeout]
  /// elapses before a terminal state is observed.
  Future<R> observe(String runId, {Duration? timeout}) async {
    final hosted = workflow;
    if (hosted != null) {
      final host = await _ensureHost();
      final run = await host.observe(hosted, runId);
      try {
        return await (timeout == null
            ? run.result
            : run.result.timeout(timeout));
      } on TimeoutException {
        throw StateError(
          'Workflow "$name" run $runId produced no result within $timeout.',
        );
      }
    }
    return _observeRef(runId, timeout);
  }

  Future<R> _observeRef(String runId, Duration? timeout) async {
    final deadline = timeout == null ? null : stemNow().add(timeout);
    while (true) {
      final state = await _app.store.get(runId);
      if (state != null) {
        switch (state.status) {
          case WorkflowStatus.completed:
            return _decodeResult(state.result);
          case WorkflowStatus.failed:
          case WorkflowStatus.cancelled:
            throw StateError(
              'Workflow "$name" run $runId ${state.status.name}: '
              '${state.result ?? state.lastError ?? 'no detail'}',
            );
          case WorkflowStatus.running:
          case WorkflowStatus.suspended:
            break;
        }
      }
      if (deadline != null && stemNow().isAfter(deadline)) {
        throw StateError(
          'Workflow "$name" run $runId produced no result within $timeout.',
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  R _decodeResult(Object? payload) {
    final decode = ref!.decodeResult;
    if (decode != null) return decode(payload);
    if (payload is R) return payload;
    if (payload is Map && payload.containsKey('value')) {
      final unwrapped = payload['value'];
      if (unwrapped is R) return unwrapped;
    }
    throw StateError(
      'Workflow "$name" result payload (${payload.runtimeType}) cannot be '
      'decoded as $R: the WorkflowRef carries no decodeResult. Use '
      'WorkflowRef.codec/json or set decodeResult on the ref.',
    );
  }

  /// Closes a closure-backed handle's host. The borrowed app is not
  /// closed. Ref-backed handles own nothing, so this is a no-op for them.
  Future<void> close() async {
    final hostFuture = _host;
    if (hostFuture == null) return;
    _host = null;
    await (await hostFuture).close();
  }
}

/// Wraps a signal codec so scalar payloads travel the map-shaped
/// workflow event transport under one `value` key (see `StemApp.task`).
Codec<T, Object?> _wrapSignalCodec<T>(Codec<T, Object?> selected) {
  return PayloadCodec<T>(
    encode: (value) => {'value': selected.encode(value)},
    decode: (payload) =>
        selected.decode(payload is Map ? payload['value'] : payload),
  );
}

/// Adds closure-first workflow registration to [StemWorkflowApp].
extension StemWorkflowAppWorkflowExtension on StemWorkflowApp {
  /// Registers a closure workflow and returns its handle.
  ///
  /// ```dart
  /// final checkout = app.workflow<Order, Receipt>(
  ///   'checkout',
  ///   (ctx, order) async {
  ///     final payment = await ctx.step(
  ///       'charge',
  ///       () => charge(order),
  ///       compensate: (_) => refund(order),
  ///     );
  ///     return ctx.step('ship', () => ship(order, payment));
  ///   },
  /// );
  /// final receipt = await checkout.run(order);
  /// ```
  ///
  /// Input/result codecs default to the payload registry's JSON defaults
  /// (scalars and untyped maps/lists); other shapes need explicit
  /// [inputCodec]/[resultCodec] values, mirroring `StemApp.task`.
  ///
  /// [mockSteps] is a **testing seam only**: named steps return the given
  /// value (checkpointed like a real result) without executing their body.
  /// It exists so workflow bodies can be unit tested without brokers or
  /// side effects. Never pass it in production registrations — a mocked
  /// step silently skips real work.
  StemWorkflowHandle<I, R> workflow<I, R>(
    String name,
    FutureOr<R> Function(StemWorkflowContext context, I input) body, {
    Codec<I, Object?>? inputCodec,
    Codec<R, Object?>? resultCodec,
    List<HostedCompensationDefinition> compensations = const [],
    Map<String, Object?> mockSteps = const {},
  }) {
    final codecs = PayloadCodecRegistry().snapshot();
    final hosted = HostedWorkflow<I, R>(
      name: name,
      inputCodec: inputCodec ?? codecs.codecFor<I>(),
      resultCodec: resultCodec ?? codecs.codecFor<R>(),
      compensations: compensations,
      run: (context, input) async {
        final ctx = StemWorkflowContext._(context, mockSteps: mockSteps);
        try {
          return await body(ctx, input);
        } on Object catch (error) {
          // Suspension/lease control flow is not a failure: the workflow
          // is healthy and will resume, so compensations must not run.
          if (!isWorkflowControlFlow(error)) {
            await ctx._runCompensations();
          }
          rethrow;
        }
      },
    );
    registerWorkflow(hosted.bind(codecs));
    return StemWorkflowHandle<I, R>._closure(this, hosted, codecs);
  }

  /// Binds a typed [WorkflowRef] (as generated by `stem_builder`) to this
  /// app, returning a [StemWorkflowHandle] — the same type closure
  /// programmes return from [workflow].
  ///
  /// The workflow definition must already be registered with the app
  /// (via module bundles or [registerWorkflow]); this only binds the
  /// typed submission surface.
  StemWorkflowHandle<I, R> workflowRef<I, R>(WorkflowRef<I, R> ref) {
    return StemWorkflowHandle<I, R>._ref(this, ref);
  }

  /// Emits a typed signal for `StemWorkflowContext.waitSignal`.
  ///
  /// Scalar payloads are wrapped under one `value` key to match the
  /// wait-side unwrapping. Events are not buffered for future watchers.
  Future<void> emitSignal<T>(
    String topic,
    T value, {
    Codec<T, Object?>? codec,
  }) {
    final selected = codec ?? PayloadCodecRegistry().codecFor<T>();
    return runtime.emit(topic, {'value': selected.encode(value)});
  }
}
