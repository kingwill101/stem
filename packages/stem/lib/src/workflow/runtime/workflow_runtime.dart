/// Durable workflow execution runtime.
///
/// This library provides the [WorkflowRuntime], which is responsible for
/// executing workflows defined via the `WorkflowDefinition` API.
///
/// ## Durability and Idempotency
///
/// The runtime is designed to be durable across worker crashes or restarts.
/// It achieves this by:
/// 1. Persisting every step result to the [WorkflowStore].
/// 2. Re-executing the workflow from the beginning on every "tick".
/// 3. Skipping steps that already have a persisted result.
///
/// Because of this "re-run" model, all code inside a workflow (including
/// non-flow-step logic) MUST be idempotent or strictly rely on the
/// provided [WorkflowScriptContext] for side effects.
///
/// ## Execution Model
///
/// Workflows are triggered by enqueuing a special `stem.workflow.run` task.
/// The [WorkflowRuntime] consumes these tasks and "ticks" the workflow
/// state machine until completion or suspension.
///
/// See also:
/// - `WorkflowDefinition` for defining flows and scripts.
/// - `WorkflowStore` for the persistence layer.
library;

import 'dart:async';
import 'dart:convert';

import 'package:contextual/contextual.dart' show Context;
import 'package:stem/src/core/contracts.dart';
import 'package:stem/src/core/envelope.dart';
import 'package:stem/src/core/payload_codec.dart';
import 'package:stem/src/core/stem.dart';
import 'package:stem/src/core/task_invocation.dart';
import 'package:stem/src/observability/logging.dart';
import 'package:stem/src/observability/metrics.dart';
import 'package:stem/src/signals/emitter.dart';
import 'package:stem/src/signals/payloads.dart';
import 'package:stem/src/workflow/core/event_bus.dart';
import 'package:stem/src/workflow/core/flow_context.dart';
import 'package:stem/src/workflow/core/flow_step.dart';
import 'package:stem/src/workflow/core/run_state.dart';
import 'package:stem/src/workflow/core/workflow_cancellation_policy.dart';
import 'package:stem/src/workflow/core/workflow_clock.dart';
import 'package:stem/src/workflow/core/workflow_compensation.dart';
import 'package:stem/src/workflow/core/workflow_concurrent_step.dart';
import 'package:stem/src/workflow/core/workflow_definition.dart';
import 'package:stem/src/workflow/core/workflow_event_ref.dart';
import 'package:stem/src/workflow/core/workflow_journal.dart';
import 'package:stem/src/workflow/core/workflow_recovery_report.dart';
import 'package:stem/src/workflow/core/workflow_ref.dart';
import 'package:stem/src/workflow/core/workflow_result.dart';
import 'package:stem/src/workflow/core/workflow_resume.dart';
import 'package:stem/src/workflow/core/workflow_runtime_metadata.dart';
import 'package:stem/src/workflow/core/workflow_script_context.dart';
import 'package:stem/src/workflow/core/workflow_status.dart';
import 'package:stem/src/workflow/core/workflow_step_entry.dart';
import 'package:stem/src/workflow/core/workflow_store.dart';
import 'package:stem/src/workflow/runtime/workflow_introspection.dart';
import 'package:stem/src/workflow/runtime/workflow_journal_controller.dart';
import 'package:stem/src/workflow/runtime/workflow_manifest.dart';
import 'package:stem/src/workflow/runtime/workflow_registry.dart';
import 'package:stem/src/workflow/runtime/workflow_views.dart';
import 'package:uuid/uuid.dart';

/// Task name used for workflow run execution tasks.
const String workflowRunTaskName = 'stem.workflow.run';

/// Large retry budget to avoid dropping workflow run tasks on lease conflicts.
const int _leaseConflictMaxRetries = 1000000;

/// Coordinates execution of workflow runs by dequeuing tasks, invoking steps,
/// and persisting progress via a [WorkflowStore].
///
/// The runtime is durable: each step is re-executed from the top after a
/// suspension or worker crash. Handlers must therefore be idempotent and rely
/// on persisted step outputs or resume payloads to detect prior progress.
class WorkflowRuntime implements WorkflowCaller, WorkflowEventEmitter {
  /// Creates a workflow runtime backed by a [Stem] instance and
  /// [WorkflowStore].
  WorkflowRuntime({
    required Stem stem,
    required WorkflowStore store,
    required EventBus eventBus,
    WorkflowClock clock = const SystemWorkflowClock(),
    Duration pollInterval = const Duration(milliseconds: 500),
    this.leaseExtension = const Duration(seconds: 30),
    this.runLeaseDuration = const Duration(seconds: 30),
    this.queue = 'workflow',
    String? continuationQueue,
    String? executionQueue,
    WorkflowRegistry? registry,
    WorkflowIntrospectionSink? introspectionSink,
    String? runtimeId,
  }) : _stem = stem,
       _store = store,
       _eventBus = eventBus,
       _clock = clock,
       _pollInterval = pollInterval,
       _registry = registry ?? InMemoryWorkflowRegistry(),
       _introspection =
           introspectionSink ?? const NoopWorkflowIntrospectionSink(),
       continuationQueue = _resolveQueueName(
         continuationQueue,
         fallback: queue,
       ),
       executionQueue = _resolveQueueName(
         executionQueue,
         fallback: 'default',
       ),
       _runtimeId = runtimeId ?? _defaultRuntimeId();

  final Stem _stem;
  final WorkflowStore _store;
  final EventBus _eventBus;
  final Duration _pollInterval;

  /// Duration used when extending worker leases for workflow runs.
  final Duration leaseExtension;

  /// Duration used when claiming and renewing workflow run leases.
  final Duration runLeaseDuration;
  final WorkflowRegistry _registry;
  final WorkflowIntrospectionSink _introspection;
  final String _runtimeId;

  /// Queue name used to enqueue workflow run tasks.
  final String queue;

  /// Queue used for continuation tasks after suspension/event delivery.
  final String continuationQueue;

  /// Default queue for step-spawned execution channel tasks.
  final String executionQueue;
  final WorkflowClock _clock;
  final StemSignalEmitter _signals = const StemSignalEmitter(
    defaultSender: 'workflow',
  );

  Timer? _timer;
  Future<void>? _activePoll;
  Future<void> _dueTail = Future<void>.value();
  final Map<String, DateTime> _stepMetricStarts = {};
  late Future<void> _startFuture;
  int _pollGeneration = 0;
  bool _started = false;

  /// Registry of workflow definitions.
  WorkflowRegistry get registry => _registry;

  /// Clock used for scheduling and timeout calculations.
  WorkflowClock get clock => _clock;

  /// Registers a workflow definition so it can be scheduled via
  /// [startWorkflow]. Typically invoked by `StemWorkflowApp` during startup.
  void registerWorkflow(WorkflowDefinition definition) {
    _registry.register(definition);
  }

  /// Returns typed manifest entries for all registered workflows.
  List<WorkflowManifestEntry> workflowManifest() {
    return _registry.all
        .map((definition) => definition.toManifestEntry())
        .toList(growable: false);
  }

  /// Persists a new workflow run and enqueues it for execution.
  ///
  /// Throws [ArgumentError] if the workflow name is unknown. The returned run
  /// identifier can be used to poll with `WorkflowStore.get`.
  Future<String> startWorkflow(
    String name, {
    Map<String, Object?> params = const {},
    String? parentRunId,
    Duration? ttl,

    /// Optional policy that caps runtime and suspension duration, causing the
    /// run to auto-cancel when limits are exceeded.
    WorkflowCancellationPolicy? cancellationPolicy,
  }) async {
    final definition = _registry.lookup(name);
    if (definition == null) {
      throw ArgumentError.value(name, 'name', 'Workflow is not registered');
    }
    final requestedRunId = const Uuid().v7();
    final runtimeMetadata = WorkflowRunRuntimeMetadata(
      workflowId: definition.stableId,
      orchestrationQueue: queue,
      continuationQueue: continuationQueue,
      executionQueue: executionQueue,
      serializationFormat: _stem.payloadEncoders.defaultArgsEncoder.id,
      frameFormat: 'stem-envelope',
      encryptionScope: _stem.signer != null ? 'signed-envelope' : 'none',
      encryptionEnabled: _stem.signer != null,
      streamId: '${name}_$requestedRunId',
    );
    final persistedParams = runtimeMetadata.attachToParams(
      params,
      parentRunId: parentRunId,
    );
    final runId = await _store.createRun(
      runId: requestedRunId,
      workflow: name,
      params: persistedParams,
      parentRunId: parentRunId,
      ttl: ttl,
      cancellationPolicy: cancellationPolicy,
    );
    await _signals.workflowRunStarted(
      WorkflowRunPayload(
        runId: runId,
        workflow: name,
        status: WorkflowRunStatus.running,
      ),
    );
    StemMetrics.instance.increment(
      'stem.workflows.started',
      tags: {'workflow': name},
    );
    await _enqueueRun(
      runId,
      workflow: name,
      continuation: false,
      reason: WorkflowContinuationReason.start,
      runtimeMetadata: runtimeMetadata,
    );
    return runId;
  }

  /// Persists a new workflow run from a DTO that already exposes `toJson()`.
  Future<String> startWorkflowJson<T extends Object>(
    String name,
    T paramsJson, {
    String? parentRunId,
    Duration? ttl,
    WorkflowCancellationPolicy? cancellationPolicy,
    String? typeName,
  }) {
    return startWorkflow(
      name,
      params: Map<String, Object?>.from(
        PayloadCodec.encodeJsonMap(
          paramsJson,
          typeName: typeName ?? '$T',
        ),
      ),
      parentRunId: parentRunId,
      ttl: ttl,
      cancellationPolicy: cancellationPolicy,
    );
  }

  /// Persists a new workflow run from a typed value plus optional [codec].
  ///
  /// When [codec] is omitted, [value] must already be a string-keyed durable
  /// map payload.
  Future<String> startWorkflowValue<T>(
    String name,
    T value, {
    Codec<T, Object?>? codec,
    String? parentRunId,
    Duration? ttl,
    WorkflowCancellationPolicy? cancellationPolicy,
  }) {
    return startWorkflow(
      name,
      params: _encodeWorkflowStartValue(name, value, codec: codec),
      parentRunId: parentRunId,
      ttl: ttl,
      cancellationPolicy: cancellationPolicy,
    );
  }

  /// Persists a new workflow run from a DTO and stores a schema [version]
  /// beside the JSON payload.
  Future<String> startWorkflowVersionedJson<T extends Object>(
    String name,
    T paramsJson, {
    required int version,
    String? parentRunId,
    Duration? ttl,
    WorkflowCancellationPolicy? cancellationPolicy,
    String? typeName,
  }) {
    return startWorkflow(
      name,
      params: Map<String, Object?>.from(
        PayloadCodec.encodeVersionedJsonMap(
          paramsJson,
          version: version,
          typeName: typeName ?? '$T',
        ),
      ),
      parentRunId: parentRunId,
      ttl: ttl,
      cancellationPolicy: cancellationPolicy,
    );
  }

  /// Starts a workflow from a typed [WorkflowRef].
  @override
  Future<String> startWorkflowRef<TParams, TResult extends Object?>(
    WorkflowRef<TParams, TResult> definition,
    TParams params, {
    String? parentRunId,
    Duration? ttl,
    WorkflowCancellationPolicy? cancellationPolicy,
  }) {
    return startWorkflow(
      definition.name,
      params: definition.encodeParams(params),
      parentRunId: parentRunId,
      ttl: ttl,
      cancellationPolicy: cancellationPolicy,
    );
  }

  /// Starts a workflow from a prebuilt [WorkflowStartCall].
  @override
  Future<String> startWorkflowCall<TParams, TResult extends Object?>(
    WorkflowStartCall<TParams, TResult> call,
  ) {
    return startWorkflowRef(
      call.definition,
      call.params,
      parentRunId: call.parentRunId,
      ttl: call.ttl,
      cancellationPolicy: call.cancellationPolicy,
    );
  }

  /// Waits for [runId] to reach a terminal state.
  Future<WorkflowResult<T>?> waitForCompletion<T extends Object?>(
    String runId, {
    Duration pollInterval = const Duration(milliseconds: 100),
    Duration? timeout,
    T Function(Object? payload)? decode,
    T Function(Map<String, dynamic> payload)? decodeJson,
    T Function(Map<String, dynamic> payload, int version)? decodeVersionedJson,
  }) async {
    assert(
      [decode, decodeJson, decodeVersionedJson].whereType<Object>().length <= 1,
      'Specify at most one of decode, decodeJson, or decodeVersionedJson.',
    );
    final startedAt = _clock.now();
    while (true) {
      final state = await _store.get(runId);
      if (state == null) {
        return null;
      }
      if (state.isTerminal) {
        return _buildResult(
          state,
          decode,
          decodeJson: decodeJson,
          decodeVersionedJson: decodeVersionedJson,
          timedOut: false,
        );
      }
      if (timeout != null && _clock.now().difference(startedAt) >= timeout) {
        return _buildResult(
          state,
          decode,
          decodeJson: decodeJson,
          decodeVersionedJson: decodeVersionedJson,
          timedOut: true,
        );
      }
      await Future<void>.delayed(pollInterval);
    }
  }

  /// Waits for [runId] using the decoding rules from a [WorkflowRef].
  @override
  Future<WorkflowResult<TResult>?>
  waitForWorkflowRef<TParams, TResult extends Object?>(
    String runId,
    WorkflowRef<TParams, TResult> definition, {
    Duration pollInterval = const Duration(milliseconds: 100),
    Duration? timeout,
  }) {
    return waitForCompletion<TResult>(
      runId,
      pollInterval: pollInterval,
      timeout: timeout,
      decode: definition.decode,
    );
  }

