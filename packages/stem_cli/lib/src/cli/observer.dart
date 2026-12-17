// Copyright (c) 2025 Glenford Williams <hey@glenfordwilliams.com>
// SPDX-License-Identifier: MIT

import 'dart:convert';

import 'package:artisanal/args.dart';
import 'package:stem/stem.dart';
import 'package:stem_cli/src/cli/cli_runner.dart';
import 'package:stem_cli/src/cli/dependencies.dart';
import 'package:stem_cli/src/cli/file_schedule_repository.dart';
import 'package:stem_cli/src/cli/utilities.dart';

class ObserveCommand extends Command<int> {
  ObserveCommand(this.dependencies) {
    addSubcommand(ObserveMetricsCommand(dependencies));
    addSubcommand(ObserveQueuesCommand(dependencies));
    addSubcommand(ObserveWorkersCommand(dependencies));
    addSubcommand(ObserveDlqCommand(dependencies));
    addSubcommand(ObserveSchedulesCommand(dependencies));
  }

  final StemCommandDependencies dependencies;

  @override
  final String name = 'observe';

  @override
  final String description = 'Inspect metrics, queues, workers, and schedules.';

  @override
  Future<int> run() async {
    throw Exception('Specify an observe subcommand.');
  }
}

class ObserveMetricsCommand extends Command<int> {
  ObserveMetricsCommand(this.dependencies);

  final StemCommandDependencies dependencies;

  @override
  final String name = 'metrics';

  @override
  final String description = 'Print metrics snapshot as JSON.';

  @override
  Future<int> run() async {
    final snapshot = StemMetrics.instance.snapshot();
    dependencies.out.writeln(jsonEncode(snapshot));
    return 0;
  }
}

class ObserveQueuesCommand extends Command<int> {
  ObserveQueuesCommand(this.dependencies) {
    argParser.addOption(
      'file',
      abbr: 'f',
      help: 'Path to queue snapshot JSON (omit to query the live broker/backend).',
    );
  }

  final StemCommandDependencies dependencies;

  @override
  final String name = 'queues';

  @override
  final String description = 'Display queue snapshot information.';

  @override
  Future<int> run() async {
    final out = dependencies.out;
    final err = dependencies.err;
    final path = argResults!['file'] as String?;
    ObservabilityReport report;
    String? liveHeader;
    if (path == null) {
      try {
        (report, liveHeader) = await _loadLiveReport(
          dependencies,
          includeQueues: true,
        );
      } catch (error) {
        err.writeln('Failed to load live queue snapshot: $error');
        return 64;
      }
    } else {
      report = ObservabilityReport.fromFile(path);
    }
    if (path == null) {
      out.writeln(liveHeader);
    }
    if (report.queues.isEmpty) {
      out.writeln('No queue data.');
      return 0;
    }
    out.writeln('Queue     | Pending | Inflight');
    out.writeln('----------+---------+---------');
    for (final queue in report.queues) {
      out.writeln(
        '${queue.queue.padRight(10)}| '
        '${queue.pending.toString().padLeft(7)} | '
        '${queue.inflight.toString().padLeft(7)}',
      );
    }
    return 0;
  }
}

class ObserveWorkersCommand extends Command<int> {
  ObserveWorkersCommand(this.dependencies) {
    argParser.addOption(
      'file',
      abbr: 'f',
      help: 'Path to worker snapshot JSON (omit to query the live backend).',
    );
  }

  final StemCommandDependencies dependencies;

  @override
  final String name = 'workers';

  @override
  final String description = 'Display worker snapshot information.';

