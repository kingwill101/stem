import 'dart:async';
import 'dart:convert';

import 'package:stem/src/backend/encoding_result_backend.dart';
import 'package:stem/src/bootstrap/factories.dart';
import 'package:stem/src/bootstrap/stem_client.dart';
import 'package:stem/src/bootstrap/stem_module.dart';
import 'package:stem/src/bootstrap/stem_stack.dart';
import 'package:stem/src/canvas/canvas.dart';
import 'package:stem/src/control/revoke_store.dart';
import 'package:stem/src/core/contracts.dart';
import 'package:stem/src/core/stem.dart';
import 'package:stem/src/core/task_payload_encoder.dart';
import 'package:stem/src/core/task_result.dart';
import 'package:stem/src/core/unique_task_coordinator.dart';
import 'package:stem/src/memory.dart' show InMemoryRevokeStore;
import 'package:stem/src/memory/scheduler/in_memory_schedule_store.dart';
import 'package:stem/src/routing/routing_config.dart';
import 'package:stem/src/routing/routing_registry.dart';
import 'package:stem/src/scheduler/beat.dart';
import 'package:stem/src/scheduler/schedule_calculator.dart';
import 'package:stem/src/scheduler/schedule_spec.dart';
import 'package:stem/src/security/signing.dart';
import 'package:stem/src/worker/worker.dart';
import 'package:stem/src/worker/worker_operation_scope.dart';
import 'package:stem/src/worker/worker_run.dart';

/// Worker lifecycle surface for a managed application runtime.
abstract interface class StemWorkerHost {
  /// Whether the managed worker is currently running.
  bool get isStarted;

  /// Starts task consumption explicitly.
  Future<void> start();

  /// Stops task consumption and disposes managed resources.
  Future<void> shutdown();
}

/// Convenience bootstrap for setting up a Stem runtime with sensible defaults.
///
/// The app combines the producer, observer, and worker-host roles for
/// applications that intentionally own all three. Narrower processes should
/// depend on [StemProducer] or [StemObserver] instead.
abstract interface class StemTaskApp
    implements TaskResultCaller, StemWorkerHost {}

/// Convenience bootstrap for setting up a Stem runtime with sensible defaults.
class StemApp implements StemTaskApp {
  StemApp._({
    required this.module,
    required this.registry,
    required this.broker,
    required this.backend,
    required this.stem,
    required this.worker,
    required List<Future<void> Function()> disposers,
    ScheduleStore? scheduleStore,
    bool embedBeat = true,
    this.namespace = 'stem',
  }) : _disposers = disposers,
       scheduleStore = scheduleStore ?? InMemoryScheduleStore(),
       _embedBeat = embedBeat {
    canvas = Canvas(
      broker: broker,
      backend: backend,
      registry: registry,
      encoderRegistry: stem.payloadEncoders,
    );
  }

  /// Task registry containing all registered handlers.
  final TaskRegistry registry;

  /// Optional default bundle registered into this app.
  final StemModule? module;

  /// Active broker instance used by the helper.
  final QueueBroker broker;

  /// Optional result backend used by the helper.
  final ResultBackend backend;

  /// Stem facade used to enqueue tasks.
  final Stem stem;

  /// Worker managed by the helper.
  final Worker worker;

  /// Schedule store holding recurring entries registered on task handles.
  ///
  /// Defaults to a process-local [InMemoryScheduleStore] shared with the
  /// embedded [Beat] started by [start]. Custom (shared) stores are not
  /// auto-embedded: run a separate Beat process for those (see below).
  final ScheduleStore scheduleStore;

  /// Logical namespace shared by this app's default broker and worker
  /// heartbeat/control channels (`stem` unless configured).
  ///
  /// Custom broker/backend factories keep their own adapter namespaces
  /// (advanced override); the app-level value applies to resources the
  /// app constructs itself.
  final String namespace;

  final bool _embedBeat;

  /// Canvas facade used for chains, groups, and chords.
  late final Canvas canvas;

  final List<Future<void> Function()> _disposers;