  /// Emits an external event and resumes all runs waiting on [topic].
  ///
  /// Each resumed run receives the event as `resumeData` for the awaiting step
  /// before being re-enqueued. Child batches are resolved before publishing one
  /// continuation per run. Publication failures do not skip other ready runs.
  Future<void> emit(String topic, Map<String, Object?> payload) async {
    await _eventBus.emit(topic, payload);
    const batchSize = 256;
    final pending = <String, RunState>{};
    final excluded = <String>{};
    (Object, StackTrace)? failure;

    Future<void> consider(
      String runId,
      Map<String, Object?>? suspensionData,
    ) async {
      if (excluded.contains(runId)) return;
      try {
        final state = pending[runId] ?? await _store.get(runId);
        if (state == null || state.isTerminal) {
          pending.remove(runId);
          excluded.add(runId);
          return;
        }
        if (await _maybeCancelForPolicy(
          state.copyWith(
            status: WorkflowStatus.suspended,
            suspensionData: suspensionData,
          ),
          now: _clock.now(),
        )) {
          pending.remove(runId);
          excluded.add(runId);
          return;
        }
        pending[runId] = state;
      } on Object catch (error, stack) {
        failure ??= (error, stack);
      }
    }

    final concurrentStore = _store is WorkflowConcurrentStore
        ? _store as WorkflowConcurrentStore
        : null;
    if (concurrentStore != null) {
      try {
        while (true) {
          final records = await concurrentStore.resolveConcurrentEvents(
            topic,
            payload,
            // Batch termination must use the same limit for custom adapters.
            // ignore: avoid_redundant_argument_values
            limit: batchSize,
          );
          for (final record in records) {
            await consider(record.runId, record.suspensionData);
          }
          if (records.length < batchSize) break;
        }
      } on Object catch (error, stack) {
        failure ??= (error, stack);
      }
    }
    try {
      while (true) {
        final resolutions = await _store.resolveWatchers(
          topic,
          payload,
          // Batch termination must use the same limit for custom adapters.
          // ignore: avoid_redundant_argument_values
          limit: batchSize,
        );
        for (final resolution in resolutions) {
          await consider(resolution.runId, resolution.resumeData);
        }
        if (resolutions.length < batchSize) break;
      }
    } on Object catch (error, stack) {
      failure ??= (error, stack);
    }
    // Resolve all child batches before publishing, not just the first batch
    // containing a run. Each affected run receives at most one continuation.
    for (final runId in pending.keys) {
      try {
        final state = await _store.get(runId);
        if (state == null || state.status != WorkflowStatus.running) {
          continue;
        }
        await _enqueueRun(
          runId,
          workflow: state.workflow,
          continuation: true,
          reason: WorkflowContinuationReason.event,
          runtimeMetadata: state.runtimeMetadata,
        );
      } on Object catch (error, stack) {
        failure ??= (error, stack);
      }
    }
    if (failure != null) {
      Error.throwWithStackTrace(failure!.$1, failure!.$2);
    }
  }

  /// Emits a DTO-backed external event without requiring a manual payload map.
  Future<void> emitJson<T extends Object>(
    String topic,
    T payloadJson, {
    String? typeName,
  }) {
    return emit(
      topic,
      Map<String, Object?>.from(
        PayloadCodec.encodeJsonMap(
          payloadJson,
          typeName: typeName ?? '$T',
        ),
      ),
    );
  }

  /// Emits a DTO-backed external event and stores a schema [version] beside
  /// the JSON payload.
  Future<void> emitVersionedJson<T extends Object>(
    String topic,
    T payloadJson, {
    required int version,
    String? typeName,
  }) {
    return emit(
      topic,
      Map<String, Object?>.from(
        PayloadCodec.encodeVersionedJsonMap(
          payloadJson,
          version: version,
          typeName: typeName ?? '$T',
        ),
      ),
    );
  }

  WorkflowResult<T> _buildResult<T extends Object?>(
    RunState state,
    T Function(Object? payload)? decode, {
    required bool timedOut,
    T Function(Map<String, dynamic> payload)? decodeJson,
    T Function(Map<String, dynamic> payload, int version)? decodeVersionedJson,
  }) {
    final value = state.status == WorkflowStatus.completed
        ? _decodeResult(
            state.result,
            decode,
            decodeJson,
            decodeVersionedJson,
          )
        : null;
    return WorkflowResult<T>(
      runId: state.id,
      status: state.status,
      state: state,
      value: value,
      rawResult: state.result,
      timedOut: timedOut && !state.isTerminal,
    );
  }

  T? _decodeResult<T extends Object?>(
    Object? payload,
    T Function(Object? payload)? decode,
    T Function(Map<String, dynamic> payload)? decodeJson,
    T Function(Map<String, dynamic> payload, int version)? decodeVersionedJson,
  ) {
    if (decode != null) {
      return decode(payload);
    }
    if (decodeVersionedJson != null) {
      return decodeVersionedJson(
        PayloadCodec.decodeJsonMap(payload, typeName: 'workflow result'),
        PayloadCodec.readPayloadVersion(payload),
      );
    }
    if (decodeJson != null) {
      return decodeJson(
        PayloadCodec.decodeJsonMap(payload, typeName: 'workflow result'),
      );
    }
    return payload as T?;
  }

  /// Emits a typed external event that serializes to the existing map-based
  /// workflow event transport.
  ///
  /// When [codec] is provided, [value] is encoded before being emitted. The
  /// encoded value must be a `Map<String, Object?>` because workflow watcher
  /// resolution and event transport are currently map-shaped.
  @override
  Future<void> emitValue<T>(
    String topic,
    T value, {
    Codec<T, Object?>? codec,
  }) {
    final encoded = codec != null ? codec.encodeDynamic(value) : value;
    return emit(topic, _coerceEventPayload(topic, encoded));
  }

  /// Emits a typed external event using a [WorkflowEventRef].
  @override
  Future<void> emitEvent<T>(WorkflowEventRef<T> event, T value) {
    return emitValue(event.topic, value, codec: event.codec);
  }

  /// Resumes currently due runs, then starts periodic polling.
  ///
  /// Waits for the initial scan and its enqueue operations so bounded workers
  /// can see overdue work without waiting for the first polling interval.
  /// Polls never overlap. If [dispose] is draining a poll, waits for that poll
  /// before restarting. Poll failures are logged without stopping later ticks.
  /// This does not guarantee redelivery after a store consumes a due run and
  /// resuming or enqueueing that run fails.
  Future<void> start() {
    if (_started) return _startFuture;
    _started = true;
    final generation = ++_pollGeneration;
    return _startFuture = _startPolling(generation);
  }

  Future<void> _startPolling(int generation) async {
    // Yield before invoking store callbacks so start ownership is published.
    // A restart also waits for the previous generation's poll to drain.
    await _activePoll;
    if (generation != _pollGeneration) return;
    await _runPoll();
    if (generation != _pollGeneration) return;
    _timer = Timer.periodic(_pollInterval, (_) {
      if (generation != _pollGeneration || _activePoll != null) return;
      unawaited(_runPoll());
    });
  }

  Future<void> _runPoll() {
    // Publish the joinable future before calling into user-provided stores.
    return _activePoll = Future<void>.microtask(_pollDueRuns).whenComplete(() {
      _activePoll = null;
    });
  }

  /// Resumes due runs using this runtime's clock, policy, and routing rules.
  ///
  /// Dispatch is enabled by default. Manual drivers may explicitly select
  /// [enqueue] false and execute returned runs themselves. Calls on the same
  /// runtime are serialized with polling, and disposal joins admitted work.
  ///
  /// Store resumption and broker publication are still separate operations.
  /// Every candidate in a consumed batch is attempted before the first error
  /// is rethrown; a successfully resumed but undispatched run can be repaired
  /// by [recoverRunnableRuns].
  Future<List<String>> resumeDueRuns({
    DateTime? now,
    int limit = 256,
    bool enqueue = true,
  }) {
    if (limit <= 0) {
      throw ArgumentError.value(limit, 'limit', 'Must be positive.');
    }
    final operation = _dueTail.then(
      (_) => _resumeDueRuns(now ?? _clock.now(), limit, enqueue),
    );
    _dueTail = operation.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return operation;
  }

  Future<List<String>> _resumeDueRuns(
    DateTime now,
    int limit,
    bool enqueue,
  ) async {
    final resumed = <String>[];
    (Object, StackTrace)? failure;
    final concurrentStore = _store is WorkflowConcurrentStore
        ? _store as WorkflowConcurrentStore
        : null;
    if (concurrentStore != null) {
      final records = await concurrentStore.resumeDueConcurrentSteps(
        now,
        limit: limit,
      );
      for (final record in records) {
        try {
          final state = await _store.get(record.runId);
          if (state == null || state.isTerminal) continue;
          if (await _maybeCancelForPolicy(
            state.copyWith(
              status: WorkflowStatus.suspended,
              suspensionData: record.suspensionData,
            ),
            now: now,
          )) {
            continue;
          }
          if (resumed.contains(record.runId)) continue;
          resumed.add(record.runId);
          if (enqueue) {
            await _enqueueRun(
              record.runId,
              workflow: state.workflow,
              continuation: true,
              reason: WorkflowContinuationReason.due,
              runtimeMetadata: state.runtimeMetadata,
            );
          }
        } on Object catch (error, stack) {
          failure ??= (error, stack);
        }
      }
    }
    final due = await _store.dueRuns(now, limit: limit);
    for (final runId in due) {
      try {
        final state = await _store.get(runId);
        if (state == null || state.status != WorkflowStatus.suspended) continue;
        if (await _maybeCancelForPolicy(state, now: now)) continue;
        await _store.markResumed(runId, data: state.dueResumeData);
        final current = await _store.get(runId);
        if (current == null || current.status != WorkflowStatus.running) {
          continue;
        }
        if (enqueue) {
          await _enqueueRun(
            runId,
            workflow: current.workflow,
            continuation: true,
            reason: WorkflowContinuationReason.due,
            runtimeMetadata: current.runtimeMetadata,
          );
        }
        resumed.add(runId);
      } on Object catch (error, stack) {
        failure ??= (error, stack);
      }
    }
    if (failure != null) Error.throwWithStackTrace(failure.$1, failure.$2);
    return resumed;
  }

  Future<void> _pollDueRuns() async {
    try {
      await resumeDueRuns();
    } on Object catch (error, stack) {
      stemLogger.warning(
        'Workflow polling failed',
        stemLogContext(
          component: 'workflow',
          subsystem: 'runtime',
          fields: {
            'error': error.toString(),
            'stack': stack.toString(),
            'runtimeId': _runtimeId,
          },
        ),
      );
    }
  }

  /// Stops new polling ticks and waits for the active poll to finish.
  ///
  /// An active poll completes its resumes, including enqueue operations, before
  /// this future completes. Does not stop workers or close the store/event bus.
  /// Polling can be restarted by calling [start] again.
  Future<void> dispose() async {
    _started = false;
    _pollGeneration++;
    _timer?.cancel();
    _timer = null;
    await _activePoll;
    await _dueTail;
    _stepMetricStarts.clear();
  }

  /// Transitions a running workflow to [WorkflowStatus.cancelled].
  Future<void> cancelWorkflow(String runId) async {
    final state = await _store.get(runId);
    if (state == null || state.isTerminal) return;
    if (!await _cancelRun(runId)) return;
    _stepMetricStarts.removeWhere((key, _) => key.startsWith('$runId:'));
    await _signals.workflowRunCancelled(
      WorkflowRunPayload(
        runId: runId,
        workflow: state.workflow,
        status: WorkflowRunStatus.cancelled,
      ),
    );
  }

  /// Exposes the task handler that executes workflow steps.
  TaskHandler<void> workflowRunnerHandler() =>
      _WorkflowRunTaskHandler(runtime: this);

  /// Returns a uniform run view for dashboard/CLI drilldowns.
  Future<WorkflowRunView?> viewRun(String runId) async {
    final state = await _store.get(runId);
    if (state == null) return null;
    return WorkflowRunView.fromState(state);
  }

  /// Returns persisted checkpoint views for [runId].
  Future<List<WorkflowCheckpointView>> viewCheckpoints(String runId) async {
    final state = await _store.get(runId);
    if (state == null) return const [];
    final checkpoints = await _store.listSteps(runId);
    return checkpoints
        .map(
          (entry) => WorkflowCheckpointView.fromEntry(
            runId: runId,
            workflow: state.workflow,
            entry: entry,
          ),
        )
        .toList(growable: false);
  }

  /// Returns combined run+checkpoint drilldown view for [runId].
  Future<WorkflowRunDetailView?> viewRunDetail(String runId) async {
    final run = await viewRun(runId);
    if (run == null) return null;
    final checkpoints = await viewCheckpoints(runId);
    return WorkflowRunDetailView(run: run, checkpoints: checkpoints);
  }

  /// Re-enqueues one bounded batch of runnable, unleased workflow runs.
  ///
  /// This repairs missing deliveries without mutating workflow state or
  /// bypassing execution claims. Existing deliveries may still exist, so
  /// callers must not interpret the report as exactly-once dispatch.
  /// Suspended runs are left to durable timer/event handling.
  Future<WorkflowRecoveryReport> recoverRunnableRuns({
    int limit = 100,
    Set<String>? workflows,
  }) async {
    if (limit <= 0) {
      throw ArgumentError.value(limit, 'limit', 'Must be positive.');
    }
    final candidates = await _store.listRunnableRuns(
      now: _clock.now(),
      limit: limit,
    );
    final enqueued = <String>[];
    final skipped = <String>[];
    final errors = <String, String>{};
    for (final id in candidates) {
      try {
        final state = await _store.get(id);
        final now = _clock.now();
        if (state == null ||
            state.status != WorkflowStatus.running ||
            state.waitTopic != null ||
            (state.leaseExpiresAt?.isAfter(now) ?? false) ||
            _registry.lookup(state.workflow) == null ||
            (workflows != null && !workflows.contains(state.workflow))) {
          skipped.add(id);
          continue;
        }
        if (await _maybeCancelForPolicy(state, now: now)) {
          skipped.add(id);
          continue;
        }
        await _enqueueRun(
          id,
          workflow: state.workflow,
          continuation: true,
          reason: WorkflowContinuationReason.manual,
          runtimeMetadata: state.runtimeMetadata,
        );
        enqueued.add(id);
      } on Object catch (error) {
        errors[id] = error.toString();
      }
    }
    return WorkflowRecoveryReport(
      enqueuedRunIds: enqueued,
      skippedRunIds: skipped,
      errors: errors,
    );
  }

  /// Returns uniform run views filtered by workflow/status.
  ///
  /// Compensation journal inspection is available separately from run status.
  Future<List<WorkflowRunView>> listRunViews({
    String? workflow,
    WorkflowStatus? status,
    int limit = 50,
    int offset = 0,
  }) async {
    final runs = await _store.listRuns(
      workflow: workflow,
      status: status,
      limit: limit,
      offset: offset,
    );
    return runs.map(WorkflowRunView.fromState).toList(growable: false);
  }

