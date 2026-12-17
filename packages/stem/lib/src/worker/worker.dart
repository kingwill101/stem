/// Main worker runtime for task consumption and execution.
///
/// This library provides the [Worker] class, which is the core runtime that
/// consumes tasks from a message broker and executes registered handlers.
///
/// ## Architecture Overview
///
/// ```text
/// ┌─────────────────────────────────────────────────────────┐
/// │                        Worker                           │
/// │  ┌──────────┐  ┌──────────┐  ┌───────────────────────┐  │
/// │  │  Broker  │  │ Registry │  │   Result Backend      │  │
/// │  │(consume) │  │(handlers)│  │  (persist state)      │  │
/// │  └────┬─────┘  └────┬─────┘  └───────────┬───────────┘  │
/// │       │             │                    │              │
/// │       ▼             ▼                    ▼              │
/// │  ┌──────────────────────────────────────────────────┐   │
/// │  │              Task Handler Loop                   │   │
/// │  │  • Rate limiting   • Retry policies              │   │
/// │  │  • Heartbeats      • Lease renewal               │   │
/// │  │  • Middleware      • Revocation                  │   │
/// │  └──────────────────────┬───────────────────────────┘   │
/// │                         │                               │
/// │                         ▼                               │
/// │  ┌──────────────────────────────────────────────────┐   │
/// │  │        WorkerExecutionSupervisor                 │   │
/// │  │  • Inline/isolate mode • Hard limits              │   │
/// │  │  • Pool lifecycle      • Recycling               │   │
/// │  └──────────────────────┬───────────────────────────┘   │
/// │                         │                               │
/// │                         ▼                               │
/// │  ┌──────────────────────────────────────────────────┐   │
/// │  │               TaskIsolatePool                    │   │
/// │  │  ┌────────┐ ┌────────┐ ┌────────┐ ┌────────┐     │   │
/// │  │  │Isolate1│ │Isolate2│ │Isolate3│ │IsolateN│     │   │
/// │  │  └────────┘ └────────┘ └────────┘ └────────┘     │   │
/// │  └──────────────────────────────────────────────────┘   │
/// └─────────────────────────────────────────────────────────┘
/// ```
///
/// ## Key Features
///
/// - **Concurrent Execution**: Tasks run in parallel up to [Worker.concurrency]
/// - **Isolate-Based Execution**: CPU-intensive tasks run in separate isolates
/// - **Rate Limiting**: Per-task rate limits via [RateLimiter]
/// - **Automatic Retries**: Configurable retry policies with backoff
/// - **Task Revocation**: Cancel running or pending tasks
/// - **Observability**: Metrics, tracing, heartbeats, and structured logging
/// - **Graceful Shutdown**: Multiple shutdown modes for different scenarios
///
/// ## Basic Usage
///
/// ```dart
/// // 1. Set up dependencies
/// final broker = RedisBroker();
/// final backend = RedisResultBackend();
///
/// // 2. Create and start worker
/// final worker = Worker(
///   broker: broker,
///   backend: backend,
///   tasks: [ProcessOrderTask()],
///   concurrency: 8,
/// );
///
/// await worker.start();
///
/// // 3. Listen to events (optional)
/// worker.events.listen((event) {
///   print('Task ${event.envelope?.name}: ${event.type}');
/// });
///
/// // 4. Graceful shutdown
/// await worker.shutdown(mode: WorkerShutdownMode.soft);
/// ```
///
/// ## Shutdown Modes
///
/// The worker supports three shutdown modes via [WorkerShutdownMode]:
///
/// | Mode | Behavior |
/// |------|----------|
/// | `warm` | Let in-flight tasks complete, don't accept new work |
/// | `soft` | Request cooperative termination, wait for grace period |
/// | `hard` | Immediately stop all tasks, requeue deliveries |
///
/// ## Task Lifecycle
///
/// 1. **Received**: Task delivered from broker
/// 2. **Validated**: Signature verification (if configured)
/// 3. **Running**: Handler executing, heartbeats active
/// 4. **Completed**: Success, failure, or retry
/// 5. **Acknowledged**: Broker notified
///
/// ## See Also
///
/// - [TaskIsolatePool] for isolate-based execution
/// - [WorkerAutoscaleConfig] for dynamic concurrency scaling
/// - [WorkerLifecycleConfig] for shutdown and recycling configuration
/// - [Stem] for the task enqueuing API
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:contextual/contextual.dart';
import 'package:dartastic_opentelemetry/dartastic_opentelemetry.dart' as dotel;
import 'package:stem/src/control/control_messages.dart';
import 'package:stem/src/control/revoke_store.dart';
import 'package:stem/src/core/chord_metadata.dart';
import 'package:stem/src/core/chord_policy.dart';
import 'package:stem/src/core/clock.dart';
import 'package:stem/src/core/contracts.dart';
import 'package:stem/src/core/encoder_keys.dart';
import 'package:stem/src/core/envelope.dart';
import 'package:stem/src/core/payload_codec.dart';
import 'package:stem/src/core/payload_map.dart';
import 'package:stem/src/core/queue_events.dart';
import 'package:stem/src/core/retry.dart';
import 'package:stem/src/core/stem.dart';
import 'package:stem/src/core/stem_event.dart';
import 'package:stem/src/core/task_invocation.dart';
import 'package:stem/src/core/task_payload_encoder.dart';
import 'package:stem/src/core/task_processor.dart';
import 'package:stem/src/core/unique_task_coordinator.dart';
import 'package:stem/src/observability/config.dart';
import 'package:stem/src/observability/heartbeat.dart';
import 'package:stem/src/observability/heartbeat_transport.dart';
import 'package:stem/src/observability/logging.dart';
import 'package:stem/src/observability/metrics.dart';
import 'package:stem/src/observability/tracing.dart';
import 'package:stem/src/security/signing.dart';
import 'package:stem/src/signals/emitter.dart';
import 'package:stem/src/signals/payloads.dart';
import 'package:stem/src/worker/isolate_pool.dart';
import 'package:stem/src/worker/worker_acknowledgement.dart';
import 'package:stem/src/worker/worker_config.dart';
import 'package:stem/src/worker/worker_consumer_loop.dart';
import 'package:stem/src/worker/worker_delivery_tracker.dart';
import 'package:stem/src/worker/worker_execution_supervisor.dart';
import 'package:stem/src/worker/worker_lease_coordinator.dart';
import 'package:stem/src/worker/worker_operation_scope.dart';
import 'package:stem/src/worker/worker_run.dart';
import 'package:stem/src/workflow/core/workflow_cancellation_policy.dart';
import 'package:stem/src/workflow/core/workflow_event_ref.dart';
import 'package:stem/src/workflow/core/workflow_ref.dart';

const _terminalFailureEnvelopeKey = 'stem.terminalFailureEnvelope';
const _terminalFailureLifecycleKey = 'state';
const _terminalFailureActionKey = 'action';
const _terminalFailurePending = 'pending';
const _terminalFailureEffectsComplete = 'effects-complete';
const _terminalFailureDone = 'done';
const _terminalFailureDeadLetterAction = 'dead-letter';
const _terminalFailureNackAction = 'nack';

/// Shutdown modes for workers.
///
/// Controls how the worker terminates when [Worker.shutdown] is called.
/// Each mode offers different trade-offs between task completion and
/// shutdown speed.
///
/// ## Mode Comparison
///
/// | Mode | In-Flight Tasks | New Tasks | Grace Period |
/// |------|-----------------|-----------|--------------|
/// | [warm] | Complete | Rejected | None |
/// | [soft] | Terminate cooperatively | Rejected | Yes |
/// | [hard] | Cancelled immediately | Rejected | None |
///
/// ## Example
///
/// ```dart
/// // For deployments: let tasks finish but stop accepting new work
/// await worker.shutdown(mode: WorkerShutdownMode.warm);
///
/// // For updates: give tasks time to checkpoint
/// await worker.shutdown(mode: WorkerShutdownMode.soft);
///
/// // For emergencies: stop immediately
/// await worker.shutdown(mode: WorkerShutdownMode.hard);
/// ```
enum WorkerShutdownMode {
  /// Allows in-flight tasks to complete without draining new work.
  ///
  /// The worker stops accepting new deliveries immediately but waits
  /// indefinitely for currently running tasks to finish. Use this for
  /// graceful deployments when tasks are short-lived.
  warm,

  /// Drains the worker before shutting down.
  ///
  /// Requests cooperative termination of running tasks by signaling them
  /// via [TaskContext]. If tasks don't terminate within
  /// [WorkerLifecycleConfig.softGracePeriod], escalates to hard shutdown.
  ///
  /// Tasks can check for termination requests by calling
  /// `context.checkTermination()` periodically.
  soft,

  /// Immediately stops and cancels active work.
  ///
  /// All running tasks are cancelled immediately and their deliveries
  /// are requeued to the broker (if supported). Use this for emergencies
  /// or when tasks are safe to retry from the beginning.
  hard,
}

/// Worker runtime that consumes tasks from a broker and executes handlers.
///
/// The [Worker] is the core runtime component of Stem that:
/// 1. Subscribes to message queues via the [broker]
/// 2. Resolves task handlers from the [registry]
/// 3. Executes tasks with full lifecycle management
/// 4. Persists results to the [backend]
///
/// ## Features
///
/// - **Concurrent Execution**: Process multiple tasks in parallel
/// - **Isolate Support**: Run CPU-intensive tasks in separate isolates
/// - **Rate Limiting**: Enforce per-task rate limits
/// - **Automatic Retries**: Retry failed tasks with configurable policies
/// - **Heartbeats**: Keep-alive signals for long-running tasks
/// - **Graceful Shutdown**: Multiple shutdown modes for different scenarios
///
/// ## Constructor Parameters
///
/// | Parameter | Required | Description |
/// |-----------|----------|-------------|
/// | `broker` | Yes | Message broker for queue operations |
/// | `backend` | Yes | Result persistence backend |
/// | `tasks` | No | Task handlers to register automatically |
/// | `registry` | No | Custom task registry for advanced setups |
/// | `concurrency` | No | Max parallel tasks (default: CPU count) |
/// | `queue` | No | Default queue name (default: 'default') |
/// | `autoscale` | No | Dynamic concurrency scaling config |
/// | `lifecycle` | No | Shutdown and recycling config |
///
/// ## Example
///
/// ```dart
/// final worker = Worker(
///   broker: RedisBroker(),
///   backend: RedisResultBackend(),
///   tasks: [ProcessOrderTask()],
///   concurrency: 8,
///   middleware: [LoggingMiddleware()],
///   autoscale: WorkerAutoscaleConfig(
///     enabled: true,
///     minConcurrency: 2,
///     maxConcurrency: 16,
///   ),
/// );
///
/// await worker.start();
/// // Worker is now consuming tasks...
///
/// // Graceful shutdown
/// await worker.shutdown(mode: WorkerShutdownMode.soft);
/// ```
///
/// ## Event Stream
///
/// Monitor task lifecycle via [events]:
///
/// ```dart
/// worker.events.listen((event) {
///   switch (event.type) {
///     case WorkerEventType.completed:
///       print('Task completed');
///       break;
///     case WorkerEventType.failed:
///       print('Task failed: ${event.error}');
///       break;
///     default:
///       break;
///   }
/// });
/// ```
///
/// ## See Also
///
/// - [Stem] for enqueuing tasks
/// - [TaskHandler] for writing task handlers
/// - [WorkerShutdownMode] for shutdown options
class Worker {
  /// Creates a worker instance.
  ///
  /// ## Required Parameters
  ///
  /// - [broker]: The message broker for consuming and acknowledging tasks.
  ///   Must be connected before calling [start].
  /// - [backend]: Stores task state and results. Used for task status tracking
  ///   and result retrieval by callers.
  ///
  /// ## Optional Parameters
  ///
  /// - [tasks]: Task handlers registered into the worker automatically.
  /// - [registry]: Optional custom registry. When omitted an in-memory registry
  ///   is created and populated from [tasks].
  /// - [enqueuer]: [Stem] instance for spawning child tasks from handlers.
  ///   Created automatically if not provided.
  /// - [workflows]: Optional workflow caller used when task handlers need to
  ///   start or wait for child workflows.
  /// - [workflowEvents]: Optional workflow event emitter used when task
  ///   handlers need to resume waiting workflows by topic or typed event ref.
  /// - [rateLimiter]: Enforces per-task rate limits. Rate limits are defined
  ///   on individual handlers via [TaskOptions.rateLimit].
  /// - [middleware]: List of middleware for intercepting task lifecycle events.
  /// - [revokeStore]: Store for task revocation commands. Enables cancellation
  ///   of running or pending tasks.
  /// - [uniqueTaskCoordinator]: Coordinates task deduplication. Ensures only
  ///   one instance of a unique task runs at a time.
  /// - [retryStrategy]: Strategy for computing retry delays. Defaults to
  ///   [ExponentialJitterRetryStrategy].
  /// - [queue]: Default queue name. Defaults to 'default'.
  /// - [subscription]: Custom routing subscription for multi-queue consumption.
  /// - [consumerName]: Identifier for this worker instance in logs and metrics.
  /// - [concurrency]: Maximum concurrent tasks. Defaults to CPU count.
  /// - [prefetchMultiplier]: Multiplier for broker prefetch count.
  /// - [prefetch]: Override for calculated prefetch count.
  /// - [heartbeatInterval]: Interval for task heartbeats. Defaults to 10s.
  /// - [workerHeartbeatInterval]: Interval for worker-level heartbeats.
  /// - [heartbeatTransport]: Transport for publishing heartbeats.
  /// - [heartbeatNamespace]: Namespace for observability data.
  /// - [autoscale]: Configuration for dynamic concurrency scaling.
  /// - [lifecycle]: Configuration for shutdown and isolate recycling.
  /// - [observability]: Configuration for metrics and tracing.
  /// - [signer]: Payload signer for envelope verification. Invalid signatures
  ///   result in dead-lettering with reason 'signature-invalid'.
  /// - [encoderRegistry]: Custom encoder registry for payload serialization.
  /// - [resultEncoder]: Default encoder for task results.
  /// - [argsEncoder]: Default encoder for task arguments.
  /// - [additionalEncoders]: Additional payload encoders to register.
  Worker({
    required QueueBroker broker,
    required ResultBackend backend,
    Iterable<TaskHandler<Object?>> tasks = const [],
    TaskRegistry? registry,
    Stem? enqueuer,
    WorkflowCaller? workflows,
    WorkflowEventEmitter? workflowEvents,
    RateLimiter? rateLimiter,
    List<Middleware> middleware = const [],
    RevokeStore? revokeStore,
    UniqueTaskCoordinator? uniqueTaskCoordinator,
    RetryStrategy? retryStrategy,
    String queue = 'default',
    RoutingSubscription? subscription,
    String? consumerName,
    int? concurrency,
    int prefetchMultiplier = 2,
    int? prefetch,
    Duration heartbeatInterval = const Duration(seconds: 10),
    Duration? workerHeartbeatInterval,
    HeartbeatTransport? heartbeatTransport,
    String heartbeatNamespace = 'stem',
    WorkerAutoscaleConfig? autoscale,
    WorkerLifecycleConfig? lifecycle,
    ObservabilityConfig? observability,
    PayloadSigner? signer,
    TaskPayloadEncoderRegistry? encoderRegistry,
    TaskPayloadEncoder resultEncoder = const JsonTaskPayloadEncoder(),
    TaskPayloadEncoder argsEncoder = const JsonTaskPayloadEncoder(),
    Iterable<TaskPayloadEncoder> additionalEncoders = const [],
  }) : this._(
         broker: broker,
         enqueuer: enqueuer,
         workflows: workflows,
         workflowEvents: workflowEvents,
         registry: _resolveTaskRegistry(registry, tasks),
         backend: backend,
         rateLimiter: rateLimiter,
         middleware: middleware,
         revokeStore: revokeStore,
         uniqueTaskCoordinator: uniqueTaskCoordinator,
         retryStrategy: retryStrategy,
         queue: queue,
         subscription: subscription,
         consumerName: consumerName,
         concurrency: concurrency,
         prefetchMultiplier: prefetchMultiplier,
         prefetch: prefetch,
         heartbeatInterval: heartbeatInterval,
         workerHeartbeatInterval: workerHeartbeatInterval,
         heartbeatTransport: heartbeatTransport,
         heartbeatNamespace: heartbeatNamespace,
         autoscale: autoscale,
         lifecycle: lifecycle,
         observability: observability,
         signer: signer,
         encoderRegistry: encoderRegistry,
         resultEncoder: resultEncoder,
         argsEncoder: argsEncoder,
         additionalEncoders: additionalEncoders,
       );

  Worker._({
    required this.broker,
    required this.registry,
    required this.backend,
    required Stem? enqueuer,
    this.workflows,
    this.workflowEvents,
    this.rateLimiter,
    this.middleware = const [],
    this.revokeStore,
    this.uniqueTaskCoordinator,
    RetryStrategy? retryStrategy,
    this.queue = 'default',
    RoutingSubscription? subscription,
    this.consumerName,
    int? concurrency,
    int prefetchMultiplier = 2,
    int? prefetch,
    this.heartbeatInterval = const Duration(seconds: 10),
    Duration? workerHeartbeatInterval,
    HeartbeatTransport? heartbeatTransport,
    String heartbeatNamespace = 'stem',
    WorkerAutoscaleConfig? autoscale,
    WorkerLifecycleConfig? lifecycle,
    ObservabilityConfig? observability,
    this.signer,
    TaskPayloadEncoderRegistry? encoderRegistry,
    TaskPayloadEncoder resultEncoder = const JsonTaskPayloadEncoder(),
    TaskPayloadEncoder argsEncoder = const JsonTaskPayloadEncoder(),
    Iterable<TaskPayloadEncoder> additionalEncoders = const [],
  }) : payloadEncoders = ensureTaskPayloadEncoderRegistry(
         encoderRegistry,
         resultEncoder: resultEncoder,
         argsEncoder: argsEncoder,
         additionalEncoders: additionalEncoders,
       ),
       workerHeartbeatInterval =
           observability?.heartbeatInterval ??
           workerHeartbeatInterval ??
           heartbeatInterval,
       heartbeatTransport =
           heartbeatTransport ?? const NoopHeartbeatTransport(),
       namespace = observability?.namespace ?? heartbeatNamespace,
       concurrency = _normalizeConcurrency(concurrency),
       autoscaleConfig = _resolveAutoscaleConfig(
         autoscale,
         _normalizeConcurrency(concurrency),
       ),
       lifecycleConfig = lifecycle ?? const WorkerLifecycleConfig(),
       prefetchMultiplier = math.max(1, prefetchMultiplier),
       prefetch = _calculatePrefetch(
         prefetch,
         _normalizeConcurrency(concurrency),
         math.max(1, prefetchMultiplier),
       ),
       retryStrategy = retryStrategy ?? ExponentialJitterRetryStrategy() {
    observability?.applyMetricExporters();
    observability?.applySignalConfiguration();
    _enqueuer =
        enqueuer ??
        Stem(
          broker: broker,
          registry: registry,
          backend: backend,
          uniqueTaskCoordinator: uniqueTaskCoordinator,
          retryStrategy: retryStrategy,
          middleware: middleware,
          signer: signer,
          encoderRegistry: payloadEncoders,
        );
    _maxConcurrency = this.concurrency;

    final autoscaleMax =
        autoscaleConfig.maxConcurrency != null &&
            autoscaleConfig.maxConcurrency! > 0
        ? math.min(autoscaleConfig.maxConcurrency!, _maxConcurrency)
        : _maxConcurrency;
    if (autoscaleConfig.enabled) {
      _currentConcurrency = math.min(autoscaleMax, _maxConcurrency);
      if (_currentConcurrency < autoscaleConfig.minConcurrency) {
        _currentConcurrency = autoscaleConfig.minConcurrency;
      }
    } else {
      _currentConcurrency = _maxConcurrency;
    }
    _currentConcurrency = math.max(1, _currentConcurrency);
    _recordConcurrencyGauge();

    final resolvedSubscription =
        subscription ?? RoutingSubscription.singleQueue(queue);

    List<String> normalize(List<String> values) {
      final seen = <String>{};
      final result = <String>[];
      for (final value in values) {
        final trimmed = value.trim();
        if (trimmed.isEmpty) continue;
        if (seen.add(trimmed)) {
          result.add(trimmed);
        }
      }
      return result;
    }

    final normalizedQueues = normalize(
      resolvedSubscription.resolveQueues(queue),
    );
    if (normalizedQueues.isEmpty) {
      normalizedQueues.add(queue);
    }
    final normalizedBroadcasts = normalize(
      resolvedSubscription.broadcastChannels,
    );

    this.subscription = resolvedSubscription;
    subscriptionQueues = List.unmodifiable(normalizedQueues);
    subscriptionBroadcasts = List.unmodifiable(normalizedBroadcasts);
    _signals = StemSignalEmitter(defaultSender: _workerIdentifier);
    _consumer = WorkerConsumerLoop(
      broker: broker,
      onCancelError: (error, stack) => _boundedRun?.fail(error, stack),
    );
    _execution = WorkerExecutionSupervisor(
      concurrency: _currentConcurrency,
      lifecycle: lifecycleConfig,
      onRecycle: _handleIsolateRecycle,
      onSpawned: (isolateId) {
        return WorkerOperationScope.run(
          this,
          () => _signals.workerChildLifecycle(
            _workerInfoSnapshot,
            isolateId,
            initializing: true,
          ),
        );
      },
      onDisposed: (isolateId) {
        return WorkerOperationScope.run(
          this,
          () => _signals.workerChildLifecycle(
            _workerInfoSnapshot,
            isolateId,
            initializing: false,
          ),
        );
      },
    );
    _acknowledgements = WorkerAcknowledgementCoordinator(
      broker,
      onFailure: (error, stack) => _boundedRun?.fail(error, stack),
    );
    _leases = WorkerLeaseCoordinator(
      broker: broker,
      onLeaseUpdated: _noteLeaseRenewal,
      onLeaseRenewed: _recordLeaseRenewal,
      onRenewalFailure: _handleLeaseRenewalFailure,
    );
  }

