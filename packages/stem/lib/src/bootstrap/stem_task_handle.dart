import 'dart:async';
import 'dart:convert';

import 'package:stem/src/bootstrap/stem_app.dart';
import 'package:stem/src/core/contracts.dart';
import 'package:stem/src/core/payload_codec.dart';
import 'package:stem/src/core/payload_codec_registry.dart';
import 'package:stem/src/scheduler/schedule_spec.dart';

/// A typed, closure-first task handle created by `StemApp.task`.
///
/// The handle owns the task's [TaskDefinition] (name, codecs, default
/// options) and its registration in the app that created it, so producers
/// and the embedded worker can never drift apart on wiring.
///
/// Handlers run inline in the worker's main isolate (see
/// `StemApp.task`), which keeps closures capturing application state
/// working and makes cancellation immediate. Delivery is at-least-once:
/// handlers with external effects must be idempotent.
class StemTaskHandle<TArgs, TResult> {
  StemTaskHandle._({required StemApp app, required this.definition})
    : _app = app;

  /// Binds an existing [definition] — for example a generated
  /// `TaskDefinition` from `stem_builder` output — to [app], giving it
  /// the same `run`/`delay`/`wait` surface as a closure-created handle.
  ///
  /// The definition must already be registered with the app's registry
  /// (generated module bundles do this via `StemModule(tasks: ...)` or
  /// `StemApp.create(module: stemModule)`); this factory does not
  /// register it. Payload encoding is the definition's own, so stored
  /// formats are identical to using the definition directly.
  factory StemTaskHandle.fromDefinition(
    StemApp app,
    TaskDefinition<TArgs, TResult> definition,
  ) {
    return StemTaskHandle<TArgs, TResult>._(app: app, definition: definition);
  }

  final StemApp _app;

  /// Typed definition backing this handle (name, codecs, options).
  final TaskDefinition<TArgs, TResult> definition;

  /// Logical task name registered with the app.
  String get name => definition.name;

  /// Builds a typed [TaskCall] for use with producer-only enqueuers.
  TaskCall<TArgs, TResult> call(
    TArgs args, {
    Map<String, String> headers = const {},
    TaskOptions? options,
    String? queue,
    Duration? countdown,
    DateTime? notBefore,
    Map<String, Object?>? meta,
    TaskEnqueueOptions? enqueueOptions,
    bool unique = false,
    Duration? uniqueFor,
    RateLimit? rateLimit,
  }) {
    return definition.buildCall(
      args,
      headers: headers,
      options: _resolveOptions(
        options,
        queue,
        unique: unique,
        uniqueFor: uniqueFor,
        rateLimit: rateLimit,
      ),
      notBefore: _resolveNotBefore(notBefore, countdown),
      meta: meta,
      enqueueOptions: enqueueOptions,
    );
  }

  /// Enqueues [args] and waits for the typed result.
  ///
  /// Throws [StateError] when the task ends without a decoded value
  /// (failed, cancelled, or [timeout] elapsed with no result).
  Future<TResult> run(
    TArgs args, {
    Map<String, String> headers = const {},
    TaskOptions? options,
    String? queue,
    Duration? countdown,
    DateTime? notBefore,
    Map<String, Object?>? meta,
    TaskEnqueueOptions? enqueueOptions,
    Duration? timeout,
    bool unique = false,
    Duration? uniqueFor,
    RateLimit? rateLimit,
  }) async {
    final taskId = await delay(
      args,
      headers: headers,
      options: options,
      queue: queue,
      countdown: countdown,
      notBefore: notBefore,
      meta: meta,
      enqueueOptions: enqueueOptions,
      unique: unique,
      uniqueFor: uniqueFor,
      rateLimit: rateLimit,
    );
    return wait(taskId, timeout: timeout);
  }

  /// Waits for a previously enqueued task id and returns its typed result.
  ///
  /// Throws [StateError] on failure, cancellation, or [timeout].
  Future<TResult> wait(String taskId, {Duration? timeout}) async {
    final result = await _app.waitForTask<TResult>(
      taskId,
      timeout: timeout,
      decode: _decodeResult,
    );
    if (result == null || result.timedOut) {
      throw StateError(
        'Task "$name" ($taskId) produced no result within $timeout.',
      );
    }
    if (result.status.state != TaskState.succeeded) {
      throw StateError(
        'Task "$name" ($taskId) ended in state ${result.status.state.name}.',
      );
    }
    final value = result.value;
    if (value != null) return value;
    // Succeeded with a null payload: legitimate for nullable/void result
    // types. `null as TResult` succeeds exactly for those type arguments
    // and throws for non-nullable ones (corrupt/absent result).
    return null as TResult;
  }