  /// Executes steps for [runId] until completion or the next suspension.
  ///
  /// Safe to invoke multiple times; if the run is already terminal the call is
  /// a no-op.
  Future<void> executeRun(String runId, {TaskContext? taskContext}) async {
    final runState = await _store.get(runId);
    if (runState == null) {
      return;
    }
    if (runState.isTerminal) {
      return;
    }
    if (runState.status == WorkflowStatus.suspended) {
      final now = _clock.now();
      if (await _maybeCancelForPolicy(runState, now: now)) {
        return;
      }
    }
    // Attempt to claim the run lease before executing steps.
    final fencedStore = _store is FencedWorkflowStore
        ? _store as FencedWorkflowStore
        : null;
    final executionClaim = await fencedStore?.claimRunExecution(
      runId,
      ownerId: _runtimeId,
      leaseDuration: runLeaseDuration,
    );
    final claimed =
        executionClaim != null ||
        (fencedStore == null &&
            await _store.claimRun(
              runId,
              ownerId: _runtimeId,
              leaseDuration: runLeaseDuration,
            ));
    if (!claimed) {
      // Reschedule the run so we don't ack and drop a redelivered task.
      throw TaskRetryRequest(
        countdown: runLeaseDuration,
        maxRetries: _leaseConflictMaxRetries,
      );
    }
    if (executionClaim != null && taskContext != null) {
      taskContext.setTerminalFailureContext({
        'runId': runId,
        'workflow': runState.workflow,
        'workflowExecutionId': executionClaim.executionId,
      });
    }
    final now = _clock.now();
    if (await _maybeCancelForPolicy(runState, now: now)) {
      if (executionClaim != null) {
        await fencedStore!.releaseRunExecution(
          runId,
          executionId: executionClaim.executionId,
        );
      } else {
        await _store.releaseRun(runId, ownerId: _runtimeId);
      }
      return;
    }
    final definition = _registry.lookup(runState.workflow);
    if (definition == null) {
      // A worker task must leave terminalization to its terminal-failure
      // callback.  In particular, notification failure can cause this task
      // to be retried; terminalizing here would make those retries return
      // before the callback can deliver the notification. Direct
      // executeRun callers retain the historical synchronous behavior.
      if (executionClaim != null && taskContext != null) {
        await fencedStore!.releaseRunExecution(
          runId,
          executionId: executionClaim.executionId,
        );
        throw StateError('Unknown workflow ${runState.workflow}');
      }
      final failure = executionClaim != null
          ? await fencedStore!.markFailedForExecution(
              runId,
              executionId: executionClaim.executionId,
              error: StateError('Unknown workflow ${runState.workflow}'),
              stack: StackTrace.current,
            )
          : null;
      if (executionClaim == null) {
        await _store.markFailed(
          runId,
          StateError('Unknown workflow ${runState.workflow}'),
          StackTrace.current,
          terminal: true,
        );
      }
      if (failure != TerminalFailureResult.superseded) {
        StemMetrics.instance.increment(
          'stem.workflows.failed',
          tags: {'workflow': runState.workflow},
        );
        await _signals.workflowRunFailed(
          WorkflowRunPayload(
            runId: runId,
            workflow: runState.workflow,
            status: WorkflowRunStatus.failed,
            metadata: {'error': 'Unknown workflow ${runState.workflow}'},
          ),
        );
      }
      if (executionClaim != null) {
        await fencedStore!.releaseRunExecution(
          runId,
          executionId: executionClaim.executionId,
        );
      } else {
        await _store.releaseRun(runId, ownerId: _runtimeId);
      }
      return;
    }

    try {
      final wasSuspended = runState.status == WorkflowStatus.suspended;
      await _store.markRunning(runId);
      if (wasSuspended) {
        stemLogger.debug(
          'Workflow {workflow} resumed',
          _runtimeLogContext(
            workflow: runState.workflow,
            runId: runId,
            extra: {'runtimeId': _runtimeId},
          ),
        );
        await _signals.workflowRunResumed(
          WorkflowRunPayload(
            runId: runId,
            workflow: runState.workflow,
            status: WorkflowRunStatus.running,
          ),
        );
      }

      if (definition.isScript) {
        await _executeScript(
          definition,
          runState,
          taskContext: taskContext,
          executionClaim: executionClaim,
        );
        return;
      }

      final policy = runState.cancellationPolicy;
      final suspensionData = runState.suspensionData;
      final completedIterations = _completedIterationCounts(
        await _store.listSteps(runId),
      );
      var cursor = _computeCursor(definition, runState, completedIterations);
      Object? previousResult;
      if (cursor > 0) {
        final prevStep = definition.steps[cursor - 1];
        final completedCount = completedIterations[prevStep.name] ?? 0;
        if (completedCount > 0) {
          final checkpoint = _checkpointName(prevStep, completedCount - 1);
          previousResult = prevStep.decodeValue(
            await _store.readStep(runId, checkpoint),
          );
        }
      }
      var resumeData = suspensionData?['payload'];

      while (cursor < definition.steps.length) {
        if (policy != null && policy.maxRunDuration != null) {
          final elapsed = _clock.now().difference(runState.createdAt);
          if (elapsed >= policy.maxRunDuration!) {
            await _cancelForPolicy(
              runState,
              reason: 'maxRunDuration',
              metadata: {
                'elapsedMillis': elapsed.inMilliseconds,
                'limitMillis': policy.maxRunDuration!.inMilliseconds,
              },
            );
            return;
          }
        }
        final step = definition.steps[cursor];
        final iteration = step.autoVersion
            ? _currentIterationForStep(
                step,
                completedIterations,
                suspensionData,
              )
            : 0;
        final checkpointName = step.autoVersion
            ? _versionedName(step.name, iteration)
            : step.name;

        if (iteration > 0) {
          await _recordStepEvent(
            WorkflowStepEventType.retrying,
            runState,
            step.name,
            iteration: iteration,
          );
        }
        await _store.markRunning(runId, stepName: step.name);
        await _extendLeases(taskContext, runId, executionClaim);
        await _recordStepEvent(
          WorkflowStepEventType.started,
          runState,
          step.name,
          iteration: iteration,
        );
        await _signals.workflowRunResumed(
          WorkflowRunPayload(
            runId: runId,
            workflow: runState.workflow,
            status: WorkflowRunStatus.running,
            step: step.name,
          ),
        );

        final cached = await _store.readStep<Object?>(runId, checkpointName);
        if (cached != null) {
          previousResult = step.decodeValue(cached);
          await _recordStepEvent(
            WorkflowStepEventType.completed,
            runState,
            step.name,
            iteration: iteration,
            result: cached,
            metadata: const {'replayed': true},
          );
          cursor += 1;
          await _extendLeases(taskContext, runId, executionClaim);
          continue;
        }

        final stepMeta = _stepMeta(
          runState: runState,
          stepName: step.name,
          stepIndex: cursor,
          iteration: iteration,
        );
        final context = FlowContext(
          workflow: runState.workflow,
          runId: runId,
          stepName: step.name,
          params: runState.workflowParams,
          previousResult: previousResult,
          stepIndex: cursor,
          iteration: iteration,
          clock: _clock,
          resumeData: resumeData,
          enqueuer: _stepEnqueuer(
            taskContext: taskContext,
            baseMeta: stepMeta,
            targetExecutionQueue: runState.executionQueue,
          ),
          workflows: _ChildWorkflowCaller(runtime: this, parentRunId: runId),
        );
        resumeData = null;
        dynamic result;
        var suspendedBySignal = false;
        try {
          result = await TaskEnqueueScope.run(
            stepMeta,
            () async => await step.handler(context),
          );
        } on WorkflowSuspensionSignal {
          suspendedBySignal = true;
        } on _WorkflowLeaseLost {
          return;
        } catch (error, stack) {
          await _failAttempt(
            runState,
            error,
            stack,
            executionClaim,
            stepName: step.name,
            failedIteration: iteration,
          );
          rethrow;
        }
        final control = context.takeControl();
        if (control != null && control.type != FlowControlType.continueRun) {
          // Suspension is not a step failure or completion. Drop the
          // in-memory timer; a resumed execution gets a fresh start event.
          _stepMetricStarts.remove(
            '${runState.id}:${step.name}:$iteration',
          );
          final metadata = <String, Object?>{
            ..._userSuspensionData(control.data),
            'step': step.name,
            'iteration': iteration,
            'iterationStep': step.name,
          };
          final suspendedAt = _clock.now();
          metadata['suspendedAt'] = suspendedAt.toIso8601String();
          DateTime? policyDeadline;
          final suspendLimit = policy?.maxSuspendDuration;
          if (suspendLimit != null) {
            policyDeadline = suspendedAt.add(suspendLimit);
            metadata['policyDeadline'] = policyDeadline.toIso8601String();
          }
          if (control.type == FlowControlType.sleep) {
            final requestedResumeAt = suspendedAt.add(control.delay!);
            var resumeAt = requestedResumeAt;
            metadata['type'] = 'sleep';
            metadata['requestedResumeAt'] = requestedResumeAt.toIso8601String();
            if (policyDeadline != null && policyDeadline.isBefore(resumeAt)) {
              resumeAt = policyDeadline;
              metadata['policyDeadlineApplied'] = true;
            }
            metadata['resumeAt'] = resumeAt.toIso8601String();
            metadata.putIfAbsent('payload', () => true);
            await _store.suspendUntil(
              runId,
              step.name,
              resumeAt,
              data: metadata,
            );
            await _signals.workflowRunSuspended(
              WorkflowRunPayload(
                runId: runId,
                workflow: runState.workflow,
                status: WorkflowRunStatus.suspended,
                step: step.name,
                metadata: {
                  'type': 'sleep',
                  'resumeAt': resumeAt.toIso8601String(),
                },
              ),
            );
            stemLogger.debug(
              'Workflow {workflow} suspended',
              _runtimeLogContext(
                workflow: runState.workflow,
                runId: runId,
                step: step.name,
                extra: {
                  'workflowSuspensionType': 'sleep',
                  'resumeAt': resumeAt.toIso8601String(),
                  'workflowIteration': iteration,
                  'runtimeId': _runtimeId,
                },
              ),
            );
          } else if (control.type == FlowControlType.waitForEvent) {
            metadata['type'] = 'event';
            metadata['topic'] = control.topic;
            var deadline = control.deadline;
            if (deadline != null) {
              metadata['deadline'] = deadline.toIso8601String();
            }
            if (policyDeadline != null) {
              if (deadline == null || policyDeadline.isBefore(deadline)) {
                deadline = policyDeadline;
                metadata['policyDeadlineApplied'] = true;
              }
            }
            await _store.registerWatcher(
              runId,
              step.name,
              control.topic!,
              deadline: deadline,
              data: metadata,
            );
            await _signals.workflowRunSuspended(
              WorkflowRunPayload(
                runId: runId,
                workflow: runState.workflow,
                status: WorkflowRunStatus.suspended,
                step: step.name,
                metadata: {
                  'type': 'waitForEvent',
                  'topic': control.topic,
                  if (deadline != null) 'deadline': deadline.toIso8601String(),
                },
              ),
            );
            stemLogger.debug(
              'Workflow {workflow} suspended',
              _runtimeLogContext(
                workflow: runState.workflow,
                runId: runId,
                step: step.name,
                extra: {
                  'workflowSuspensionType': 'event',
                  'topic': control.topic,
                  'workflowIteration': iteration,
                  if (deadline != null) 'deadline': deadline.toIso8601String(),
                  'runtimeId': _runtimeId,
                },
              ),
            );
          }
          return;
        }
        if (suspendedBySignal) {
          throw StateError(
            'Flow step "${step.name}" threw WorkflowSuspensionSignal without '
            'scheduling a suspension control.',
          );
        }

        final storedResult = step.encodeValue(result);
        await _store.saveStep(runId, checkpointName, storedResult);
        await _extendLeases(taskContext, runId, executionClaim);
        await _recordStepEvent(
          WorkflowStepEventType.completed,
          runState,
          step.name,
          iteration: iteration,
          result: storedResult,
        );
        if (step.autoVersion) {
          completedIterations[step.name] = iteration + 1;
        } else {
          completedIterations[step.name] = 1;
        }
        previousResult = result;
        cursor += 1;
      }

      final storedWorkflowResult = definition.encodeResult(previousResult);
      await _finishRun(runState, storedWorkflowResult);
    } on _WorkflowLeaseLost {
      return;
    } finally {
      if (executionClaim != null) {
        await fencedStore!.releaseRunExecution(
          runId,
          executionId: executionClaim.executionId,
        );
      } else {
        await _store.releaseRun(runId, ownerId: _runtimeId);
      }
    }
  }

  /// Executes a script-based workflow definition with resume handling.
  Future<void> _executeScript(
    WorkflowDefinition definition,
    RunState runState, {
    TaskContext? taskContext,
    WorkflowExecutionClaim? executionClaim,
  }) async {
    final script = definition.scriptBody;
    if (script == null) {
      return;
    }
    final runId = runState.id;
    // executeRun owns the run-entry transition for both flow and script kinds.
    final checkpoints = await _store.listSteps(runId);
    final completedIterations = _completedIterationCounts(checkpoints);
    Object? previousResult;
    if (_store is! WorkflowConcurrentStore && checkpoints.isNotEmpty) {
      previousResult =
          definition
              .checkpointByName(checkpoints.last.baseName)
              ?.decodeValue(checkpoints.last.value) ??
          checkpoints.last.value;
    }
    final execution = _WorkflowScriptExecution(
      runtime: this,
      runState: runState,
      taskContext: taskContext,
      executionClaim: executionClaim,
      completedIterations: completedIterations,
      definition: definition,
      previousResult: previousResult,
      // Invocation ordinals are allocated by the script, not reconstructed
      // from the number of completed legacy rows.  This is important when a
      // sibling is still suspended (and for records whose value is null).
      initialStepIndex: 0,
      legacyCheckpoints: {
        for (final checkpoint in checkpoints) checkpoint.name: checkpoint.value,
      },
      suspensionData: runState.suspensionData,
      policy: runState.cancellationPolicy,
    );

    var suspended = false;
    try {
      Object? result;
      Object? scriptError;
      StackTrace? scriptStack;
      try {
        result = await script(execution);
      } on Object catch (error, stack) {
        scriptError = error;
        scriptStack = stack;
      } finally {
        await execution.drainSteps();
      }
      if (scriptError != null) {
        Error.throwWithStackTrace(scriptError, scriptStack!);
      }
      if (execution.wasSuspended) {
        suspended = true;
        return;
      }
      final storedWorkflowResult = definition.encodeResult(result);
      await _finishRun(runState, storedWorkflowResult);
    } on _WorkflowLeaseLost {
      return;
    } on _WorkflowScriptSuspended {
      suspended = true;
      return;
    } on WorkflowJournalConflict {
      // A superseding execution owns the journal claim. Do not report the
      // stale worker's control flow as a workflow failure.
      return;
    } catch (error, stack) {
      // An eager-error join may return before its siblings. Drain before
      // recording failure or releasing the claim.
      await execution.drainSteps();
      await _failAttempt(
        runState,
        error,
        stack,
        executionClaim,
        stepName: execution.failureStep(error, stack) ?? execution.lastStepName,
      );
      rethrow;
    } finally {
      // Suspension exits the script before a completed/failed step can
      // consume its start timestamp. Do not retain timers across executions.
      _stepMetricStarts.removeWhere((key, _) => key.startsWith('$runId:'));
      final concurrentStore = _store;
      if (concurrentStore is WorkflowConcurrentStore &&
          executionClaim != null) {
        await (concurrentStore as WorkflowConcurrentStore)
            .releaseConcurrentExecution(
              runId,
              executionId: executionClaim.executionId,
              suspended: suspended,
            );
      }
    }
  }

