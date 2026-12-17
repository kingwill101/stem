// Copyright (c) 2025 Glenford Williams <hey@glenfordwilliams.com>
// SPDX-License-Identifier: MIT

/// Runtime-neutral Stem API for producers and event-driven task execution.
///
/// This entrypoint excludes VM worker lifecycle, process signals, isolate
/// transport, filesystem stores, and host-specific configuration.
///
/// Delivery semantics are unchanged from the core: at-least-once, never
/// exactly-once. When no atomic-claim lock store is configured, concurrent
/// one-shot schedule runners can both dispatch the same due entry, so
/// handlers must be idempotent. Publication and schedule persistence are
/// not transactional across a crash.
library;

export 'src/core/contracts.dart';
export 'src/core/encoder_keys.dart';
export 'src/core/envelope.dart';
export 'src/core/function_task_handler.dart';
export 'src/core/payload_codec.dart';
export 'src/core/payload_map.dart';
export 'src/core/retry.dart';
export 'src/core/stem.dart';
export 'src/core/task_invocation.dart';
export 'src/core/task_payload_encoder.dart';
export 'src/core/task_processor.dart';
export 'src/core/task_result.dart';
export 'src/observability/metrics.dart';
export 'src/routing/routing_config.dart';
export 'src/routing/routing_registry.dart';
export 'src/scheduler/schedule_calculator.dart';
export 'src/scheduler/schedule_runner.dart';
export 'src/scheduler/schedule_spec.dart';
export 'src/scheduler/solar_calculator.dart';
export 'src/security/signing.dart';