  static TaskRegistry _resolveTaskRegistry(
    TaskRegistry? registry,
    Iterable<TaskHandler<Object?>> tasks,
  ) {
    final resolved = registry ?? InMemoryTaskRegistry();
    tasks.forEach(resolved.register);
    return resolved;
  }

  /// Broker used to consume and acknowledge deliveries.
  final QueueBroker broker;

  /// Coordinates recoverable terminal acknowledgements.
  late final WorkerAcknowledgementCoordinator _acknowledgements;

  /// Coordinates automatic lease renewal for active deliveries.
  late final WorkerLeaseCoordinator _leases;

  /// Supervises inline and isolate-backed task execution.
  late final WorkerExecutionSupervisor _execution;

  /// Owns broker subscription replacement and cancellation.
  late final WorkerConsumerLoop _consumer;

  /// Task registry containing handlers and metadata.
  final TaskRegistry registry;

  /// Result backend used to persist task status.
  final ResultBackend backend;

  /// Optional rate limiter applied to task execution.
  final RateLimiter? rateLimiter;

  /// Middleware chain invoked around task lifecycle hooks.
  final List<Middleware> middleware;

  /// Retry strategy used to compute backoff delays.
  final RetryStrategy retryStrategy;

  /// Default queue name when no subscription is provided.
  final String queue;

  /// Optional consumer name used by the broker.
  final String? consumerName;

  /// Identifier used in worker heartbeats, signals, and control queues.
  String get workerId => _workerIdentifier;

  /// Coordinator used to enforce task uniqueness.
  final UniqueTaskCoordinator? uniqueTaskCoordinator;

  /// Max concurrent tasks for this worker.
  final int concurrency;

  /// Prefetch multiplier used to derive broker prefetch.
  final int prefetchMultiplier;

  /// Prefetch count passed to the broker.
  final int prefetch;

  /// Autoscaling configuration for worker isolates.
  final WorkerAutoscaleConfig autoscaleConfig;

  /// Lifecycle configuration for shutdown and recycling.
  final WorkerLifecycleConfig lifecycleConfig;

  /// Heartbeat interval for in-flight tasks.
  final Duration heartbeatInterval;

  /// Heartbeat interval for the worker itself.
  final Duration workerHeartbeatInterval;

  /// Transport used to publish heartbeat payloads.
  final HeartbeatTransport heartbeatTransport;

  /// Namespace prefix for observability and control messages.
  final String namespace;

  /// Optional payload signer used to verify envelopes.
  final PayloadSigner? signer;

  /// Optional revoke store for task cancellation.
  final RevokeStore? revokeStore;

  /// Registry of payload encoders used by the worker.
  final TaskPayloadEncoderRegistry payloadEncoders;

  /// Enqueuer used by task contexts for spawning new work.
  Stem? _enqueuer;

  /// Workflow caller used by task contexts for child workflow operations.
  /// Active workflow caller used by task handlers, if configured.
  WorkflowCaller? workflows;

  /// Workflow event emitter used by task contexts for workflow resumes.
  WorkflowEventEmitter? workflowEvents;

  // The worker verifies signatures before using these execution primitives.
  // Do not call process() here without configuring its signer as well.
  late final TaskProcessor _processor = TaskProcessor(
    registry: registry,
    retryStrategy: retryStrategy,
    middleware: middleware,
    encoderRegistry: payloadEncoders,
  );

  /// Resolved routing subscription for this worker.
  late final RoutingSubscription subscription;

  /// Resolved queue subscriptions derived from [subscription].
  late final List<String> subscriptionQueues;

  /// Resolved broadcast subscriptions derived from [subscription].
  late final List<String> subscriptionBroadcasts;
  late final StemSignalEmitter _signals;

  /// Returns the queue list to subscribe to, falling back to [queue].
  List<String> get _effectiveQueues =>
      subscriptionQueues.isNotEmpty ? subscriptionQueues : [queue];

  /// Returns broadcast channels this worker should receive.
  List<String> get _broadcastSubscriptions => subscriptionBroadcasts;

  /// Primary queue name resolved from the subscription.
  String get primaryQueue =>
      _effectiveQueues.isNotEmpty ? _effectiveQueues.first : queue;

  final Map<Delivery, Timer> _heartbeatTimers = {};
  final StreamController<WorkerEvent> _events = StreamController.broadcast();
  late final int _maxConcurrency;
  late int _currentConcurrency;
  Timer? _autoscaleTimer;
  bool _autoscaleEvaluating = false;
  DateTime? _lastScaleUp;
  DateTime? _lastScaleDown;
  DateTime? _idleSince;
  Completer<void>? _shutdownCompleter;
  WorkerShutdownMode? _shutdownMode;
  Completer<void>? _drainCompleter;
  StreamSubscription<ProcessSignal>? _sigintSub;
  StreamSubscription<ProcessSignal>? _sigtermSub;
  StreamSubscription<ProcessSignal>? _sigquitSub;

  bool _running = false;
  Future<void>? _startFuture;
  WorkerRunState? _boundedRun;
  Future<void>? _boundedStopSubscriptions;
  final WorkerDeliveryTracker _deliveryTracker = WorkerDeliveryTracker();
  Map<int, WorkerActiveDelivery> get _activeDeliveries =>
      _deliveryTracker.active;
  Map<String, int> get _inflightPerQueue => _deliveryTracker.inflightPerQueue;
  int get _inflight => _deliveryTracker.inflight;
  Timer? _workerHeartbeatTimer;
  DateTime? _lastLeaseRenewal;
  int? _lastQueueDepth;
  final Map<String, RevokeEntry> _revocations = {};
  final Map<String, RevokeEntry> _queuePauses = {};
  final Map<Delivery, dotel.Context> _deliveryTraceContexts = Map.identity();
  int _latestRevocationVersion = 0;
  DateTime? _startedAt;
  int _startedCount = 0;
  int _completedCount = 0;
  int _failedCount = 0;
  static const String _queuePauseTaskPrefix = '__stem.queue.pause__:';

  /// A stream of events emitted during task processing.
  ///
  /// Includes events like task start, completion, failure, and heartbeats.
  Stream<WorkerEvent> get events => _events.stream;

  /// Emits an event while the worker event stream is still open.
  ///
  /// Broker callbacks, timers, and isolate completions can race with
  /// shutdown. Those callbacks must not turn a successful shutdown into an
  /// asynchronous `Bad state: Cannot add new events` error.
  void _emitEvent(WorkerEvent event) {
    if (!_events.isClosed) {
      _events.add(event);
    }
    if (lifecycleConfig.publishLifecycleEvents) {
      _publishLifecycleEvent(event);
    }
  }

  /// Publishes terminal lifecycle events to the broker queue-events
  /// channel (`stem.task.<type>`) for cross-process observers.
  ///
  /// Fire-and-forget by design: publishing must never delay or fail task
  /// execution, so broker errors are swallowed.
  void _publishLifecycleEvent(WorkerEvent event) {
    const publishable = <WorkerEventType>{
      WorkerEventType.completed,
      WorkerEventType.failed,
      WorkerEventType.retried,
      WorkerEventType.revoked,
    };
    final envelope = event.envelope;
    if (envelope == null || !publishable.contains(event.type)) return;
    unawaited(
      QueueEventsProducer(broker: broker)
          .emit(
            envelope.queue,
            'stem.task.${event.type.name}',
            payload: {
              'taskId': envelope.id,
              'task': envelope.name,
              'queue': envelope.queue,
              'type': event.type.name,
              'timestamp': event.timestamp.toUtc().toIso8601String(),
              if (consumerName != null) 'consumer': consumerName,
              if (event.error != null) 'error': event.error.toString(),
            },
          )
          .catchError((Object _) => ''),
    );
  }

  /// Current active concurrency for isolate-backed tasks.
  int get activeConcurrency => _currentConcurrency;

  /// Starts the worker, beginning task consumption and processing.
  ///
  /// Initializes heartbeat loops and subscribes to the queue. Concurrent calls
  /// from external owners share startup. A redundant start from this worker's
  /// active callbacks is a no-op, not a readiness wait. A shut down worker
  /// cannot be restarted.
  Future<void> start() {
    if (_shutdownCompleter != null) {
      return Future.error(StateError('Cannot start a shut down Worker.'));
    }
    if (WorkerOperationScope.isActiveFor(this)) return Future<void>.value();
    if (_boundedRun != null) {
      return Future.error(StateError('Worker is owned by runUntilIdle.'));
    }
    // Publish startup ownership before any synchronous lifecycle hook can
    // reenter start/run/shutdown.
    return _startFuture ??= Future<void>.microtask(_start);
  }

  /// Processes eligible deliveries using the normal worker execution lifecycle,
  /// then permanently shuts down this worker (not its caller-owned stores).
  ///
  /// Requires a fresh worker. Admission stops after [budget] minus
  /// [shutdownReserve], when [cancellation] completes, or after [idleTimeout]
  /// without an active delivery lifecycle. Choose an idle interval longer than
  /// the transport's polling interval and expected latency. Idle does not prove
  /// a queue is globally empty; delayed work requires another invocation.
  ///
  /// Cancellation stops admission, not the handler. Already-admitted work
  /// settles using normal acknowledgement/retry semantics. Shutdown waits for
  /// acknowledgements, postrun hooks, and underlying inline Futures even when a
  /// task timeout has already fired. Neither the budget nor reserve is a hard
  /// deadline: a hung handler or store can prevent completion indefinitely.
  ///
  /// Bounded runs use prefetch one per selected queue and do not start the
  /// long-lived control plane, autoscaler, process signal watchers, or worker
  /// heartbeat publisher. Task leases and task heartbeat behavior are retained.
  /// Deliveries racing with stop are rejected with requeue, never acknowledged
  /// as completed. Transport claims already in flight recover via broker
  /// leases. Broadcast subscriptions are not supported by bounded runs.
  ///
  /// Infrastructure failures are returned as a failed outcome. Invalid
  /// arguments and reuse throw before taking ownership. A concurrent [shutdown]
  /// requests cancellation and joins the same safe drain, even in hard mode.
  Future<WorkerRunOutcome> runUntilIdle({
    required Duration budget,
    Duration shutdownReserve = const Duration(seconds: 5),
    Duration idleTimeout = const Duration(seconds: 1),
    Future<void>? cancellation,
  }) {
    WorkerRunState.validate(budget, shutdownReserve, idleTimeout);
    if (_startFuture != null ||
        _shutdownCompleter != null ||
        _boundedRun != null) {
      throw StateError('runUntilIdle requires a fresh Worker.');
    }
    if (_broadcastSubscriptions.isNotEmpty) {
      throw ArgumentError('runUntilIdle requires task queues, not broadcasts.');
    }
    final run = _boundedRun = WorkerRunState(
      budget: budget,
      shutdownReserve: shutdownReserve,
      idleTimeout: idleTimeout,
      cancellation: cancellation,
    );
    return _runUntilIdle(run);
  }

  Future<WorkerRunOutcome> _runUntilIdle(WorkerRunState run) async {
    // Stop consumption even if an asynchronous worker-ready hook is still
    // running. Subscription installation rechecks admission after its awaits.
    _boundedStopSubscriptions = run.stopped.then((_) async {
      try {
        await _cancelAllSubscriptions();
      } on Object catch (error, stack) {
        run.fail(error, stack);
      }
    });
    try {
      // Observe an already-completed cancellation before opening subscriptions.
      await Future<void>.delayed(Duration.zero);
      if (run.accepting) {
        await (_startFuture = _start());
        run.ready();
      }
      await run.stopped;
    } on Object catch (error, stack) {
      run.fail(error, stack);
    }
    try {
      await shutdown(mode: WorkerShutdownMode.warm);
    } on Object catch (error, stack) {
      run.fail(error, stack);
    }
    return run.finish();
  }

  Future<void> _start() async {
    _running = true;
    _shutdownMode = null;
    _idleSince = null;
    _lastScaleUp = null;
    _lastScaleDown = null;
    _drainCompleter = null;
    _startedAt ??= stemNow().toUtc();
    _startedCount = 0;
    _completedCount = 0;
    _failedCount = 0;
    // Scope awaited startup work, not the subscription registrations below.
    // External events must not inherit an active startup ownership marker.
    await WorkerOperationScope.run(
      this,
      () => _signals.workerInit(_workerInfoSnapshot),
    );
    await WorkerOperationScope.run(this, _initializeRevocations);
    if (_boundedRun == null) _startWorkerHeartbeatLoop();
    _recordInflightGauge();
    _recordConcurrencyGauge();
    if (_boundedRun == null) unawaited(_publishWorkerHeartbeat());
    if (_effectiveQueues.isEmpty) {
      throw StateError('Worker subscription resolved no queues.');
    }
    await _refreshQueueSubscriptions();
    if (_boundedRun == null) {
      _startControlPlane();
      _startAutoscaler();
      _installSignalHandlers();
    }
    await WorkerOperationScope.run(
      this,
      () => _signals.workerReady(_workerInfoSnapshot),
    );
  }

  /// Stops the worker according to [mode], cancelling subscriptions and
  /// resources.
  ///
  /// Warm shutdown drains in-flight tasks before exiting. Soft shutdown
  /// requests cooperative termination and escalates to hard shutdown if
  /// tasks ignore the grace period. Hard shutdown immediately requeues
  /// in-flight deliveries.
  ///
  /// Calling this from the worker's own active task or lifecycle hook returns
  /// a failed Future: joining that operation would deadlock. Signal the bounded
  /// run's caller-owned cancellation Future, or ask an external owner to shut
  /// down after the hook/task returns.
  Future<void> shutdown({
    WorkerShutdownMode mode = WorkerShutdownMode.hard,
  }) {
    if (WorkerOperationScope.isActiveFor(this)) {
      return Future.error(
        StateError(
          'Cannot await Worker.shutdown from its own active operation. '
          'Request cancellation or shut down from the external runtime owner.',
        ),
      );
    }
    final effectiveMode = _boundedRun == null ? mode : WorkerShutdownMode.warm;
    if (_boundedRun != null) {
      _boundedRun!.stop(WorkerRunStopReason.cancelled);
    }
    if (_shutdownCompleter != null) {
      if (effectiveMode == WorkerShutdownMode.hard &&
          (_shutdownMode ?? WorkerShutdownMode.warm) !=
              WorkerShutdownMode.hard) {
        _shutdownMode = WorkerShutdownMode.hard;
        return _forceStopActiveTasks().then(
          (_) => _shutdownCompleter!.future,
        );
      }
      return _shutdownCompleter!.future;
    }

    _shutdownMode = effectiveMode;
    final completer = Completer<void>();
    _shutdownCompleter = completer;
    unawaited(
      WorkerOperationScope.run(this, () => _shutdown(effectiveMode)).then(
        completer.complete,
        onError: completer.completeError,
      ),
    );
    return completer.future;
  }

  Future<void> _shutdown(WorkerShutdownMode mode) async {
    try {
      await _startFuture;
    } on Object {
      // Startup failure belongs to the start/run caller. Still release state.
    }
    _running = false;

    if (_boundedRun != null) {
      await _shutdownBounded();
      return;
    }

    await _signals.workerStopping(_workerInfoSnapshot, reason: mode.name);

    _autoscaleTimer?.cancel();
    _autoscaleTimer = null;
    _workerHeartbeatTimer?.cancel();
    _workerHeartbeatTimer = null;

    await _cancelAllSubscriptions();
    await _stopSignalWatchers();

    var drained = false;
    if (mode == WorkerShutdownMode.hard) {
      await _forceStopActiveTasks();
    } else {
      if (mode == WorkerShutdownMode.soft) {
        _requestTerminationForActiveTasks(reason: mode.name);
      }
      drained = await _awaitDrainWithTimeout(
        mode == WorkerShutdownMode.soft
            ? lifecycleConfig.softGracePeriod
            : null,
      );
      if (!drained) {
        await _forceStopActiveTasks();
      }
    }

    await _disposePool();
    _cancelTimers();
    await heartbeatTransport.close();
    _revocations.clear();
    _queuePauses.clear();
    _latestRevocationVersion = 0;
    _deliveryTracker.clear();
    _idleSince = null;
    _recordConcurrencyGauge();

    if (!_events.isClosed) {
      await _events.close();
    }

    await _signals.workerShutdown(_workerInfoSnapshot, reason: mode.name);
  }

  Future<void> _shutdownBounded() async {
    final run = _boundedRun!;
    Future<void> attempt(Future<void> Function() operation) async {
      try {
        await operation();
      } on Object catch (error, stack) {
        run.fail(error, stack);
      }
    }

    await attempt(
      () => _signals.workerStopping(_workerInfoSnapshot, reason: 'bounded'),
    );
    await _boundedStopSubscriptions;
    await attempt(_cancelAllSubscriptions);
    // Active handler tracking excludes validation and some postrun work.
    // Only the complete callback Future establishes delivery quiescence.
    await _consumer.drain();
    await _execution.drainInline();
    await attempt(_disposePool);
    await attempt(_execution.drainLifecycle);
    _cancelTimers();
    await _leases.drain();
    await attempt(heartbeatTransport.close);
    _revocations.clear();
    _queuePauses.clear();
    _latestRevocationVersion = 0;
    _deliveryTracker.clear();
    _idleSince = null;
    _recordConcurrencyGauge();
    if (!_events.isClosed) await attempt(_events.close);
    await attempt(
      () => _signals.workerShutdown(_workerInfoSnapshot, reason: 'bounded'),
    );
  }