  /// Records a workflow step lifecycle event to the introspection sink.
  Future<void> _recordStepEvent(
    WorkflowStepEventType type,
    RunState runState,
    String stepName, {
    int? iteration,
    String? invocationId,
    Object? result,
    String? error,
    Map<String, Object?>? metadata,
  }) async {
    final tags = {'workflow': runState.workflow, 'step': stepName};
    final metricKey =
        '${runState.id}:${invocationId ?? '$stepName:${iteration ?? 0}'}';
    switch (type) {
      case WorkflowStepEventType.started:
        StemMetrics.instance.increment(
          'stem.workflow.steps.started',
          tags: tags,
        );
        _stepMetricStarts[metricKey] = _clock.now();
      case WorkflowStepEventType.completed:
        final replayed = metadata?['replayed'] == true;
        StemMetrics.instance.increment(
          replayed
              ? 'stem.workflow.steps.replayed'
              : 'stem.workflow.steps.succeeded',
          tags: tags,
        );
        final started = _stepMetricStarts.remove(metricKey);
        if (!replayed && started != null) {
          StemMetrics.instance.recordDuration(
            'stem.workflow.step.duration',
            _clock.now().difference(started),
            tags: tags,
          );
        }
      case WorkflowStepEventType.failed:
        StemMetrics.instance.increment(
          'stem.workflow.steps.failed',
          tags: tags,
        );
        _stepMetricStarts.remove(metricKey);
      case WorkflowStepEventType.retrying:
        StemMetrics.instance.increment(
          'stem.workflow.steps.retried',
          tags: tags,
        );
    }
    try {
      await _introspection.recordStepEvent(
        WorkflowStepEvent(
          runId: runState.id,
          workflow: runState.workflow,
          stepId: stepName,
          type: type,
          timestamp: _clock.now(),
          iteration: iteration,
          result: result,
          error: error,
          metadata: metadata == null && invocationId == null
              ? null
              : Map.unmodifiable({
                  ...?metadata,
                  'invocationId': ?invocationId,
                }),
        ),
      );
    } on Object catch (_) {
      // Ignore introspection failures to avoid impacting workflow execution.
    }
  }

  /// Records a runtime orchestration event to the introspection sink.
  Future<void> _recordRuntimeEvent({
    required String runId,
    required String workflow,
    required WorkflowRuntimeEventType type,
    Map<String, Object?>? metadata,
  }) async {
    try {
      await _introspection.recordRuntimeEvent(
        WorkflowRuntimeEvent(
          runId: runId,
          workflow: workflow,
          type: type,
          timestamp: _clock.now(),
          metadata: metadata == null ? null : Map.unmodifiable(metadata),
        ),
      );
    } on Object catch (_) {
      // Ignore introspection failures to avoid impacting workflow execution.
    }
  }

  /// Derives iteration counts from the same checkpoint snapshot as replay.
  Map<String, int> _completedIterationCounts(
    Iterable<WorkflowStepEntry> entries,
  ) {
    final counts = <String, int>{};
    for (final entry in entries) {
      final base = _basePersistedNodeName(entry.name);
      final suffix = _parseIterationSuffix(entry.name);
      final nextIndex = suffix != null ? suffix + 1 : 1;
      final current = counts[base] ?? 0;
      if (nextIndex > current) counts[base] = nextIndex;
    }
    return counts;
  }

  /// Computes the next step cursor from persisted state and suspension data.
  int _computeCursor(
    WorkflowDefinition definition,
    RunState runState,
    Map<String, int> completedIterations,
  ) {
    final suspendedStep = runState.suspensionData?['step'] as String?;
    if (suspendedStep != null) {
      final index = definition.steps.indexWhere((s) => s.name == suspendedStep);
      if (index >= 0) {
        return index;
      }
    }

    var cursor = 0;
    for (final step in definition.steps) {
      final completed = completedIterations[step.name] ?? 0;
      if (completed == 0) {
        break;
      }
      cursor += 1;
    }
    return cursor;
  }

  /// Resolves the current iteration index for a step.
  int _currentIterationForStep(
    FlowStep step,
    Map<String, int> completedIterations,
    Map<String, Object?>? suspensionData,
  ) {
    if (!step.autoVersion) return 0;
    final suspendedStep = suspensionData?['iterationStep'] as String?;
    if (suspendedStep == step.name) {
      final suspendedIteration = suspensionData?['iteration'] as int?;
      if (suspendedIteration != null) {
        return suspendedIteration;
      }
    }
    return completedIterations[step.name] ?? 0;
  }

  String _versionedName(String name, int iteration) => '$name#$iteration';

  String _checkpointName(FlowStep step, int iteration) =>
      step.autoVersion ? _versionedName(step.name, iteration) : step.name;

  /// Parses an iteration suffix from a versioned step name.
  int? _parseIterationSuffix(String name) {
    final hashIndex = name.lastIndexOf('#');
    if (hashIndex == -1) return null;
    final suffix = name.substring(hashIndex + 1);
    return int.tryParse(suffix);
  }

  /// Removes an iteration suffix from a persisted step/checkpoint name.
  String _basePersistedNodeName(String name) {
    final hashIndex = name.indexOf('#');
    if (hashIndex == -1) return name;
    return name.substring(0, hashIndex);
  }

  /// Extends the broker visibility timeout for the current workflow task.
  Future<void> _extendLease(TaskContext? context) async {
    if (context == null) return;
    if (leaseExtension.inMicroseconds <= 0) return;
    try {
      await context.extendLease(leaseExtension);
    } on Object {
      // Ignore lease extension failures; broker will fall back to default TTL.
    }
  }

  /// Renews the workflow run lease and the broker visibility timeout.
  Future<void> _extendLeases(
    TaskContext? context,
    String runId,
    WorkflowExecutionClaim? executionClaim,
  ) async {
    if (runLeaseDuration.inMicroseconds > 0) {
      final renewed = executionClaim != null
          ? await (_store as FencedWorkflowStore).renewRunExecution(
              runId,
              executionId: executionClaim.executionId,
              leaseDuration: runLeaseDuration,
            )
          : await _store.renewRunLease(
              runId,
              ownerId: _runtimeId,
              leaseDuration: runLeaseDuration,
            );
      if (!renewed) {
        throw const _WorkflowLeaseLost();
      }
    }
    await _extendLease(context);
  }

  Future<void> _failAttempt(
    RunState state,
    Object error,
    StackTrace stack,
    WorkflowExecutionClaim? claim, {
    String? stepName,
    int? failedIteration,
  }) async {
    final outcome = await _markFailed(state.id, error, stack, claim);
    if (outcome == TerminalFailureResult.superseded) return;
    final metadata = {
      'error': error.toString(),
      'stack': stack.toString(),
    };
    stemLogger.warning(
      'Workflow {workflow} failed',
      _runtimeLogContext(
        workflow: state.workflow,
        runId: state.id,
        step: stepName,
        extra: {...metadata, 'runtimeId': _runtimeId},
      ),
    );
    if (stepName != null && failedIteration != null) {
      await _recordStepEvent(
        WorkflowStepEventType.failed,
        state,
        stepName,
        iteration: failedIteration,
        error: error.toString(),
      );
    }
    await _signals.workflowRunFailed(
      WorkflowRunPayload(
        runId: state.id,
        workflow: state.workflow,
        status: WorkflowRunStatus.failed,
        step: stepName,
        metadata: metadata,
      ),
    );
  }

  Future<void> _finishRun(RunState state, Object? result) async {
    final store = _store;
    if (store is WorkflowTerminalStore) {
      if (!await (store as WorkflowTerminalStore).completeIfActive(
        state.id,
        result,
      )) {
        return;
      }
    } else {
      await store.markCompleted(state.id, result);
    }
    StemMetrics.instance.increment(
      'stem.workflows.succeeded',
      tags: {'workflow': state.workflow},
    );
    StemMetrics.instance.recordDuration(
      'stem.workflow.duration',
      _clock.now().difference(state.createdAt),
      tags: {'workflow': state.workflow},
    );
    stemLogger.debug(
      'Workflow {workflow} completed',
      _runtimeLogContext(
        workflow: state.workflow,
        runId: state.id,
        extra: {'runtimeId': _runtimeId},
      ),
    );
    await _signals.workflowRunCompleted(
      WorkflowRunPayload(
        runId: state.id,
        workflow: state.workflow,
        status: WorkflowRunStatus.completed,
        metadata: {'result': result},
      ),
    );
  }

  Future<bool> _cancelRun(String runId, {String? reason}) async {
    final store = _store;
    if (store is WorkflowTerminalStore) {
      return (store as WorkflowTerminalStore).cancelIfActive(
        runId,
        reason: reason,
      );
    }
    await store.cancel(runId, reason: reason);
    return true;
  }

  Future<TerminalFailureResult> _markFailed(
    String runId,
    Object error,
    StackTrace stack,
    WorkflowExecutionClaim? claim,
  ) async {
    if (claim != null) {
      return (_store as FencedWorkflowStore).markFailedForExecution(
        runId,
        executionId: claim.executionId,
        error: error,
        stack: stack,
        terminal: false,
      );
    } else {
      await _store.markFailed(runId, error, stack);
      return TerminalFailureResult.applied;
    }
  }

  /// Generates a unique runtime identifier for workflow lease ownership.
  ///
  /// Compensation uses separate journal leases, not a new workflow run claim.
  static String _defaultRuntimeId() => 'workflow-runtime-${const Uuid().v7()}';

  /// Reads registered cleanup progress without changing workflow status.
  Future<List<WorkflowJournalEntry>> compensationJournal(String runId) {
    final store = _store;
    if (store is! WorkflowJournalStore) {
      throw UnsupportedError('Compensation requires a workflow journal store.');
    }
    return (store as WorkflowJournalStore).listCompensations(runId);
  }

  /// Enqueues failed-run cleanup, optionally extending exhausted retry budgets.
  ///
  /// This is an explicit operator action. Lifetime attempt counts are retained.
  /// Cancellation does not activate cleanup.
  Future<void> retryCompensations(
    String runId, {
    int additionalAttempts = 0,
  }) async {
    if (additionalAttempts < 0) {
      throw ArgumentError.value(additionalAttempts, 'additionalAttempts');
    }
    final state = await _store.get(runId);
    if (state == null ||
        state.status != WorkflowStatus.failed ||
        state.executionId == null) {
      throw StateError('Compensation requires a failed, fenced workflow run.');
    }
    final store = _store;
    if (store is! WorkflowJournalStore) {
      throw UnsupportedError('Compensation requires a workflow journal store.');
    }
    final journalStore = store as WorkflowJournalStore;
    final journal = WorkflowJournalController(journalStore, _clock);
    if (additionalAttempts > 0) {
      for (final entry in await journalStore.listCompensations(runId)) {
        if (entry.data['state'] == 'exhausted') {
          await journal.extendCompensationBudget(
            runId,
            entry.name,
            state.executionId!,
            additionalAttempts,
          );
        }
      }
    }
    await _enqueueCompensation(state, state.executionId!);
  }

  Future<void> _enqueueCompensation(RunState state, String executionId) async {
    final store = _store;
    if (store is! WorkflowJournalStore) return;
    final entries = await (store as WorkflowJournalStore).listCompensations(
      state.id,
    );
    if (!entries.any(
      (entry) =>
          entry.data['state'] != 'completed' &&
          entry.data['state'] != 'exhausted',
    )) {
      return;
    }
    await _enqueueRun(
      state.id,
      workflow: state.workflow,
      continuation: true,
      reason: WorkflowContinuationReason.manual,
      runtimeMetadata: state.runtimeMetadata,
      compensationExecutionId: executionId,
    );
  }

  Future<void> _executeCompensations(
    String runId,
    String executionId,
  ) async {
    final state = await _store.get(runId);
    if (state == null ||
        state.status != WorkflowStatus.failed ||
        state.executionId != executionId) {
      return;
    }
    final store = _store;
    if (store is! WorkflowJournalStore) {
      throw UnsupportedError('Compensation requires a workflow journal store.');
    }
    final definition = _registry.lookup(state.workflow);
    if (definition == null) {
      throw StateError(
        'Workflow ${state.workflow} is not registered for cleanup.',
      );
    }
    final journal = WorkflowJournalController(
      store as WorkflowJournalStore,
      _clock,
    );
    const lease = Duration(seconds: 30);
    try {
      while (true) {
        final attempt = await journal.claimCompensation(
          runId,
          executionId,
        );
        if (attempt == null) return;
        if (attempt.state == 'exhausted') {
          throw WorkflowCompensationRetryExhausted(
            runId,
            attempt.entry.name,
            attempt.attempts,
            attempt.entry.data['lastError'],
          );
        }
        if (!attempt.acquired) {
          final delay = attempt.readyAt?.difference(_clock.now()) ?? lease;
          throw TaskRetryRequest(
            countdown: delay.isNegative ? Duration.zero : delay,
            maxRetries: _leaseConflictMaxRetries,
          );
        }
        final handlerId = attempt.entry.data['handler']! as String;
        final handler = definition.compensationHandlers[handlerId];
        final context = WorkflowCompensationContext(
          runId: runId,
          stepName: attempt.entry.name,
          handler: handlerId,
          attempt: attempt.attempts,
          heartbeat: () => journal.renewCompensation(attempt, lease),
        );
        Future<void>? renewal;
        final timer = Timer.periodic(const Duration(seconds: 10), (_) {
          if (renewal != null) return;
          renewal = context
              .heartbeat()
              .catchError((Object error, StackTrace stack) {
                stemLogger.warning(
                  'Compensation lease renewal failed',
                  _runtimeLogContext(
                    runId: runId,
                    workflow: state.workflow,
                    extra: {'error': error.toString()},
                  ),
                );
              })
              .whenComplete(() => renewal = null);
        });
        Object? failure;
        StackTrace? failureStack;
        StemMetrics.instance.increment(
          'stem.workflow.compensations.started',
          tags: {'workflow': state.workflow, 'handler': handlerId},
        );
        try {
          if (handler == null) {
            throw StateError(
              'Compensation handler $handlerId is not registered.',
            );
          }
          await handler(context, attempt.entry.data['input']);
        } on Object catch (error, stack) {
          failure = error;
          failureStack = stack;
        } finally {
          timer.cancel();
          await renewal;
        }
        if (failure != null) {
          final failed = await journal.fail(attempt, failure, failureStack!);
          StemMetrics.instance.increment(
            'stem.workflow.compensations.failed',
            tags: {'workflow': state.workflow, 'handler': handlerId},
          );
          if (failed.state == 'exhausted') {
            throw WorkflowCompensationRetryExhausted(
              runId,
              failed.entry.name,
              failed.attempts,
              failed.entry.data['lastError'],
            );
          }
          final delay = failed.readyAt!.difference(_clock.now());
          throw TaskRetryRequest(
            countdown: delay.isNegative ? Duration.zero : delay,
            maxRetries: _leaseConflictMaxRetries,
          );
        }
        await journal.completeCompensation(attempt);
        StemMetrics.instance.increment(
          'stem.workflow.compensations.completed',
          tags: {'workflow': state.workflow, 'handler': handlerId},
        );
      }
    } on WorkflowJournalConflict {
      // A replacement cleanup claim or administrative rewind owns the work.
      return;
    }
  }