  bool _started = false;
  Future<void>? _startFuture;
  Future<void>? _shutdownFuture;
  Future<WorkerRunOutcome>? _runWorkerFuture;
  final Completer<void> _runCancellation = Completer<void>();

  /// Whether the managed worker has been started.
  @override
  bool get isStarted => _started;

  /// Registers an additional task handler with the underlying registry.
  void register(TaskHandler<Object?> handler) => registry.register(handler);

  /// Registers [handler] with the underlying registry.
  void registerTask(TaskHandler<Object?> handler) => register(handler);

  /// Registers [handlers] with the underlying registry.
  void registerTasks(Iterable<TaskHandler<Object?>> handlers) {
    handlers.forEach(register);
  }

  /// Registers all task handlers from [module] into this app.
  void registerModule(StemModule module) {
    registerTasks(module.tasks);
  }

  /// Registers all task handlers from [modules] into this app.
  void registerModules(Iterable<StemModule> modules) {
    final merged = StemModule.combine(modules: modules);
    if (merged == null) {
      return;
    }
    registerModule(merged);
  }

  @override
  Future<String> enqueue(
    String name, {
    Map<String, Object?> args = const {},
    Map<String, String> headers = const {},
    TaskOptions options = const TaskOptions(),
    DateTime? notBefore,
    Map<String, Object?> meta = const {},
    TaskEnqueueOptions? enqueueOptions,
  }) async {
    return stem.enqueue(
      name,
      args: args,
      headers: headers,
      options: options,
      notBefore: notBefore,
      meta: meta,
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
  }) async {
    return stem.enqueueValue(
      name,
      value,
      codec: codec,
      headers: headers,
      options: options,
      notBefore: notBefore,
      meta: meta,
      enqueueOptions: enqueueOptions,
    );
  }

  @override
  Future<String> enqueueCall<TArgs, TResult>(
    TaskCall<TArgs, TResult> call, {
    TaskEnqueueOptions? enqueueOptions,
  }) async {
    return stem.enqueueCall(call, enqueueOptions: enqueueOptions);
  }

  @override
  Future<TaskStatus?> getTaskStatus(String taskId) async {
    return stem.getTaskStatus(taskId);
  }

  @override
  Future<GroupStatus?> getGroupStatus(String groupId) async {
    return stem.getGroupStatus(groupId);
  }

  @override
  Future<TaskResult<TResult>?> waitForTask<TResult extends Object?>(
    String taskId, {
    Duration? timeout,
    TResult Function(Object? payload)? decode,
    TResult Function(Map<String, dynamic> payload)? decodeJson,
    TResult Function(Map<String, dynamic> payload, int version)?
    decodeVersionedJson,
  }) async {
    return stem.waitForTask(
      taskId,
      timeout: timeout,
      decode: decode,
      decodeJson: decodeJson,
      decodeVersionedJson: decodeVersionedJson,
    );
  }

  void _insertAutoDisposers(
    List<Future<void> Function()> autoDisposers,
  ) {
    if (autoDisposers.isEmpty) return;
    final insertionIndex = _disposers.length >= 2
        ? _disposers.length - 2
        : _disposers.length;
    _disposers.insertAll(insertionIndex, autoDisposers);
  }

  /// Starts the managed worker if it is not already running.
  ///
  /// A redundant call from that worker's active callback is a no-op; readiness
  /// must be awaited by an external owner rather than by a startup hook itself.
  @override
  Future<void> start() {
    if (_shutdownFuture != null) {
      return Future.error(StateError('Cannot start a shut down StemApp.'));
    }
    if (WorkerOperationScope.isActiveFor(worker)) return Future<void>.value();
    if (_runWorkerFuture != null) {
      return Future.error(StateError('StemApp is owned by runUntilIdle.'));
    }
    return _startFuture ??= _start();
  }

  Future<void> _start() async {
    try {
      await worker.start();
      // Single-process scheduling: an embedded Beat ticks the app-owned
      // in-memory schedule store. Shared stores are deliberately not
      // embedded — a separate Beat process owns those entries, so the
      // two can never double-fire.
      if (_embedBeat && scheduleStore is InMemoryScheduleStore) {
        final beat = Beat(store: scheduleStore, broker: broker);
        await beat.start();
        _insertAutoDisposers([beat.stop]);
      }
      _started = _shutdownFuture == null;
    } on Object {
      // A partially started worker cannot safely be restarted. Retain the
      // failed future for subsequent callers until the app is shut down.
      _started = false;
      rethrow;
    }
  }