  /// Enqueues [args] without waiting and returns the task id.
  ///
  /// This is also the handle's *trigger* operation (CLI parity): it
  /// dispatches one immediate execution and never reads or modifies any
  /// recurring schedule entry registered via `scheduleEvery`/`scheduleCron`.
  ///
  /// Use [countdown] for relative delays or [notBefore] for an absolute
  /// scheduled time; [queue] overrides the definition's default queue.
  /// [unique]/[uniqueFor]/[rateLimit] merge over the definition defaults
  /// (see `StemApp.task`).
  Future<String> delay(
    TArgs args, {
    Map<String, String> headers = const {},
    TaskOptions? options,
    String? queue,
    Duration? countdown,
    DateTime? notBefore,
    Map<String, Object?>? meta,
    TaskEnqueueOptions? enqueueOptions,
    bool unique = false,
    Duration? uniqueFor,
    RateLimit? rateLimit,
  }) {
    return _app.enqueueCall(
      call(
        args,
        headers: headers,
        options: options,
        queue: queue,
        countdown: countdown,
        notBefore: notBefore,
        meta: meta,
        enqueueOptions: enqueueOptions,
        unique: unique,
        uniqueFor: uniqueFor,
        rateLimit: rateLimit,
      ),
    );
  }

  /// Registers this task on a fixed interval in the app schedule store.
  ///
  /// The embedded Beat (started with the app for in-memory stores)
  /// dispatches due entries; shared stores need a separate Beat
  /// process. Re-registering with the same [id] (or the same default
  /// id derivation) upserts the entry.
  Future<ScheduleEntry> scheduleEvery(
    Duration every,
    TArgs args, {
    String? id,
    Duration? jitter,
    DateTime? startAt,
    DateTime? endAt,
    Map<String, Object?>? meta,
  }) {
    return _schedule(
      IntervalScheduleSpec(every: every, startAt: startAt, endAt: endAt),
      args,
      id: id,
      jitter: jitter,
      meta: meta,
    );
  }

  /// Registers this task on a cron [expression] (5-field, optionally
  /// 6-field via [secondField]).
  ///
  /// [timezone] is an IANA name evaluated by the schedule store's
  /// calculator: a non-UTC timezone without a configured timezone
  /// resolver fails loudly at registration instead of silently firing
  /// in UTC.
  Future<ScheduleEntry> scheduleCron(
    String expression,
    TArgs args, {
    String? id,
    String? timezone,
    Duration? jitter,
    String? secondField,
    Map<String, Object?>? meta,
  }) {
    return _schedule(
      CronScheduleSpec(expression: expression, secondField: secondField),
      args,
      id: id,
      timezone: timezone,
      jitter: jitter,
      meta: meta,
    );
  }

  /// Registers this task daily at [hour]:[minute] (cron sugar).
  Future<ScheduleEntry> scheduleDailyAt(
    int hour,
    int minute,
    TArgs args, {
    String? id,
    String? timezone,
    Duration? jitter,
    Map<String, Object?>? meta,
  }) {
    if (hour < 0 || hour > 23 || minute < 0 || minute > 59) {
      throw ArgumentError(
        'scheduleDailyAt expects hour 0-23 and minute 0-59, '
        'got $hour:$minute.',
      );
    }
    return scheduleCron(
      '$minute $hour * * *',
      args,
      id: id,
      timezone: timezone,
      jitter: jitter,
      meta: meta,
    );
  }

  /// Registers this task once at [when].
  Future<ScheduleEntry> scheduleAt(
    DateTime when,
    TArgs args, {
    String? id,
    Map<String, Object?>? meta,
  }) {
    return _schedule(
      ClockedScheduleSpec(runAt: when),
      args,
      id: id,
      meta: meta,
    );
  }

  Future<ScheduleEntry> _schedule(
    ScheduleSpec spec,
    TArgs args, {
    String? id,
    String? timezone,
    Duration? jitter,
    Map<String, Object?>? meta,
  }) async {
    final entry = ScheduleEntry(
      id: id ?? _defaultScheduleId(spec),
      taskName: name,
      queue: definition.defaultOptions.queue,
      spec: spec,
      args: definition.encodeArgs(args),
      jitter: jitter,
      timezone: timezone,
      meta: meta,
    );
    await _app.scheduleStore.upsert(entry);
    return await _app.scheduleStore.get(entry.id) ?? entry;
  }

  String _defaultScheduleId(ScheduleSpec spec) {
    final seed = '$name:${spec.kind}:${spec.toJson()}';
    var hash = 0;
    for (final unit in seed.codeUnits) {
      hash = (hash * 31 + unit) & 0x7fffffff;
    }
    return 'sched-$hash';
  }

  TaskOptions? _resolveOptions(
    TaskOptions? options,
    String? queue, {
    bool unique = false,
    Duration? uniqueFor,
    RateLimit? rateLimit,
  }) {
    if (queue == null && !unique && uniqueFor == null && rateLimit == null) {
      return options;
    }
    return (options ?? definition.defaultOptions).copyWith(
      queue: queue,
      unique: unique ? true : null,
      uniqueFor: uniqueFor,
      rateLimit: rateLimit,
    );
  }