  @override
  Future<int> run() async {
    final out = dependencies.out;
    final err = dependencies.err;
    final path = argResults!['file'] as String?;
    ObservabilityReport report;
    String? liveHeader;
    if (path == null) {
      try {
        (report, liveHeader) = await _loadLiveReport(
          dependencies,
          includeWorkers: true,
        );
      } catch (error) {
        err.writeln('Failed to load live worker snapshot: $error');
        return 64;
      }
    } else {
      report = ObservabilityReport.fromFile(path);
    }
    if (path == null) {
      out.writeln(liveHeader);
    }
    if (report.workers.isEmpty) {
      out.writeln('No worker data.');
      return 0;
    }
    out.writeln('Worker        | Active | Last Heartbeat');
    out.writeln('--------------+--------+----------------');
    for (final worker in report.workers) {
      out.writeln(
        '${worker.id.padRight(14)}| '
        '${worker.active.toString().padLeft(6)} | '
        '${worker.lastHeartbeat.toIso8601String()}',
      );
    }
    return 0;
  }
}

class ObserveDlqCommand extends Command<int> {
  ObserveDlqCommand(this.dependencies) {
    argParser.addOption(
      'file',
      abbr: 'f',
      help: 'Path to DLQ snapshot JSON (omit to query the live broker).',
    );
  }

  final StemCommandDependencies dependencies;

  @override
  final String name = 'dlq';

  @override
  final String description = 'Display dead-letter queue snapshot.';

  @override
  Future<int> run() async {
    final out = dependencies.out;
    final err = dependencies.err;
    final path = argResults!['file'] as String?;
    ObservabilityReport report;
    String? liveHeader;
    if (path == null) {
      try {
        (report, liveHeader) = await _loadLiveReport(
          dependencies,
          includeDlq: true,
        );
      } catch (error) {
        err.writeln('Failed to load live DLQ snapshot: $error');
        return 64;
      }
    } else {
      report = ObservabilityReport.fromFile(path);
    }
    if (path == null) {
      out.writeln(liveHeader);
    }
    if (report.dlq.isEmpty) {
      out.writeln('Dead letter queue is empty.');
      return 0;
    }
    out.writeln('Queue     | Task ID                        | Reason');
    out.writeln('----------+--------------------------------+----------------');
    for (final entry in report.dlq) {
      out.writeln(
        '${entry.queue.padRight(10)}| '
        '${entry.taskId.padRight(32)}| '
        '${entry.reason}',
      );
    }
    return 0;
  }
}

Future<(ObservabilityReport, String)> _loadLiveReport(
  StemCommandDependencies dependencies, {
  bool includeQueues = false,
  bool includeWorkers = false,
  bool includeDlq = false,
}) async {
  final config = StemConfig.fromEnvironment(dependencies.environment);
  final context = await dependencies.createCliContext();
  try {
    final queues = includeQueues || includeDlq
        ? await _discoverQueues(config, context)
        : const <String>{};
    final queueSnapshots = includeQueues
        ? await _loadQueueSnapshots(context.broker, queues)
        : const <QueueSnapshot>[];
    final workerSnapshots = includeWorkers
        ? await _loadWorkerSnapshots(context.backend)
        : const <WorkerSnapshot>[];
    final dlqSnapshots = includeDlq
        ? await _loadDlqSnapshots(context.broker, queues)
        : const <DlqEntrySnapshot>[];
    final report = ObservabilityReport(
      queues: queueSnapshots,
      workers: workerSnapshots,
      dlq: dlqSnapshots,
    );
    return (report, _liveHeader(config, dependencies, context.broker));
  } finally {
    await context.dispose();
  }
}

/// One-line provenance for live observe output so an empty result is
/// diagnosable in one screen: which broker/store was queried, under
/// which control namespace, and which broadcast semantics the adapter
/// actually guarantees (`Fanout: broadcast= ephemeral|none
/// durable=yes|no`). Snapshot (``--file``) mode prints no header.
String _liveHeader(
  StemConfig config,
  StemCommandDependencies dependencies,
  Broker broker,
) {
  final namespace =
      dependencies.environment['STEM_NAMESPACE']?.trim().isNotEmpty == true
      ? dependencies.environment['STEM_NAMESPACE']!.trim()
      : 'stem';
  final backend = config.resultBackendUrl ?? '(none)';
  final capabilities = broker.capabilities;
  final fanout = capabilities.supportsBroadcastFanout
      ? (capabilities.supportsDurableBroadcastFanout
            ? 'broadcast=yes durable=yes'
            : 'broadcast=yes durable=no (ephemeral)')
      : 'broadcast=no durable=no';
  return 'Broker: ${config.brokerUrl} | Backend: $backend | '
      'Namespace: $namespace | Fanout: $fanout';
}