  /// Handles a single broker delivery end-to-end.
  Future<void> _handle(Delivery delivery) async {
    final envelope = delivery.envelope;
    final tracer = StemTracer.instance;
    final parentContext = tracer.extractTraceContext(envelope.headers);
    final traceLinks = tracer.extractTraceLinks(envelope.headers);
    final baseSpanAttributes = _deliverySpanAttributes(envelope);
    final consumeSpanAttributes = <String, Object>{
      ...baseSpanAttributes,
      'stem.span.phase': 'consume',
    };
    final executeSpanAttributes = <String, Object>{
      ...baseSpanAttributes,
      'stem.span.phase': 'execute',
    };

    await tracer.trace(
      'stem.consume',
      () async {
        final consumeContext = tracer.ambientContextOrNull();
        if (consumeContext != null) {
          _deliveryTraceContexts[delivery] = consumeContext;
        }
        // Start lease protection as soon as the delivery enters the worker.
        // Consume middleware, signature verification, status lookups, and
        // rate-limit calls all happen before handler execution and can be
        // slower than a short broker visibility timeout.
        var deliveryTracked = false;
        try {
          _scheduleLeaseRenewal(delivery);
          final handler = registry.resolve(envelope.name);
          final argsEncoder = _resolveArgsEncoder(handler);
          final resultEncoder = _resolveResultEncoder(handler);

          await _runConsumeMiddleware(delivery);

          final groupId = envelope.headers['stem-group-id'];

          if (signer != null) {
            try {
              await signer!.verify(envelope);
            } on SignatureVerificationException catch (error, stack) {
              await _handleSignatureFailure(
                delivery,
                envelope,
                resultEncoder,
                error,
                stack,
                groupId,
              );
              await _releaseUniqueLock(envelope);
              return;
            }
          }

          final priorStatus = await backend.get(envelope.id);
          // Finalization belongs to the persisted failure, not to this
          // redelivery's expiry, revocation, or potentially changed arguments.
          // Signature validation still precedes all recovery callbacks.
          if (priorStatus?.state == TaskState.failed &&
              _hasTerminalFailureRecord(priorStatus!)) {
            await _finalizeTaskFailure(
              priorStatus,
              delivery: delivery,
              resultEncoder: resultEncoder,
            );
            return;
          }

          // Executing a task needs a handler; recovering already-recorded
          // terminal effects does not. Authentication still precedes both.
          if (handler == null) {
            await _deadLetterOrDiscard(delivery, reason: 'unregistered-task');
            await _releaseUniqueLock(envelope);
            return;
          }

          if (_isTaskRevoked(envelope.id)) {
            await _handleRevokedDelivery(
              delivery,
              envelope,
              resultEncoder,
              groupId: groupId,
            );
            await _releaseUniqueLock(envelope);
            return;
          }

          if (_isExpired(envelope)) {
            await _handleExpiredDelivery(delivery, envelope, resultEncoder);
            await _releaseUniqueLock(envelope);
            return;
          }

          if (priorStatus?.state.isTerminal ?? false) {
            // An acknowledgement can be lost after the result is durable. Do
            // not execute a redelivered terminal task a second time.
            await _acknowledgements.tryAcknowledge(
              delivery,
              envelope: envelope,
              phase: 'terminal recovery',
            );
            await _releaseUniqueLock(envelope);
            return;
          }

          if (_deliveryTracker.containsEnvelopeId(envelope.id)) {
            // A short lease or broker retry can deliver the same envelope to
            // this worker while its first delivery is still in progress. The
            // active delivery owns execution; acknowledging this duplicate
            // avoids concurrent side effects without affecting recovery after
            // a process-wide worker failure.
            StemMetrics.instance.increment(
              'stem.tasks.duplicate_suppressed',
              tags: {'task': envelope.name, 'queue': envelope.queue},
            );
            await _acknowledgements.tryAcknowledge(
              delivery,
              envelope: envelope,
              phase: 'active duplicate recovery',
            );
            return;
          }

          final interrupted =
              priorStatus?.state == TaskState.running &&
              priorStatus?.attempt == envelope.attempt;
          final retryInterrupted =
              interrupted &&
              handler.options.recoveryPolicy == TaskRecoveryPolicy.retry;
          if (interrupted) {
            await _signals.taskInterrupted(
              envelope,
              _workerInfoSnapshot,
              priorStatus: priorStatus!,
              policy: handler.options.recoveryPolicy,
            );
          }

          // Recovery classification must precede scheduling deferrals: those
          // write `retried` and would erase the retained interruption evidence.
          // Retry recovery never invokes user code, so pause/rate limits do not
          // apply until its next attempt. Replay still respects those controls.
          if (!retryInterrupted && _isQueuePaused(envelope.queue)) {
            await _handlePausedQueueDelivery(delivery, envelope, resultEncoder);
            return;
          }

          Map<String, Object?> decodedArgs;
          try {
            decodedArgs = retryInterrupted
                ? const <String, Object?>{}
                : _decodeArgs(envelope, argsEncoder);
          } on Object catch (error, stack) {
            await _handlePayloadDecodeFailure(
              delivery,
              envelope,
              resultEncoder,
              error,
              stack,
              groupId,
            );
            await _releaseUniqueLock(envelope);
            return;
          }

          final groupRateSpec = handler.options.groupRateLimit;
          if (!retryInterrupted &&
              rateLimiter != null &&
              groupRateSpec != null) {
            final groupKey = _groupRateLimitKey(handler.options, envelope);
            try {
              final decision = await rateLimiter!.acquire(
                'group:$groupKey',
                tokens: groupRateSpec.tokens,
                interval: groupRateSpec.interval,
                meta: {'task': envelope.name, 'queue': envelope.queue},
              );
              if (!decision.allowed) {
                final backoff =
                    decision.retryAfter ??
                    retryStrategy.nextDelay(
                      envelope.attempt,
                      StateError('group-rate-limit'),
                      StackTrace.current,
                    );
                await _retryDelivery(
                  delivery,
                  envelope,
                  resultEncoder,
                  backoff: backoff,
                  extra: {
                    'rateLimited': true,
                    'groupRateLimited': true,
                    'groupKey': groupKey,
                    'retryAfterMs': backoff.inMilliseconds,
                  },
                );
                return;
              }
            } on Object catch (error, stack) {
              final mode = handler.options.groupRateLimiterFailureMode;
              if (mode == RateLimiterFailureMode.failOpen) {
                StemMetrics.instance.increment(
                  'stem.rate_limiter.degraded',
                  tags: {
                    'task': envelope.name,
                    'queue': envelope.queue,
                    'scope': 'group',
                    'mode': mode.name,
                  },
                );
                stemLogger.warning(
                  'Group rate limiter unavailable; continuing in '
                  'fail-open mode',
                  Context(
                    _logContext({
                      'task': envelope.name,
                      'id': envelope.id,
                      'queue': envelope.queue,
                      'group': groupKey,
                      'error': error.toString(),
                      'stack': stack.toString(),
                    }),
                  ),
                );
              } else {
                final backoff = retryStrategy.nextDelay(
                  envelope.attempt,
                  error,
                  stack,
                );
                await _retryDelivery(
                  delivery,
                  envelope,
                  resultEncoder,
                  backoff: backoff,
                  extra: {
                    'groupRateLimited': true,
                    'groupKey': groupKey,
                    'rateLimiterUnavailable': true,
                    'failureMode': mode.name,
                    'error': error.toString(),
                  },
                );
                return;
              }
            }
          }

          final rateSpec = handler.options.rateLimit;
          if (!retryInterrupted && rateLimiter != null && rateSpec != null) {
            final decision = await rateLimiter!.acquire(
              _rateLimitKey(handler.options, envelope),
              tokens: rateSpec.tokens,
              interval: rateSpec.interval,
              meta: {'task': envelope.name},
            );
            if (!decision.allowed) {
              final backoff =
                  decision.retryAfter ??
                  retryStrategy.nextDelay(
                    envelope.attempt,
                    StateError('rate-limit'),
                    StackTrace.current,
                  );
              await _retryDelivery(
                delivery,
                envelope,
                resultEncoder,
                backoff: backoff,
                extra: {
                  'rateLimited': true,
                  'retryAfterMs': backoff.inMilliseconds,
                },
              );
              return;
            }
          }

          _trackDelivery(delivery);
          deliveryTracked = true;

          await _signals.taskReceived(envelope, _workerInfoSnapshot);

          stemLogger.debug(
            'Task {task} started',
            Context(_deliveryLogContext(envelope)),
          );
          StemMetrics.instance.increment(
            'stem.tasks.started',
            tags: {'task': envelope.name, 'queue': envelope.queue},
          );
          final queueWait = stemNow().toUtc().difference(envelope.enqueuedAt);
          if (!queueWait.isNegative) {
            StemMetrics.instance.recordDuration(
              // The envelope timestamp predates scheduled/retry deliveries,
              // so this is task age rather than broker-only queue wait.
              'stem.task.age',
              queueWait,
              tags: {'task': envelope.name, 'queue': envelope.queue},
            );
          }
          _startedCount += 1;

          String? startedAtIso;
          final startedAt = stemNow().toUtc();
          final runningMeta = _statusMeta(
            envelope,
            resultEncoder,
            extra: {
              'queue': envelope.queue,
              'worker': consumerName,
              'startedAt': (startedAtIso = startedAt.toIso8601String()),
            },
          );
          await backend.set(
            envelope.id,
            TaskState.running,
            attempt: envelope.attempt,
            meta: runningMeta,
          );

          final cancellation = TaskCancellationToken(
            isCancelled: () => _revocationFor(envelope.id)?.terminate ?? false,
          );

          void checkTermination() {
            try {
              _enforceTerminationIfRequested(envelope.id);
            } on TaskRevokedException {
              cancellation.cancel();
              rethrow;
            }
          }

          final context = TaskContext(
            id: envelope.id,
            args: envelope.args,
            attempt: envelope.attempt,
            headers: envelope.headers,
            meta: envelope.meta,
            heartbeat: () {
              checkTermination();
              _sendHeartbeat(envelope.id);
            },
            extendLease: (duration) async {
              checkTermination();
              await broker.extendLease(delivery, duration);
              _recordLeaseRenewal(delivery);
              _restartLeaseTimer(delivery, duration);
              _noteLeaseRenewal(delivery);
            },
            progress: (progress, {data}) async {
              checkTermination();
              _reportProgress(envelope, progress, data: data);
            },
            cancellation: cancellation,
            enqueuer: _enqueuer,
            workflows: workflows,
            workflowEvents: workflowEvents,
          );

          await _signals.taskPrerun(envelope, _workerInfoSnapshot, context);

          Timer? heartbeatTimer;
          Timer? softTimer;

          dynamic result;
          var completionState = TaskState.running;
          var terminalWriteOwned = false;
          var failureLinksFinalized = false;

          try {
            checkTermination();
            if (retryInterrupted) {
              throw TaskInterruptedException(
                taskId: envelope.id,
                attempt: envelope.attempt,
              );
            }
            heartbeatTimer = _startHeartbeat(delivery);
            softTimer = _scheduleSoftLimit(envelope, handler.options);

            result = await tracer.trace(
              'stem.execute.${envelope.name}',
              () => _processor.invoke(
                context,
                () => _executeWithHardLimit(
                  handler,
                  context,
                  envelope,
                  decodedArgs,
                ),
              ),
              attributes: executeSpanAttributes,
            );

            _heartbeatTimers.remove(delivery)?.cancel();

            final ignoreResult = _shouldIgnoreResult(envelope);
            final persistedResult = ignoreResult ? null : result;
            final successMeta = _statusMeta(
              envelope,
              resultEncoder,
              extra: {
                'queue': envelope.queue,
                'worker': consumerName,
                'completedAt': stemNow().toIso8601String(),
                'startedAt': startedAtIso,
              },
            );
            final successStatus = TaskStatus(
              id: envelope.id,
              state: TaskState.succeeded,
              payload: persistedResult,
              attempt: envelope.attempt,
              meta: successMeta,
            );
            final terminal = await _writeTerminalStatus(successStatus);
            completionState = terminal.status.state;
            terminalWriteOwned = terminal.applied;
            GroupStatus? groupStatus;
            if (terminal.applied) {
              if (groupId != null) {
                groupStatus = await backend.addGroupResult(
                  groupId,
                  successStatus,
                );
              }
              StemMetrics.instance.increment(
                'stem.tasks.succeeded',
                tags: {'task': envelope.name, 'queue': envelope.queue},
              );
              _completedCount += 1;
              stemLogger.debug(
                'Task {task} succeeded',
                Context(_deliveryLogContext(envelope)),
              );
              _emitEvent(
                WorkerEvent(
                  type: WorkerEventType.completed,
                  envelope: envelope,
                ),
              );
              await _signals.taskSucceeded(
                envelope,
                _workerInfoSnapshot,
                result: result,
              );
              if (groupStatus != null) {
                await _maybeDispatchChord(groupStatus);
              }
            }
            // Persisting success before acknowledgement makes an uncertain
            // acknowledgement safe to recover as an at-least-once duplicate.
            // A later delivery can observe the terminal result and avoid
            // executing the handler again.
            await _acknowledgements.tryAcknowledge(
              delivery,
              envelope: envelope,
              phase: 'terminal success',
            );
          } on TaskCancellationException catch (_) {
            _heartbeatTimers.remove(delivery)?.cancel();
            final completion = await _handleRevokedDelivery(
              delivery,
              envelope,
              resultEncoder,
              groupId: groupId,
            );
            completionState = completion.state;
            terminalWriteOwned = completion.terminalWriteOwned;
          } on TaskRevokedException catch (_) {
            _heartbeatTimers.remove(delivery)?.cancel();
            final completion = await _handleRevokedDelivery(
              delivery,
              envelope,
              resultEncoder,
              groupId: groupId,
            );
            completionState = completion.state;
            terminalWriteOwned = completion.terminalWriteOwned;
          } on TaskRetryRequest catch (request) {
            _heartbeatTimers.remove(delivery)?.cancel();
            final completion = await _handleRetryRequest(
              handler,
              delivery,
              envelope,
              resultEncoder,
              request,
              groupId,
              context,
            );
            completionState = completion.state;
            terminalWriteOwned = completion.terminalWriteOwned;
            failureLinksFinalized =
                terminalWriteOwned && completionState == TaskState.failed;
          } on Object catch (error, stack) {
            await _notifyErrorMiddleware(context, error, stack);
            _heartbeatTimers.remove(delivery)?.cancel();
            final completion = await _handleFailure(
              handler,
              delivery,
              envelope,
              resultEncoder,
              error,
              stack,
              groupId,
              startedAtIso,
              context,
            );
            completionState = completion.state;
            terminalWriteOwned = completion.terminalWriteOwned;
            failureLinksFinalized =
                terminalWriteOwned && completionState == TaskState.failed;
          } finally {
            if (terminalWriteOwned && completionState == TaskState.succeeded) {
              await _dispatchLinkedTasks(envelope, onSuccess: true);
            } else if (terminalWriteOwned &&
                completionState == TaskState.failed &&
                !failureLinksFinalized) {
              await _dispatchLinkedTasks(envelope, onSuccess: false);
            }
            heartbeatTimer?.cancel();
            softTimer?.cancel();
            final completed = _releaseDelivery(delivery);
            if (completed != null) {
              final duration = stemNow().toUtc().difference(
                completed.startedAt,
              );
              StemMetrics.instance.recordDuration(
                'stem.task.duration',
                duration,
                tags: {'task': envelope.name, 'queue': envelope.queue},
              );
            }
            await _signals.taskPostrun(
              envelope,
              _workerInfoSnapshot,
              context,
              result: result,
              state: completionState,
            );
            if (terminalWriteOwned && _isTerminalState(completionState)) {
              await _releaseUniqueLock(envelope);
            }
            // Keep the broker lease alive through terminal result persistence,
            // group/chord bookkeeping, retry or dead-letter publication, linked
            // task dispatch, acknowledgement, postrun hooks, and unique-lock
            // release. Those operations can outlive the handler itself and
            // must not create a duplicate delivery by allowing the lease to
            // expire before the lifecycle is complete.
            _cancelLeaseTimer(delivery);
            if (deliveryTracked) {
              // The normal lifecycle finally releases this entry. Keep the
              // outer guard for failures in prerun/status setup before that
              // inner finally is entered.
              _releaseDelivery(delivery);
            }
          }
        } finally {
          // Early exits before handler execution use the same lease cleanup as
          // normal terminal handling. The inner lifecycle finally also
          // cancels this timer after acknowledgement and task postrun hooks.
          _cancelLeaseTimer(delivery);
          _deliveryTraceContexts.remove(delivery);
        }
      },
      context: parentContext,
      links: traceLinks,
      spanKind: dotel.SpanKind.consumer,
      attributes: consumeSpanAttributes,
    );
  }

  /// Executes the consume middleware chain for a delivery before task handling.
  ///
  /// ## Implementation Details
  ///
  /// Uses a recursive chain pattern where each middleware calls the `next`
  /// function to invoke the next middleware in sequence. The chain starts
  /// at index 0 and progresses through [middleware] until all have executed.
  ///
  /// ```dart
  /// middleware[0].onConsume(delivery, () =>
  ///   middleware[1].onConsume(delivery, () =>
  ///     middleware[2].onConsume(delivery, () => done)
  ///   )
  /// )
  /// ```
  ///
  /// If a middleware throws, the error propagates up and subsequent
  /// middleware are not executed.
  ///
  /// ## Data Flow
  ///
  /// 1. Called after delivery received, before handler resolution
  /// 2. Middleware can inspect/modify delivery headers and metadata
  /// 3. Middleware can short-circuit by not calling `next()`
  ///
  /// See also:
  /// - [TaskProcessor.invoke] for handler execution middleware
  /// - `_notifyErrorMiddleware` for error notification
  Future<void> _runConsumeMiddleware(Delivery delivery) async {
    Future<void> run(int index) async {
      if (index >= middleware.length) return;
      await middleware[index].onConsume(delivery, () => run(index + 1));
    }

    await run(0);
  }

  /// Notifies all middleware about an error raised during task processing.
  ///
  /// ## Implementation Details
  ///
  /// Unlike [_runConsumeMiddleware], this iterates through ALL middleware
  /// sequentially without a chain pattern. Each middleware's `onError` method
  /// is awaited before the next, ensuring error handlers run in order.
  ///
  /// Errors thrown by middleware error handlers are NOT caught here - they
  /// will propagate to the caller, potentially affecting task state.
  ///
  /// ## When Called
  ///
  /// - After catching an exception from the task handler
  /// - Before determining retry behavior
  /// - Allows middleware to log, transform, or suppress errors
  ///
  /// ## Parameters
  ///
  /// - [context]: The task context with id, attempt, headers, meta
  /// - [error]: The caught exception object
  /// - [stack]: The stack trace captured at the error site
  Future<void> _notifyErrorMiddleware(
    TaskContext context,
    Object error,
    StackTrace stack,
  ) async {
    for (final m in middleware) {
      await m.onError(context, error, stack);
    }
  }

  /// Runs the handler with a hard time limit if configured.
  Future<dynamic> _executeWithHardLimit(
    TaskHandler<Object?> handler,
    TaskContext context,
    Envelope envelope,
    Map<String, Object?> args,
  ) {
    final hard = _resolveHardTimeLimit(envelope, handler.options);
    return _execution.execute(
      handler: handler,
      context: context,
      envelope: envelope,
      args: args,
      controlHandler: _controlHandler(context),
      hardTimeout: hard,
    );
  }

  /// Schedules a soft timeout warning timer for a task.
  ///
  /// If [options] or [envelope] metadata specify a soft time limit, creates
  /// a timer that fires a [WorkerEventType.timeout] event when exceeded.
  /// Unlike hard limits, soft timeouts don't terminate the task but allow
  /// handlers to checkpoint their work.
  ///
  /// Returns `null` if no soft limit is configured.
  ///
  /// See also:
  /// - [_resolveHardTimeLimit] for hard timeout behavior
  /// - [TaskOptions.softTimeLimit] for per-handler configuration
  Timer? _scheduleSoftLimit(Envelope envelope, TaskOptions options) {
    final soft = _resolveSoftTimeLimit(envelope, options);
    if (soft == null) return null;
    return Timer(soft, () {
      _emitEvent(
        WorkerEvent(
          type: WorkerEventType.timeout,
          envelope: envelope,
          data: {'level': 'soft'},
        ),
      );
    });
  }

  /// Starts a periodic heartbeat timer for a running task.
  ///
  /// Heartbeats are emitted at [heartbeatInterval] intervals and serve as:
  /// - Keep-alive signals to monitoring systems
  /// - Progress indicators for long-running tasks
  ///
  /// Broker lease renewal is handled by [WorkerLeaseCoordinator]. A heartbeat
  /// is an observability signal; task code should call `extendLease` when it
  /// needs an explicit lease extension.
  ///
  /// The timer is stored in [_heartbeatTimers] by delivery identity and
  /// cancelled when that delivery completes or is revoked.
  ///
  /// Returns `null` if heartbeat interval is zero or negative.
  Timer? _startHeartbeat(Delivery delivery) {
    if (heartbeatInterval <= Duration.zero) return null;
    final timer = Timer.periodic(
      heartbeatInterval,
      (_) => _sendHeartbeat(delivery.envelope.id),
    );
    _heartbeatTimers[delivery]?.cancel();
    _heartbeatTimers[delivery] = timer;
    return timer;
  }

  /// Schedules automatic lease/visibility renewal as soon as a delivery is
  /// accepted by the worker, including consume middleware and pre-execution
  /// validation.
  ///
  /// ## Implementation Details
  ///
  /// Brokers like SQS grant a "visibility timeout" for each message. If
  /// not acknowledged or renewed within this window, the message becomes
  /// visible to other consumers. This method prevents that for long-running
  /// tasks.
  ///
  /// ## Algorithm
  ///
  /// 1. Get the lease expiration time from `delivery.leaseExpiresAt`
  /// 2. Calculate remaining time: `expiresAt - now`
  /// 3. Set renewal interval to half the remaining time, capped at 30s
  /// 4. Start a periodic timer that calls `broker.extendLease`
  ///
  /// The "half remaining" strategy ensures we renew well before expiration
  /// while not hammering the broker with too-frequent requests.
  ///
  /// ## Edge Cases
  ///
  /// - If `leaseExpiresAt` is null: broker doesn't support leases, skip
  /// - If remaining time <= 0: lease already expired, skip
  /// - Minimum interval: 1 second for ordinary leases; short leases use the
  ///   shorter deadline-safe interval instead of being delayed past expiry
  /// - Maximum interval: 30 seconds (ensures timely renewal)
  ///
  /// ## State Changes
  ///
  /// - Adds a renewal timer keyed by the delivery identity
  /// - Updates `_lastLeaseRenewal` via `_noteLeaseRenewal`
  void _scheduleLeaseRenewal(Delivery delivery) {
    _leases.schedule(delivery);
  }

  /// Restarts the lease timer after a successful manual renewal.
  ///
  /// ## Implementation Details
  ///
  /// Called when task code explicitly extends its lease via
  /// [TaskContext.extendLease]. The new timer interval is calculated as
  /// half the granted [duration], capped at 30 seconds. Short explicit
  /// extensions use the shorter interval so the configured minimum cannot
  /// delay renewal past the new deadline.
  ///
  /// This differs from [_scheduleLeaseRenewal] in that:
  /// - It uses a provided duration rather than calculating from expiry time
  /// - It's triggered by explicit user action, not automatic scheduling
  ///
  /// ## Side Effects
  ///
  /// - Cancels existing lease timer for this delivery
  /// - Creates new timer with recalculated interval
  /// - Updates [_lastLeaseRenewal] timestamp
  void _restartLeaseTimer(Delivery delivery, Duration duration) {
    _leases.restart(delivery, duration);
  }

  /// Cancels and removes the lease renewal timer for a delivery.
  ///
  /// ## Implementation Details
  ///
  /// Called after the delivery's terminal handling is complete, including
  /// result persistence, group/chord bookkeeping, retry or dead-letter
  /// publication, linked-task dispatch, and acknowledgement. It is also
  /// called when a delivery is revoked or the worker is shutting down.
  ///
  /// Uses [Map.remove] with null-safe chaining to atomically remove
  /// and cancel in one operation. If no timer exists for the receipt,
  /// this is a no-op.
  ///
  /// ## Parameters
  ///
  /// - [delivery]: The broker delivery whose timer should be cancelled.
  void _cancelLeaseTimer(Delivery delivery) {
    _leases.cancel(delivery);
  }

  /// Records a failed lease renewal without escaping the timer callback.
  void _handleLeaseRenewalFailure(
    Delivery delivery,
    Object error,
    StackTrace stackTrace,
  ) {
    final consumeContext = _deliveryTraceContexts[delivery];
    if (consumeContext != null) {
      StemTracer.instance.addEvent(
        'stem.lease.renewal_failed',
        context: consumeContext,
        attributes: {
          'stem.task': delivery.envelope.name,
          'stem.queue': delivery.envelope.queue,
          'stem.task.attempt': delivery.envelope.attempt,
          'stem.error.type': error.runtimeType.toString(),
        },
      );
    }
    _boundedRun?.fail(error, stackTrace);
    StemMetrics.instance.increment(
      'stem.lease.renewal_failed',
      tags: {'task': delivery.envelope.name, 'queue': delivery.envelope.queue},
    );
    stemLogger.warning(
      'Task lease renewal failed',
      Context(
        _logContext({
          'task': delivery.envelope.name,
          'id': delivery.envelope.id,
          'queue': delivery.envelope.queue,
          'receipt': delivery.receipt,
          'error': error.toString(),
          'stack': stackTrace.toString(),
        }),
      ),
    );
  }

  /// Records the timestamp of the most recent lease renewal.
  ///
  /// ## Implementation Details
  ///
  /// Updates two locations with the current UTC timestamp:
  ///
  /// 1. **Worker-level**: [_lastLeaseRenewal] - used in worker heartbeats
  ///    to show when any task last renewed its lease
  ///
  /// 2. **Per-delivery**: [WorkerActiveDelivery.lastLeaseRenewal] - used for
  ///    per-task observability and debugging stalled tasks
  ///
  /// This is called after every successful lease extension, both automatic
  /// (from the lease coordinator) and manual (from [TaskContext.extendLease]).
  ///
  /// ## Difference from [_recordLeaseRenewal]
  ///
  /// - This method: updates timestamps for observability
  /// - [_recordLeaseRenewal]: emits metrics to the metrics backend
  void _noteLeaseRenewal(Delivery delivery) {
    final now = stemNow().toUtc();
    _lastLeaseRenewal = now;
    final active = _deliveryTracker.forDelivery(delivery);
    if (active != null) {
      active.lastLeaseRenewal = now;
    }
  }