  DateTime? _resolveNotBefore(DateTime? notBefore, Duration? countdown) {
    if (notBefore != null) return notBefore;
    if (countdown == null) return null;
    return DateTime.now().add(countdown);
  }

  TResult _decodeResult(Object? payload) {
    final decoder = definition.decodeResult;
    if (decoder != null) {
      // EncodingResultBackend may already have decoded the stored
      // payload through the registered result encoder (the same codec);
      // only run the decoder when the payload is still in encoded form.
      if (payload is TResult && payload is! Map && payload is! List) {
        return payload;
      }
      return decoder(payload);
    }
    return payload as TResult;
  }
}

/// Adds closure-first typed task registration to [StemApp]; see
/// [StemTaskHandle] for the handle surface.
extension StemAppTaskExtension on StemApp {
  /// Creates and registers a closure-first typed task on this app.
  ///
  /// ```dart
  /// final greet = app.task<String, String>(
  ///   'greet',
  ///   (name) async => 'Hello, $name',
  /// );
  /// final greeting = await greet.run('Ada');
  /// ```
  ///
  /// Argument serialization follows the narrowed zero-codegen surface:
  /// when [argsCodec] is omitted, the registry's JSON defaults are used,
  /// which cover only scalar JSON types, `Object`, `List<Object?>`, and
  /// `Map<String, Object?>` (plus nullable variants). Typed collections,
  /// DTOs, records, enums, and `DateTime` require an explicit [argsCodec]
  /// (for example `PayloadCodec<T>.json(decode: ...)`); without one this
  /// throws the registry's registration-guidance [StateError]. Runtime
  /// reflection is never used.
  ///
  /// The handler runs inline in the worker's main isolate, so [handler]
  /// may capture application state; it must still be idempotent because
  /// delivery is at-least-once.
  ///
  /// Cancellation contract: inline handlers cannot be force-terminated
  /// mid-flight, and this closure signature receives no execution context,
  /// so revoke/`terminate` cannot interrupt a running handle task — it
  /// runs to completion once admitted. If you need cooperative
  /// cancellation tokens or isolate termination, use the manual
  /// `TaskDefinition` path (`FunctionTaskHandler.inline` vs the default
  /// isolate mode) where `TaskExecutionContext` is available.
  ///
  /// [unique] enforces at most one in-flight execution per canonical
  /// args key via the app's `UniqueTaskCoordinator` for [uniqueFor];
  /// [rateLimit] applies the app's rate limiter to every execution.
  /// Both merge over [options] and can be overridden per call on
  /// `run`/`delay`/`call`. Signing is app-level configuration
  /// (`StemApp.create(signer: ...)`), not per-handle.
  StemTaskHandle<TArgs, TResult> task<TArgs, TResult>(
    String name,
    Future<TResult> Function(TArgs args) handler, {
    Codec<TArgs, Object?>? argsCodec,
    Codec<TResult, Object?>? resultCodec,
    TaskOptions options = const TaskOptions(),
    TaskMetadata metadata = const TaskMetadata(),
    bool overrideExisting = false,
    bool unique = false,
    Duration? uniqueFor,
    RateLimit? rateLimit,
  }) {
    final effectiveOptions = options.copyWith(
      unique: unique ? true : null,
      uniqueFor: uniqueFor,
      rateLimit: rateLimit,
    );
    final resolvedArgsCodec =
        argsCodec ?? PayloadCodecRegistry().codecFor<TArgs>();
    // Stem transports args as a string-keyed map, so the encoded payload
    // is wrapped under a single `value` key and unwrapped on decode.
    // The envelope is uniform for every args shape (scalar, list, map,
    // DTO), which keeps wrapping unambiguous.
    final definition = TaskDefinition<TArgs, TResult>(
      name: name,
      encodeArgs: (args) => {'value': resolvedArgsCodec.encode(args)},
      decodeArgs: (map) => resolvedArgsCodec.decode(map['value']),
      defaultOptions: effectiveOptions,
      // Mirror TaskDefinition.codec: a supplied result codec must also
      // control persistence (worker serialization), not just decoding.
      // An explicit metadata.resultEncoder still wins, as in the factory.
      metadata: (resultCodec != null && metadata.resultEncoder == null)
          ? TaskMetadata(
              description: metadata.description,
              tags: metadata.tags,
              idempotent: metadata.idempotent,
              attributes: metadata.attributes,
              argsEncoder: metadata.argsEncoder,
              resultEncoder: CodecTaskPayloadEncoder<TResult>(
                idValue: '$name.result.codec',
                codec: resultCodec,
              ),
            )
          : metadata,
      decodeResult: resultCodec?.decode,
    );
    registry.register(
      definition.handler(entrypoint: (context, args) => handler(args)),
      overrideExisting: overrideExisting,
    );
    return StemTaskHandle<TArgs, TResult>._(
      app: this,
      definition: definition,
    );
  }
}