Future<Set<String>> _discoverQueues(
  StemConfig config,
  CliContext context,
) async {
  final names = <String>{};
  if (config.defaultQueue.trim().isNotEmpty) {
    names.add(config.defaultQueue.trim());
  }
  names.addAll(config.workerQueues.where((q) => q.trim().isNotEmpty));
  final routing = context.routing.config;
  if (routing.defaultQueue.queue.trim().isNotEmpty) {
    names.add(routing.defaultQueue.queue.trim());
  }
  names.addAll(routing.queues.keys.where((q) => q.trim().isNotEmpty));
  final backend = context.backend;
  if (backend != null) {
    try {
      final heartbeats = await backend.listWorkerHeartbeats();
      for (final heartbeat in heartbeats) {
        for (final queue in heartbeat.queues) {
          if (queue.name.trim().isNotEmpty) {
            names.add(queue.name.trim());
          }
        }
        final subscriptions = heartbeat.extras['subscriptions'];
        if (subscriptions is Map) {
          final queues = subscriptions['queues'];
          if (queues is List) {
            for (final entry in queues) {
              final name = entry?.toString().trim();
              if (name != null && name.isNotEmpty) {
                names.add(name);
              }
            }
          }
        }
      }
    } catch (_) {
      // Ignore backend discovery failures.
    }
  }
  if (names.isEmpty) {
    names.add(config.defaultQueue);
  }
  return names;
}

Future<List<QueueSnapshot>> _loadQueueSnapshots(
  Broker broker,
  Set<String> queues,
) async {
  final snapshots = <QueueSnapshot>[];
  for (final queue in queues) {
    final pending = await broker.pendingCount(queue) ?? 0;
    final inflight = await broker.inflightCount(queue) ?? 0;
    snapshots.add(
      QueueSnapshot(queue: queue, pending: pending, inflight: inflight),
    );
  }
  snapshots.sort((a, b) => a.queue.compareTo(b.queue));
  return snapshots;
}

Future<List<WorkerSnapshot>> _loadWorkerSnapshots(
  ResultBackend? backend,
) async {
  if (backend == null) return const [];
  try {
    final heartbeats = await backend.listWorkerHeartbeats();
    final snapshots = heartbeats
        .map(
          (heartbeat) => WorkerSnapshot(
            id: heartbeat.workerId,
            active: heartbeat.isolateCount,
            lastHeartbeat: heartbeat.timestamp,
          ),
        )
        .toList(growable: false);
    return snapshots..sort((a, b) => a.id.compareTo(b.id));
  } catch (_) {
    return const [];
  }
}

Future<List<DlqEntrySnapshot>> _loadDlqSnapshots(
  Broker broker,
  Set<String> queues,
) async {
  const pageSize = 200;
  const maxIterations = 10;
  const maxEntries = 1000;
  final entries = <DlqEntrySnapshot>[];
  for (final queue in queues) {
    var offset = 0;
    for (var iteration = 0; iteration < maxIterations; iteration++) {
      final page = await broker.listDeadLetters(
        queue,
        limit: pageSize,
        offset: offset,
      );
      for (final entry in page.entries) {
        entries.add(
          DlqEntrySnapshot(
            queue: entry.envelope.queue,
            taskId: entry.envelope.id,
            reason: entry.reason ?? 'Unknown',
            deadAt: entry.deadAt,
          ),
        );
        if (entries.length >= maxEntries) {
          return entries;
        }
      }
      final next = page.nextOffset;
      if (next == null) break;
      offset = next;
    }
  }
  return entries;
}