  /// Releases the unique task lock after processing completes.
  ///
  /// ## Implementation Details
  ///
  /// Unique tasks use distributed locks to ensure only one instance
  /// runs at a time. This method releases the lock so another task
  /// with the same unique key can execute.
  ///
  /// ## Lock Identification
  ///
  /// Locks are identified by two metadata values from the envelope:
  /// - `UniqueTaskMetadata.key`: The unique key (e.g., `report:daily`)
  /// - `UniqueTaskMetadata.owner`: The lock owner ID (prevents stealing)
  ///
  /// If either value is missing or not a string, the method silently returns
  /// (task wasn't unique-constrained).
  ///
  /// ## Release Behavior
  ///
  /// The [UniqueTaskCoordinator.release] method compares the owner ID to
  /// ensure only the rightful lock holder can release. If the lock was
  /// already released (expired, stolen, or duplicate call), `release`
  /// returns `false` and we log at debug level.
  ///
  /// ## Error Handling
  ///
  /// Errors from the coordinator (e.g., network issues) are caught and
  /// logged at warning level. We don't rethrow because lock release is
  /// best-effort - the lock will eventually expire anyway.
  ///
  /// ## When Called
  ///
  /// Called at the end of task processing for all terminal states:
  /// - SUCCESS: Task completed normally
  /// - FAILURE: Task exhausted retries
  /// - REVOKED: Task was cancelled
  Future<void> _releaseUniqueLock(Envelope envelope) async {
    final coordinator = uniqueTaskCoordinator;
    if (coordinator == null) return;
    final uniqueKey = envelope.meta[UniqueTaskMetadata.key];
    final owner = envelope.meta[UniqueTaskMetadata.owner];
    if (uniqueKey is! String || owner is! String) return;
    try {
      final released = await coordinator.release(uniqueKey, owner);
      if (!released) {
        stemLogger.debug(
          'Unique lock already released or expired',
          Context(
            _logContext({
              'task': envelope.name,
              'id': envelope.id,
              'unique': uniqueKey,
            }),
          ),
        );
      }
    } on Object catch (error, stack) {
      stemLogger.warning(
        'Failed to release unique task lock',
        Context(
          _logContext({
            'task': envelope.name,
            'id': envelope.id,
            'unique': uniqueKey,
            'error': error.toString(),
            'stack': stack.toString(),
          }),
        ),
      );
    }
  }

  /// Dispatches chord callbacks once all group member tasks complete.
  ///
  /// ## What is a Chord?
  ///
  /// A chord is a group of tasks that must ALL complete successfully
  /// before a callback task runs with the aggregated results.
  ///
  /// ## Implementation Details
  ///
  /// 1. Check if group is complete (all member tasks finished)
  /// 2. Verify all members succeeded (chords don't fire on partial failure)
  /// 3. Extract callback envelope from group metadata
  /// 4. Build results payload as ordered list of member results
  /// 5. Enqueue callback task with results as arguments
  ///
  /// ## Callback Envelope Format
  ///
  /// The callback definition is stored in
  /// `status.meta[ChordMetadata.callbackEnvelope]`:
  /// ```json
  /// {
  ///   "name": "process_results",
  ///   "id": "optional-custom-id",
  ///   "args": {"extra": "args"},
  ///   "headers": {},
  ///   "meta": {}
  /// }
  /// ```
  ///
  /// ## Error Handling
  ///
  /// Errors during callback dispatch are logged but don't affect the
  /// original task's status. The increment of 'stem.chords.dispatch_failed'
  /// helps monitor callback failures.
  ///
  /// ## Metrics
  ///
  /// - `stem.chords.dispatched`: Successful callback enqueue
  /// - `stem.chords.dispatch_failed`: Failed callback enqueue
  Future<void> _maybeDispatchChord(GroupStatus status) async {
    final policy = ChordPolicy.fromJson(status.meta[ChordMetadata.policy]);
    if (!policy.shouldDispatch(status)) return;

    final callbackData = status.meta[ChordMetadata.callbackEnvelope];
    if (callbackData is! Map) {
      return;
    }

    final resultsPayload = status.results.values
        .map(
          (result) =>
              result.state == TaskState.succeeded ? result.payload : null,
        )
        .toList();
    final failurePayload = status.results.values
        .where(
          (result) =>
              result.state == TaskState.failed ||
              result.state == TaskState.cancelled,
        )
        .map(
          (result) => {
            'taskId': result.id,
            'state': result.state.name,
            if (result.error != null) 'error': result.error!.toJson(),
          },
        )
        .toList(growable: false);
    final dispatchedAt = stemNow().toUtc();
    final callbackTaskId =
        (callbackData['id'] as String?) ?? generateEnvelopeId();

    final claimed = await backend.claimChord(
      status.id,
      callbackTaskId: callbackTaskId,
      dispatchedAt: dispatchedAt,
    );
    if (!claimed) {
      return;
    }

    try {
      var callbackEnvelope = Envelope.fromJson(
        callbackData.cast<String, Object?>(),
      );
      callbackEnvelope = callbackEnvelope.copyWith(
        id: callbackTaskId,
        headers: {...callbackEnvelope.headers, 'stem-chord-id': status.id},
        meta: {
          ...callbackEnvelope.meta,
          'chordId': status.id,
          'chordResults': resultsPayload,
          ChordMetadata.policy: policy.toJson(),
          if (failurePayload.isNotEmpty) ChordMetadata.failures: failurePayload,
        },
      );

      if (signer != null && signer!.config.canSign) {
        callbackEnvelope = await signer!.sign(callbackEnvelope);
      } else if (signer != null && !signer!.config.canSign) {
        stemLogger.warning(
          'Chord callback signing skipped due to incomplete signing config',
          Context(
            _logContext({
              'chord': status.id,
              'callback': callbackEnvelope.name,
            }),
          ),
        );
      }

      await broker.publish(callbackEnvelope);
      final callbackHandler = registry.resolve(callbackEnvelope.name);
      final callbackResultEncoder = _resolveResultEncoder(callbackHandler);
      final callbackMeta = _withResultEncoderMeta({
        ...callbackEnvelope.meta,
        'queue': callbackEnvelope.queue,
        'chordId': status.id,
        'dispatchedAt': dispatchedAt.toIso8601String(),
      }, callbackResultEncoder);
      await backend.set(
        callbackEnvelope.id,
        TaskState.queued,
        attempt: callbackEnvelope.attempt,
        meta: callbackMeta,
      );
      StemMetrics.instance.increment(
        'stem.chords.dispatched',
        tags: {'callback': callbackEnvelope.name},
      );
      stemLogger.info(
        'Chord {chord} dispatched callback {task}',
        Context(
          _logContext({
            'chord': status.id,
            'callback': callbackEnvelope.name,
            'taskId': callbackEnvelope.id,
          }),
        ),
      );
    } on Object catch (error, stack) {
      StemMetrics.instance.increment(
        'stem.chords.dispatch_failed',
        tags: {'chord': status.id},
      );
      stemLogger.warning(
        'Failed to dispatch chord callback',
        Context(
          _logContext({
            'chord': status.id,
            'error': error.toString(),
            'stack': stack.toString(),
          }),
        ),
      );
    }
  }

  /// Enqueues linked tasks for chains or chord callbacks.
  Future<void> _dispatchLinkedTasks(
    Envelope envelope, {
    required bool onSuccess,
    bool propagateErrors = false,
  }) async {
    final key = onSuccess ? 'stem.link' : 'stem.linkError';
    final raw = envelope.meta[key];
    if (raw is! List) return;

    for (final entry in raw) {
      if (entry is! Map) continue;
      final data = entry.cast<String, Object?>();
      final name = data['name'];
      if (name is! String || name.trim().isEmpty) continue;
      final args = _castObjectMap(data['args']);
      final headers = _castStringMap(data['headers']);
      final meta = _castObjectMap(data['meta']);
      final options = _decodeTaskOptions(data['options']);
      final enqueueOptions = _decodeTaskEnqueueOptions(data['enqueueOptions']);
      final notBefore = _parseDateTime(data['notBefore']);

      final mergedHeaders = Map<String, String>.from(envelope.headers)
        ..addAll(headers);

      final mergedMeta = Map<String, Object?>.from(envelope.meta)
        ..remove('stem.link')
        ..remove('stem.linkError')
        ..addAll(meta);

      if (enqueueOptions?.addToParent ?? true) {
        mergedMeta['stem.parentTaskId'] = envelope.id;
        mergedMeta['stem.parentAttempt'] = envelope.attempt;
        final root = envelope.meta['stem.rootTaskId'];
        mergedMeta['stem.rootTaskId'] = root is String && root.isNotEmpty
            ? root
            : envelope.id;
      }

      try {
        final enqueuer = _enqueuer;
        if (enqueuer == null) {
          if (propagateErrors) {
            throw StateError(
              'Cannot finalize linked tasks without an enqueuer.',
            );
          }
          stemLogger.warning(
            'Skipping linked task enqueue; no enqueuer configured.',
            Context(_logContext({'task': name})),
          );
          continue;
        }
        await enqueuer.enqueue(
          name,
          args: args,
          headers: mergedHeaders,
          options: options,
          notBefore: notBefore,
          meta: mergedMeta,
          enqueueOptions: enqueueOptions,
        );
      } on Object catch (error, stack) {
        stemLogger.warning(
          'Failed to dispatch linked task',
          Context(
            _logContext({
              'task': envelope.name,
              'id': envelope.id,
              'linkedTask': name,
              'error': error.toString(),
              'stack': stack.toString(),
            }),
          ),
        );
        if (propagateErrors) rethrow;
      }
    }
  }

  /// Decodes [TaskOptions] from envelope metadata.
  ///
  /// ## Implementation Details
  ///
  /// Handles three input types:
  /// 1. **TaskOptions instance**: Returns as-is (already decoded)
  /// 2. **Map**: Deserializes via [TaskOptions.fromJson]
  /// 3. **null/other**: Returns empty [TaskOptions]
  ///
  /// This flexibility allows linked tasks to pass options as either
  /// pre-constructed objects or serialized JSON from the envelope.
  ///
  /// ## Usage
  ///
  /// Called when processing linked task metadata in [_dispatchLinkedTasks]
  /// to extract handler configuration like retries, timeouts, and rate limits.
  TaskOptions _decodeTaskOptions(Object? value) {
    if (value is TaskOptions) return value;
    if (value is Map) {
      return TaskOptions.fromJson(value.cast<String, Object?>());
    }
    return const TaskOptions();
  }

  /// Decodes [TaskEnqueueOptions] from envelope metadata.
  ///
  /// ## Implementation Details
  ///
  /// Similar to [_decodeTaskOptions] but returns `null` instead of
  /// empty defaults when no valid input is provided. This allows
  /// distinguishing between "use defaults" and "explicitly configured".
  ///
  /// Handles:
  /// - **TaskEnqueueOptions instance**: Returns as-is
  /// - **Map**: Deserializes via [TaskEnqueueOptions.fromJson]
  /// - **null/other**: Returns null (use system defaults)
  ///
  /// ## EnqueueOptions vs TaskOptions
  ///
  /// - **TaskOptions**: Handler-level config (retries, timeouts, rate limits)
  /// - **TaskEnqueueOptions**: Enqueue-level config (queue routing, priority)
  TaskEnqueueOptions? _decodeTaskEnqueueOptions(Object? value) {
    if (value is TaskEnqueueOptions) return value;
    if (value is Map) {
      return TaskEnqueueOptions.fromJson(value.cast<String, Object?>());
    }
    return null;
  }

  /// Parses a [DateTime] from various input formats.
  ///
  /// Accepts:
  /// - `null` → returns `null`
  /// - [DateTime] instance → returns as-is
  /// - [String] → parses using [DateTime.tryParse] (ISO-8601 format)
  /// - Other types → converts to string and attempts parse
  ///
  /// Used internally to parse timestamps from envelope metadata.
  DateTime? _parseDateTime(Object? value) {
    if (value == null) return null;
    if (value is DateTime) return value;
    return DateTime.tryParse(value.toString());
  }

  /// Checks if a task state represents a terminal (final) condition.
  ///
  /// ## Terminal States
  ///
  /// Terminal states are end-of-lifecycle states where no further
  /// processing will occur:
  ///
  /// - [TaskState.succeeded]: Task completed successfully
  /// - [TaskState.failed]: Task exhausted all retry attempts
  /// - [TaskState.cancelled]: Task was revoked before/during execution
  ///
  /// ## Non-Terminal States
  ///
  /// - `TaskState.pending`: Not yet started
  /// - `TaskState.running`: Currently executing
  /// - `TaskState.retried`: Scheduled for retry
  ///
  /// ## Usage
  ///
  /// Used to determine if unique locks should be released and if
  /// linked tasks should be dispatched at the end of processing.
  bool _isTerminalState(TaskState state) {
    return state == TaskState.succeeded ||
        state == TaskState.failed ||
        state == TaskState.cancelled;
  }

  /// Dead-letters envelopes with invalid signatures and records failures.
  ///
  /// ## Implementation Details
  ///
  /// When signature verification fails (tampering, key mismatch, etc.),
  /// the envelope is removed from normal processing and moved to the
  /// dead-letter queue for manual inspection.
  ///
  /// ## Processing Flow
  ///
  /// 1. Dead-letter the delivery with reason 'signature-invalid'
  /// 2. Record failure status to backend with security metadata
  /// 3. If task belongs to a group, record group failure
  /// 4. Emit 'failed' event to worker event stream
  /// 5. Fire task failure signal
  ///
  /// ## Security Metadata
  ///
  /// The dead-letter metadata includes:
  /// - `error`: Human-readable error message
  /// - `keyId`: The key ID that failed (if available)
  ///
  /// ## Metrics
  ///
  /// - `stem.tasks.failed` incremented with `security=signature` tag
  /// - Failure recorded to result backend for status queries
  ///
  /// ## Error Handling
  ///
  /// This method doesn't throw - all errors are handled internally
  /// to ensure the task is properly failed and cleaned up.
  Future<_TaskCompletion> _handleSignatureFailure(
    Delivery delivery,
    Envelope envelope,
    TaskPayloadEncoder resultEncoder,
    SignatureVerificationException error,
    StackTrace stack,
    String? groupId,
  ) async {
    final failureMeta = _statusMeta(
      envelope,
      resultEncoder,
      extra: {
        'queue': envelope.queue,
        'worker': consumerName,
        'failedAt': stemNow().toIso8601String(),
        'security': 'signature-invalid',
      },
    );

    final failureStatus = TaskStatus(
      id: envelope.id,
      state: TaskState.failed,
      error: TaskError(
        type: error.runtimeType.toString(),
        message: error.toString(),
        stack: stack.toString(),
        meta: {
          'reason': error.message,
          if (error.keyId != null) 'keyId': error.keyId,
        },
      ),
      attempt: envelope.attempt,
      meta: failureMeta,
    );

    final terminal = await _writeTerminalStatus(failureStatus);
    if (!terminal.applied) {
      await _acknowledgements.tryAcknowledge(
        delivery,
        envelope: envelope,
        phase: 'terminal signature duplicate',
      );
      return _TaskCompletion(
        state: terminal.status.state,
        terminalWriteOwned: false,
      );
    }
    await _deadLetterOrDiscard(
      delivery,
      reason: 'signature-invalid',
      meta: {
        'error': error.message,
        if (error.keyId != null) 'keyId': error.keyId,
      },
    );
    if (groupId != null) {
      await backend.addGroupResult(groupId, failureStatus);
    }

    StemMetrics.instance.increment(
      'stem.tasks.signature_invalid',
      tags: {'task': envelope.name, 'queue': envelope.queue},
    );
    StemMetrics.instance.increment(
      'stem.tasks.failed',
      tags: {'task': envelope.name, 'queue': envelope.queue},
    );

    stemLogger.error(
      'Task {task} signature verification failed',
      Context(
        _deliveryLogContext(
          envelope,
          extra: {
            'error': error.message,
            if (error.keyId != null) 'keyId': error.keyId,
          },
        ),
      ),
    );

    _emitEvent(
      WorkerEvent(
        type: WorkerEventType.failed,
        envelope: envelope,
        error: error,
        stackTrace: stack,
        data: {'security': 'signature-invalid'},
      ),
    );
    await _signals.taskFailed(
      envelope,
      _workerInfoSnapshot,
      error: error,
      stackTrace: stack,
    );
    return const _TaskCompletion(
      state: TaskState.failed,
      terminalWriteOwned: true,
    );
  }

  /// Handles task failure, determining retry behavior and updating state.
  ///
  /// ## Implementation Details
  ///
  /// This is the central failure handler that decides whether to retry
  /// or permanently fail a task. The decision tree is:
  ///
  /// 1. **Resolve retry policy**: Check envelope metadata and handler options
  /// 2. **Check retry budget**: Compare `attempt` vs `maxRetries`
  /// 3. **Check error eligibility**: Apply retry policy filters (if any)
  /// 4. **Retry or fail permanently**
  ///
  /// ## Retry Flow (if eligible)
  ///
  /// 1. Compute backoff delay using [retryStrategy]
  /// 2. NACK delivery to broker (don't requeue directly)
  /// 3. Publish new envelope with incremented attempt and `notBefore`
  /// 4. Update backend state to `retried`
  /// 5. Increment 'stem.tasks.retried' metric
  /// 6. Emit retry event and signal
  ///
  /// ## Permanent Failure Flow
  ///
  /// 1. ACK delivery to broker (remove from queue)
  /// 2. Update backend state to `failed`
  /// 3. If in group, record group failure
  /// 4. Increment 'stem.tasks.failed' metric
  /// 5. Emit failed event and signal
  ///
  /// ## Parameters
  ///
  /// - [handler]: The task handler (for retry policy extraction)
  /// - [delivery]: The broker delivery (for ACK/NACK)
  /// - [envelope]: The task envelope (for metadata and republishing)
  /// - [resultEncoder]: Encoder for result serialization
  /// - [error]: The caught exception
  /// - [stack]: The stack trace at error site
  /// - [groupId]: Optional group ID for chord/group tracking
  /// - [startedAtIso]: ISO timestamp when task started (for duration calc)
  ///
  /// ## Returns
  ///
  /// The resulting [TaskState]: either `retried` or `failed`.
  Future<_TaskCompletion> _handleFailure(
    TaskHandler<Object?> handler,
    Delivery delivery,
    Envelope envelope,
    TaskPayloadEncoder resultEncoder,
    Object error,
    StackTrace stack,
    String? groupId,
    String? startedAtIso,
    TaskContext context,
  ) async {
    final outcome = _processor.classifyFailure(envelope, handler, error, stack);
    if (outcome is TaskProcessRetry) {
      final delay = outcome.delay;
      final retryEnvelope = outcome.nextEnvelope;
      final nextRunAt = retryEnvelope.notBefore!;
      await broker.nack(delivery, requeue: false);
      await _publishWithOptionalSigning(retryEnvelope);
      final retriedMeta = _statusMeta(
        envelope,
        resultEncoder,
        extra: {'retryDelayMs': delay.inMilliseconds},
      );
      await backend.set(
        envelope.id,
        TaskState.retried,
        attempt: envelope.attempt,
        error: TaskError(
          type: error.runtimeType.toString(),
          message: error.toString(),
          stack: stack.toString(),
          retryable: true,
        ),
        meta: retriedMeta,
      );
      StemMetrics.instance.increment(
        'stem.tasks.retried',
        tags: {'task': envelope.name, 'queue': envelope.queue},
      );
      _emitEvent(
        WorkerEvent(
          type: WorkerEventType.retried,
          envelope: envelope,
          error: error,
          stackTrace: stack,
          data: {'retryDelayMs': delay.inMilliseconds},
        ),
      );
      await _signals.taskRetry(
        envelope,
        _workerInfoSnapshot,
        reason: error,
        nextRetryAt: nextRunAt,
      );
      stemLogger.debug(
        'Task {task} scheduled for retry',
        Context(
          _deliveryLogContext(
            envelope,
            extra: {
              'error': error.toString(),
              'retryAfterMs': delay.inMilliseconds,
              'nextAttempt': retryEnvelope.attempt,
              'nextRunAt': nextRunAt.toIso8601String(),
            },
          ),
        ),
      );
      return const _TaskCompletion(
        state: TaskState.retried,
        terminalWriteOwned: false,
      );
    } else {
      final failureMeta = _statusMeta(
        envelope,
        resultEncoder,
        extra: {
          'queue': envelope.queue,
          'worker': consumerName,
          'failedAt': stemNow().toIso8601String(),
          'startedAt': startedAtIso,
          if (handler is TaskTerminalFailureHandler)
            _terminalFailureEnvelopeKey: {
              'version': 1,
              _terminalFailureLifecycleKey: _terminalFailurePending,
              _terminalFailureActionKey: _terminalFailureDeadLetterAction,
              'envelope': envelope.toJson(),
              'context': context.terminalFailureContext,
            },
        },
      );
      final failureStatus = TaskStatus(
        id: envelope.id,
        state: TaskState.failed,
        error: TaskError(
          type: error.runtimeType.toString(),
          message: error.toString(),
          stack: stack.toString(),
        ),
        attempt: envelope.attempt,
        meta: failureMeta,
      );
      final terminal = await _writeTerminalStatus(failureStatus);
      if (!terminal.applied) {
        await _acknowledgements.tryAcknowledge(
          delivery,
          envelope: envelope,
          phase: 'terminal failure duplicate',
        );
        return _TaskCompletion(
          state: terminal.status.state,
          terminalWriteOwned: false,
        );
      }
      await _completeTerminalFailure(
        delivery: delivery,
        envelope: envelope,
        status: failureStatus,
        groupId: groupId,
        resultEncoder: resultEncoder,
        reason: 'max-retries-exhausted',
        error: error,
        stack: stack,
        action: _terminalFailureDeadLetterAction,
      );
      return const _TaskCompletion(
        state: TaskState.failed,
        terminalWriteOwned: true,
      );
    }
  }

  bool _hasTerminalFailureRecord(TaskStatus status) =>
      status.meta[_terminalFailureEnvelopeKey] is Map;