  static String _resolveQueueName(String? raw, {required String fallback}) {
    final trimmed = raw?.trim();
    if (trimmed == null || trimmed.isEmpty) return fallback;
    return trimmed;
  }

  /// Enqueues a workflow run execution task.
  Future<void> _enqueueRun(
    String runId, {
    required bool continuation,
    required WorkflowContinuationReason reason,
    String? workflow,
    WorkflowRunRuntimeMetadata? runtimeMetadata,
    String? compensationExecutionId,
  }) async {
    final metadata =
        runtimeMetadata ??
        WorkflowRunRuntimeMetadata(
          workflowId: '',
          orchestrationQueue: queue,
          continuationQueue: continuationQueue,
          executionQueue: executionQueue,
        );
    final orchestrationQueue = _resolveQueueName(
      metadata.orchestrationQueue,
      fallback: queue,
    );
    final resolvedContinuationQueue = _resolveQueueName(
      metadata.continuationQueue,
      fallback: continuationQueue,
    );
    final resolvedExecutionQueue = _resolveQueueName(
      metadata.executionQueue,
      fallback: executionQueue,
    );
    final targetQueue = continuation
        ? resolvedContinuationQueue
        : orchestrationQueue;
    final meta = <String, Object?>{
      'stem.workflow.channel': WorkflowChannelKind.orchestration.name,
      'stem.workflow.runId': runId,
      'stem.workflow.continuation': continuation,
      'stem.workflow.continuationReason': reason.name,
      'stem.workflow.orchestrationQueue': orchestrationQueue,
      'stem.workflow.continuationQueue': resolvedContinuationQueue,
      'stem.workflow.executionQueue': resolvedExecutionQueue,
      'stem.workflow.serialization.format': metadata.serializationFormat,
      'stem.workflow.serialization.version': metadata.serializationVersion,
      'stem.workflow.frame.format': metadata.frameFormat,
      'stem.workflow.frame.version': metadata.frameVersion,
      'stem.workflow.encryption.scope': metadata.encryptionScope,
      'stem.workflow.encryption.enabled': metadata.encryptionEnabled,
      if (metadata.streamId != null)
        'stem.workflow.stream.id': metadata.streamId,
      if (metadata.workflowId.isNotEmpty)
        'stem.workflow.id': metadata.workflowId,
      if (workflow != null && workflow.isNotEmpty)
        'stem.workflow.name': workflow,
      if (compensationExecutionId != null)
        'stem.workflow.phase': 'compensation',
    };
    await _recordRuntimeEvent(
      runId: runId,
      workflow: workflow ?? '',
      type: WorkflowRuntimeEventType.continuationEnqueued,
      metadata: {
        'continuation': continuation,
        'reason': reason.name,
        'queue': targetQueue,
      },
    );
    await _stem.enqueue(
      workflowRunTaskName,
      args: {
        'runId': runId,
        if (compensationExecutionId != null) ...{
          'phase': 'compensation',
          'executionId': compensationExecutionId,
        },
      },
      meta: meta,
      options: TaskOptions(queue: targetQueue),
    );
    stemLogger.debug(
      'Workflow {workflow} enqueued',
      _runtimeLogContext(
        workflow: workflow ?? '',
        runId: runId,
        extra: {
          'workflowChannel': WorkflowChannelKind.orchestration.name,
          'workflowContinuation': continuation,
          'workflowReason': reason.name,
          'queue': targetQueue,
          'runtimeId': _runtimeId,
        },
      ),
    );
  }

  /// Builds workflow metadata injected into step task enqueues.
  Map<String, Object?> _stepMeta({
    required RunState runState,
    required String stepName,
    required int stepIndex,
    required int iteration,
  }) {
    final runtime = runState.runtimeMetadata;
    return Map<String, Object?>.unmodifiable({
      'stem.workflow.channel': WorkflowChannelKind.execution.name,
      'stem.workflow.name': runState.workflow,
      'stem.workflow.runId': runState.id,
      'stem.workflow.step': stepName,
      'stem.workflow.stepIndex': stepIndex,
      'stem.workflow.iteration': iteration,
      'stem.workflow.orchestrationQueue': runState.orchestrationQueue,
      'stem.workflow.continuationQueue': runState.continuationQueue,
      'stem.workflow.executionQueue': runState.executionQueue,
      'stem.workflow.serialization.format': runtime.serializationFormat,
      'stem.workflow.serialization.version': runtime.serializationVersion,
      'stem.workflow.frame.format': runtime.frameFormat,
      'stem.workflow.frame.version': runtime.frameVersion,
      'stem.workflow.encryption.scope': runtime.encryptionScope,
      'stem.workflow.encryption.enabled': runtime.encryptionEnabled,
      if (runtime.streamId != null) 'stem.workflow.stream.id': runtime.streamId,
      if (runtime.workflowId.isNotEmpty) 'stem.workflow.id': runtime.workflowId,
    });
  }

  /// Returns an enqueuer that injects workflow metadata for step tasks.
  TaskEnqueuer _stepEnqueuer({
    required Map<String, Object?> baseMeta,
    TaskContext? taskContext,
    String? targetExecutionQueue,
  }) {
    final delegate = taskContext ?? _stem;
    return _WorkflowStepEnqueuer(
      delegate: delegate,
      baseMeta: baseMeta,
      executionQueue: _resolveQueueName(
        targetExecutionQueue,
        fallback: executionQueue,
      ),
    );
  }

  Context _runtimeLogContext({
    required String workflow,
    required String runId,
    String? step,
    Map<String, Object?> extra = const {},
  }) {
    return stemLogContext(
      component: 'stem',
      subsystem: 'workflow',
      fields: {
        'workflow': workflow,
        'workflowRunId': runId,
        if (step != null && step.isNotEmpty) 'workflowStep': step,
        ...extra,
      },
    );
  }

  /// Returns true when a cancellation policy triggers a terminal cancel.
  Future<bool> _maybeCancelForPolicy(
    RunState state, {
    required DateTime now,
  }) async {
    if (state.isTerminal) {
      return false;
    }
    final policy = state.cancellationPolicy;
    if (policy == null || policy.isEmpty) {
      return false;
    }

    final maxRun = policy.maxRunDuration;
    if (maxRun != null) {
      final elapsed = now.difference(state.createdAt);
      if (elapsed >= maxRun) {
        await _cancelForPolicy(
          state,
          reason: 'maxRunDuration',
          metadata: {
            'elapsedMillis': elapsed.inMilliseconds,
            'limitMillis': maxRun.inMilliseconds,
          },
        );
        return true;
      }
    }

    final maxSuspend = policy.maxSuspendDuration;
    if (maxSuspend != null && state.status == WorkflowStatus.suspended) {
      final suspendedAtRaw = state.suspensionData?['suspendedAt'];
      DateTime? suspendedAt;
      if (suspendedAtRaw is String) {
        suspendedAt = DateTime.tryParse(suspendedAtRaw);
      }
      suspendedAt ??= state.updatedAt ?? state.createdAt;
      final elapsedSuspend = now.difference(suspendedAt);
      if (elapsedSuspend >= maxSuspend) {
        final metadata = <String, Object?>{
          'elapsedMillis': elapsedSuspend.inMilliseconds,
          'limitMillis': maxSuspend.inMilliseconds,
        };
        final suspendedStep = state.suspensionData?['step'];
        if (suspendedStep is String && suspendedStep.isNotEmpty) {
          metadata['step'] = suspendedStep;
        }
        await _cancelForPolicy(
          state,
          reason: 'maxSuspendDuration',
          metadata: metadata,
        );
        return true;
      }
    }

    return false;
  }

  /// Marks a workflow run as cancelled due to a [WorkflowCancellationPolicy]
  /// violation.
  ///
  /// This updates the [WorkflowStore] and emits a [WorkflowRunStatus.cancelled]
  /// signal. The [reason] should identify which policy limit was exceeded
  /// (e.g., 'maxRunDuration').
  Future<void> _cancelForPolicy(
    RunState state, {
    required String reason,
    required Map<String, Object?> metadata,
  }) async {
    if (!await _cancelRun(state.id, reason: reason)) return;
    final payloadMetadata = <String, Object?>{
      'policy': reason,
      'cancelledAt': _clock.now().toIso8601String(),
      ...metadata,
    };
    await _signals.workflowRunCancelled(
      WorkflowRunPayload(
        runId: state.id,
        workflow: state.workflow,
        status: WorkflowRunStatus.cancelled,
        metadata: payloadMetadata,
      ),
    );
  }
}

Map<String, Object?> _encodeWorkflowStartValue<T>(
  String name,
  T value, {
  Codec<T, Object?>? codec,
}) {
  final payload = codec == null ? value : codec.encode(value);
  if (payload is Map<String, Object?>) {
    return Map<String, Object?>.from(payload);
  }
  if (payload is Map) {
    final normalized = <String, Object?>{};
    for (final entry in payload.entries) {
      final key = entry.key;
      if (key is! String) {
        throw StateError(
          'Workflow start payload for $name must use string keys, got '
          '${key.runtimeType}.',
        );
      }
      normalized[key] = entry.value;
    }
    return normalized;
  }
  throw StateError(
    'Workflow start payload for $name must encode to Map<String, Object?>, got '
    '${payload.runtimeType}.',
  );
}

/// Task handler that dispatches workflow run execution for a run id.
class _WorkflowRunTaskHandler
    implements TaskHandler<void>, TaskTerminalFailureHandler {
  _WorkflowRunTaskHandler({required this.runtime});

  final WorkflowRuntime runtime;

  @override
  Future<void> onTerminalFailure(Envelope envelope, TaskStatus status) async {
    if (envelope.args['phase'] == 'compensation') return;
    final runId = envelope.args['runId'] as String?;
    if (runId == null) return;
    final state = await runtime._store.get(runId);
    if (state == null) return;
    final error = status.error;
    final marker = status.meta['stem.terminalFailureEnvelope'];
    final markerMap = marker is Map ? marker.cast<String, Object?>() : null;
    final context =
        markerMap?['context'] ?? markerMap?['workflowExecutionContext'];
    final executionId = context is Map
        ? context['workflowExecutionId']?.toString()
        : null;
    TerminalFailureResult? outcome;
    final fencedStore = runtime._store is FencedWorkflowStore
        ? runtime._store as FencedWorkflowStore
        : null;
    if (fencedStore != null) {
      if (executionId == null ||
          (context is Map && context['runId']?.toString() != runId) ||
          (context is Map &&
              context['workflow']?.toString() != state.workflow)) {
        stemLogger.warning(
          'Cannot finalize workflow failure without a matching execution claim',
          runtime._runtimeLogContext(workflow: state.workflow, runId: runId),
        );
        return;
      }
      outcome = await fencedStore.markFailedForExecution(
        runId,
        executionId: executionId,
        error: error?.message ?? 'Workflow runner failed',
        stack: StackTrace.fromString(error?.stack ?? ''),
      );
      if (outcome == TerminalFailureResult.superseded) return;
      final shouldNotify =
          outcome == TerminalFailureResult.applied ||
          outcome == TerminalFailureResult.alreadyFailedForExecution;
      if (!shouldNotify) return;
    } else {
      stemLogger.warning(
        'Legacy workflow store cannot safely finalize terminal failure',
        runtime._runtimeLogContext(workflow: state.workflow, runId: runId),
      );
      return;
    }
    if (context is Map && context['workflowExecutionId'] == null) return;
    // Metrics are owned by the transition, not by notification retries.
    if (outcome == TerminalFailureResult.applied) {
      StemMetrics.instance.increment(
        'stem.workflows.failed',
        tags: {'workflow': state.workflow},
      );
    }
    await runtime._enqueueCompensation(state, executionId);
    await runtime._signals.workflowRunFailed(
      WorkflowRunPayload(
        runId: runId,
        workflow: state.workflow,
        status: WorkflowRunStatus.failed,
        metadata: {
          'error': error?.message,
          'terminal': true,
          'executionId': executionId,
        },
      ),
    );
  }

  @override
  String get name => workflowRunTaskName;

  @override
  TaskOptions get options => TaskOptions(queue: runtime.queue, maxRetries: 5);

  @override
  TaskMetadata get metadata =>
      const TaskMetadata(description: 'Executes workflow runs');

  @override
  TaskEntrypoint? get isolateEntrypoint => null;

  @override
  /// Executes a workflow run based on the payload in the task args.
  Future<void> call(TaskContext context, Map<String, Object?> args) async {
    final runId = args['runId'] as String?;
    if (runId == null) {
      throw ArgumentError('workflow.run missing runId');
    }
    if (args['phase'] == 'compensation') {
      final executionId = args['executionId'];
      if (executionId is! String || executionId.isEmpty) {
        throw ArgumentError(
          'Compensation task is missing its failure identity.',
        );
      }
      await runtime._executeCompensations(runId, executionId);
      return;
    }
    await runtime.executeRun(runId, taskContext: context);
  }
}

/// Runtime-owned routing and timing fields cannot be supplied as user data.
/// Arbitrary names remain available inside the opaque `payload` field.
Map<String, Object?> _userSuspensionData(Map<String, Object?>? data) {
  const reserved = {
    'step',
    'iteration',
    'iterationStep',
    'type',
    'topic',
    'dueAt',
    'resumeAt',
    'deadline',
    'requestedResumeAt',
    'suspendedAt',
    'resumeReason',
    'deliveredAt',
    'policyDeadline',
    'policyDeadlineApplied',
  };
  return {
    for (final entry in (data ?? const <String, Object?>{}).entries)
      if (!reserved.contains(entry.key)) entry.key: entry.value,
  };
}