class ObserveSchedulesCommand extends Command<int> {
  ObserveSchedulesCommand(this.dependencies) {
    argParser.addOption(
      'file',
      abbr: 'f',
      help: 'Path to schedules snapshot file',
    );
  }

  final StemCommandDependencies dependencies;

  @override
  final String name = 'schedules';

  @override
  final String description = 'Display schedule snapshot information.';

  @override
  Future<int> run() async {
    final out = dependencies.out;
    final scheduleCtx = await dependencies.createScheduleContext();
    try {
      final repoPath =
          argResults!['file'] as String? ?? dependencies.scheduleFilePath;
      FileScheduleRepository? fileRepo;
      if (repoPath != null) {
        fileRepo = FileScheduleRepository(path: repoPath);
      } else {
        fileRepo = scheduleCtx.repo;
      }
      final entries = scheduleCtx.store != null
          ? await scheduleCtx.store!.list()
          : await (fileRepo ?? FileScheduleRepository()).load();
      if (entries.isEmpty) {
        out.writeln('No schedules found.');
        return 0;
      }
      final calculator = ScheduleCalculator();
      final now = stemNow();
      var dueCount = 0;
      var overdueCount = 0;
      Duration? maxDrift;
      for (final entry in entries) {
        final next =
            entry.nextRunAt ??
            calculator.nextRun(
              entry.copyWith(lastRunAt: entry.lastRunAt ?? now),
              entry.lastRunAt ?? now,
              includeJitter: false,
            );
        if (!next.isAfter(now)) {
          dueCount += 1;
          overdueCount += 1;
        }
        final drift = entry.drift;
        if (drift != null) {
          final magnitude = drift.abs();
          if (maxDrift == null || magnitude > maxDrift) {
            maxDrift = magnitude;
          }
        }
      }

      final metricsSnapshot = StemMetrics.instance.snapshot();
      double? dueGauge = _gaugeValue(
        metricsSnapshot,
        'stem.scheduler.due.entries',
      );
      double? overdueGauge = _gaugeValue(
        metricsSnapshot,
        'stem.scheduler.overdue.entries',
      );
      out.writeln(
        'Summary: due=$dueCount overdue=$overdueCount'
        '${dueGauge != null ? ' (gauge=${dueGauge.toStringAsFixed(0)})' : ''}'
        '${overdueGauge != null ? ', gaugeOverdue=${overdueGauge.toStringAsFixed(0)}' : ''}'
        '${maxDrift != null ? ', maxDrift=${formatDuration(maxDrift)}' : ''}',
      );

      out.writeln(
        'ID        | Task           | Queue     | Next Run                | Last Run                | Total | Drift   | Last Error',
      );
      out.writeln(
        '----------+----------------+-----------+------------------------+------------------------+-------+---------+-----------',
      );
      for (final entry in entries) {
        final reference = entry.lastRunAt ?? now;
        final next =
            entry.nextRunAt ??
            calculator.nextRun(
              entry.copyWith(lastRunAt: reference),
              reference,
              includeJitter: false,
            );
        final drift = entry.drift != null ? formatDuration(entry.drift) : '-';
        final lastError = (entry.lastError?.isEmpty ?? true)
            ? '-'
            : entry.lastError!;
        out.writeln(
          '${entry.id.padRight(10)}| '
          '${entry.taskName.padRight(16)}| '
          '${entry.queue.padRight(10)}| '
          '${next.toIso8601String().padRight(24)}| '
          '${formatDateTime(entry.lastRunAt).padRight(24)}| '
          '${entry.totalRunCount.toString().padLeft(5)} | '
          '${drift.toString().padRight(7)} | '
          '$lastError',
        );
      }
      return 0;
    } finally {
      await scheduleCtx.dispose();
    }
  }
}

double? _gaugeValue(Map<String, Object> snapshot, String name) {
  final gauges = snapshot['gauges'];
  if (gauges is! List) return null;
  for (final entry in gauges) {
    if (entry is Map && entry['name'] == name) {
      final value = entry['value'];
      if (value is num) return value.toDouble();
    }
  }
  return null;
}