  Future<Envelope?> _finalizeTaskFailure(
    TaskStatus status, {
    required Delivery delivery,
    required TaskPayloadEncoder resultEncoder,
  }) async {
    final marker = status.meta[_terminalFailureEnvelopeKey];
    if (marker is! Map) {
      return _settleInvalidTaskFailureRecovery(
        delivery,
        reason: 'terminal-failure-invalid-marker',
      );
    }

    // Catch only persisted marker decoding failures here. Callback and
    // bookkeeping failures below must leave the delivery available for retry.
    late final Map<String, Object?> markerMap;
    late final Envelope envelope;
    try {
      markerMap = Map<String, Object?>.from(marker);
    } on Object {
      return _settleInvalidTaskFailureRecovery(
        delivery,
        reason: 'terminal-failure-invalid-marker',
      );
    }
    final storedEnvelope = markerMap['envelope'] ?? marker;
    if (storedEnvelope is! Map) {
      return _settleInvalidTaskFailureRecovery(
        delivery,
        reason: 'terminal-failure-invalid-envelope',
      );
    }
    try {
      envelope = Envelope.fromJson(Map<String, Object?>.from(storedEnvelope));
      // Envelope.fromJson uses lazy casts for nested maps. Materialize them
      // here so malformed keys remain validation failures, not callback-time
      // exceptions that can strand the delivery.
      Map<String, Object?>.from(envelope.args);
      Map<String, String>.from(envelope.headers);
      Map<String, Object?>.from(envelope.meta);
    } on Object {
      return _settleInvalidTaskFailureRecovery(
        delivery,
        reason: 'terminal-failure-invalid-envelope',
      );
    }

    if (envelope.id != status.id || envelope.id != delivery.envelope.id) {
      return _settleInvalidTaskFailureRecovery(
        delivery,
        reason: 'terminal-failure-id-mismatch',
      );
    }
    if (envelope.name != delivery.envelope.name) {
      return _settleInvalidTaskFailureRecovery(
        delivery,
        reason: 'terminal-failure-name-mismatch',
      );
    }
    // Compare with the persisted failure, not the wakeup delivery: an older
    // delivery can legitimately recover a later attempt's terminal bookkeeping.
    if (envelope.attempt != status.attempt) {
      return _settleInvalidTaskFailureRecovery(
        delivery,
        reason: 'terminal-failure-attempt-mismatch',
      );
    }
    final phase = markerMap[_terminalFailureLifecycleKey];
    // Done and effects-complete markers do not need the callback handler. This
    // is intentionally checked before resolving handler compatibility so a
    // deployment can recover settlement after a callback is removed.
    if (phase == _terminalFailureDone) {
      await _releaseUniqueLock(envelope);
      await _acknowledgements.tryAcknowledge(
        delivery,
        envelope: envelope,
        phase: 'completed terminal failure recovery',
      );
      return null;
    }
    final effectsComplete = phase == _terminalFailureEffectsComplete;
    if (!effectsComplete) {
      final handler = registry.resolve(envelope.name);
      if (handler == null) {
        return _settleInvalidTaskFailureRecovery(
          delivery,
          reason: 'terminal-failure-handler-unavailable',
        );
      }
      if (handler is! TaskTerminalFailureHandler) {
        return _settleInvalidTaskFailureRecovery(
          delivery,
          reason: 'terminal-failure-handler-incompatible',
        );
      }
    }
    await _completeTerminalFailure(
      delivery: delivery,
      envelope: envelope,
      status: status,
      groupId: envelope.headers['stem-group-id'],
      resultEncoder: resultEncoder,
      reason: 'max-retries-exhausted',
      error: status.error ?? StateError('task failed'),
      stack: StackTrace.empty,
      action: markerMap[_terminalFailureActionKey] == _terminalFailureNackAction
          ? _terminalFailureNackAction
          : _terminalFailureDeadLetterAction,
      effectsComplete: effectsComplete,
    );
    return envelope;
  }

  Future<Envelope?> _settleInvalidTaskFailureRecovery(
    Delivery delivery, {
    required String reason,
  }) async {
    // Do not include marker contents or task payload in broker diagnostics.
    // Settlement errors intentionally propagate so the broker can retry them.
    await _deadLetterOrDiscard(delivery, reason: reason);
    await _releaseUniqueLock(delivery.envelope);
    return null;
  }

  Future<void> _completeTerminalFailure({
    required Delivery delivery,
    required Envelope envelope,
    required TaskStatus status,
    required String? groupId,
    required TaskPayloadEncoder resultEncoder,
    required String reason,
    required Object error,
    required StackTrace stack,
    required String action,
    bool effectsComplete = false,
  }) async {
    final marker = status.meta[_terminalFailureEnvelopeKey];
    if (marker is Map &&
        marker[_terminalFailureLifecycleKey] == _terminalFailureDone) {
      return;
    }
    if (!effectsComplete) {
      final handler = registry.resolve(envelope.name);
      if (handler is TaskTerminalFailureHandler) {
        await (handler! as TaskTerminalFailureHandler).onTerminalFailure(
          envelope,
          status,
        );
      }
      GroupStatus? groupStatus;
      if (groupId != null) {
        groupStatus = await backend.addGroupResult(groupId, status);
      }
      if (groupStatus != null) await _maybeDispatchChord(groupStatus);
      StemMetrics.instance.increment(
        'stem.tasks.failed',
        tags: {'task': envelope.name, 'queue': envelope.queue},
      );
      _failedCount += 1;
      _emitEvent(
        WorkerEvent(
          type: WorkerEventType.failed,
          envelope: envelope,
          error: error,
          stackTrace: stack,
        ),
      );
      await _signals.taskFailed(
        envelope,
        _workerInfoSnapshot,
        error: error,
        stackTrace: stack,
      );
      // Keep the lease outstanding until all recoverable bookkeeping and
      // linked dispatch have succeeded.
      await _dispatchLinkedTasks(
        envelope,
        onSuccess: false,
        propagateErrors: marker is Map,
      );
      await _releaseUniqueLock(envelope);
      if (marker is Map) {
        // Establish the durable boundary between effects and settlement.
        // A crash before this write may repeat idempotent effects; a crash
        // after it retries only settlement.
        await _writeTerminalFailurePhase(
          status,
          marker,
          _terminalFailureEffectsComplete,
        );
      }
    }
    // Effects are durably complete before permanent settlement. A settlement
    // failure leaves this phase available for retry without repeating effects.
    if (action == _terminalFailureDeadLetterAction) {
      await _deadLetterOrDiscard(
        delivery,
        reason: reason,
        meta: {'error': error.toString()},
      );
    } else {
      await broker.nack(delivery, requeue: false);
    }
    if (marker is Map) {
      await _writeTerminalFailurePhase(
        status,
        marker,
        _terminalFailureDone,
      );
    }
  }

  Future<void> _writeTerminalFailurePhase(
    TaskStatus status,
    Map<Object?, Object?> marker,
    String phase,
  ) {
    final retainedMarker = <String, Object?>{
      ...Map<String, Object?>.from(marker),
      _terminalFailureLifecycleKey: phase,
    };
    return backend.set(
      status.id,
      status.state,
      payload: status.payload,
      error: status.error,
      attempt: status.attempt,
      meta: {
        ...status.meta,
        _terminalFailureEnvelopeKey: retainedMarker,
      },
    );
  }

  /// Handles explicit retry requests surfaced from task handlers.
  Future<_TaskCompletion> _handleRetryRequest(
    TaskHandler<Object?> handler,
    Delivery delivery,
    Envelope envelope,
    TaskPayloadEncoder resultEncoder,
    TaskRetryRequest request,
    String? groupId,
    TaskContext context,
  ) async {
    final outcome = _processor.classifyRetry(
      envelope,
      handler,
      request,
      StackTrace.current,
    );
    if (outcome is TaskProcessFailure) {
      final failureMeta = _statusMeta(
        envelope,
        resultEncoder,
        extra: {
          'queue': envelope.queue,
          'worker': consumerName,
          'failedAt': stemNow().toIso8601String(),
          'retryExhausted': true,
          if (handler is TaskTerminalFailureHandler)
            _terminalFailureEnvelopeKey: {
              'version': 1,
              _terminalFailureLifecycleKey: _terminalFailurePending,
              _terminalFailureActionKey: _terminalFailureNackAction,
              'envelope': envelope.toJson(),
              'context': context.terminalFailureContext,
            },
        },
      );
      const failureError = TaskError(
        type: 'RetryExhausted',
        message: 'retry requested but max retries exceeded',
      );
      final failureStatus = TaskStatus(
        id: envelope.id,
        state: TaskState.failed,
        error: failureError,
        attempt: envelope.attempt,
        meta: failureMeta,
      );
      final terminal = await _writeTerminalStatus(failureStatus);
      if (!terminal.applied) {
        await _acknowledgements.tryAcknowledge(
          delivery,
          envelope: envelope,
          phase: 'terminal retry-exhausted duplicate',
        );
        return _TaskCompletion(
          state: terminal.status.state,
          terminalWriteOwned: false,
        );
      }
      await _completeTerminalFailure(
        delivery: delivery,
        envelope: envelope,
        status: failureStatus,
        groupId: groupId,
        resultEncoder: resultEncoder,
        reason: 'retry-exhausted',
        error: StateError('retry exhausted'),
        stack: StackTrace.current,
        action: _terminalFailureNackAction,
      );
      return const _TaskCompletion(
        state: TaskState.failed,
        terminalWriteOwned: true,
      );
    }

    final retry = outcome as TaskProcessRetry;
    final delay = retry.delay;
    final retryEnvelope = retry.nextEnvelope;
    final notBefore = retryEnvelope.notBefore!;
    await broker.nack(delivery, requeue: false);
    await _publishWithOptionalSigning(retryEnvelope);
    StemTracer.instance.addEvent(
      'stem.task.retry_scheduled',
      attributes: {
        'stem.task': envelope.name,
        'stem.queue': envelope.queue,
        'stem.task.attempt': envelope.attempt,
        'stem.retry.delay_ms': delay.inMilliseconds,
      },
    );

    final retriedMeta = _statusMeta(
      envelope,
      resultEncoder,
      extra: {'retryDelayMs': delay.inMilliseconds},
    );
    await backend.set(
      envelope.id,
      TaskState.retried,
      attempt: envelope.attempt,
      error: const TaskError(
        type: 'RetryRequested',
        message: 'explicit retry requested',
        retryable: true,
      ),
      meta: retriedMeta,
    );
    _emitEvent(
      WorkerEvent(
        type: WorkerEventType.retried,
        envelope: envelope,
        data: {'retryDelayMs': delay.inMilliseconds},
      ),
    );
    await _signals.taskRetry(
      envelope,
      _workerInfoSnapshot,
      reason: request,
      nextRetryAt: notBefore,
    );
    stemLogger.debug(
      'Task {task} retry requested',
      Context(
        _deliveryLogContext(
          envelope,
          extra: {
            'retryAfterMs': delay.inMilliseconds,
            'nextAttempt': retryEnvelope.attempt,
            'nextRunAt': notBefore.toIso8601String(),
          },
        ),
      ),
    );
    return const _TaskCompletion(
      state: TaskState.retried,
      terminalWriteOwned: false,
    );
  }

  /// Builds a rate-limit key based on task options and the envelope.
  String _rateLimitKey(TaskOptions options, Envelope envelope) =>
      '${envelope.name}:${envelope.headers['tenant'] ?? 'global'}';

  /// Resolves a shared group rate-limit key for the current task.
  String _groupRateLimitKey(TaskOptions options, Envelope envelope) {
    final configured = options.groupRateKey?.trim();
    if (configured != null && configured.isNotEmpty) {
      return configured;
    }
    final header = options.groupRateKeyHeader.trim();
    if (header.isNotEmpty) {
      final fromHeader = envelope.headers[header]?.trim();
      if (fromHeader != null && fromHeader.isNotEmpty) {
        return fromHeader;
      }
    }
    return 'global';
  }

  /// Requeues a delivery after [backoff] and records retry metadata.
  Future<void> _retryDelivery(
    Delivery delivery,
    Envelope envelope,
    TaskPayloadEncoder resultEncoder, {
    required Duration backoff,
    Map<String, Object?> extra = const {},
  }) async {
    final retryEnvelope = envelope.copyWith(notBefore: stemNow().add(backoff));
    await broker.nack(delivery, requeue: false);
    await _publishWithOptionalSigning(retryEnvelope);
    StemTracer.instance.addEvent(
      'stem.task.retry_scheduled',
      attributes: {
        'stem.task': envelope.name,
        'stem.queue': envelope.queue,
        'stem.task.attempt': envelope.attempt,
        'stem.retry.delay_ms': backoff.inMilliseconds,
      },
    );
    final data = <String, Object?>{
      ...extra,
      if (!extra.containsKey('retryAfterMs'))
        'retryAfterMs': backoff.inMilliseconds,
    };
    await backend.set(
      envelope.id,
      TaskState.retried,
      attempt: envelope.attempt,
      meta: _statusMeta(envelope, resultEncoder, extra: data),
    );
    _emitEvent(
      WorkerEvent(
        type: WorkerEventType.retried,
        envelope: envelope,
        data: data,
      ),
    );
  }

  Future<void> _publishWithOptionalSigning(Envelope envelope) async {
    final payloadSigner = signer;
    if (payloadSigner == null) {
      await broker.publish(envelope);
      return;
    }
    final signed = await payloadSigner.sign(envelope);
    await broker.publish(signed);
  }

  /// Retains a failed delivery when the broker supports dead letters, or
  /// discards it safely when the transport only implements [QueueBroker].
  ///
  /// A queue-only adapter must not fail task processing merely because it has
  /// no dead-letter store. The terminal task status remains persisted in the
  /// result backend; the broker fallback removes the delivery without
  /// requeueing it.
  Future<void> _deadLetterOrDiscard(
    Delivery delivery, {
    String? reason,
    Map<String, Object?>? meta,
  }) {
    if (broker.capabilities.supportsDeadLettering) {
      return broker.deadLetter(delivery, reason: reason, meta: meta);
    }
    return broker.nack(delivery, requeue: false);
  }

  /// Requeues deliveries from paused queues without executing handlers.
  Future<void> _handlePausedQueueDelivery(
    Delivery delivery,
    Envelope envelope,
    TaskPayloadEncoder resultEncoder,
  ) async {
    const backoff = Duration(milliseconds: 250);
    await _retryDelivery(
      delivery,
      envelope,
      resultEncoder,
      backoff: backoff,
      extra: {'queuePaused': true, 'queue': envelope.queue},
    );
  }

  /// Emits a heartbeat update for a running task.
  void _sendHeartbeat(String id) {
    _emitEvent(WorkerEvent(type: WorkerEventType.heartbeat, envelopeId: id));
  }

  /// Tracks an in-flight delivery for lease renewal and metrics.
  void _trackDelivery(Delivery delivery) {
    _deliveryTracker.track(
      delivery,
      startedAt: stemNow().toUtc(),
    );
    _recordInflightGauge();
  }

  /// Removes an in-flight delivery from tracking.
  WorkerActiveDelivery? _releaseDelivery(Delivery delivery) {
    final entry = _deliveryTracker.release(delivery);
    if (entry != null) {
      if (_activeDeliveries.isEmpty) {
        _lastLeaseRenewal = null;
        final drain = _drainCompleter;
        if (drain != null && !drain.isCompleted) {
          drain.complete();
        }
        _drainCompleter = null;
      }
      _recordInflightGauge();
    }
    return entry;
  }

  /// Records the total in-flight task count metric.
  void _recordInflightGauge() {
    StemMetrics.instance.setGauge(
      'stem.worker.inflight',
      _inflight.toDouble(),
      tags: {'worker': _workerIdentifier, 'namespace': namespace},
    );
  }

  /// Records the active concurrency metric.
  void _recordConcurrencyGauge() {
    StemMetrics.instance.setGauge(
      'stem.worker.concurrency',
      _currentConcurrency.toDouble(),
      tags: {'worker': _workerIdentifier, 'namespace': namespace},
    );
  }

  /// Updates queue depth metrics when supported by the broker.
  Future<void> _recordQueueDepth() async {
    try {
      final depths = await _collectQueueDepths();
      if (depths.isEmpty) return;
      _lastQueueDepth = depths.values.fold<int>(
        0,
        (previous, value) => previous + value,
      );
      for (final entry in depths.entries) {
        StemMetrics.instance.setGauge(
          'stem.queue.depth',
          entry.value.toDouble(),
          tags: {
            'queue': entry.key,
            'worker': _workerIdentifier,
            'namespace': namespace,
          },
        );
      }
    } on Object {
      // Swallow errors to avoid impacting worker loops; rely on logging
      // elsewhere.
    }
  }

  /// Collects pending counts for each subscribed queue.
  Future<Map<String, int>> _collectQueueDepths() async {
    final result = <String, int>{};
    for (final queueName in _effectiveQueues) {
      final depth = await broker.pendingCount(queueName);
      if (depth != null) {
        result[queueName] = depth;
      }
    }
    return result;
  }

  /// Refreshes queue subscriptions after pause/resume changes.
  Future<void> _refreshQueueSubscriptions() async {
    if (_boundedRun != null && !_boundedRun!.accepting) return;
    final activeQueues = _effectiveQueues
        .where((queueName) => !_isQueuePaused(queueName))
        .toList(growable: false);
    if (activeQueues.isEmpty) {
      stemLogger.info(
        'All subscribed queues are paused.',
        Context(
          _logContext({
            'worker': _workerIdentifier,
            'queues': _effectiveQueues.join(','),
          }),
        ),
      );
    }

    await _consumer.replaceQueueSubscriptions(
      queues: activeQueues,
      broadcastChannels: _broadcastSubscriptions,
      canSubscribe: () => _boundedRun?.accepting ?? true,
      prefetch: _boundedRun == null ? prefetch : 1,
      consumerName: consumerName,
      onDelivery: (delivery) => WorkerOperationScope.run(this, () async {
        final run = _boundedRun;
        if (run == null) return _handle(delivery);
        if (!run.admit()) {
          await broker.nack(delivery);
          return;
        }
        try {
          await _handle(delivery);
        } finally {
          run.finished();
        }
      }),
      onDeliveryError: (delivery, error, stack) {
        _boundedRun?.fail(error, stack);
        _emitEvent(
          WorkerEvent(
            type: WorkerEventType.error,
            envelope: delivery.envelope,
            error: error,
            stackTrace: stack,
          ),
        );
      },
      onStreamError: (error, stack) {
        _boundedRun?.fail(error, stack);
        _emitEvent(
          WorkerEvent(
            type: WorkerEventType.error,
            error: error,
            stackTrace: stack,
          ),
        );
      },
    );
  }

  /// Cancels broker subscriptions and clears tracking state.
  Future<void> _cancelAllSubscriptions() => _consumer.close();

  /// Cancels active timers used by the worker runtime.
  void _cancelTimers() {
    _leases.cancelAll();
    for (final timer in _heartbeatTimers.values) {
      timer.cancel();
    }
    _heartbeatTimers.clear();
    _workerHeartbeatTimer?.cancel();
    _workerHeartbeatTimer = null;
  }

  /// Disposes the execution supervisor if an isolate pool is active.
  Future<void> _disposePool() async {
    await _execution.dispose();
  }

  /// Forcibly stops active tasks, requeuing deliveries when possible.
  Future<void> _forceStopActiveTasks() async {
    final deliveries = List<WorkerActiveDelivery>.from(
      _activeDeliveries.values,
    );
    if (deliveries.isEmpty) return;
    for (final active in deliveries) {
      _cancelLeaseTimer(active.delivery);
      _heartbeatTimers.remove(active.delivery)?.cancel();
      _releaseDelivery(active.delivery);
      try {
        await broker.nack(active.delivery);
      } on Object catch (error, stack) {
        stemLogger.warning(
          'Failed to requeue delivery during shutdown: $error',
          Context(
            _logContext({
              'queue': active.queue,
              'task': active.envelope.name,
              'stack': stack.toString(),
            }),
          ),
        );
      }
      _revocations.remove(active.envelope.id);
    }
  }

  /// Requests cooperative termination for all active tasks.
  void _requestTerminationForActiveTasks({required String reason}) {
    if (_activeDeliveries.isEmpty) return;
    final now = stemNow().toUtc();
    var version = generateRevokeVersion();
    for (final active in _activeDeliveries.values) {
      final entry = RevokeEntry(
        namespace: namespace,
        taskId: active.envelope.id,
        version: version++,
        issuedAt: now,
        terminate: true,
        reason: reason,
        requestedBy: _workerIdentifier,
      );
      _applyRevocationEntry(entry, clock: now);
    }
  }

  /// Waits for in-flight tasks to drain, honoring the optional [timeout].
  Future<bool> _awaitDrainWithTimeout(Duration? timeout) async {
    if (_activeDeliveries.isEmpty) return true;
    final completer = _drainCompleter ??= Completer<void>();
    if (_activeDeliveries.isEmpty && !completer.isCompleted) {
      completer.complete();
    }
    if (timeout == null) {
      await completer.future;
      _drainCompleter = null;
      return true;
    }
    try {
      await completer.future.timeout(timeout);
      return true;
    } on TimeoutException {
      return false;
    } finally {
      if (_drainCompleter != null && _drainCompleter!.isCompleted) {
        _drainCompleter = null;
      }
    }
  }

  /// Stops process signal subscriptions for shutdown handling.
  Future<void> _stopSignalWatchers() async {
    final futures = <Future<void>>[];
    if (_sigintSub != null) {
      futures.add(_sigintSub!.cancel());
      _sigintSub = null;
    }
    if (_sigtermSub != null) {
      futures.add(_sigtermSub!.cancel());
      _sigtermSub = null;
    }
    if (_sigquitSub != null) {
      futures.add(_sigquitSub!.cancel());
      _sigquitSub = null;
    }
    if (futures.isNotEmpty) {
      await Future.wait(futures);
    }
  }

  /// Records the last lease renewal timestamp for monitoring.
  void _recordLeaseRenewal(Delivery delivery) {
    final envelope = delivery.envelope;
    StemMetrics.instance.increment(
      'stem.lease.renewed',
      tags: {
        'queue': envelope.queue,
        'task': envelope.name,
        'worker': _workerIdentifier,
      },
    );
  }