/// Script-based workflow execution adapter with checkpointing and suspension.
class _WorkflowScriptExecution
    implements WorkflowScriptContext, WorkflowScriptJournalContext {
  _WorkflowScriptExecution({
    required this.runtime,
    required this.definition,
    required this.runState,
    required this.taskContext,
    required this.executionClaim,
    required Map<String, int> completedIterations,
    required Object? previousResult,
    required int initialStepIndex,
    required this.policy,
    Map<String, Object?>? suspensionData,
    this.branch = '',
    this.parent,
    this.legacyCheckpoints = const {},
    Set<Future<Object?>>? activeSteps,
    List<(Object, StackTrace, String)>? failureAttribution,
  }) : _completedIterations = Map<String, int>.from(completedIterations),
       _previousResult = previousResult,
       _stepIndex = initialStepIndex,
       _resumePayload = suspensionData?['payload'],
       _eventDeadline = suspensionData?['resumeReason'] == 'eventDeadline',
       _suspensionStep =
           (suspensionData?['iterationStep'] ?? suspensionData?['step'])
               as String?,
       _suspensionIteration = suspensionData?['iteration'] as int?,
       clock = runtime.clock,
       _activeSteps = activeSteps ?? <Future<Object?>>{},
       _failureAttribution = failureAttribution ?? [];

  final WorkflowRuntime runtime;
  final WorkflowDefinition definition;
  final RunState runState;
  final TaskContext? taskContext;
  final WorkflowExecutionClaim? executionClaim;
  final Map<String, int> _completedIterations;
  final Map<String, int> _invocationIterations = {};
  int _parallelIndex = 0;
  final Set<Future<Object?>> _activeSteps;
  // Observing a future cannot tell whether application code catches its error.
  // Keep this information only for diagnostics, never for outcome selection.
  final List<(Object, StackTrace, String)> _failureAttribution;

  /// Path of a named branch.  A branch is a real invocation scope, rather
  /// than another view of the parent context.
  final String branch;
  final _WorkflowScriptExecution? parent;
  final Map<String, Object?> legacyCheckpoints;
  final WorkflowCancellationPolicy? policy;
  final WorkflowClock clock;
  Object? _previousResult;
  int _lastResultIndex = -1;
  int _stepIndex;
  bool _wasSuspended = false;
  String? _lastStepName;
  String? _suspensionStep;
  int? _suspensionIteration;
  Object? _resumePayload;
  final bool _eventDeadline;
  WorkflowConcurrentStore? get _concurrentStore =>
      runtime._store is WorkflowConcurrentStore
      ? runtime._store as WorkflowConcurrentStore
      : null;
  String get _branchPath => branch;
  String _invocationId(String name, int index, int iteration) {
    return StepInvocationId.scoped(
      branchPath: branch.isEmpty ? const [] : [branch],
      stepName: name,
      iteration: iteration,
    ).value;
  }

  /// Whether a script checkpoint suspended the run.
  bool get wasSuspended => _wasSuspended;

  void _markSuspended() {
    _wasSuspended = true;
    parent?._markSuspended();
  }

  void _publishResult(int index, Object? value) {
    if (index >= _lastResultIndex) {
      _lastResultIndex = index;
      _previousResult = value;
    }
  }

  /// Last executed checkpoint name, if any.
  String? get lastStepName => _lastStepName;

  String? failureStep(Object error, StackTrace stack) {
    for (final entry in _failureAttribution) {
      if (identical(entry.$1, error) && identical(entry.$2, stack)) {
        return entry.$3;
      }
    }
    return null;
  }

  @override
  Map<String, Object?> get params => runState.workflowParams;

  @override
  String get runId => runState.id;

  @override
  String get workflow => runState.workflow;

  @override
  Future<T> step<T>(
    String name,
    FutureOr<T> Function(WorkflowScriptStepContext context) handler, {
    bool autoVersion = false,
  }) {
    if (_concurrentStore == null && _activeSteps.isNotEmpty) {
      return Future.error(
        UnsupportedError('Concurrent steps require WorkflowConcurrentStore.'),
      );
    }
    // Allocate traversal order at invocation, not after handler completion.
    // Durable identity is a separate branch/name/iteration key.
    final index = _stepIndex++;
    final previous = _previousResult;
    final future = _step(
      name,
      handler,
      autoVersion: autoVersion,
      invocationIndex: index,
      previousResult: previous,
    );
    return _trackStep(future, name);
  }

  @override
  Future<Map<String, T>> parallel<T>(
    Map<String, Future<T> Function(WorkflowScriptContext)> branches,
  ) => _trackStep(_parallel(branches), '<parallel>');

  Future<Map<String, T>> _parallel<T>(
    Map<String, Future<T> Function(WorkflowScriptContext)> branches,
  ) async {
    if (_concurrentStore == null) {
      throw UnsupportedError(
        'Durable parallel branches require WorkflowConcurrentStore.',
      );
    }
    final group = _parallelIndex++;
    final entries = branches.entries.toList(growable: false);
    final outcomes =
        await Future.wait<({T? value, (Object, StackTrace)? failure})>(
          entries.map((entry) async {
            final child = _child(group, entry.key);
            try {
              return (value: await entry.value(child), failure: null);
            } on Object catch (error, stack) {
              return (value: null, failure: (error, stack));
            }
          }),
        );
    final failures = outcomes.map((outcome) => outcome.failure).nonNulls;
    // An explicit join sees branch outcomes, unlike an observer on arbitrary
    // Dart futures. Honor catches inside a branch, but never let a suspension
    // mask an exception which escaped another branch. Claim loss has priority.
    final failure =
        failures
            .where(
              (entry) =>
                  entry.$1 is _WorkflowLeaseLost ||
                  entry.$1 is WorkflowJournalConflict,
            )
            .firstOrNull ??
        failures
            .where((entry) => entry.$1 is! _WorkflowScriptSuspended)
            .firstOrNull ??
        failures.firstOrNull;
    if (failure != null) {
      Error.throwWithStackTrace(failure.$1, failure.$2);
    }
    return <String, T>{
      for (var index = 0; index < entries.length; index++)
        entries[index].key: outcomes[index].value as T,
    };
  }

  _WorkflowScriptExecution _child(int group, String name) {
    final childBranch = jsonEncode([_branchPath, group, name]);
    return _WorkflowScriptExecution(
      runtime: runtime,
      definition: definition,
      runState: runState,
      taskContext: taskContext,
      executionClaim: executionClaim,
      completedIterations: _completedIterations,
      previousResult: _previousResult,
      initialStepIndex: 0,
      policy: policy,
      branch: childBranch,
      parent: this,
      legacyCheckpoints: legacyCheckpoints,
      activeSteps: _activeSteps,
      failureAttribution: _failureAttribution,
    );
  }

  @override
  Future<T> stepWithRetry<T>(
    String name,
    FutureOr<T> Function(WorkflowScriptStepContext context) handler, {
    required WorkflowRetryPolicy retryPolicy,
    bool autoVersion = false,
    WorkflowCompensationRegistration? Function(T result)? compensationForResult,
  }) {
    if (_concurrentStore == null && _activeSteps.isNotEmpty) {
      return Future.error(
        UnsupportedError('Concurrent steps require WorkflowConcurrentStore.'),
      );
    }
    final index = _stepIndex++;
    final previous = _previousResult;
    final future = _step(
      name,
      handler,
      autoVersion: autoVersion,
      retryPolicy: retryPolicy,
      compensationForResult: compensationForResult,
      invocationIndex: index,
      previousResult: previous,
    );
    return _trackStep(future, name);
  }

  Future<T> _trackStep<T>(Future<T> future, String name) {
    late final Future<T> tracked;
    tracked = future.then<T>(
      (value) {
        _activeSteps.remove(tracked);
        return value;
      },
      onError: (Object error, StackTrace stack) {
        _activeSteps.remove(tracked);
        if (error is! _WorkflowScriptSuspended &&
            error is! _WorkflowLeaseLost &&
            error is! WorkflowJournalConflict) {
          _failureAttribution.add((error, stack, name));
        }
        Error.throwWithStackTrace(error, stack);
      },
    );
    _activeSteps.add(tracked);
    // Observe errors even when script code has not yet attached its join.
    // Removal occurs before the caller-visible future completes, not in this
    // observer, so sequential legacy calls cannot see an already-finished step.
    unawaited(
      tracked.then<void>((_) {}, onError: (Object _, StackTrace _) {}),
    );
    return tracked;
  }

  /// Waits for all handlers admitted by this script invocation.
  ///
  /// This is intentionally a drain, rather than cancellation: Dart futures
  /// cannot cancel arbitrary user handlers, and finalizing a run while a
  /// sibling is still persisting would corrupt its journal.
  Future<void> drainSteps() async {
    while (_activeSteps.isNotEmpty) {
      final pending = List<Future<Object?>>.of(_activeSteps);
      await Future.wait(
        pending.map(
          (future) => future.catchError((Object _, StackTrace _) => null),
        ),
      );
    }
  }

  Future<T> _step<T>(
    String name,
    FutureOr<T> Function(WorkflowScriptStepContext context) handler, {
    required int invocationIndex,
    required Object? previousResult,
    bool autoVersion = false,
    WorkflowRetryPolicy? retryPolicy,
    WorkflowCompensationRegistration? Function(T result)? compensationForResult,
  }) async {
    /// Executes a script checkpoint with replay and suspension handling.
    _lastStepName = name;
    final policy = this.policy;
    if (policy != null && policy.maxRunDuration != null) {
      final elapsed = clock.now().difference(runState.createdAt);
      if (elapsed >= policy.maxRunDuration!) {
        await runtime._cancelForPolicy(
          runState,
          reason: 'maxRunDuration',
          metadata: {
            'elapsedMillis': elapsed.inMilliseconds,
            'limitMillis': policy.maxRunDuration!.inMilliseconds,
          },
        );
        throw const _WorkflowScriptSuspended();
      }
    }
    final iteration = autoVersion ? _nextIteration(name) : 0;
    final checkpointName = branch.isNotEmpty
        ? _invocationId(name, invocationIndex, iteration)
        : autoVersion
        ? runtime._versionedName(name, iteration)
        : name;
    final concurrent = _concurrentStore;
    final declaredCheckpoint = definition.checkpointByName(name);
    WorkflowConcurrentStepRecord? record;
    Object? concurrentResume;
    var concurrentResuming = false;
    var concurrentTimeout = false;
    DateTime? resumedSleepAt;
    if (concurrent != null) {
      if (executionClaim == null) {
        throw StateError(
          'WorkflowConcurrentStore requires a fenced execution claim.',
        );
      }
      final invocationId = _invocationId(name, invocationIndex, iteration);
      record = await concurrent.readConcurrentStep(runId, invocationId);
      if (record == null && legacyCheckpoints.containsKey(checkpointName)) {
        final value = legacyCheckpoints[checkpointName];
        final decoded = declaredCheckpoint?.decodeValue(value) ?? value;
        _publishResult(invocationIndex, decoded);
        return decoded as T;
      }
      if (record != null &&
          record.status == WorkflowConcurrentStepStatus.completed) {
        final value = record.value;
        final decoded = declaredCheckpoint?.decodeValue(value) ?? value;
        _publishResult(invocationIndex, decoded);
        return decoded as T;
      }
      if (record?.status == WorkflowConcurrentStepStatus.suspended) {
        _markSuspended();
        throw const _WorkflowScriptSuspended();
      }
      if (record?.status == WorkflowConcurrentStepStatus.ready ||
          (record != null &&
              (record.status == WorkflowConcurrentStepStatus.running ||
                  record.status == WorkflowConcurrentStepStatus.failed) &&
              record.suspensionData?['type'] != null)) {
        concurrentResuming = true;
        concurrentTimeout =
            record!.suspensionData?['resumeReason'] == 'eventDeadline';
        concurrentResume = record.suspensionData?['payload'];
        final rawResumeAt = record.suspensionData?['resumeAt'];
        if (record.suspensionData?['type'] == 'sleep' &&
            rawResumeAt is String) {
          resumedSleepAt = DateTime.tryParse(rawResumeAt);
        }
      }
      final executionId = executionClaim?.executionId ?? runtime._runtimeId;
      if (record == null) {
        if (branch.isEmpty &&
            _suspensionStep == name &&
            (!autoVersion ||
                _suspensionIteration == null ||
                _suspensionIteration == iteration)) {
          concurrentResuming = true;
          concurrentTimeout = _eventDeadline;
          concurrentResume = _takeResumePayload(
            name,
            autoVersion ? iteration : null,
          );
        }
        record = WorkflowConcurrentStepRecord(
          runId: runId,
          invocationId: invocationId,
          branch: _branchPath,
          stepName: name,
          stepIndex: invocationIndex,
          iteration: iteration,
          revision: 1,
          status: WorkflowConcurrentStepStatus.running,
          executionId: executionId,
          updatedAt: clock.now(),
        );
        record = await concurrent.writeConcurrentStep(
          record,
          executionId: executionId,
        );
      } else {
        final next = _concurrentUpdate(
          record,
          status: WorkflowConcurrentStepStatus.running,
          executionId: executionId,
          suspensionData: record.suspensionData,
          updatedAt: clock.now(),
        );
        record = await concurrent.writeConcurrentStep(
          next,
          expectedRevision: record.revision,
          executionId: executionId,
        );
      }
    }

    if (iteration > 0) {
      await runtime._recordStepEvent(
        WorkflowStepEventType.retrying,
        runState,
        name,
        iteration: iteration,
        invocationId: record?.invocationId,
      );
    }
    await runtime._store.markRunning(runId, stepName: name);
    await runtime._extendLeases(taskContext, runId, executionClaim);
    await runtime._recordStepEvent(
      WorkflowStepEventType.started,
      runState,
      name,
      iteration: iteration,
      invocationId: record?.invocationId,
    );
    await runtime._signals.workflowRunResumed(
      WorkflowRunPayload(
        runId: runId,
        workflow: workflow,
        status: WorkflowRunStatus.running,
        step: name,
      ),
    );

    final cached = concurrent == null
        ? await runtime._store.readStep<Object?>(runId, checkpointName)
        : null;
    if (cached != null) {
      final decodedCached = declaredCheckpoint?.decodeValue(cached) ?? cached;
      _publishResult(invocationIndex, decodedCached);
      await runtime._recordStepEvent(
        WorkflowStepEventType.completed,
        runState,
        name,
        iteration: iteration,
        result: cached,
        metadata: const {'replayed': true},
        invocationId: record?.invocationId,
      );
      if (autoVersion) {
        _completedIterations[name] = iteration + 1;
      } else {
        _completedIterations[name] = 1;
      }
      await runtime._extendLeases(taskContext, runId, executionClaim);
      return decodedCached as T;
    }

    final isResuming = concurrent != null
        ? concurrentResuming
        : _suspensionStep == name &&
              (!autoVersion ||
                  _suspensionIteration == null ||
                  _suspensionIteration == iteration);
    final resumeData = concurrent != null
        ? concurrentResume
        : _takeResumePayload(name, autoVersion ? iteration : null);
    final stepMeta = runtime._stepMeta(
      runState: runState,
      stepName: name,
      stepIndex: invocationIndex,
      iteration: iteration,
    );
    final stepContext = _WorkflowScriptStepContextImpl(
      execution: this,
      stepName: name,
      stepIndex: invocationIndex,
      previousResult: previousResult,
      iteration: iteration,
      resumeData: resumeData,
      resumedSleepAt: resumedSleepAt,
      isResuming: isResuming,
      isEventTimeout:
          isResuming &&
          (concurrent != null ? concurrentTimeout : _eventDeadline),
      enqueuer: runtime._stepEnqueuer(
        taskContext: taskContext,
        baseMeta: stepMeta,
        targetExecutionQueue: runState.executionQueue,
      ),
      workflows: _ChildWorkflowCaller(runtime: runtime, parentRunId: runId),
    );

    final journalStore = retryPolicy == null
        ? null
        : runtime._store is WorkflowJournalStore
        ? runtime._store as WorkflowJournalStore
        : null;
    if (retryPolicy != null) {
      if (journalStore == null) {
        throw StateError(
          'stepWithRetry requires a WorkflowJournalStore-backed runtime.',
        );
      }
      final claim = executionClaim;
      if (claim == null) {
        throw StateError(
          'stepWithRetry requires a fenced workflow execution claim.',
        );
      }
      final journal = WorkflowJournalController(journalStore, clock);
      final attempt = await journal.claimStep(
        runId,
        checkpointName,
        claim.executionId,
        retryPolicy,
      );
      if (attempt.state == 'completed') {
        final replayed =
            declaredCheckpoint?.decodeValue(attempt.entry.data['value']) ??
            attempt.entry.data['value'];
        if (concurrent != null && record != null) {
          await concurrent.writeConcurrentStep(
            _concurrentUpdate(
              record,
              status: WorkflowConcurrentStepStatus.completed,
              executionId: claim.executionId,
              value: attempt.entry.data['value'],
            ),
            expectedRevision: record.revision,
            executionId: claim.executionId,
          );
        }
        _publishResult(invocationIndex, replayed);
        _completedIterations[name] = autoVersion ? iteration + 1 : 1;
        return replayed as T;
      }
      if (attempt.state == 'exhausted') {
        throw WorkflowStepRetryExhausted(
          runId,
          checkpointName,
          attempt.attempts,
          attempt.entry.data['lastError'],
        );
      }
      if (!attempt.acquired) {
        if (attempt.state == 'waiting' && attempt.readyAt != null) {
          final delay = attempt.readyAt!.difference(clock.now());
          await _suspend(
            _ScriptControl.sleep(
              delay.isNegative ? Duration.zero : delay,
              null,
            ),
            name,
            iteration,
            record: record,
          );
        } else if (attempt.state == 'running') {
          // Another worker owns the durable body claim.
          throw const _WorkflowLeaseLost();
        }
        throw const _WorkflowScriptSuspended();
      }

      late final T result;
      late final Object? storedResult;
      WorkflowCompensationRegistration? registration;
      try {
        result = await TaskEnqueueScope.run(
          stepMeta,
          () async => await handler(stepContext),
        );
        final control = stepContext.takeControl();
        if (control != null && control.type != _ScriptControlType.continueRun) {
          throw UnsupportedError(
            'Place durable waits outside journaled action checkpoints.',
          );
        }
        storedResult = declaredCheckpoint?.encodeValue(result) ?? result;
        registration = compensationForResult?.call(result);
      } on Object catch (error, stack) {
        if (error is _WorkflowScriptSuspended ||
            error is _WorkflowLeaseLost ||
            error is WorkflowJournalConflict ||
            error is WorkflowSuspensionSignal ||
            error is WorkflowStepRetryExhausted) {
          rethrow;
        }
        try {
          final failed = await journal.fail(attempt, error, stack);
          await runtime._recordStepEvent(
            WorkflowStepEventType.failed,
            runState,
            name,
            iteration: iteration,
            error: error.toString(),
            invocationId: record?.invocationId,
          );
          if (failed.state == 'exhausted') {
            throw WorkflowStepRetryExhausted(
              runId,
              checkpointName,
              failed.attempts,
              failed.entry.data['lastError'],
            );
          }
          final readyAt = failed.readyAt;
          if (readyAt != null) {
            final delay = readyAt.difference(clock.now());
            await _suspend(
              _ScriptControl.sleep(
                delay.isNegative ? Duration.zero : delay,
                null,
              ),
              name,
              iteration,
              record: record,
            );
          }
          throw const _WorkflowScriptSuspended();
        } on WorkflowJournalConflict {
          rethrow;
        }
      }
      // Persistence/notification errors are not another user-action failure.
      // A transport retry replays a committed checkpoint if the response was
      // lost after the journal transaction succeeded.
      await journal.completeStep(
        attempt,
        storedResult,
        compensation: registration,
      );
      await runtime._extendLeases(taskContext, runId, executionClaim);
      await runtime._recordStepEvent(
        WorkflowStepEventType.completed,
        runState,
        name,
        iteration: iteration,
        result: storedResult,
        invocationId: record?.invocationId,
      );
      if (concurrent != null && record != null) {
        await concurrent.writeConcurrentStep(
          _concurrentUpdate(
            record,
            status: WorkflowConcurrentStepStatus.completed,
            executionId: claim.executionId,
            value: storedResult,
          ),
          expectedRevision: record.revision,
          executionId: claim.executionId,
        );
      }
      _completedIterations[name] = autoVersion ? iteration + 1 : 1;
      _publishResult(invocationIndex, result);
      return result;
    }

    late final T result;
    var suspendedBySignal = false;
    try {
      result = await TaskEnqueueScope.run(
        stepMeta,
        () async => await handler(stepContext),
      );
    } on WorkflowSuspensionSignal {
      suspendedBySignal = true;
    } catch (error, stack) {
      if (concurrent != null && record != null) {
        final executionId = executionClaim?.executionId ?? runtime._runtimeId;
        final failed = _concurrentUpdate(
          record,
          status: WorkflowConcurrentStepStatus.failed,
          executionId: executionId,
          error: error.toString(),
          stack: stack.toString(),
        );
        await _concurrentStore!.writeConcurrentStep(
          failed,
          expectedRevision: record.revision,
          executionId: executionId,
        );
      }
      final outcome = await runtime._markFailed(
        runId,
        error,
        stack,
        executionClaim,
      );
      if (outcome != TerminalFailureResult.superseded) {
        await runtime._recordStepEvent(
          WorkflowStepEventType.failed,
          runState,
          name,
          iteration: iteration,
          error: error.toString(),
          invocationId: record?.invocationId,
        );
      }
      Error.throwWithStackTrace(error, stack);
    }

    final control = stepContext.takeControl();
    if (control != null) {
      if (control.type != _ScriptControlType.continueRun) {
        await _suspend(control, name, iteration, record: record);
        throw const _WorkflowScriptSuspended();
      }
    }
    if (suspendedBySignal) {
      throw StateError(
        'Script checkpoint "$name" threw WorkflowSuspensionSignal without '
        'scheduling a suspension control.',
      );
    }

    final storedResult = declaredCheckpoint?.encodeValue(result) ?? result;
    if (concurrent != null && record != null) {
      final executionId = executionClaim?.executionId ?? runtime._runtimeId;
      final next = _concurrentUpdate(
        record,
        status: WorkflowConcurrentStepStatus.completed,
        executionId: executionId,
        value: storedResult,
      );
      await concurrent.writeConcurrentStep(
        next,
        expectedRevision: record.revision,
        executionId: executionId,
        checkpointName: checkpointName,
      );
    } else {
      await runtime._store.saveStep(runId, checkpointName, storedResult);
    }
    await runtime._extendLeases(taskContext, runId, executionClaim);
    await runtime._recordStepEvent(
      WorkflowStepEventType.completed,
      runState,
      name,
      iteration: iteration,
      result: storedResult,
      invocationId: record?.invocationId,
    );
    if (autoVersion) {
      _completedIterations[name] = iteration + 1;
    } else {
      _completedIterations[name] = 1;
    }
    _publishResult(invocationIndex, result);
    return result;
  }

  WorkflowConcurrentStepRecord _concurrentUpdate(
    WorkflowConcurrentStepRecord record, {
    required WorkflowConcurrentStepStatus status,
    required String executionId,
    Object? value,
    Map<String, Object?>? suspensionData,
    String? error,
    String? stack,
    DateTime? updatedAt,
  }) {
    return WorkflowConcurrentStepRecord(
      runId: record.runId,
      invocationId: record.invocationId,
      branch: record.branch,
      stepName: record.stepName,
      stepIndex: record.stepIndex,
      iteration: record.iteration,
      revision: record.revision + 1,
      status: status,
      executionId: executionId,
      value: value,
      suspensionData: suspensionData ?? record.suspensionData,
      error: error,
      stack: stack,
      updatedAt: updatedAt ?? clock.now(),
    );
  }

  /// Computes the next iteration for an auto-versioned checkpoint.
  int _nextIteration(String name) {
    if (_concurrentStore != null) {
      final next = _invocationIterations[name] ?? 0;
      _invocationIterations[name] = next + 1;
      return next;
    }
    final completed = _completedIterations[name] ?? 0;
    if (_suspensionStep == name && _suspensionIteration != null) {
      return _suspensionIteration!;
    }
    return completed;
  }

  /// Returns resume payload if it matches the current checkpoint/iteration.
  Object? _takeResumePayload(String stepName, int? iteration) {
    final matchesStep = _suspensionStep == stepName;
    if (!matchesStep) return null;
    if (iteration != null && _suspensionIteration != null) {
      if (_suspensionIteration != iteration) {
        return null;
      }
    }
    final payload = _resumePayload;
    _resumePayload = null;
    _suspensionStep = null;
    _suspensionIteration = null;
    return payload;
  }

  /// Persists suspension metadata and registers watchers/alarms.
  Future<void> _suspend(
    _ScriptControl control,
    String stepName,
    int iteration, {
    WorkflowConcurrentStepRecord? record,
  }) async {
    if (control.type == _ScriptControlType.continueRun) {
      return;
    }
    final metadata = <String, Object?>{
      ..._userSuspensionData(control.data),
      'step': stepName,
      'iteration': iteration,
      'iterationStep': stepName,
    };
    final now = clock.now();
    metadata['suspendedAt'] = now.toIso8601String();
    DateTime? policyDeadline;
    final suspendLimit = policy?.maxSuspendDuration;
    if (suspendLimit != null) {
      policyDeadline = now.add(suspendLimit);
      metadata['policyDeadline'] = policyDeadline.toIso8601String();
    }
    if (_concurrentStore != null && record != null) {
      DateTime? deadline;
      if (control.type == _ScriptControlType.sleep) {
        deadline = now.add(control.delay!);
        metadata['type'] = 'sleep';
        metadata['resumeAt'] = deadline.toIso8601String();
        metadata.putIfAbsent('payload', () => true);
      } else if (control.type == _ScriptControlType.waitForEvent) {
        deadline = control.deadline;
        metadata['type'] = 'event';
        metadata['topic'] = control.topic;
        if (deadline != null) metadata['deadline'] = deadline.toIso8601String();
      }
      if (policyDeadline != null &&
          (deadline == null || policyDeadline.isBefore(deadline))) {
        deadline = policyDeadline;
        metadata['policyDeadlineApplied'] = true;
        metadata[control.type == _ScriptControlType.sleep
            ? 'resumeAt'
            : 'deadline'] = deadline
            .toIso8601String();
      }
      final executionId = executionClaim?.executionId ?? runtime._runtimeId;
      final next = _concurrentUpdate(
        record,
        status: WorkflowConcurrentStepStatus.suspended,
        executionId: executionId,
        suspensionData: metadata,
      );
      await _concurrentStore!.writeConcurrentStep(
        next,
        expectedRevision: record.revision,
        executionId: executionId,
      );
      _markSuspended();
      await runtime._signals.workflowRunSuspended(
        WorkflowRunPayload(
          runId: runId,
          workflow: workflow,
          status: WorkflowRunStatus.suspended,
          step: stepName,
          metadata: metadata,
        ),
      );
      return;
    }
    if (control.type == _ScriptControlType.sleep) {
      final requestedResumeAt = now.add(control.delay!);
      var resumeAt = requestedResumeAt;
      metadata['type'] = 'sleep';
      metadata['requestedResumeAt'] = requestedResumeAt.toIso8601String();
      if (policyDeadline != null && policyDeadline.isBefore(resumeAt)) {
        resumeAt = policyDeadline;
        metadata['policyDeadlineApplied'] = true;
      }
      metadata['resumeAt'] = resumeAt.toIso8601String();
      metadata.putIfAbsent('payload', () => true);
      await runtime._store.suspendUntil(
        runId,
        stepName,
        resumeAt,
        data: metadata,
      );
      await runtime._signals.workflowRunSuspended(
        WorkflowRunPayload(
          runId: runId,
          workflow: workflow,
          status: WorkflowRunStatus.suspended,
          step: stepName,
          metadata: {'type': 'sleep', 'resumeAt': resumeAt.toIso8601String()},
        ),
      );
      stemLogger.debug(
        'Workflow {workflow} suspended',
        runtime._runtimeLogContext(
          workflow: workflow,
          runId: runId,
          step: stepName,
          extra: {
            'workflowSuspensionType': 'sleep',
            'resumeAt': resumeAt.toIso8601String(),
            'workflowIteration': iteration,
            'runtimeId': runtime._runtimeId,
          },
        ),
      );
    } else if (control.type == _ScriptControlType.waitForEvent) {
      metadata['type'] = 'event';
      metadata['topic'] = control.topic;
      var deadline = control.deadline;
      if (deadline != null) {
        metadata['deadline'] = deadline.toIso8601String();
      }
      if (policyDeadline != null) {
        if (deadline == null || policyDeadline.isBefore(deadline)) {
          deadline = policyDeadline;
          metadata['policyDeadlineApplied'] = true;
        }
      }
      await runtime._store.registerWatcher(
        runId,
        stepName,
        control.topic!,
        deadline: deadline,
        data: metadata,
      );
      await runtime._signals.workflowRunSuspended(
        WorkflowRunPayload(
          runId: runId,
          workflow: workflow,
          status: WorkflowRunStatus.suspended,
          step: stepName,
          metadata: {
            'type': 'waitForEvent',
            'topic': control.topic,
            if (deadline != null) 'deadline': deadline.toIso8601String(),
          },
        ),
      );
      stemLogger.debug(
        'Workflow {workflow} suspended',
        runtime._runtimeLogContext(
          workflow: workflow,
          runId: runId,
          step: stepName,
          extra: {
            'workflowSuspensionType': 'event',
            'topic': control.topic,
            'workflowIteration': iteration,
            if (deadline != null) 'deadline': deadline.toIso8601String(),
            'runtimeId': runtime._runtimeId,
          },
        ),
      );
    }
    _markSuspended();
  }

  /// Previously completed checkpoint result, if any.
  Object? get previousResult => _previousResult;

  /// Builds a stable idempotency key for a checkpoint/iteration scope.
  String idempotencyKey(String stepName, int iteration, [String? scope]) {
    final defaultScope = iteration > 0 ? '$stepName#$iteration' : stepName;
    final effectiveScope = (scope == null || scope.isEmpty)
        ? defaultScope
        : scope;
    if (branch.isNotEmpty) {
      return '$workflow/$runId/${Uri.encodeComponent(branch)}/$effectiveScope';
    }
    return '$workflow/$runId/$effectiveScope';
  }
}