  /// Runs a fresh callback-owned application once and disposes owned resources.
  ///
  /// Uses [Worker.runUntilIdle] with this app's configured subscription. Stops
  /// admission at [budget] minus [shutdownReserve], on [cancellation], or after
  /// [idleTimeout] of observed quiescence. Cancellation does not interrupt
  /// handlers. All delivery work and underlying inline Futures are awaited
  /// before factory-owned stores are closed; there is no hard deadline.
  ///
  /// The returned outcome describes the invocation, not individual task
  /// success. Cleanup failures throw after all disposers have been attempted.
  /// Caller-owned resources (factories without disposers, or a shared client)
  /// remain open. Concurrent [shutdown] requests cancellation and joins
  /// cleanup.
  ///
  /// Requires a fresh app; do not call [start] first or invoke this twice.
  Future<WorkerRunOutcome> runUntilIdle({
    required Duration budget,
    Duration shutdownReserve = const Duration(seconds: 5),
    Duration idleTimeout = const Duration(seconds: 1),
    Future<void>? cancellation,
  }) async {
    WorkerRunState.validate(budget, shutdownReserve, idleTimeout);
    if (_startFuture != null ||
        _shutdownFuture != null ||
        _runWorkerFuture != null) {
      throw StateError('runUntilIdle requires a fresh StemApp.');
    }
    // Worker validation is synchronous, before ownership is acquired. This
    // also rejects an app whose exposed worker was started directly.
    final execution = _runWorkerFuture = worker.runUntilIdle(
      budget: budget,
      shutdownReserve: shutdownReserve,
      idleTimeout: idleTimeout,
      cancellation: _runCancellation.future,
    );
    _started = true;
    if (cancellation != null) {
      // A host may retain its stop Future indefinitely. Capture only the
      // completion signal, not this app and its task registry/store handles.
      final runCancellation = _runCancellation;
      unawaited(
        cancellation.then(
          (_) {
            if (!runCancellation.isCompleted) runCancellation.complete();
          },
          onError: (Object error, StackTrace stack) {
            if (!runCancellation.isCompleted) {
              runCancellation.completeError(error, stack);
            }
          },
        ),
      );
    }
    try {
      return await execution;
    } finally {
      await shutdown();
    }
  }

  /// Permanently shuts down the worker and disposes managed resources once.
  ///
  /// Waits for an in-flight start before disposing resources. All disposers are
  /// attempted; concurrent and subsequent callers receive the same result.
  /// Self-joins from the managed worker's active callbacks are rejected.
  /// Request cancellation and let the external owner await shutdown instead.
  @override
  Future<void> shutdown() {
    if (WorkerOperationScope.isActiveFor(worker)) {
      return Future.error(
        StateError(
          'Cannot await StemApp.shutdown from its worker operation. '
          'Request cancellation or shut down from the external runtime owner.',
        ),
      );
    }
    if (!_runCancellation.isCompleted) _runCancellation.complete();
    return _shutdownFuture ??= _shutdown();
  }

  Future<void> _shutdown() async {
    _started = false;
    try {
      await _startFuture;
      await _runWorkerFuture;
    } on Object {
      // Startup errors belong to start callers, not resource cleanup.
    }
    await _disposeAll(_disposers);
  }

  static Future<void> _disposeAll(
    Iterable<Future<void> Function()> disposers,
  ) async {
    Object? firstError;
    StackTrace? firstStackTrace;
    for (final disposer in disposers) {
      try {
        await disposer();
      } on Object catch (error, stackTrace) {
        firstError ??= error;
        firstStackTrace ??= stackTrace;
      }
    }
    if (firstError != null) {
      Error.throwWithStackTrace(firstError, firstStackTrace!);
    }
  }

  /// Alias for [shutdown].
  Future<void> close() => shutdown();