  /// Adds standard worker metadata to a log context map.
  Map<String, Object?> _logContext(Map<String, Object> base) {
    final context = stemContextFields(
      component: 'stem',
      subsystem: 'worker',
      fields: {
        'worker': _workerIdentifier,
        ...base,
      },
    );
    final traceFields = StemTracer.instance.traceFields();
    if (traceFields.isEmpty) return context;
    return {...context, ...traceFields};
  }

  Map<String, Object?> _deliveryLogContext(
    Envelope envelope, {
    Map<String, Object?> extra = const {},
  }) {
    final fields = <String, Object?>{
      'task': envelope.name,
      'id': envelope.id,
      'attempt': envelope.attempt,
      'queue': envelope.queue,
      ...extra,
    };
    _appendEnvelopeMetaLogFields(fields, envelope.meta);
    return _logContext(fields.cast<String, Object>());
  }

  void _appendEnvelopeMetaLogFields(
    Map<String, Object?> fields,
    Map<String, Object?> meta,
  ) {
    final workflowChannel = _metaString(meta, const [
      'stem.workflow.channel',
      'workflow.channel',
    ]);
    if (workflowChannel != null) {
      fields.putIfAbsent('workflowChannel', () => workflowChannel);
    }

    final workflowContinuation = _metaBool(meta, const [
      'stem.workflow.continuation',
      'workflow.continuation',
    ]);
    if (workflowContinuation != null) {
      fields.putIfAbsent('workflowContinuation', () => workflowContinuation);
    }

    final workflowReason = _metaString(meta, const [
      'stem.workflow.continuationReason',
      'workflow.continuationReason',
    ]);
    if (workflowReason != null) {
      fields.putIfAbsent('workflowReason', () => workflowReason);
    }

    final workflowRunId = _metaString(meta, const [
      'stem.workflow.runId',
      'workflow.runId',
      'stem.workflow.run_id',
    ]);
    if (workflowRunId != null) {
      fields.putIfAbsent('workflowRunId', () => workflowRunId);
    }

    final workflowId = _metaString(meta, const [
      'stem.workflow.id',
      'workflow.id',
    ]);
    if (workflowId != null) {
      fields.putIfAbsent('workflowId', () => workflowId);
    }

    final workflowName = _metaString(meta, const [
      'stem.workflow.name',
      'workflow.name',
    ]);
    if (workflowName != null) {
      fields.putIfAbsent('workflow', () => workflowName);
    }

    final workflowStep = _metaString(meta, const [
      'stem.workflow.step',
      'workflow.step',
      'stem.workflow.stepName',
      'workflow.stepName',
      'stepName',
      'step',
    ]);
    if (workflowStep != null) {
      fields.putIfAbsent('workflowStep', () => workflowStep);
    }

    final workflowStepId = _metaString(meta, const [
      'stem.workflow.stepId',
      'workflow.stepId',
      'stepId',
    ]);
    if (workflowStepId != null) {
      fields.putIfAbsent('workflowStepId', () => workflowStepId);
    }

    final workflowStepIndex = _metaInt(meta, const [
      'stem.workflow.stepIndex',
      'stem.workflow.step_index',
    ]);
    if (workflowStepIndex != null) {
      fields.putIfAbsent('workflowStepIndex', () => workflowStepIndex);
    }

    final workflowIteration = _metaInt(meta, const [
      'stem.workflow.iteration',
    ]);
    if (workflowIteration != null) {
      fields.putIfAbsent('workflowIteration', () => workflowIteration);
    }

    final workflowStepAttempt = _metaInt(meta, const [
      'stem.workflow.stepAttempt',
      'workflow.stepAttempt',
      'stepAttempt',
    ]);
    if (workflowStepAttempt != null) {
      fields.putIfAbsent('workflowStepAttempt', () => workflowStepAttempt);
    }
  }

  Map<String, Object> _deliverySpanAttributes(Envelope envelope) {
    final attributes = <String, Object>{
      'stem.task': envelope.name,
      'stem.task.id': envelope.id,
      'stem.task.attempt': envelope.attempt,
      'stem.task.max_retries': envelope.maxRetries,
      'stem.task.priority': envelope.priority,
      'stem.queue': envelope.queue,
      'stem.worker.id': _workerIdentifier,
      'stem.worker.namespace': namespace,
    };

    final groupId = envelope.headers['stem-group-id']?.trim();
    if (groupId != null && groupId.isNotEmpty) {
      attributes['stem.group.id'] = groupId;
    }

    final host = _safeLocalHostname();
    if (host != null) {
      attributes['host.name'] = host;
    }

    _appendEnvelopeMetaTraceAttributes(attributes, envelope.meta);
    return attributes;
  }

  void _appendEnvelopeMetaTraceAttributes(
    Map<String, Object> attributes,
    Map<String, Object?> meta,
  ) {
    final namespaceValue = _metaString(meta, const [
      'stem.namespace',
      'namespace',
    ]);
    if (namespaceValue != null) {
      attributes['stem.namespace'] = namespaceValue;
    }

    final parentTaskId = _metaString(meta, const ['stem.parentTaskId']);
    if (parentTaskId != null) {
      attributes['stem.parent_task_id'] = parentTaskId;
    }

    final rootTaskId = _metaString(meta, const ['stem.rootTaskId']);
    if (rootTaskId != null) {
      attributes['stem.root_task_id'] = rootTaskId;
    }

    final workflowRunId = _metaString(meta, const [
      'stem.workflow.runId',
      'workflow.runId',
      'stem.workflow.run_id',
    ]);
    if (workflowRunId != null) {
      attributes['stem.workflow.run_id'] = workflowRunId;
    }

    final workflowName = _metaString(meta, const [
      'stem.workflow.name',
      'workflow.name',
    ]);
    if (workflowName != null) {
      attributes['stem.workflow.name'] = workflowName;
    }

    final workflowStep = _metaString(meta, const [
      'stem.workflow.step',
      'workflow.step',
      'stem.workflow.stepName',
      'workflow.stepName',
      'stepName',
      'step',
    ]);
    if (workflowStep != null) {
      attributes['stem.workflow.step'] = workflowStep;
    }

    final workflowStepId = _metaString(meta, const [
      'stem.workflow.stepId',
      'workflow.stepId',
      'stepId',
    ]);
    if (workflowStepId != null) {
      attributes['stem.workflow.step_id'] = workflowStepId;
    }

    final workflowStepIndex = _metaInt(meta, const [
      'stem.workflow.stepIndex',
      'stem.workflow.step_index',
    ]);
    if (workflowStepIndex != null) {
      attributes['stem.workflow.step_index'] = workflowStepIndex;
    }

    final workflowIteration = _metaInt(meta, const ['stem.workflow.iteration']);
    if (workflowIteration != null) {
      attributes['stem.workflow.iteration'] = workflowIteration;
    }

    final workflowStepAttempt = _metaInt(meta, const [
      'stem.workflow.stepAttempt',
      'workflow.stepAttempt',
      'stepAttempt',
    ]);
    if (workflowStepAttempt != null) {
      attributes['stem.workflow.step_attempt'] = workflowStepAttempt;
    }
  }

  String? _metaString(Map<String, Object?> meta, List<String> keys) {
    for (final key in keys) {
      final value = meta[key];
      if (value is String) {
        final trimmed = value.trim();
        if (trimmed.isNotEmpty) {
          return trimmed;
        }
      }
    }
    return null;
  }

  int? _metaInt(Map<String, Object?> meta, List<String> keys) {
    for (final key in keys) {
      final value = meta[key];
      if (value is int) {
        return value;
      }
      if (value is num) {
        return value.toInt();
      }
      if (value is String) {
        final parsed = int.tryParse(value.trim());
        if (parsed != null) {
          return parsed;
        }
      }
    }
    return null;
  }

  bool? _metaBool(Map<String, Object?> meta, List<String> keys) {
    for (final key in keys) {
      final value = meta[key];
      if (value is bool) {
        return value;
      }
      if (value is String) {
        final normalized = value.trim().toLowerCase();
        if (normalized == 'true') {
          return true;
        }
        if (normalized == 'false') {
          return false;
        }
      }
    }
    return null;
  }

  static String? _safeLocalHostname() {
    try {
      final hostname = Platform.localHostname.trim();
      return hostname.isEmpty ? null : hostname;
    } on Object {
      return null;
    }
  }

  /// Starts periodic worker heartbeat publishing and metrics updates.
  void _startWorkerHeartbeatLoop() {
    _workerHeartbeatTimer?.cancel();
    if (workerHeartbeatInterval <= Duration.zero) return;
    _workerHeartbeatTimer = Timer.periodic(
      workerHeartbeatInterval,
      (_) => unawaited(_publishWorkerHeartbeat()),
    );
  }

  bool get _autoscaleEnabled => autoscaleConfig.enabled;

  /// Starts the autoscaling evaluation timer if enabled.
  void _startAutoscaler() {
    _autoscaleTimer?.cancel();
    if (!_autoscaleEnabled) return;
    _autoscaleTimer = Timer.periodic(
      autoscaleConfig.tick,
      (_) => unawaited(_evaluateAutoscale()),
    );
  }

  /// Evaluates autoscale rules and updates concurrency if needed.
  Future<void> _evaluateAutoscale() async {
    if (!_running || !_autoscaleEnabled) return;
    if (_autoscaleEvaluating) return;
    _autoscaleEvaluating = true;
    try {
      final depthMap = await _collectQueueDepths();
      final depth = depthMap.isEmpty
          ? _lastQueueDepth ?? 0
          : depthMap.values.fold<int>(0, (value, element) => value + element);
      if (depthMap.isNotEmpty) {
        _lastQueueDepth = depth;
      }
      final inflight = _inflight;
      final now = stemNow();
      final configuredMax = autoscaleConfig.maxConcurrency ?? _maxConcurrency;
      final maxAllowed = configuredMax < _maxConcurrency
          ? configuredMax
          : _maxConcurrency;
      final minAllowed = autoscaleConfig.minConcurrency <= maxAllowed
          ? autoscaleConfig.minConcurrency
          : maxAllowed;

      if (depth == 0 && inflight == 0) {
        _idleSince ??= now;
      } else {
        _idleSince = null;
      }

      final current = _currentConcurrency;
      if (depth > 0 &&
          current < maxAllowed &&
          _cooldownElapsed(
            _lastScaleUp,
            autoscaleConfig.scaleUpCooldown,
            now,
          )) {
        final backlogPerIsolate = depth / math.max(1, current);
        if (backlogPerIsolate >= autoscaleConfig.backlogPerIsolate) {
          final step = math.max(1, autoscaleConfig.scaleUpStep);
          final candidate = current + step;
          final desired = candidate > maxAllowed ? maxAllowed : candidate;
          if (desired != current) {
            await _updateConcurrency(
              desired,
              reason: 'scale-up',
              backlog: depth,
              inflight: inflight,
            );
            _lastScaleUp = now;
            _idleSince = null;
          }
        }
      }

      final idleSince = _idleSince;
      if (idleSince != null &&
          current > minAllowed &&
          now.difference(idleSince) >= autoscaleConfig.idlePeriod &&
          _cooldownElapsed(
            _lastScaleDown,
            autoscaleConfig.scaleDownCooldown,
            now,
          )) {
        final step = math.max(1, autoscaleConfig.scaleDownStep);
        final candidate = current - step;
        final desired = candidate < minAllowed ? minAllowed : candidate;
        if (desired != current) {
          await _updateConcurrency(
            desired,
            reason: 'scale-down',
            backlog: depth,
            inflight: inflight,
          );
          _lastScaleDown = now;
        }
      }
    } on Object catch (error, stack) {
      stemLogger.warning(
        'Autoscale evaluation failed: $error',
        Context(_logContext({'stack': stack.toString()})),
      );
    } finally {
      _autoscaleEvaluating = false;
    }
  }

  /// Updates the isolate pool size and worker concurrency targets.
  Future<void> _updateConcurrency(
    int newConcurrency, {
    required String reason,
    required int backlog,
    required int inflight,
  }) async {
    final clamped = math.max(1, math.min(newConcurrency, _maxConcurrency));
    if (clamped == _currentConcurrency) return;
    final previous = _currentConcurrency;
    _currentConcurrency = clamped;
    if (_currentConcurrency > previous) {
      _idleSince = null;
    }

    await _execution.resize(_currentConcurrency);

    _recordConcurrencyGauge();

    stemLogger.info(
      'Adjusted concurrency from {from} to {to} ({reason})',
      Context(
        _logContext({
          'from': previous,
          'to': _currentConcurrency,
          'reason': reason,
          'backlog': backlog,
          'inflight': inflight,
        }),
      ),
    );
  }

  /// Returns true if the autoscale cooldown has elapsed.
  bool _cooldownElapsed(DateTime? last, Duration cooldown, DateTime clock) {
    if (cooldown <= Duration.zero) return true;
    if (last == null) return true;
    return clock.difference(last) >= cooldown;
  }

  /// Handles isolate pool recycling events.
  void _handleIsolateRecycle(IsolateRecycleEvent event) {
    final ctx = Context(
      _logContext({
        'reason': event.reason.name,
        'tasks': event.tasksExecuted,
        if (event.memoryBytes != null) 'memoryBytes': event.memoryBytes!,
      }),
    );
    switch (event.reason) {
      case IsolateRecycleReason.maxTasks:
        stemLogger.info('Recycled isolate after max task threshold', ctx);
      case IsolateRecycleReason.memory:
        stemLogger.info('Recycled isolate after memory threshold', ctx);
      case IsolateRecycleReason.scaleDown:
      case IsolateRecycleReason.shutdown:
        stemLogger.debug('Recycled isolate ({reason})', ctx);
    }
  }

  /// Installs process signal handlers for graceful shutdown.
  void _installSignalHandlers() {
    if (!lifecycleConfig.installSignalHandlers) return;
    _sigintSub ??= _safeWatch(ProcessSignal.sigint, () {
      if (_running) {
        unawaited(shutdown(mode: WorkerShutdownMode.soft));
      }
    });

    // Windows does not support the full Unix signal set. Only install the
    // additional handlers when the platform can actually deliver them.
    if (!Platform.isWindows) {
      _sigtermSub ??= _safeWatch(ProcessSignal.sigterm, () {
        if (_running) {
          unawaited(shutdown(mode: WorkerShutdownMode.warm));
        }
      });
      _sigquitSub ??= _safeWatch(ProcessSignal.sigquit, () {
        if (_running) {
          unawaited(shutdown());
        }
      });
    }
  }

  /// Wraps [ProcessSignal.watch] to guard against unsupported runtimes.
  StreamSubscription<ProcessSignal>? _safeWatch(
    ProcessSignal signal,
    void Function() handler,
  ) {
    try {
      return signal.watch().listen((_) => handler());
    } on Object {
      return null;
    }
  }

  /// Parses a shutdown mode from a signal handler or environment value.
  WorkerShutdownMode _parseShutdownMode(String? value) {
    switch (value?.toLowerCase()) {
      case 'force':
      case 'hard':
        return WorkerShutdownMode.hard;
      case 'soft':
        return WorkerShutdownMode.soft;
      case 'warm':
      case 'graceful':
      default:
        return WorkerShutdownMode.warm;
    }
  }

  /// Handles control-plane requests to shut down the worker.
  Future<Map<String, Object?>> _handleShutdownRequest(
    WorkerShutdownMode mode,
  ) async {
    if (_shutdownCompleter != null) {
      return {
        'status': 'in-progress',
        'mode': (_shutdownMode ?? WorkerShutdownMode.warm).name,
        'active': _activeDeliveries.length,
      };
    }
    unawaited(shutdown(mode: mode));
    return {
      'status': 'initiated',
      'mode': mode.name,
      'active': _activeDeliveries.length,
    };
  }

  /// Publishes the current worker heartbeat to the backend.
  Future<void> _publishWorkerHeartbeat() async {
    if (!_running) return;
    await _recordQueueDepth();
    final heartbeat = _buildHeartbeat();
    await _signals.workerHeartbeat(_workerInfoSnapshot, heartbeat.timestamp);
    try {
      await heartbeatTransport.publish(heartbeat);
    } on Object catch (error, stack) {
      stemLogger.warning(
        'Worker heartbeat publish failed: $error',
        Context({
          'worker': _workerIdentifier,
          'channel': WorkerHeartbeat.topic(namespace),
          'stack': stack.toString(),
        }),
      );
    }
    try {
      await backend.setWorkerHeartbeat(heartbeat);
    } on Object catch (error, stack) {
      stemLogger.warning(
        'Failed to persist worker heartbeat to backend: $error',
        Context({'worker': _workerIdentifier, 'stack': stack.toString()}),
      );
    }
  }

  /// Builds a worker heartbeat payload from current runtime state.
  WorkerHeartbeat _buildHeartbeat() {
    final now = stemNow().toUtc();
    final activeIsolates = _execution.activeIsolates == 0
        ? math.min(_inflight, _currentConcurrency)
        : _execution.activeIsolates;
    final queues =
        _inflightPerQueue.entries
            .where((entry) => entry.value > 0)
            .map(
              (entry) => QueueHeartbeat(name: entry.key, inflight: entry.value),
            )
            .toList()
          ..sort((a, b) => a.name.compareTo(b.name));
    return WorkerHeartbeat(
      workerId: _workerIdentifier,
      namespace: namespace,
      timestamp: now,
      isolateCount: activeIsolates,
      inflight: _inflight,
      lastLeaseRenewal: _lastLeaseRenewal,
      queues: queues,
      extras: () {
        final startedAt = _startedAt ?? now;
        final uptime = now.difference(startedAt);
        final memoryBytes = ProcessInfo.currentRss;
        final memoryMaxBytes = ProcessInfo.maxRss;
        final loadAvg = _readLoadAverage();
        final extras = {
          'host': Platform.localHostname,
          'hostname': Platform.localHostname,
          'pid': pid,
          'concurrency': _currentConcurrency,
          'maxConcurrency': concurrency,
          'prefetch': prefetch,
          'autoscale': autoscaleConfig.enabled,
          'startedAt': startedAt.toIso8601String(),
          'uptimeMs': uptime.inMilliseconds,
          'uptime': _formatUptime(uptime),
          'memoryBytes': memoryBytes,
          'memoryMaxBytes': memoryMaxBytes,
          'memoryPercent': _calculatePercent(memoryBytes, memoryMaxBytes),
          'loadAvg': loadAvg,
          'cpuCount': Platform.numberOfProcessors,
          'started': _startedCount,
          'completed': _completedCount,
          'failed': _failedCount,
        };
        if (_lastQueueDepth != null) {
          extras['queueDepth'] = _lastQueueDepth!;
        }
        extras['subscriptions'] = {
          'queues': subscriptionQueues,
          if (subscriptionBroadcasts.isNotEmpty)
            'broadcasts': subscriptionBroadcasts,
        };
        return extras;
      }(),
    );
  }

  /// Reads the system load average from `/proc/loadavg` (Linux only).
  ///
  /// Returns a list of three values representing the 1, 5, and 15 minute
  /// load averages. On non-Linux platforms or if the file is unreadable,
  /// returns an empty list.
  ///
  /// Used in [_buildHeartbeat] for worker observability metrics.
  static List<double> _readLoadAverage() {
    if (!Platform.isLinux) {
      return const [];
    }
    try {
      final content = File('/proc/loadavg').readAsStringSync().trim();
      final parts = content.split(RegExp(r'\s+'));
      if (parts.length < 3) return const [];
      return [
        double.tryParse(parts[0]) ?? 0,
        double.tryParse(parts[1]) ?? 0,
        double.tryParse(parts[2]) ?? 0,
      ];
    } on Object catch (_) {
      return const [];
    }
  }

  /// Calculates a percentage value from [current] and [max] values.
  ///
  /// Returns 0 if [max] is zero or negative to avoid division errors.
  /// Result is rounded to the nearest integer.
  ///
  /// Used for memory usage percentage in heartbeat metrics.
  static int _calculatePercent(int current, int max) {
    if (max <= 0) return 0;
    return ((current / max) * 100).round();
  }

  /// Formats an uptime duration as a human-readable string.
  ///
  /// Format examples:
  /// - `5d 2h 30m` for durations >= 1 day
  /// - `2h 30m` for durations >= 1 hour
  /// - `30m` for durations < 1 hour
  ///
  /// Used in worker heartbeat payloads for human-readable uptime display.
  static String _formatUptime(Duration uptime) {
    final days = uptime.inDays;
    final hours = uptime.inHours % 24;
    final minutes = uptime.inMinutes % 60;
    if (days > 0) {
      return '${days}d ${hours}h ${minutes}m';
    }
    if (hours > 0) {
      return '${hours}h ${minutes}m';
    }
    return '${minutes}m';
  }

  /// Unique identifier for this worker instance.
  ///
  /// Uses [consumerName] if provided, otherwise generates a default
  /// identifier using the process ID: `stem-worker-<pid>`.
  ///
  /// Used for:
  /// - Heartbeat identification
  /// - Log context
  /// - Metric tags
  /// - Control plane commands
  String get _workerIdentifier =>
      consumerName != null && consumerName!.isNotEmpty
      ? consumerName!
      : 'stem-worker-$pid';

  /// Snapshot of worker metadata used for signals and events.
  WorkerInfo get _workerInfoSnapshot => WorkerInfo(
    id: _workerIdentifier,
    queues: subscriptionQueues,
    broadcasts: subscriptionBroadcasts,
  );

  /// Emits a progress update for a running task.
  void _reportProgress(
    Envelope envelope,
    double progress, {
    Map<String, Object?>? data,
  }) {
    _emitEvent(
      WorkerEvent(
        type: WorkerEventType.progress,
        envelope: envelope,
        progress: progress,
        data: data,
      ),
    );
  }

  /// Seeds the in-memory revocation cache from the revoke store.
  Future<void> _initializeRevocations() async {
    if (revokeStore == null) return;
    try {
      await _syncRevocations();
    } on Object catch (error, stack) {
      stemLogger.warning(
        'Failed to initialize revoke cache: $error',
        Context(_logContext({'stack': stack.toString()})),
      );
    }
  }