/// Workflow script checkpoint context used by script-defined workflows.
class _WorkflowScriptStepContextImpl
    implements WorkflowScriptStepContext, WorkflowScriptResumeDetails {
  _WorkflowScriptStepContextImpl({
    required this.execution,
    required String stepName,
    required int stepIndex,
    required int iteration,
    required this.previousResult,
    required this.isResuming,
    required this.isEventTimeout,
    this.resumedSleepAt,
    Object? resumeData,
    this.enqueuer,
    this.workflows,
  }) : _stepName = stepName,
       _stepIndex = stepIndex,
       _iteration = iteration,
       _resumeData = resumeData;

  final _WorkflowScriptExecution execution;
  final String _stepName;
  final int _stepIndex;
  final int _iteration;
  @override
  final Object? previousResult;
  _ScriptControl? _control;
  Object? _resumeData;

  @override
  final bool isResuming;

  @override
  final bool isEventTimeout;
  final DateTime? resumedSleepAt;

  @override
  Future<String> enqueueValue<T>(
    String name,
    T value, {
    Codec<T, Object?>? codec,
    Map<String, String> headers = const {},
    TaskOptions options = const TaskOptions(),
    DateTime? notBefore,
    Map<String, Object?> meta = const {},
    TaskEnqueueOptions? enqueueOptions,
  }) {
    return enqueue(
      name,
      args: _encodeWorkflowStepValue(name, value, codec: codec),
      headers: headers,
      options: options,
      notBefore: notBefore,
      meta: meta,
      enqueueOptions: enqueueOptions,
    );
  }

  /// Consumes any control signal emitted by the step.
  _ScriptControl? takeControl() {
    final value = _control;
    _control = null;
    return value;
  }

  @override
  Future<void> awaitEvent(
    String topic, {
    DateTime? deadline,
    Map<String, Object?>? data,
  }) async {
    /// Suspends the run until an external event arrives.
    _control = _ScriptControl.waitForEvent(
      topic,
      deadline,
      data == null ? null : Map<String, Object?>.from(data),
    );
  }

  @override
  Future<void> suspendFor(
    Duration duration, {
    Map<String, Object?>? data,
  }) {
    return sleep(duration, data: data);
  }

  @override
  Future<void> waitForTopic(
    String topic, {
    DateTime? deadline,
    Map<String, Object?>? data,
  }) {
    return awaitEvent(topic, deadline: deadline, data: data);
  }

  @override
  /// Suspends the run until the sleep duration elapses.
  Future<void> sleep(Duration duration, {Map<String, Object?>? data}) async {
    final completedSleep = resumedSleepAt;
    if (completedSleep != null &&
        !completedSleep.isAfter(execution.clock.now())) {
      _control = const _ScriptControl.continueRun();
      return;
    }
    final resume = _resumeData;
    if (resume is Map<String, Object?>) {
      final type = resume['type'];
      final resumeAtRaw = resume['resumeAt'];
      if (type == 'sleep' && resumeAtRaw is String) {
        final resumeAt = DateTime.tryParse(resumeAtRaw);
        if (resumeAt != null && !resumeAt.isAfter(execution.clock.now())) {
          _control = const _ScriptControl.continueRun();
          return;
        }
      }
    }
    _control = _ScriptControl.sleep(
      duration,
      data == null ? null : Map<String, Object?>.from(data),
    );
  }

  @override
  String idempotencyKey([String? scope]) =>
      execution.idempotencyKey(_stepName, _iteration, scope);

  @override
  Map<String, Object?> get params => execution.params;

  @override
  /// Returns and clears any resume payload supplied to this step.
  Object? takeResumeData() {
    final value = _resumeData;
    _resumeData = null;
    return value;
  }

  @override
  String get runId => execution.runId;

  @override
  int get stepIndex => _stepIndex;

  @override
  String get stepName => _stepName;

  @override
  int get iteration => _iteration;

  @override
  final TaskEnqueuer? enqueuer;

  @override
  final WorkflowCaller? workflows;

  @override
  String get workflow => execution.workflow;

  @override
  Future<String> enqueue(
    String name, {
    Map<String, Object?> args = const {},
    Map<String, String> headers = const {},
    Map<String, Object?> meta = const {},
    TaskOptions options = const TaskOptions(),
    DateTime? notBefore,
    TaskEnqueueOptions? enqueueOptions,
  }) async {
    final delegate = enqueuer;
    if (delegate == null) {
      throw StateError('WorkflowScriptStepContext has no enqueuer configured');
    }
    return delegate.enqueue(
      name,
      args: args,
      headers: headers,
      meta: meta,
      options: options,
      notBefore: notBefore,
      enqueueOptions: enqueueOptions,
    );
  }

  @override
  Future<String> enqueueCall<TArgs, TResult>(
    TaskCall<TArgs, TResult> call, {
    TaskEnqueueOptions? enqueueOptions,
  }) async {
    final delegate = enqueuer;
    if (delegate == null) {
      throw StateError('WorkflowScriptStepContext has no enqueuer configured');
    }
    return delegate.enqueueCall(call, enqueueOptions: enqueueOptions);
  }

  @override
  Future<String> startWorkflowRef<TParams, TResult extends Object?>(
    WorkflowRef<TParams, TResult> definition,
    TParams params, {
    String? parentRunId,
    Duration? ttl,
    WorkflowCancellationPolicy? cancellationPolicy,
  }) async {
    final caller = workflows;
    if (caller == null) {
      throw StateError(
        'WorkflowScriptStepContext has no workflow caller configured',
      );
    }
    return caller.startWorkflowRef(
      definition,
      params,
      parentRunId: parentRunId,
      ttl: ttl,
      cancellationPolicy: cancellationPolicy,
    );
  }

  @override
  Future<String> startWorkflowCall<TParams, TResult extends Object?>(
    WorkflowStartCall<TParams, TResult> call,
  ) async {
    final caller = workflows;
    if (caller == null) {
      throw StateError(
        'WorkflowScriptStepContext has no workflow caller configured',
      );
    }
    return caller.startWorkflowCall(call);
  }

  @override
  Future<WorkflowResult<TResult>?>
  waitForWorkflowRef<TParams, TResult extends Object?>(
    String runId,
    WorkflowRef<TParams, TResult> definition, {
    Duration pollInterval = const Duration(milliseconds: 100),
    Duration? timeout,
  }) async {
    final caller = workflows;
    if (caller == null) {
      throw StateError(
        'WorkflowScriptStepContext has no workflow caller configured',
      );
    }
    return caller.waitForWorkflowRef(
      runId,
      definition,
      pollInterval: pollInterval,
      timeout: timeout,
    );
  }
}

