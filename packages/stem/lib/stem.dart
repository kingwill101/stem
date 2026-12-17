/// Distributed task queue and worker framework for Dart.
///
/// Stem is an experimental Dart-native background job system designed to
/// orchestrate asynchronous workflows across multiple processes and machines.
///
/// ## Key Concepts
///
/// *   **[Stem]**: The main entry point for producers to enqueue tasks.
/// *   **[Broker]**: The transport layer that manages task delivery (e.g.,
///     Redis, SQS, In-Memory).
/// *   **[Worker]**: The runtime that consumes tasks and executes them in
///     isolates or inline.
/// *   **[ResultBackend]**: Persists task status and results for later
///     retrieval and coordination.
/// *   **[Beat]**: A distributed scheduler for recurring tasks using cron or
///     interval specs.
///
/// ## Features
///
/// *   **Typed Task Definitions**: Guarantee type safety for arguments and
///     results using [TaskDefinition].
/// *   **Observability**: First-class support for OpenTelemetry tracing,
///     metrics, and structured logging.
/// *   **Reliability**: Automatic retries with backoff, heartbeats, lease
///     management, and idempotent claims.
/// *   **Scalability**: Managed isolate pools with automatic recycling and
///     dynamic autoscaling.
/// *   **Coordination**: High-level workflows like Chords, Groups, and Chains,
///     plus unique task enforcement.
///
/// Stem-owned structured logging is available from the optional
/// `package:stem/observability.dart` entrypoint; its logging dependency stays
/// an implementation detail.
///
/// New application code may use `package:stem/stable.dart` for the narrower
/// high-level surface. This historical barrel remains source-compatible, and
/// `package:stem/advanced.dart` collects the low-level integration APIs.
///
/// ## Quick Start
///
/// ```dart
/// import 'package:stem/stable.dart';
/// import 'package:stem/memory.dart';
///
/// void main() async {
///   // 1. Define a typed task
///   final addDefinition = TaskDefinition<Map<String, int>, int>(
///     name: 'add_task',
///     encodeArgs: (args) => args,
///     decodeArgs: (args) => args.cast<String, int>(),
///   );
///
///   // 2. Define the handler
///   final addHandler = addDefinition.handler(
///     entrypoint: (context, args) async {
///       return args['a']! + args['b']!;
///     },
///   );
///
///   // 3. Initialize Stem with a broker (e.g., In-Memory for testing)
///   final stem = Stem(
///     broker: InMemoryBroker(),
///     tasks: [addHandler],
///   );
///
///   // 4. Enqueue work and wait for the result
///   final taskId = await addDefinition.call({
///     'a': 10,
///     'b': 20,
///   }).enqueue(stem);
///   final result = await stem.waitForTask<int>(taskId);
///
///   print('Sum is: ${result?.value}'); // Sum is: 30
/// }
/// ```
library;

import 'package:stem/src/core/contracts.dart';
import 'package:stem/src/core/stem.dart';
import 'package:stem/src/scheduler/beat.dart';
import 'package:stem/src/worker/worker.dart';

export 'src/backend/encoding_result_backend.dart';
export 'src/bootstrap/factories.dart';
export 'src/bootstrap/stem_app.dart';
export 'src/bootstrap/stem_canvas_handle.dart';
export 'src/bootstrap/stem_client.dart';
export 'src/bootstrap/stem_dev.dart';
export 'src/bootstrap/stem_module.dart';
export 'src/bootstrap/stem_stack.dart';
export 'src/bootstrap/stem_task_handle.dart';
export 'src/bootstrap/stem_workflow_handle.dart';
export 'src/bootstrap/workflow_app.dart';
export 'src/canvas/canvas.dart';
export 'src/control/control_messages.dart';
export 'src/control/file_revoke_store.dart';
export 'src/control/revoke_store.dart';
export 'src/core/chord_metadata.dart';
export 'src/core/chord_policy.dart';
export 'src/core/clock.dart' hide FakeStemClock;
export 'src/core/config.dart';
export 'src/core/contracts.dart';
export 'src/core/encoder_keys.dart';
export 'src/core/envelope.dart';
export 'src/core/function_task_handler.dart';
export 'src/core/payload_codec.dart';
export 'src/core/payload_codec_defn.dart';
export 'src/core/payload_codec_registry.dart';
export 'src/core/payload_map.dart';
export 'src/core/queue_events.dart';
export 'src/core/retry.dart';
export 'src/core/stem.dart';
export 'src/core/stem_event.dart';
export 'src/core/task_invocation.dart';
export 'src/core/task_payload_encoder.dart';
export 'src/core/task_result.dart';
export 'src/core/unique_task_coordinator.dart';
export 'src/observability/config.dart';
export 'src/observability/heartbeat.dart';
export 'src/observability/heartbeat_transport.dart';
export 'src/observability/metrics.dart';
export 'src/observability/snapshots.dart';
export 'src/observability/tracing.dart';
export 'src/routing/routing_config.dart';
export 'src/routing/routing_registry.dart';
export 'src/scheduler/beat.dart';
export 'src/scheduler/schedule_calculator.dart';
export 'src/scheduler/schedule_runner.dart';
export 'src/scheduler/schedule_spec.dart';
export 'src/scheduler/solar_calculator.dart';
export 'src/security/signing.dart';
export 'src/security/tls.dart';
export 'src/signals/emitter.dart';
export 'src/signals/middleware.dart';
export 'src/signals/payloads.dart';
export 'src/signals/signal.dart';
export 'src/signals/stem_signals.dart';
export 'src/worker/worker.dart';
export 'src/worker/worker_config.dart';
export 'src/worker/worker_run.dart' show WorkerRunOutcome, WorkerRunStopReason;
export 'src/workflow/workflow.dart';