  /// Syncs revocation entries from the revoke store.
  Future<void> _syncRevocations() async {
    final store = revokeStore;
    if (store == null) return;
    final now = stemNow().toUtc();
    try {
      final fetched = await store.list(namespace);
      for (final entry in fetched) {
        if (_isQueuePauseTaskId(entry.taskId)) {
          _applyQueuePauseEntry(entry, clock: now);
          continue;
        }
        _applyRevocationEntry(entry, clock: now);
      }
      await store.pruneExpired(namespace, now);
      _pruneExpiredLocalRevocations(now);
      _pruneExpiredQueuePauses(now);
    } on Object catch (error, stack) {
      stemLogger.warning(
        'Failed to synchronize revokes: $error',
        Context(_logContext({'stack': stack.toString()})),
      );
    }
  }

  /// Drops expired revocations from the local cache.
  void _pruneExpiredLocalRevocations(DateTime now) {
    final remove = <String>[];
    _revocations.forEach((key, value) {
      if (value.isExpired(now)) {
        remove.add(key);
      }
    });
    remove.forEach(_revocations.remove);
  }

  /// Drops expired queue pause entries from local state.
  void _pruneExpiredQueuePauses(DateTime now) {
    final remove = <String>[];
    _queuePauses.forEach((key, value) {
      if (value.isExpired(now)) {
        remove.add(key);
      }
    });
    remove.forEach(_queuePauses.remove);
  }

  bool _isQueuePauseTaskId(String taskId) =>
      taskId.startsWith(_queuePauseTaskPrefix);

  String _queuePauseTaskId(String queue) => '$_queuePauseTaskPrefix$queue';

  String? _queueNameFromPauseTaskId(String taskId) {
    if (!_isQueuePauseTaskId(taskId)) return null;
    final queue = taskId.substring(_queuePauseTaskPrefix.length).trim();
    return queue.isEmpty ? null : queue;
  }

  void _applyQueuePauseEntry(RevokeEntry entry, {DateTime? clock}) {
    final queueName = _queueNameFromPauseTaskId(entry.taskId);
    if (queueName == null) return;
    final now = clock ?? stemNow().toUtc();
    if (entry.isExpired(now)) {
      _queuePauses.remove(queueName);
      return;
    }
    final current = _queuePauses[queueName];
    if (current == null || entry.version >= current.version) {
      _queuePauses[queueName] = entry;
    }
  }

  bool _isQueuePaused(String queueName) {
    final entry = _queuePauses[queueName];
    if (entry == null) return false;
    if (entry.isExpired(stemNow().toUtc())) {
      _queuePauses.remove(queueName);
      return false;
    }
    return true;
  }

  List<String> _pausedQueueNames() {
    _pruneExpiredQueuePauses(stemNow().toUtc());
    final queues = _queuePauses.keys.toList()..sort();
    return queues;
  }

  RevokeEntry? _revocationFor(String taskId) {
    final entry = _revocations[taskId];
    if (entry == null) return null;
    if (entry.isExpired(stemNow().toUtc())) {
      _revocations.remove(taskId);
      return null;
    }
    return entry;
  }

  /// Throws if the task has been revoked and should terminate.
  void _enforceTerminationIfRequested(String taskId) {
    final entry = _revocationFor(taskId);
    if (entry != null && entry.terminate) {
      throw TaskRevokedException(
        taskId: taskId,
        reason: entry.reason,
        requestedBy: entry.requestedBy,
      );
    }
  }

  /// Applies a revocation entry to the local cache.
  void _applyRevocationEntry(RevokeEntry entry, {DateTime? clock}) {
    final now = clock ?? stemNow().toUtc();
    if (entry.isExpired(now)) {
      _revocations.remove(entry.taskId);
      return;
    }
    final current = _revocations[entry.taskId];
    if (current == null || entry.version >= current.version) {
      _revocations[entry.taskId] = entry;
      if (entry.version > _latestRevocationVersion) {
        _latestRevocationVersion = entry.version;
      }
    }
  }

  /// Returns true if the task id is currently revoked.
  bool _isTaskRevoked(String taskId) {
    return _revocationFor(taskId) != null;
  }

  /// Resolves the args encoder for a handler or falls back to defaults.
  TaskPayloadEncoder _resolveArgsEncoder(TaskHandler<Object?>? handler) {
    final encoder = handler?.metadata.argsEncoder;
    payloadEncoders.register(encoder);
    return encoder ?? payloadEncoders.defaultArgsEncoder;
  }

  /// Resolves the result encoder for a handler or falls back to defaults.
  TaskPayloadEncoder _resolveResultEncoder(TaskHandler<Object?>? handler) {
    final encoder = handler?.metadata.resultEncoder;
    payloadEncoders.register(encoder);
    return encoder ?? payloadEncoders.defaultResultEncoder;
  }

  /// Decodes task arguments from the envelope using an encoder.
  Map<String, Object?> _decodeArgs(
    Envelope envelope,
    TaskPayloadEncoder fallbackEncoder,
  ) {
    final encoderId =
        envelope.headers[stemArgsEncoderHeader] ??
        (envelope.meta[stemArgsEncoderMetaKey] as String?);
    final encoder = encoderId != null
        ? payloadEncoders.resolveArgs(encoderId)
        : fallbackEncoder;
    final decoded = encoder.decode(envelope.args);
    return _castArgsMap(decoded, encoder);
  }

  /// Normalizes decoded args into a safe map for handlers.
  Map<String, Object?> _castArgsMap(Object? value, TaskPayloadEncoder encoder) {
    if (value == null) return const {};
    if (value is Map<String, Object?>) {
      return Map<String, Object?>.from(value);
    }
    if (value is Map) {
      final result = <String, Object?>{};
      value.forEach((key, entry) {
        if (key is! String) {
          throw StateError(
            'Task args encoder ${encoder.id} must use string keys, found $key',
          );
        }
        result[key] = entry;
      });
      return result;
    }
    throw StateError(
      'Task args encoder ${encoder.id} must decode to '
      'Map<String, Object?> values, got ${value.runtimeType}.',
    );
  }

  /// Coerces untyped objects into a string-keyed map.
  Map<String, Object?> _castObjectMap(Object? value) {
    if (value == null) return const {};
    if (value is Map<String, Object?>) {
      return Map<String, Object?>.from(value);
    }
    if (value is Map) {
      final result = <String, Object?>{};
      value.forEach((key, entry) {
        if (key is String) {
          result[key] = entry;
        }
      });
      return result;
    }
    return const {};
  }

  /// Coerces untyped objects into a string-keyed string map.
  Map<String, String> _castStringMap(Object? value) {
    if (value == null) return const {};
    if (value is Map<String, String>) {
      return Map<String, String>.from(value);
    }
    if (value is Map) {
      final result = <String, String>{};
      value.forEach((key, entry) {
        if (key is! String) return;
        if (entry == null) return;
        result[key] = entry is String ? entry : entry.toString();
      });
      return result;
    }
    return const {};
  }

  /// Parses a duration from envelope metadata values.
  Duration? _durationFromMeta(Object? value) {
    if (value == null) return null;
    if (value is Duration) return value;
    if (value is num) {
      return Duration(milliseconds: value.toInt());
    }
    final parsed = value is String
        ? int.tryParse(value)
        : int.tryParse(value.toString());
    if (parsed != null) {
      return Duration(milliseconds: parsed);
    }
    final fallback = value is String
        ? double.tryParse(value)
        : double.tryParse(value.toString());
    if (fallback != null) {
      return Duration(milliseconds: fallback.toInt());
    }
    return null;
  }

  /// Resolves the hard time limit from metadata overrides or options.
  Duration? _resolveHardTimeLimit(Envelope envelope, TaskOptions options) {
    final override = _durationFromMeta(envelope.meta['stem.timeLimitMs']);
    return override ?? options.hardTimeLimit;
  }

  /// Resolves the soft time limit from metadata overrides or options.
  Duration? _resolveSoftTimeLimit(Envelope envelope, TaskOptions options) {
    final override = _durationFromMeta(envelope.meta['stem.softTimeLimitMs']);
    return override ?? options.softTimeLimit;
  }

  /// Returns true when a task result should not be persisted.
  bool _shouldIgnoreResult(Envelope envelope) {
    final value = envelope.meta['stem.ignoreResult'];
    if (value is bool) return value;
    if (value is num) return value != 0;
    if (value is String) {
      final normalized = value.toLowerCase();
      if (normalized == 'true' || normalized == '1' || normalized == 'yes') {
        return true;
      }
      if (normalized == 'false' || normalized == '0' || normalized == 'no') {
        return false;
      }
    }
    return false;
  }

  /// Persists a terminal status with backend arbitration when available.
  ///
  /// Terminal writes use the optional backend arbitration capability so a
  /// late duplicate delivery cannot replace a terminal result persisted by a
  /// different worker. Non-capable custom backends retain the historical
  /// unconditional write behavior.
  Future<_TerminalWriteResult> _writeTerminalStatus(TaskStatus status) async {
    final candidate = backend;
    if (candidate is AtomicTerminalResultStore &&
        (candidate as AtomicTerminalResultStore).supportsAtomicTerminalWrites) {
      final atomic = candidate as AtomicTerminalResultStore;
      final applied = await atomic.setTerminalIfAbsent(status);
      if (!applied) {
        final existing = await backend.get(status.id);
        if (existing != null && existing.state.isTerminal) {
          StemMetrics.instance.increment(
            'stem.tasks.terminal_write_lost',
            tags: {'state': status.state.name},
          );
          return _TerminalWriteResult(applied: false, status: existing);
        }
      }
      return _TerminalWriteResult(applied: applied, status: status);
    }

    await backend.set(
      status.id,
      status.state,
      payload: status.payload,
      error: status.error,
      attempt: status.attempt,
      meta: status.meta,
    );
    return _TerminalWriteResult(applied: true, status: status);
  }

  /// Builds status metadata for result backend writes.
  Map<String, Object?> _statusMeta(
    Envelope envelope,
    TaskPayloadEncoder resultEncoder, {
    Map<String, Object?> extra = const {},
  }) {
    final merged = <String, Object?>{
      for (final entry in envelope.meta.entries)
        if (entry.key != _terminalFailureEnvelopeKey) entry.key: entry.value,
      'task': envelope.name,
      'stem.task': envelope.name,
      'queue': envelope.queue,
      'stem.queue': envelope.queue,
      ...extra,
    };
    return _withResultEncoderMeta(merged, resultEncoder);
  }

  /// Adds encoder metadata to a result status payload.
  Map<String, Object?> _withResultEncoderMeta(
    Map<String, Object?> meta,
    TaskPayloadEncoder encoder,
  ) {
    return {...meta, stemResultEncoderMetaKey: encoder.id};
  }

  /// Marks revoked deliveries and ensures the broker is acknowledged.
  Future<_TaskCompletion> _handleRevokedDelivery(
    Delivery delivery,
    Envelope envelope,
    TaskPayloadEncoder resultEncoder, {
    String? groupId,
  }) async {
    final revokeEntry = _revocationFor(envelope.id);
    final meta = _statusMeta(
      envelope,
      resultEncoder,
      extra: {'queue': envelope.queue, 'worker': consumerName, 'revoked': true},
    );
    if (revokeEntry?.reason != null) {
      meta['revokedReason'] = revokeEntry!.reason;
    }
    if (revokeEntry?.requestedBy != null) {
      meta['revokedBy'] = revokeEntry!.requestedBy;
    }
    if (revokeEntry != null) {
      meta['revokedAt'] = revokeEntry.issuedAt.toIso8601String();
    }
    final status = TaskStatus(
      id: envelope.id,
      state: TaskState.cancelled,
      attempt: envelope.attempt,
      meta: meta,
    );
    final terminal = await _writeTerminalStatus(status);
    if (!terminal.applied) {
      await _acknowledgements.tryAcknowledge(
        delivery,
        envelope: envelope,
        phase: 'terminal revocation duplicate',
      );
      return _TaskCompletion(
        state: terminal.status.state,
        terminalWriteOwned: false,
      );
    }
    await broker.ack(delivery);
    StemTracer.instance.addEvent(
      revokeEntry == null ? 'stem.task.cancelled' : 'stem.task.revoked',
      attributes: {
        'stem.task': envelope.name,
        'stem.queue': envelope.queue,
        'stem.task.attempt': envelope.attempt,
      },
    );
    if (groupId != null) {
      await backend.addGroupResult(groupId, status);
    }
    StemMetrics.instance.increment(
      'stem.tasks.revoked',
      tags: {'task': envelope.name, 'queue': envelope.queue},
    );
    stemLogger.info(
      'Task {task} revoked',
      Context(
        _logContext({
          'task': envelope.name,
          'id': envelope.id,
          'queue': envelope.queue,
          'worker': consumerName ?? 'unknown',
        }),
      ),
    );
    _emitEvent(
      WorkerEvent(
        type: WorkerEventType.revoked,
        envelope: envelope,
        data: {
          'reason': revokeEntry?.reason,
          'requestedBy': revokeEntry?.requestedBy,
        },
      ),
    );
    await _signals.taskRevoked(
      envelope,
      _workerInfoSnapshot,
      reason: revokeEntry?.reason ?? 'revoked',
    );
    _revocations.remove(envelope.id);
    return const _TaskCompletion(
      state: TaskState.cancelled,
      terminalWriteOwned: true,
    );
  }

  /// Returns true when the delivery is past its expiration time.
  bool _isExpired(Envelope envelope) {
    final value = envelope.meta['stem.expiresAt'];
    if (value == null) return false;
    final expiresAt = value is DateTime
        ? value
        : DateTime.tryParse(value.toString());
    if (expiresAt == null) return false;
    return stemNow().isAfter(expiresAt);
  }

  /// Marks expired deliveries and acknowledges them.
  Future<_TaskCompletion> _handleExpiredDelivery(
    Delivery delivery,
    Envelope envelope,
    TaskPayloadEncoder resultEncoder,
  ) async {
    final meta = _statusMeta(
      envelope,
      resultEncoder,
      extra: {
        'queue': envelope.queue,
        'worker': consumerName,
        'expiredAt': stemNow().toIso8601String(),
        'stem.expired': true,
      },
    );
    final status = TaskStatus(
      id: envelope.id,
      state: TaskState.cancelled,
      attempt: envelope.attempt,
      error: const TaskError(
        type: 'TaskExpired',
        message: 'Task expired before execution',
      ),
      meta: meta,
    );
    final terminal = await _writeTerminalStatus(status);
    await _acknowledgements.tryAcknowledge(
      delivery,
      envelope: envelope,
      phase: terminal.applied
          ? 'expired task'
          : 'terminal expiration duplicate',
    );
    return _TaskCompletion(
      state: terminal.status.state,
      terminalWriteOwned: terminal.applied,
    );
  }

  /// Permanently rejects a delivery whose arguments cannot be decoded.
  ///
  /// A payload-decoding error is a poison message, not a handler failure. It
  /// cannot be repaired by retrying the same bytes, so the delivery is
  /// terminally failed and dead-lettered even when the task's normal retry
  /// policy allows handler retries.
  Future<_TaskCompletion> _handlePayloadDecodeFailure(
    Delivery delivery,
    Envelope envelope,
    TaskPayloadEncoder resultEncoder,
    Object error,
    StackTrace stack,
    String? groupId,
  ) async {
    final meta = _statusMeta(
      envelope,
      resultEncoder,
      extra: {
        'queue': envelope.queue,
        'worker': consumerName,
        'failedAt': stemNow().toIso8601String(),
        'invalidPayload': true,
      },
    );
    final status = TaskStatus(
      id: envelope.id,
      state: TaskState.failed,
      attempt: envelope.attempt,
      error: TaskError(
        type: error.runtimeType.toString(),
        message: error.toString(),
        stack: stack.toString(),
        meta: const {'reason': 'invalid-payload'},
      ),
      meta: meta,
    );
    final terminal = await _writeTerminalStatus(status);
    if (!terminal.applied) {
      await _acknowledgements.tryAcknowledge(
        delivery,
        envelope: envelope,
        phase: 'terminal invalid-payload duplicate',
      );
      return _TaskCompletion(
        state: terminal.status.state,
        terminalWriteOwned: false,
      );
    }

    await _deadLetterOrDiscard(
      delivery,
      reason: 'invalid-payload',
      meta: {
        'error': error.toString(),
        'errorType': error.runtimeType.toString(),
      },
    );
    if (groupId != null) {
      await backend.addGroupResult(groupId, status);
    }
    StemMetrics.instance.increment(
      'stem.tasks.invalid_payload',
      tags: {'task': envelope.name, 'queue': envelope.queue},
    );
    StemMetrics.instance.increment(
      'stem.tasks.failed',
      tags: {'task': envelope.name, 'queue': envelope.queue},
    );
    _failedCount += 1;
    stemLogger.error(
      'Task {task} payload decoding failed',
      Context(
        _deliveryLogContext(
          envelope,
          extra: {
            'error': error.toString(),
            'stack': stack.toString(),
            'reason': 'invalid-payload',
          },
        ),
      ),
    );
    _emitEvent(
      WorkerEvent(
        type: WorkerEventType.failed,
        envelope: envelope,
        error: error,
        stackTrace: stack,
        data: const {'reason': 'invalid-payload'},
      ),
    );
    await _signals.taskFailed(
      envelope,
      _workerInfoSnapshot,
      error: error,
      stackTrace: stack,
    );
    return const _TaskCompletion(
      state: TaskState.failed,
      terminalWriteOwned: true,
    );
  }

  /// Processes control-plane revoke commands and updates the cache.
  Future<Map<String, Object?>> _processRevokeCommand(
    ControlCommandMessage command,
  ) async {
    final payload = command.payload;
    final namespaceOverride = (payload['namespace'] as String?)?.trim();
    final defaultNamespace =
        namespaceOverride != null && namespaceOverride.isNotEmpty
        ? namespaceOverride
        : namespace;
    final rawRevocations = (payload['revocations'] as List?) ?? const [];
    final requester = (payload['requester'] as String?)?.trim();
    final now = stemNow().toUtc();

    final entries = <RevokeEntry>[];
    for (final raw in rawRevocations) {
      if (raw is! Map) continue;
      final map = raw.cast<String, Object?>();
      final taskId = (map['taskId'] as String?)?.trim();
      if (taskId == null || taskId.isEmpty) continue;
      final targetNamespace = (map['namespace'] as String?)?.trim();
      final entryNamespace =
          targetNamespace != null && targetNamespace.isNotEmpty
          ? targetNamespace
          : defaultNamespace;
      if (entryNamespace != namespace) {
        continue;
      }
      final issuedAtStr = (map['issuedAt'] as String?)?.trim();
      DateTime issuedAt;
      if (issuedAtStr != null && issuedAtStr.isNotEmpty) {
        issuedAt = DateTime.parse(issuedAtStr).toUtc();
      } else {
        issuedAt = now;
      }
      final expiresAtStr = (map['expiresAt'] as String?)?.trim();
      final expiresAt = expiresAtStr != null && expiresAtStr.isNotEmpty
          ? DateTime.parse(expiresAtStr).toUtc()
          : null;
      final versionValue = map['version'];
      final version = versionValue is num
          ? versionValue.toInt()
          : generateRevokeVersion();
      final terminate = map['terminate'] == true;
      final reason = (map['reason'] as String?)?.trim();
      final requestedBy = (map['requestedBy'] as String?)?.trim() ?? requester;

      entries.add(
        RevokeEntry(
          namespace: entryNamespace,
          taskId: taskId,
          version: version,
          issuedAt: issuedAt,
          terminate: terminate,
          reason: reason,
          requestedBy: requestedBy,
          expiresAt: expiresAt,
        ),
      );
    }

    final result = await _applyRevocationEntries(entries);
    result['latestVersion'] = _latestRevocationVersion;
    result['namespace'] = namespace;
    return result;
  }

  /// Applies revocation entries from a control-plane payload.
  Future<Map<String, Object?>> _applyRevocationEntries(
    List<RevokeEntry> entries,
  ) async {
    if (entries.isEmpty) {
      return {
        'tasks': const <String>[],
        'revoked': 0,
        'inflight': const <String>[],
      };
    }

    final now = stemNow().toUtc();
    final applied = <String>[];
    final inflight = <String>[];
    final ignored = <String>[];
    final expired = <String>[];

    final store = revokeStore;
    if (store != null) {
      try {
        await store.upsertAll(entries);
        await store.pruneExpired(namespace, now);
      } on Object catch (error, stack) {
        stemLogger.warning(
          'Failed to persist revocations: $error',
          Context(_logContext({'stack': stack.toString()})),
        );
        throw StateError('Failed to persist revocations: $error');
      }
    }

    for (final entry in entries) {
      if (entry.namespace != namespace) {
        continue;
      }
      if (entry.isExpired(now)) {
        _revocations.remove(entry.taskId);
        expired.add(entry.taskId);
        continue;
      }
      final current = _revocations[entry.taskId];
      if (current != null && entry.version <= current.version) {
        ignored.add(entry.taskId);
        continue;
      }
      _revocations[entry.taskId] = entry;
      if (entry.version > _latestRevocationVersion) {
        _latestRevocationVersion = entry.version;
      }
      applied.add(entry.taskId);
      if (_deliveryTracker.containsEnvelopeId(entry.taskId)) {
        inflight.add(entry.taskId);
      }
    }

    _pruneExpiredLocalRevocations(now);

    return {
      'tasks': applied,
      'revoked': applied.length,
      if (inflight.isNotEmpty) 'inflight': inflight,
      if (ignored.isNotEmpty) 'ignored': ignored,
      if (expired.isNotEmpty) 'expired': expired,
    };
  }

  List<String> _extractQueueTargets(Map<String, Object?> payload) {
    final queues = <String>{};
    final queue = (payload['queue'] as String?)?.trim();
    if (queue != null && queue.isNotEmpty) {
      queues.add(queue);
    }
    final rawQueues = payload['queues'];
    if (rawQueues is List) {
      for (final value in rawQueues) {
        if (value is! String) {
          continue;
        }
        final queueName = value.trim();
        if (queueName.isNotEmpty) {
          queues.add(queueName);
        }
      }
    }
    return queues.toList()..sort();
  }