  /// Creates a new Stem application with the provided configuration.
  ///
  /// [timezoneResolver] (typically `tz.getLocation` after
  /// `initializeTimeZones()`) enables named-timezone schedules on the
  /// default in-memory schedule store; without it, non-UTC named zones
  /// fail loudly at registration instead of silently computing in UTC.
  /// Ignored when a custom [scheduleStore] is supplied (configure that
  /// store's calculator yourself).
  static Future<StemApp> create({
    StemModule? module,
    Iterable<StemModule> modules = const [],
    Iterable<TaskHandler<Object?>> tasks = const [],
    TaskRegistry? registry,
    StemBrokerFactory? broker,
    StemBackendFactory? backend,
    StemWorkerConfig workerConfig = const StemWorkerConfig(),
    RevokeStore? revokeStore,
    UniqueTaskCoordinator? uniqueTaskCoordinator,
    RetryStrategy? retryStrategy,
    Iterable<Middleware> middleware = const [],
    PayloadSigner? signer,
    RoutingRegistry? routing,
    ScheduleStore? scheduleStore,
    ScheduleTimezoneResolver? timezoneResolver,
    bool embedBeat = true,
    String namespace = 'stem',
    TaskPayloadEncoderRegistry? encoderRegistry,
    TaskPayloadEncoder resultEncoder = const JsonTaskPayloadEncoder(),
    TaskPayloadEncoder argsEncoder = const JsonTaskPayloadEncoder(),
    Iterable<TaskPayloadEncoder> additionalEncoders = const [],
  }) async {
    final effectiveModule = StemModule.combine(
      module: module,
      modules: modules,
    );
    final bundledTasks =
        effectiveModule?.tasks ?? const <TaskHandler<Object?>>[];
    final allTasks = [...bundledTasks, ...tasks];
    final taskRegistry = registry ?? InMemoryTaskRegistry();
    registerModuleTaskHandlers(taskRegistry, allTasks);

    final brokerFactory =
        broker ?? StemBrokerFactory.inMemory(namespace: namespace);
    final backendFactory = backend ?? StemBackendFactory.inMemory();
    final disposers = <Future<void> Function()>[];
    try {
      final brokerInstance = await brokerFactory.create();
      disposers.insert(0, () => brokerFactory.dispose(brokerInstance));
      final backendInstance = await backendFactory.create();
      disposers.insert(0, () => backendFactory.dispose(backendInstance));

      final payloadEncoders = ensureTaskPayloadEncoderRegistry(
        encoderRegistry,
        resultEncoder: resultEncoder,
        argsEncoder: argsEncoder,
        additionalEncoders: additionalEncoders,
      );

      final encodedBackend = withTaskPayloadEncoder(
        backendInstance,
        payloadEncoders,
      );

      final resolvedMiddleware = middleware.toList(growable: false);
      final stem = Stem(
        broker: brokerInstance,
        registry: taskRegistry,
        backend: encodedBackend,
        uniqueTaskCoordinator: uniqueTaskCoordinator,
        retryStrategy: retryStrategy,
        middleware: resolvedMiddleware,
        routing: routing ?? RoutingRegistry(RoutingConfig.legacy()),
        signer: signer,
        encoderRegistry: payloadEncoders,
      );

      final revoke =
          workerConfig.revokeStore ?? revokeStore ?? InMemoryRevokeStore();
      final workerMiddleware = workerConfig.middleware ?? resolvedMiddleware;
      final workerRetryStrategy = workerConfig.retryStrategy ?? retryStrategy;
      final workerUniqueTaskCoordinator =
          workerConfig.uniqueTaskCoordinator ?? uniqueTaskCoordinator;
      final workerSigner = workerConfig.signer ?? signer;
      final inferredSubscription =
          workerConfig.subscription ??
          effectiveModule?.inferTaskWorkerSubscription(
            defaultQueue: workerConfig.queue,
            additionalTasks: tasks,
          ) ??
          (() {
            final tempModule = StemModule(tasks: tasks);
            return tempModule.inferTaskWorkerSubscription(
              defaultQueue: workerConfig.queue,
            );
          })();

      final worker = Worker(
        broker: brokerInstance,
        registry: taskRegistry,
        backend: encodedBackend,
        rateLimiter: workerConfig.rateLimiter,
        middleware: workerMiddleware,
        revokeStore: revoke,
        uniqueTaskCoordinator: workerUniqueTaskCoordinator,
        retryStrategy: workerRetryStrategy,
        queue: workerConfig.queue,
        subscription: inferredSubscription,
        consumerName: workerConfig.consumerName,
        concurrency: workerConfig.concurrency,
        prefetchMultiplier: workerConfig.prefetchMultiplier,
        prefetch: workerConfig.prefetch,
        heartbeatInterval: workerConfig.heartbeatInterval,
        workerHeartbeatInterval: workerConfig.workerHeartbeatInterval,
        heartbeatTransport: workerConfig.heartbeatTransport,
        heartbeatNamespace: workerConfig.heartbeatNamespace != 'stem'
            ? workerConfig.heartbeatNamespace
            : namespace,
        autoscale: workerConfig.autoscale,
        lifecycle: workerConfig.lifecycle,
        observability: workerConfig.observability,
        signer: workerSigner,
        encoderRegistry: payloadEncoders,
      );

      disposers.insert(0, worker.shutdown);

      return StemApp._(
        module: effectiveModule,
        registry: taskRegistry,
        broker: brokerInstance,
        backend: encodedBackend,
        stem: stem,
        worker: worker,
        disposers: disposers,
        scheduleStore:
            scheduleStore ??
            (timezoneResolver == null
                ? null
                : InMemoryScheduleStore(
                    calculator: ScheduleCalculator(
                      timezoneResolver: timezoneResolver,
                    ),
                  )),
        embedBeat: embedBeat,
        namespace: namespace,
      );
    } on Object catch (error, stackTrace) {
      try {
        await _disposeAll(disposers);
      } on Object {
        // Rollback must not hide the original startup failure.
      }
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  /// Creates an in-memory Stem application (broker + result backend).
  static Future<StemApp> inMemory({
    StemModule? module,
    Iterable<StemModule> modules = const [],
    Iterable<TaskHandler<Object?>> tasks = const [],
    StemWorkerConfig workerConfig = const StemWorkerConfig(),
    TaskPayloadEncoderRegistry? encoderRegistry,
    TaskPayloadEncoder resultEncoder = const JsonTaskPayloadEncoder(),
    TaskPayloadEncoder argsEncoder = const JsonTaskPayloadEncoder(),
    Iterable<TaskPayloadEncoder> additionalEncoders = const [],
    ScheduleStore? scheduleStore,
    ScheduleTimezoneResolver? timezoneResolver,
    bool embedBeat = true,
    String namespace = 'stem',
  }) {
    return StemApp.create(
      module: module,
      modules: modules,
      tasks: tasks,
      broker: StemBrokerFactory.inMemory(namespace: namespace),
      backend: StemBackendFactory.inMemory(),
      workerConfig: workerConfig,
      scheduleStore: scheduleStore,
      timezoneResolver: timezoneResolver,
      embedBeat: embedBeat,
      namespace: namespace,
      encoderRegistry: encoderRegistry,
      resultEncoder: resultEncoder,
      argsEncoder: argsEncoder,
      additionalEncoders: additionalEncoders,
    );
  }

  /// Creates a single-process in-memory application and, by default,
  /// starts its embedded worker immediately.
  ///
  /// This is the zero-configuration starting point for tests, scripts,
  /// and local development: producer, result observer, and worker share
  /// one registry and one in-memory broker/backend by construction, so
  /// no registration, namespace, or serialization wiring can drift apart.
  ///
  /// State is process-local and does not survive process death. Delivery
  /// is at-least-once, not exactly-once — external effects still need
  /// idempotency keys. Pass [autoStart] `false` for producer-only
  /// processes that must not embed a worker, and call [start] explicitly
  /// if consumption is needed later.
  static Future<StemApp> memory({
    StemModule? module,
    Iterable<StemModule> modules = const [],
    Iterable<TaskHandler<Object?>> tasks = const [],
    StemWorkerConfig workerConfig = const StemWorkerConfig(),
    TaskPayloadEncoderRegistry? encoderRegistry,
    TaskPayloadEncoder resultEncoder = const JsonTaskPayloadEncoder(),
    TaskPayloadEncoder argsEncoder = const JsonTaskPayloadEncoder(),
    Iterable<TaskPayloadEncoder> additionalEncoders = const [],
    ScheduleStore? scheduleStore,
    ScheduleTimezoneResolver? timezoneResolver,
    bool embedBeat = true,
    String namespace = 'stem',
    bool autoStart = true,
  }) async {
    final app = await inMemory(
      module: module,
      modules: modules,
      tasks: tasks,
      workerConfig: workerConfig,
      encoderRegistry: encoderRegistry,
      resultEncoder: resultEncoder,
      argsEncoder: argsEncoder,
      additionalEncoders: additionalEncoders,
      scheduleStore: scheduleStore,
      timezoneResolver: timezoneResolver,
      embedBeat: embedBeat,
      namespace: namespace,
    );
    if (!autoStart) return app;
    try {
      await app.start();
    } on Object {
      await app.shutdown();
      rethrow;
    }
    return app;
  }

  /// Creates an app from a single backend URL plus adapter wiring.
  ///
  /// This helper resolves broker/backend factories via [StemStack.fromUrl] and
  /// can optionally auto-wire revoke and unique-task coordination stores.
  static Future<StemApp> fromUrl(
    String url, {
    StemModule? module,
    Iterable<StemModule> modules = const [],
    Iterable<TaskHandler<Object?>> tasks = const [],
    TaskRegistry? registry,
    Iterable<StemStoreAdapter> adapters = const [],
    StemStoreOverrides overrides = const StemStoreOverrides(),
    StemWorkerConfig workerConfig = const StemWorkerConfig(),
    RevokeStore? revokeStore,
    UniqueTaskCoordinator? uniqueTaskCoordinator,
    bool uniqueTasks = false,
    Duration uniqueTaskDefaultTtl = const Duration(minutes: 5),
    String uniqueTaskNamespace = 'stem:unique',
    bool requireRevokeStore = false,
    RetryStrategy? retryStrategy,
    Iterable<Middleware> middleware = const [],
    PayloadSigner? signer,
    RoutingRegistry? routing,
    TaskPayloadEncoderRegistry? encoderRegistry,
    TaskPayloadEncoder resultEncoder = const JsonTaskPayloadEncoder(),
    TaskPayloadEncoder argsEncoder = const JsonTaskPayloadEncoder(),
    Iterable<TaskPayloadEncoder> additionalEncoders = const [],
    StemStack? stack,
  }) async {
    final needsUniqueLockStore =
        uniqueTasks &&
        uniqueTaskCoordinator == null &&
        workerConfig.uniqueTaskCoordinator == null;
    final needsRevokeStore =
        requireRevokeStore &&
        revokeStore == null &&
        workerConfig.revokeStore == null;

    final resolvedStack =
        stack ??
        StemStack.fromUrl(
          url,
          adapters: adapters,
          overrides: overrides,
          uniqueTasks: needsUniqueLockStore,
          requireRevokeStore: needsRevokeStore,
        );

    final autoDisposers = <Future<void> Function()>[];

    var resolvedUniqueTaskCoordinator =
        uniqueTaskCoordinator ?? workerConfig.uniqueTaskCoordinator;
    if (needsUniqueLockStore) {
      final lockFactory = resolvedStack.lockStore;
      if (lockFactory == null) {
        throw StateError(
          'Unique task coordination requested but lock store factory missing.',
        );
      }
      final lockStore = await lockFactory.create();
      resolvedUniqueTaskCoordinator = UniqueTaskCoordinator(
        lockStore: lockStore,
        defaultTtl: uniqueTaskDefaultTtl,
        namespace: uniqueTaskNamespace,
      );
      autoDisposers.add(() async => lockFactory.dispose(lockStore));
    }

    var resolvedRevokeStore = revokeStore ?? workerConfig.revokeStore;
    if (needsRevokeStore) {
      final revokeFactory = resolvedStack.revokeStore;
      if (revokeFactory == null) {
        throw StateError('Revoke store required but no revoke factory found.');
      }
      final createdRevokeStore = await revokeFactory.create();
      resolvedRevokeStore = createdRevokeStore;
      autoDisposers.add(() async => revokeFactory.dispose(createdRevokeStore));
    }

    try {
      final app = await create(
        module: module,
        modules: modules,
        tasks: tasks,
        registry: registry,
        broker: resolvedStack.broker,
        backend: resolvedStack.backend,
        workerConfig: workerConfig,
        revokeStore: resolvedRevokeStore,
        uniqueTaskCoordinator: resolvedUniqueTaskCoordinator,
        retryStrategy: retryStrategy,
        middleware: middleware,
        signer: signer,
        routing: routing,
        encoderRegistry: encoderRegistry,
        resultEncoder: resultEncoder,
        argsEncoder: argsEncoder,
        additionalEncoders: additionalEncoders,
      );

      // Dispose auto-provisioned lock/revoke stores after worker shutdown and
      // before backend/broker factories are disposed.
      app._insertAutoDisposers(autoDisposers);

      return app;
    } on Object catch (error, stackTrace) {
      // If app creation fails, release any auto-provisioned stores now to avoid
      // leaking startup resources.
      for (final disposer in autoDisposers.reversed) {
        try {
          await disposer();
        } on Object {
          // Keep the original startup error as the primary failure.
        }
      }
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  /// Creates a Stem app using a shared [StemClient].
  static Future<StemApp> fromClient(
    StemClient client, {
    StemModule? module,
    Iterable<StemModule> modules = const [],
    Iterable<TaskHandler<Object?>> tasks = const [],
    StemWorkerConfig workerConfig = const StemWorkerConfig(),
  }) async {
    final effectiveModule =
        StemModule.combine(module: module, modules: modules) ?? client.module;
    final bundledTasks =
        effectiveModule?.tasks ?? const <TaskHandler<Object?>>[];
    final allTasks = [...bundledTasks, ...tasks];
    final taskRegistry = client.taskRegistry;
    registerModuleTaskHandlers(taskRegistry, allTasks);
    final inferredSubscription =
        workerConfig.subscription ??
        effectiveModule?.inferTaskWorkerSubscription(
          defaultQueue: workerConfig.queue,
          additionalTasks: tasks,
        ) ??
        (() {
          final tempModule = StemModule(tasks: tasks);
          return tempModule.inferTaskWorkerSubscription(
            defaultQueue: workerConfig.queue,
          );
        })();

    final worker = Worker(
      broker: client.broker,
      registry: taskRegistry,
      backend: client.backend,
      enqueuer: client.stem,
      rateLimiter: workerConfig.rateLimiter,
      middleware: workerConfig.middleware ?? client.middleware,
      revokeStore: workerConfig.revokeStore,
      uniqueTaskCoordinator:
          workerConfig.uniqueTaskCoordinator ?? client.uniqueTaskCoordinator,
      retryStrategy: workerConfig.retryStrategy ?? client.retryStrategy,
      queue: workerConfig.queue,
      subscription: inferredSubscription,
      consumerName: workerConfig.consumerName,
      concurrency: workerConfig.concurrency,
      prefetchMultiplier: workerConfig.prefetchMultiplier,
      prefetch: workerConfig.prefetch,
      heartbeatInterval: workerConfig.heartbeatInterval,
      workerHeartbeatInterval: workerConfig.workerHeartbeatInterval,
      heartbeatTransport: workerConfig.heartbeatTransport,
      heartbeatNamespace: workerConfig.heartbeatNamespace,
      autoscale: workerConfig.autoscale,
      lifecycle: workerConfig.lifecycle,
      observability: workerConfig.observability,
      signer: workerConfig.signer ?? client.signer,
      encoderRegistry: client.encoderRegistry,
    );

    return StemApp._(
      module: effectiveModule,
      registry: taskRegistry,
      broker: client.broker,
      backend: client.backend,
      stem: client.stem,
      worker: worker,
      disposers: [
        () async {
          await worker.shutdown();
        },
      ],
    );
  }
}
