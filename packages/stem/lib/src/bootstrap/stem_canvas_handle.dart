import 'dart:async';

import 'package:stem/src/bootstrap/stem_app.dart';
import 'package:stem/src/bootstrap/stem_task_handle.dart';
import 'package:stem/src/canvas/canvas.dart';
import 'package:stem/src/core/chord_policy.dart';
import 'package:stem/src/core/contracts.dart';

/// A fluent typed chain built from [StemTaskHandle]s.
///
/// Each [then] is compile-time checked: the next handle's argument type
/// must be the current result type.
final class StemTaskChain<TInput, TCurrent extends Object?> {
  StemTaskChain._(this._chain);

  final TypedCanvasChain<TInput, TCurrent> _chain;

  /// Appends a task whose arguments accept the current result type.
  StemTaskChain<TInput, TNext> then<TNext extends Object?>(
    StemTaskHandle<TCurrent, TNext> next, {
    Map<String, String> headers = const {},
    TaskOptions? options,
    DateTime? notBefore,
    Map<String, Object?>? meta,
  }) {
    return StemTaskChain<TInput, TNext>._(
      _chain.then<TNext>(
        next.definition,
        headers: headers,
        options: options,
        notBefore: notBefore,
        meta: meta,
      ),
    );
  }

  /// Runs the chain; each step starts only after the previous succeeds.
  Future<TaskChainResult<TCurrent>> run({
    void Function(int index, TaskStatus status, Object? value)? onStepCompleted,
  }) => _chain.run(onStepCompleted: onStepCompleted);
}

/// Plain-function Canvas composition over [StemTaskHandle]s.
///
/// These delegate to the existing [Canvas] engine with identical
/// semantics: constructing a group/batch/chord never starts execution
/// until dispatch, chains stop on first failure, and fan-out delivery
/// is at-least-once (never exactly-once).
extension StemAppCanvasExtension on StemApp {
  /// Starts a typed chain from [first] invoked with [args].
  StemTaskChain<TArgs, TResult> chain<TArgs, TResult extends Object?>(
    StemTaskHandle<TArgs, TResult> first,
    TArgs args, {
    Map<String, String> headers = const {},
    TaskOptions? options,
    DateTime? notBefore,
    Map<String, Object?>? meta,
  }) {
    return StemTaskChain<TArgs, TResult>._(
      canvas.typedChain<TArgs, TResult>(
        first.definition,
        args,
        headers: headers,
        options: options,
        notBefore: notBefore,
        meta: meta,
      ),
    );
  }

  /// Fans [handle] out over [argsList], streaming typed completions.
  Future<GroupDispatch<TResult>> group<TArgs, TResult extends Object?>(
    StemTaskHandle<TArgs, TResult> handle,
    List<TArgs> argsList, {
    String? groupId,
    Map<String, String> headers = const {},
    TaskOptions? options,
    DateTime? notBefore,
    Map<String, Object?>? meta,
  }) {
    return canvas.group<TResult>(
      [
        for (final args in argsList)
          handle.definition.toSignature(
            args,
            headers: headers,
            options: options,
            notBefore: notBefore,
            meta: meta,
          ),
      ],
      groupId: groupId,
    );
  }

  /// Submits [handle] over [argsList] as an immutable durable batch.
  Future<BatchSubmission> batch<TArgs, TResult extends Object?>(
    StemTaskHandle<TArgs, TResult> handle,
    List<TArgs> argsList, {
    String? batchId,
    Duration? ttl,
    Map<String, String> headers = const {},
    TaskOptions? options,
    DateTime? notBefore,
    Map<String, Object?>? meta,
  }) {
    return canvas.submitBatch<TResult>(
      [
        for (final args in argsList)
          handle.definition.toSignature(
            args,
            headers: headers,
            options: options,
            notBefore: notBefore,
            meta: meta,
          ),
      ],
      batchId: batchId,
      ttl: ttl,
    );
  }

  /// Reads durable lifecycle status for a batch from [batch].
  Future<BatchStatus?> inspectBatch(String batchId) =>
      canvas.inspectBatch(batchId);

  /// Runs [header] over [headerArgs] as a chord, then fires [callback].
  ///
  /// The default [ChordPolicy.allOrFail] skips the callback when any
  /// header task fails. Header results are delivered to the callback in
  /// invocation `meta['chordResults']` (with `null` for failed branches
  /// under partial policies); closure handles receive only their args,
  /// so callbacks that need the results should use the existing
  /// handler-entrypoint APIs and read the invocation context.
  Future<ChordResult<TResult>> chord<TArgs, TResult extends Object?, TCallback>(
    StemTaskHandle<TArgs, TResult> header,
    List<TArgs> headerArgs,
    StemTaskHandle<Map<String, Object?>, TCallback> callback,
    Map<String, Object?> callbackArgs, {
    ChordPolicy policy = const ChordPolicy.allOrFail(),
    Duration pollInterval = const Duration(milliseconds: 100),
    Map<String, String> headers = const {},
    TaskOptions? options,
    DateTime? notBefore,
    Map<String, Object?>? meta,
  }) {
    return canvas.chord<TResult>(
      body: [
        for (final args in headerArgs)
          header.definition.toSignature(
            args,
            headers: headers,
            options: options,
            notBefore: notBefore,
            meta: meta,
          ),
      ],
      callback: callback.definition.toSignature(callbackArgs),
      policy: policy,
      pollInterval: pollInterval,
    );
  }
}