  Future<Map<String, Object?>> _processQueuePauseCommand(
    ControlCommandMessage command, {
    required bool paused,
  }) async {
    final payload = command.payload;
    final namespaceOverride = (payload['namespace'] as String?)?.trim();
    if (namespaceOverride != null &&
        namespaceOverride.isNotEmpty &&
        namespaceOverride != namespace) {
      return {
        'queues': const <String>[],
        'updated': 0,
        'paused': _pausedQueueNames(),
        'namespace': namespace,
      };
    }
    final queues = _extractQueueTargets(payload);
    if (queues.isEmpty) {
      throw StateError('Queue control command requires at least one queue.');
    }

    final now = stemNow().toUtc();
    final requester = (payload['requester'] as String?)?.trim();
    final reason = (payload['reason'] as String?)?.trim();
    final baseVersion = generateRevokeVersion();
    final entries = <RevokeEntry>[];
    for (var i = 0; i < queues.length; i += 1) {
      entries.add(
        RevokeEntry(
          namespace: namespace,
          taskId: _queuePauseTaskId(queues[i]),
          version: baseVersion + i,
          issuedAt: now,
          reason: reason,
          requestedBy: requester,
          expiresAt: paused ? null : now,
        ),
      );
    }

    final store = revokeStore;
    if (store != null) {
      try {
        await store.upsertAll(entries);
        await store.pruneExpired(namespace, now);
      } on Object catch (error, stack) {
        stemLogger.warning(
          'Failed to persist queue pause state: $error',
          Context(_logContext({'stack': stack.toString()})),
        );
        throw StateError('Failed to persist queue pause state: $error');
      }
    }

    for (final entry in entries) {
      _applyQueuePauseEntry(entry, clock: now);
    }
    _pruneExpiredQueuePauses(now);
    await _refreshQueueSubscriptions();

    return {
      'queues': queues,
      'updated': queues.length,
      'persisted': store != null,
      'paused': _pausedQueueNames(),
      'namespace': namespace,
    };
  }

  /// Starts the control-plane subscription for revoke and shutdown commands.
  void _startControlPlane() {
    final controlQueues = <String>{
      ControlQueueNames.worker(namespace, _workerIdentifier),
      ControlQueueNames.broadcast(namespace),
    };
    for (final queueName in controlQueues) {
      if (_consumer.contains(queueName)) {
        continue;
      }
      _consumer.subscribe(
        name: queueName,
        routing: RoutingSubscription.singleQueue(queueName),
        consumerName: '$_workerIdentifier-control',
        onDelivery: _processControlCommandDelivery,
        onDeliveryError: (delivery, error, stack) {
          stemLogger.warning(
            'Control command error: $error',
            Context(
              _logContext({
                'queue': queueName,
                'task': delivery.envelope.id,
                'stack': stack.toString(),
              }),
            ),
          );
        },
        onStreamError: (error, stack) {
          stemLogger.warning(
            'Control channel error: $error',
            Context(
              _logContext({'queue': queueName, 'stack': stack.toString()}),
            ),
          );
        },
      );
    }
  }

  /// Processes an incoming control command delivery.
  Future<void> _processControlCommandDelivery(Delivery delivery) async {
    try {
      final envelope = delivery.envelope;
      if (envelope.name != ControlEnvelopeTypes.command) {
        await broker.ack(delivery);
        return;
      }
      final command = controlCommandFromEnvelope(envelope);
      await _handleControlCommand(command);
      await broker.ack(delivery);
    } on Object catch (error, stack) {
      stemLogger.warning(
        'Failed to process control command: $error',
        Context(_logContext({'stack': stack.toString()})),
      );
      try {
        await broker.ack(delivery);
      } on Object {
        // Ignore ack failures for control channel cleanup.
      }
    }
  }

  /// Dispatches control command handlers based on message type.
  ///
  /// This method is the entry point for the control plane. It routes commands
  /// like `revoke`, `inspect`, and `stats` to their respective implementations
  /// and ensures a reply is sent back to the requester.
  Future<void> _handleControlCommand(ControlCommandMessage command) async {
    await _signals.controlCommandReceived(_workerInfoSnapshot, command);

    ControlReplyMessage reply;
    try {
      switch (command.type) {
        case 'ping':
          reply = ControlReplyMessage(
            requestId: command.requestId,
            workerId: _workerIdentifier,
            status: 'ok',
            payload: {
              'timestamp': stemNow().toUtc().toIso8601String(),
              'queue': primaryQueue,
              'inflight': _inflight,
              'subscriptions': _subscriptionMetadata(),
            },
          );
        case 'stats':
          reply = ControlReplyMessage(
            requestId: command.requestId,
            workerId: _workerIdentifier,
            status: 'ok',
            payload: _buildStatsSnapshot(),
          );
        case 'inspect':
          final includeRevoked = command.payload['includeRevoked'] != false;
          reply = ControlReplyMessage(
            requestId: command.requestId,
            workerId: _workerIdentifier,
            status: 'ok',
            payload: _buildInspectSnapshot(includeRevoked: includeRevoked),
          );
        case 'revoke':
          try {
            final result = await _processRevokeCommand(command);
            reply = ControlReplyMessage(
              requestId: command.requestId,
              workerId: _workerIdentifier,
              status: 'ok',
              payload: result,
            );
          } on Object catch (error, stack) {
            stemLogger.warning(
              'Failed to apply revocations: $error',
              Context(_logContext({'stack': stack.toString()})),
            );
            reply = ControlReplyMessage(
              requestId: command.requestId,
              workerId: _workerIdentifier,
              status: 'error',
              error: {
                'message': 'Failed to apply revocations',
                'detail': error.toString(),
              },
            );
          }
        case 'queue_pause':
          final result = await _processQueuePauseCommand(
            command,
            paused: true,
          );
          reply = ControlReplyMessage(
            requestId: command.requestId,
            workerId: _workerIdentifier,
            status: 'ok',
            payload: result,
          );
        case 'queue_resume':
          final result = await _processQueuePauseCommand(
            command,
            paused: false,
          );
          reply = ControlReplyMessage(
            requestId: command.requestId,
            workerId: _workerIdentifier,
            status: 'ok',
            payload: result,
          );
        case 'queue_status':
          reply = ControlReplyMessage(
            requestId: command.requestId,
            workerId: _workerIdentifier,
            status: 'ok',
            payload: {
              'namespace': namespace,
              'paused': _pausedQueueNames(),
              'subscriptions': _subscriptionMetadata(),
            },
          );
        case 'shutdown':
          final mode = _parseShutdownMode(command.payload['mode'] as String?);
          final summary = await _handleShutdownRequest(mode);
          reply = ControlReplyMessage(
            requestId: command.requestId,
            workerId: _workerIdentifier,
            status: 'ok',
            payload: summary,
          );
        default:
          reply = ControlReplyMessage(
            requestId: command.requestId,
            workerId: _workerIdentifier,
            status: 'error',
            error: {'message': 'Unknown control command ${command.type}'},
          );
      }
    } on Object catch (error, stack) {
      stemLogger.warning(
        'Control command handler failed: $error',
        Context(_logContext({'stack': stack.toString()})),
      );
      reply = ControlReplyMessage(
        requestId: command.requestId,
        workerId: _workerIdentifier,
        status: 'error',
        error: {'message': error.toString(), 'stack': stack.toString()},
      );
    }

    await _sendControlReply(reply);
    await _signals.controlCommandCompleted(
      _workerInfoSnapshot,
      command,
      status: reply.status,
      response: reply.payload.isNotEmpty ? reply.payload : null,
      error: reply.error,
    );
  }

  /// Publishes a control reply message to the control reply queue.
  Future<void> _sendControlReply(ControlReplyMessage reply) async {
    final queueName = ControlQueueNames.reply(namespace, reply.requestId);
    try {
      await broker.publish(reply.toEnvelope(queue: queueName));
    } on Object catch (error, stack) {
      stemLogger.warning(
        'Failed to publish control reply: $error',
        Context(_logContext({'queue': queueName, 'stack': stack.toString()})),
      );
    }
  }

  /// Builds subscription metadata for control-plane snapshots.
  Map<String, Object?> _subscriptionMetadata() => {
    'queues': subscriptionQueues,
    if (subscriptionBroadcasts.isNotEmpty) 'broadcasts': subscriptionBroadcasts,
  };

  /// Internal helper to build a stats snapshot for the control plane.
  ///
  /// Collects metrics from the broker, active deliveries, and the isolate pool
  /// to provide a comprehensive view of worker health.
  Map<String, Object?> _buildStatsSnapshot() {
    final now = stemNow().toUtc();
    final activeTasks = _activeDeliveries.entries.map((entry) {
      final delivery = entry.value;
      final envelope = delivery.envelope;
      final runtime = now.difference(delivery.startedAt);
      return {
        'id': envelope.id,
        'task': envelope.name,
        'queue': delivery.queue,
        'attempt': envelope.attempt,
        'runtimeMs': runtime.inMilliseconds,
        'startedAt': delivery.startedAt.toIso8601String(),
      };
    }).toList();

    final queues = Map<String, int>.from(_inflightPerQueue);

    return {
      'timestamp': now.toIso8601String(),
      'namespace': namespace,
      'queue': primaryQueue,
      'host': Platform.localHostname,
      'pid': pid,
      'concurrency': _currentConcurrency,
      'maxConcurrency': concurrency,
      'autoscaleEnabled': autoscaleConfig.enabled,
      'prefetch': prefetch,
      'inflight': _inflight,
      'queues': queues,
      'pausedQueues': _pausedQueueNames(),
      'active': activeTasks,
      'subscriptions': _subscriptionMetadata(),
      'lastLeaseRenewalMsAgo': _lastLeaseRenewal == null
          ? null
          : now.difference(_lastLeaseRenewal!).inMilliseconds,
      'lastQueueDepth': _lastQueueDepth,
    };
  }

  /// Builds a detailed inspect snapshot for control commands.
  Map<String, Object?> _buildInspectSnapshot({bool includeRevoked = true}) {
    final now = stemNow().toUtc();
    final active = _activeDeliveries.values.map((delivery) {
      final envelope = delivery.envelope;
      final runtime = now.difference(delivery.startedAt);
      final leaseAge = delivery.lastLeaseRenewal != null
          ? now.difference(delivery.lastLeaseRenewal!)
          : null;
      return {
        'id': envelope.id,
        'task': envelope.name,
        'queue': delivery.queue,
        'attempt': envelope.attempt,
        'runtimeMs': runtime.inMilliseconds,
        'startedAt': delivery.startedAt.toIso8601String(),
        if (leaseAge != null) 'lastLeaseRenewalMsAgo': leaseAge.inMilliseconds,
        'status': 'running',
      };
    }).toList();

    final revoked = includeRevoked
        ? _revocations.values
              .where((entry) => !entry.isExpired(now))
              .map((entry) => entry.toJson())
              .toList()
        : const <Map<String, Object?>>[];

    return {
      'timestamp': now.toIso8601String(),
      'inflight': _inflight,
      'active': active,
      'pausedQueues': _pausedQueueNames(),
      if (includeRevoked) 'revoked': revoked,
    };
  }

  /// Returns a [TaskControlHandler] that manages signals from isolate tasks.
  ///
  /// The handler processes [HeartbeatSignal]s, [ExtendLeaseSignal]s,
  /// [ProgressSignal]s, and [EnqueueTaskSignal]s by delegating back to the
  /// worker's core components.
  TaskControlHandler _controlHandler(TaskContext context) {
    return (signal) async {
      if (signal is HeartbeatSignal) {
        context.heartbeat();
      } else if (signal is ExtendLeaseSignal) {
        await context.extendLease(signal.by);
      } else if (signal is ProgressSignal) {
        await context.progress(signal.percentComplete, data: signal.data);
      } else if (signal is EnqueueTaskSignal) {
        try {
          final options = TaskOptions.fromJson(signal.request.options);
          final enqueueOptions = signal.request.enqueueOptions != null
              ? TaskEnqueueOptions.fromJson(
                  signal.request.enqueueOptions!.cast<String, Object?>(),
                )
              : null;
          final notBefore = signal.request.notBefore;
          final enqueuer = _enqueuer;
          if (enqueuer == null) {
            signal.replyPort.send(
              const TaskEnqueueResponse(error: 'No enqueuer configured'),
            );
            return;
          }
          final taskId = await enqueuer.enqueue(
            signal.request.name,
            args: signal.request.args,
            headers: signal.request.headers,
            options: options,
            notBefore: notBefore,
            meta: signal.request.meta,
            enqueueOptions: enqueueOptions,
          );
          signal.replyPort.send(TaskEnqueueResponse(taskId: taskId));
        } on Exception catch (error) {
          signal.replyPort.send(
            TaskEnqueueResponse(error: error.toString()),
          );
        }
      } else if (signal is StartWorkflowSignal) {
        try {
          final workflows = this.workflows;
          if (workflows == null) {
            signal.replyPort.send(
              const StartWorkflowResponse(
                error: 'No workflow caller configured',
              ),
            );
            return;
          }
          final runId = await workflows.startWorkflowRef(
            _workerWorkflowRef(signal.request.workflowName),
            signal.request.params,
            parentRunId: signal.request.parentRunId,
            ttl: signal.request.ttlMs == null
                ? null
                : Duration(milliseconds: signal.request.ttlMs!),
            cancellationPolicy: WorkflowCancellationPolicy.fromJson(
              signal.request.cancellationPolicy,
            ),
          );
          signal.replyPort.send(StartWorkflowResponse(runId: runId));
        } on Exception catch (error) {
          signal.replyPort.send(
            StartWorkflowResponse(error: error.toString()),
          );
        }
      } else if (signal is WaitForWorkflowSignal) {
        try {
          final workflows = this.workflows;
          if (workflows == null) {
            signal.replyPort.send(
              const WaitForWorkflowResponse(
                error: 'No workflow caller configured',
              ),
            );
            return;
          }
          final result = await workflows.waitForWorkflowRef(
            signal.request.runId,
            _workerWorkflowRef(signal.request.workflowName),
            pollInterval: signal.request.pollIntervalMs == null
                ? const Duration(milliseconds: 100)
                : Duration(milliseconds: signal.request.pollIntervalMs!),
            timeout: signal.request.timeoutMs == null
                ? null
                : Duration(milliseconds: signal.request.timeoutMs!),
          );
          signal.replyPort.send(
            WaitForWorkflowResponse(
              result: result?.toJson(),
            ),
          );
        } on Exception catch (error) {
          signal.replyPort.send(
            WaitForWorkflowResponse(error: error.toString()),
          );
        }
      } else if (signal is EmitWorkflowEventSignal) {
        try {
          final workflowEvents = this.workflowEvents;
          if (workflowEvents == null) {
            signal.replyPort.send(
              const EmitWorkflowEventResponse(
                error: 'No workflow event emitter configured',
              ),
            );
            return;
          }
          await workflowEvents.emitValue<Map<String, Object?>>(
            signal.request.topic,
            signal.request.payload,
          );
          signal.replyPort.send(const EmitWorkflowEventResponse());
        } on Exception catch (error) {
          signal.replyPort.send(
            EmitWorkflowEventResponse(error: error.toString()),
          );
        }
      }
    };
  }

  WorkflowRef<Map<String, Object?>, Object?> _workerWorkflowRef(String name) {
    return WorkflowRef<Map<String, Object?>, Object?>(
      name: name,
      encodeParams: (params) => params,
    );
  }

  static int _normalizeConcurrency(int? value) =>
      math.max(1, value ?? Platform.numberOfProcessors);

  static int _calculatePrefetch(
    int? provided,
    int concurrency,
    int multiplier,
  ) => math.max(1, provided ?? concurrency * multiplier);

  static WorkerAutoscaleConfig _resolveAutoscaleConfig(
    WorkerAutoscaleConfig? provided,
    int normalizedConcurrency,
  ) {
    if (provided == null || !provided.enabled) {
      return const WorkerAutoscaleConfig.disabled();
    }
    final min = math.max(1, provided.minConcurrency);
    final rawMax = provided.maxConcurrency ?? normalizedConcurrency;
    final max = math.max(min, math.min(rawMax, normalizedConcurrency));
    final scaleUpStep = math.max(1, provided.scaleUpStep);
    final scaleDownStep = math.max(1, provided.scaleDownStep);
    final backlogPerIsolate = provided.backlogPerIsolate <= 0
        ? 1.0
        : provided.backlogPerIsolate;
    final tick = provided.tick <= const Duration(milliseconds: 100)
        ? const Duration(seconds: 1)
        : provided.tick;
    final idle = provided.idlePeriod <= Duration.zero
        ? const Duration(seconds: 30)
        : provided.idlePeriod;
    final upCooldown = provided.scaleUpCooldown <= Duration.zero
        ? const Duration(seconds: 1)
        : provided.scaleUpCooldown;
    final downCooldown = provided.scaleDownCooldown <= Duration.zero
        ? const Duration(seconds: 1)
        : provided.scaleDownCooldown;
    return WorkerAutoscaleConfig(
      enabled: true,
      minConcurrency: math.min(min, max),
      maxConcurrency: max,
      scaleUpStep: scaleUpStep,
      scaleDownStep: scaleDownStep,
      backlogPerIsolate: backlogPerIsolate,
      idlePeriod: idle,
      tick: tick,
      scaleUpCooldown: upCooldown,
      scaleDownCooldown: downCooldown,
    );
  }
}

/// An event emitted during worker operation.
///
/// Provides details about task lifecycle, errors, and progress.
class WorkerEvent implements StemEvent {
  /// Creates a worker event.
  ///
  /// [type] indicates the event kind. [envelope] provides task details for
  /// relevant events. [envelopeId] identifies the task for heartbeats.
  /// [error] and [stackTrace] capture exceptions. [progress] shows completion
  /// percentage. [data] holds additional event-specific information.
  WorkerEvent({
    required this.type,
    DateTime? timestamp,
    this.envelope,
    this.envelopeId,
    this.error,
    this.stackTrace,
    this.progress,
    this.data,
  }) : timestamp = timestamp ?? stemNow();

  /// The type of event.
  final WorkerEventType type;

  /// Time when the event was created.
  final DateTime timestamp;

  /// The envelope associated with the event, if applicable.
  final Envelope? envelope;

  /// The envelope ID for heartbeat events.
  final String? envelopeId;

  /// The error that occurred, if any.
  final Object? error;

  /// The stack trace for the error.
  final StackTrace? stackTrace;

  /// The progress percentage, if reporting progress.
  final double? progress;

  /// Additional data for the event.
  final Map<String, Object?>? data;

  /// Returns the decoded data value for [key], or `null` when absent.
  T? dataValue<T>(String key, {Codec<T, Object?>? codec}) {
    final payload = data;
    if (payload == null) return null;
    return payload.value<T>(key, codec: codec);
  }

  /// Returns the decoded data value for [key], or [fallback] when absent.
  T dataValueOr<T>(String key, T fallback, {Codec<T, Object?>? codec}) {
    final payload = data;
    if (payload == null) return fallback;
    return payload.valueOr<T>(key, fallback, codec: codec);
  }

  /// Returns the decoded data value for [key], throwing when absent.
  T requiredDataValue<T>(String key, {Codec<T, Object?>? codec}) {
    final payload = data;
    if (payload == null) {
      throw StateError('WorkerEvent.data does not contain "$key".');
    }
    return payload.requiredValue<T>(key, codec: codec);
  }

  /// Decodes the full data payload as a typed DTO with [codec].
  T? dataAs<T>({required Codec<T, Object?> codec}) {
    final payload = data;
    if (payload == null) return null;
    return codec.decode(payload);
  }

  /// Decodes the full data payload as a typed DTO with a JSON decoder.
  T? dataJson<T>({
    required T Function(Map<String, dynamic> payload) decode,
    String? typeName,
  }) {
    final payload = data;
    if (payload == null) return null;
    return PayloadCodec<T>.json(
      decode: decode,
      typeName: typeName,
    ).decode(payload);
  }

  /// Decodes the full data payload as a typed DTO with a version-aware JSON
  /// decoder.
  T? dataVersionedJson<T>({
    required int version,
    required T Function(Map<String, dynamic> payload, int version) decode,
    int? defaultDecodeVersion,
    String? typeName,
  }) {
    final payload = data;
    if (payload == null) return null;
    return PayloadCodec<T>.versionedJson(
      version: version,
      decode: decode,
      defaultDecodeVersion: defaultDecodeVersion,
      typeName: typeName,
    ).decode(payload);
  }

  @override
  String get eventName => 'worker.${type.name}';

  @override
  DateTime get occurredAt => timestamp;

  @override
  Map<String, Object?> get attributes => {
    if (envelope != null) 'envelopeId': envelope!.id,
    if (envelope != null) 'taskName': envelope!.name,
    if (envelope != null) 'queue': envelope!.queue,
    if (envelopeId != null) 'trackedEnvelopeId': envelopeId,
    if (error != null) 'error': error.toString(),
    if (stackTrace != null) 'stackTrace': stackTrace.toString(),
    if (progress != null) 'progress': progress,
    if (data != null) 'data': data,
  };
}

/// Types of events a worker can emit.
enum WorkerEventType {
  /// A heartbeat signal for an active task.
  heartbeat,

  /// Progress update for a task.
  progress,

  /// Soft timeout warning for a task.
  timeout,

  /// Task completed successfully.
  completed,

  /// Task was retried after failure.
  retried,

  /// Task failed permanently.
  failed,

  /// Task was revoked before or during execution.
  revoked,

  /// An error occurred outside task execution.
  error,
}

class _TaskCompletion {
  const _TaskCompletion({
    required this.state,
    required this.terminalWriteOwned,
  });

  final TaskState state;
  final bool terminalWriteOwned;
}

class _TerminalWriteResult {
  const _TerminalWriteResult({
    required this.applied,
    required this.status,
  });

  final bool applied;
  final TaskStatus status;
}

/// Exception thrown when a task is revoked during execution.
class TaskRevokedException implements Exception {
  /// Creates a revoked-task exception.
  TaskRevokedException({required this.taskId, this.reason, this.requestedBy});

  /// Identifier of the revoked task.
  final String taskId;

  /// Optional reason for revocation.
  final String? reason;

  /// Optional requester identifier.
  final String? requestedBy;

  @override
  String toString() => 'Task $taskId revoked';
}