/// Enqueuer that prefixes workflow step metadata onto spawned tasks.
class _WorkflowStepEnqueuer implements TaskEnqueuer {
  _WorkflowStepEnqueuer({
    required this.delegate,
    required this.baseMeta,
    required this.executionQueue,
  });

  final TaskEnqueuer delegate;
  final Map<String, Object?> baseMeta;
  final String executionQueue;

  @override
  Future<String> enqueue(
    String name, {
    Map<String, Object?> args = const {},
    Map<String, String> headers = const {},
    TaskOptions options = const TaskOptions(),
    DateTime? notBefore,
    Map<String, Object?> meta = const {},
    TaskEnqueueOptions? enqueueOptions,
  }) {
    /// Merges workflow metadata into task enqueue requests.
    final mergedMeta = Map<String, Object?>.from(baseMeta)..addAll(meta);
    final resolvedOptions =
        (options.queue == 'default' && executionQueue != 'default')
        ? options.copyWith(queue: executionQueue)
        : options;
    return delegate.enqueue(
      name,
      args: args,
      headers: headers,
      options: resolvedOptions,
      notBefore: notBefore,
      meta: mergedMeta,
      enqueueOptions: enqueueOptions,
    );
  }

  @override
  Future<String> enqueueCall<TArgs, TResult>(
    TaskCall<TArgs, TResult> call, {
    TaskEnqueueOptions? enqueueOptions,
  }) {
    final mergedMeta = Map<String, Object?>.from(baseMeta)..addAll(call.meta);
    var resolvedOptions = call.options;
    if (resolvedOptions == null) {
      final inherited = call.definition.defaultOptions;
      if (inherited.queue == 'default' && executionQueue != 'default') {
        resolvedOptions = inherited.copyWith(queue: executionQueue);
      }
    } else if (resolvedOptions.queue == 'default' &&
        executionQueue != 'default') {
      resolvedOptions = resolvedOptions.copyWith(queue: executionQueue);
    }
    final mergedCall = call.definition.buildCall(
      call.args,
      headers: call.headers,
      options: resolvedOptions,
      notBefore: call.notBefore,
      meta: Map.unmodifiable(mergedMeta),
      enqueueOptions: call.enqueueOptions,
    );
    return delegate.enqueueCall(
      mergedCall,
      enqueueOptions: enqueueOptions,
    );
  }

  @override
  Future<String> enqueueValue<T>(
    String name,
    T value, {
    Codec<T, Object?>? codec,
    Map<String, String> headers = const {},
    TaskOptions options = const TaskOptions(),
    DateTime? notBefore,
    Map<String, Object?> meta = const {},
    TaskEnqueueOptions? enqueueOptions,
  }) {
    return enqueue(
      name,
      args: _encodeWorkflowStepValue(name, value, codec: codec),
      headers: headers,
      options: options,
      notBefore: notBefore,
      meta: meta,
      enqueueOptions: enqueueOptions,
    );
  }
}

Map<String, Object?> _encodeWorkflowStepValue<T>(
  String name,
  T value, {
  Codec<T, Object?>? codec,
}) {
  final payload = codec == null ? value : codec.encode(value);
  if (payload is Map<String, Object?>) {
    return Map<String, Object?>.from(payload);
  }
  if (payload is Map) {
    final normalized = <String, Object?>{};
    for (final entry in payload.entries) {
      final key = entry.key;
      if (key is! String) {
        throw StateError(
          'Task payload for $name must use string keys, got '
          '${key.runtimeType}.',
        );
      }
      normalized[key] = entry.value;
    }
    return normalized;
  }
  throw StateError(
    'Task payload for $name must encode to Map<String, Object?>, got '
    '${payload.runtimeType}.',
  );
}

class _ChildWorkflowCaller implements WorkflowCaller {
  const _ChildWorkflowCaller({
    required this.runtime,
    required this.parentRunId,
  });

  final WorkflowRuntime runtime;
  final String parentRunId;

  @override
  Future<String> startWorkflowRef<TParams, TResult extends Object?>(
    WorkflowRef<TParams, TResult> definition,
    TParams params, {
    String? parentRunId,
    Duration? ttl,
    WorkflowCancellationPolicy? cancellationPolicy,
  }) {
    return runtime.startWorkflowRef(
      definition,
      params,
      parentRunId: this.parentRunId,
      ttl: ttl,
      cancellationPolicy: cancellationPolicy,
    );
  }

  @override
  Future<String> startWorkflowCall<TParams, TResult extends Object?>(
    WorkflowStartCall<TParams, TResult> call,
  ) {
    return runtime.startWorkflowCall(
      call.definition.buildStart(
        params: call.params,
        parentRunId: parentRunId,
        ttl: call.ttl,
        cancellationPolicy: call.cancellationPolicy,
      ),
    );
  }

  @override
  Future<WorkflowResult<TResult>?>
  waitForWorkflowRef<TParams, TResult extends Object?>(
    String runId,
    WorkflowRef<TParams, TResult> definition, {
    Duration pollInterval = const Duration(milliseconds: 100),
    Duration? timeout,
  }) {
    return _waitForChildWorkflow(
      runId,
      definition,
      pollInterval: pollInterval,
      timeout: timeout,
    );
  }

  Future<WorkflowResult<TResult>?>
  _waitForChildWorkflow<TParams, TResult extends Object?>(
    String runId,
    WorkflowRef<TParams, TResult> definition, {
    required Duration pollInterval,
    required Duration? timeout,
  }) async {
    final startedAt = runtime.clock.now();
    while (true) {
      final state = await runtime._store.get(runId);
      if (state == null) {
        return null;
      }
      if (state.isTerminal) {
        return runtime._buildResult(
          state,
          definition.decode,
          timedOut: false,
        );
      }
      if (timeout != null &&
          runtime.clock.now().difference(startedAt) >= timeout) {
        return runtime._buildResult(
          state,
          definition.decode,
          timedOut: true,
        );
      }
      await runtime.executeRun(runId);
      if (pollInterval > Duration.zero) {
        await Future<void>.delayed(pollInterval);
      }
    }
  }
}

Map<String, Object?> _coerceEventPayload(String topic, Object? payload) {
  if (payload is Map<String, Object?>) {
    return Map<String, Object?>.from(payload);
  }
  if (payload is Map) {
    final encoded = <String, Object?>{};
    for (final MapEntry(:key, :value) in payload.entries) {
      if (key is! String) {
        throw ArgumentError.value(
          payload,
          'payload',
          'Workflow event payloads for topic "$topic" must use String keys.',
        );
      }
      encoded[key] = value;
    }
    return encoded;
  }
  throw ArgumentError.value(
    payload,
    'payload',
    'Workflow event payloads for topic "$topic" must encode to '
        'Map<String, Object?>.',
  );
}

class _WorkflowScriptSuspended implements Exception {
  const _WorkflowScriptSuspended();
}

/// Whether [error] is workflow control flow — suspension (sleep, signal
/// waits, step suspension), lease loss, or a journal conflict — that
/// must propagate without failure handling such as compensations. A step
/// ultimately failing (including exhausted step retries) is NOT control
/// flow: it is a genuine failure and compensations should run.
bool isWorkflowControlFlow(Object error) =>
    error is _WorkflowScriptSuspended ||
    error is _WorkflowLeaseLost ||
    error is WorkflowJournalConflict ||
    error is WorkflowSuspensionSignal;

class _WorkflowLeaseLost implements Exception {
  const _WorkflowLeaseLost();
}

enum _ScriptControlType { continueRun, sleep, waitForEvent }

class _ScriptControl {
  const _ScriptControl.sleep(this.delay, this.data)
    : type = _ScriptControlType.sleep,
      topic = null,
      deadline = null;

  const _ScriptControl.waitForEvent(this.topic, this.deadline, this.data)
    : type = _ScriptControlType.waitForEvent,
      delay = null;

  const _ScriptControl.continueRun()
    : type = _ScriptControlType.continueRun,
      delay = null,
      topic = null,
      deadline = null,
      data = null;

  final _ScriptControlType type;
  final Duration? delay;
  final String? topic;
  final DateTime? deadline;
  final Map<String, Object?>? data;
}
