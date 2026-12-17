// Copyright (c) 2025 Glenford Williams <hey@glenfordwilliams.com>
// SPDX-License-Identifier: MIT

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:artisanal/args.dart';
import 'package:stem_cli/src/cli/dependencies.dart';
import 'package:stem_cli/src/cli/dlq.dart';
import 'package:stem_cli/src/cli/observer.dart';
import 'package:stem_cli/src/cli/routing.dart';
import 'package:stem_cli/src/cli/schedule.dart';
import 'package:stem_cli/src/cli/utilities.dart';
import 'package:stem_cli/src/cli/worker.dart';
import 'package:stem_cli/src/cli/tasks.dart';
import 'package:stem_cli/src/cli/workflow.dart';
import 'package:stem/memory.dart' show InMemoryBroker;
import 'package:stem/stem.dart';
import 'package:stem_postgres/stem_postgres.dart';
import 'package:stem_redis/stem_redis.dart';
import 'package:stem_sqlite/stem_sqlite.dart';

const brokerEnvKey = 'STEM_BROKER_URL';
const backendEnvKey = 'STEM_RESULT_BACKEND_URL';

typedef CliContextBuilder = Future<CliContext> Function();

class StemCommandRunner extends CommandRunner<int> {
  StemCommandRunner({required this.dependencies})
    : super('stem', 'Stem command-line interface') {
    addCommand(ScheduleCommand(dependencies));
    addCommand(ObserveCommand(dependencies));
    addCommand(WorkerCommand(dependencies));
    addCommand(DlqCommand(dependencies));
    addCommand(HealthCommand(dependencies));
    addCommand(RoutingCommand(dependencies));
    addCommand(TasksCommand(dependencies));
    addCommand(WorkflowCommand(dependencies));
    addCommand(DevCommand(dependencies));
  }

  final StemCommandDependencies dependencies;

  Future<int> execute(List<String> arguments) async {
    try {
      final result = await run(arguments);
      return result ?? 0;
    } on Exception catch (e) {
      dependencies.err.writeln(e);
      return 64;
    }
  }
}

Future<int> runStemCli(
  List<String> arguments, {
  StringSink? out,
  StringSink? err,
  String? scheduleFilePath,
  Future<CliContext> Function()? contextBuilder,
  Map<String, String>? environment,
  ScheduleContextBuilder? scheduleContextBuilder,
  WorkflowContextBuilder? workflowContextBuilder,
  DevAppBuilder? devAppBuilder,
}) async {
  final stdoutSink = out ?? stdout;
  final stderrSink = err ?? stderr;
  final resolvedEnvironment = Map<String, String>.from(
    environment ?? Platform.environment,
  );
  final CliContextBuilder cliContextBuilder =
      contextBuilder ??
      (() => createDefaultContext(environment: resolvedEnvironment));

  final dependencies = StemCommandDependencies(
    out: stdoutSink,
    err: stderrSink,
    environment: resolvedEnvironment,
    scheduleFilePath: scheduleFilePath,
    cliContextBuilder: cliContextBuilder,
    scheduleContextBuilder: scheduleContextBuilder,
    workflowContextBuilder: workflowContextBuilder,
    devAppBuilder: devAppBuilder,
  );

  final runner = StemCommandRunner(dependencies: dependencies);
  return runner.execute(arguments);
}

class HealthCommand extends Command<int> {
  HealthCommand(this.dependencies) {
    argParser
      ..addOption(
        'broker',
        help: 'Override broker URL (defaults to STEM_BROKER_URL).',
        valueHelp: 'redis://host:port',
      )
      ..addOption(
        'backend',
        help: 'Override result backend URL.',
        valueHelp: 'redis://host:port',
      )
      ..addFlag(
        'skip-backend',
        defaultsTo: false,
        negatable: false,
        help: 'Skip checking the result backend connection.',
      )
      ..addFlag(
        'allow-insecure',
        defaultsTo: false,
        negatable: false,
        help: 'Temporarily allow TLS handshakes without certificate validation for debugging.',
      )
      ..addFlag(
        'smoke',
        defaultsTo: false,
        negatable: false,
        help:
            'Also run an end-to-end probe: enqueue a probe task on a '
            'dedicated queue, execute it with a temporary in-process '
            'worker, and await its result. Proves broker + backend + '
            'worker loop, not that production workers are alive.',
      )
      ..addOption(
        'smoke-timeout',
        defaultsTo: '10s',
        help: 'Max wait for the smoke probe result (e.g. 10s, 1m).',
        valueHelp: 'duration',
      )
      ..addFlag(
        'json',
        defaultsTo: false,
        negatable: false,
        help: 'Emit health results as JSON.',
      );
  }

  final StemCommandDependencies dependencies;

  @override
  final String name = 'health';

  @override
  final String description = 'Perform broker/backend connectivity checks.';

  @override
  Future<int> run() async => _healthCheck(argResults!);

  Future<int> _healthCheck(ArgResults args) async {
    final out = dependencies.out;
    final err = dependencies.err;
    final io = dependencies.console;
    final environment = dependencies.environment;

    final overrides = Map<String, String>.from(environment);
    final brokerOverride = (args['broker'] as String?)?.trim();
    if (brokerOverride != null && brokerOverride.isNotEmpty) {
      overrides[brokerEnvKey] = brokerOverride;
    }
    final backendOverride = (args['backend'] as String?)?.trim();
    if (backendOverride != null && backendOverride.isNotEmpty) {
      overrides[backendEnvKey] = backendOverride;
    }
    if (args['allow-insecure'] == true) {
      overrides[TlsEnvKeys.allowInsecure] = 'true';
    }

    StemConfig config;
    try {
      config = StemConfig.fromEnvironment(overrides);
    } on Object catch (error) {
      err.writeln('Failed to load StemConfig: $error');
      return 64;
    }

    final results = <_HealthCheckResult>[];
    final brokerUrl = overrides[brokerEnvKey] ?? config.brokerUrl;
    results.add(await _checkBrokerHealth(brokerUrl, config.tls));

    final skipBackend = args['skip-backend'] as bool? ?? false;
    final backendUrl = overrides[backendEnvKey] ?? config.resultBackendUrl;
    if (!skipBackend && backendUrl != null && backendUrl.isNotEmpty) {
      results.add(await _checkBackendHealth(backendUrl, config.tls));
    }

    final smoke = args['smoke'] as bool? ?? false;
    if (smoke) {
      final smokeTimeout =
          parseOptionalDuration(args['smoke-timeout'] as String?) ??
          const Duration(seconds: 10);
      results.add(await _runSmokeCheck(smokeTimeout));
    }

    final jsonOutput = args['json'] as bool? ?? false;
    if (jsonOutput) {
      out.writeln(jsonEncode(results.map((r) => r.toJson()).toList()));
    } else {
      io.title('Health checks');
      for (final result in results) {
        final message = '${result.component}: ${result.message}';
        if (result.success) {
          io.success(message);
        } else {
          io.error(message);
        }
        if (result.component == 'broker' &&
            result.context['adapter'] != null) {
          io.writeln('       ${_capabilitySummary(result.context)}');
        }
        if (!result.success && result.context.isNotEmpty) {
          final tls = result.context['tls'] as Map<String, Object?>?;
          if (tls != null) {
            io.writeln(
              '       TLS -> ca=${tls['caCertificate']}, client=${tls['clientCertificate']}, allowInsecure=${tls['allowInsecure']}',
            );
          }
          final hints = result.context['hints'] as List<String>? ?? const [];
          for (final hint in hints) {
            io.writeln('       hint: $hint');
          }
        }
      }
    }

    final success = results.every((result) => result.success);
    return success ? 0 : 70;
  }

  Future<_HealthCheckResult> _checkBrokerHealth(
    String url,
    TlsConfig tls,
  ) async {
    final uri = Uri.parse(url);
    if (uri.scheme == 'memory') {
      final broker = InMemoryBroker();
      final caps = broker.capabilities;
      broker.dispose();
      return _HealthCheckResult(
        component: 'broker',
        success: true,
        message: 'In-memory broker (process-local; no durability)',
        context: _capabilityContext('memory', caps),
      );
    }
    if (isPostgresScheme(uri.scheme)) {
      try {
        final broker = await PostgresBroker.connect(url, tls: tls);
        final caps = broker.capabilities;
        await broker.close();
        return _HealthCheckResult(
          component: 'broker',
          success: true,
          message: 'Connected to $url',
          context: _capabilityContext('postgres', caps),
        );
      } on SocketException catch (error) {
        return _HealthCheckResult(
          component: 'broker',
          success: false,
          message: 'Connection failed for $url: $error',
        );
      } on Object catch (error) {
        return _HealthCheckResult(
          component: 'broker',
          success: false,
          message: 'Connection failed for $url: $error',
        );
      }
    }

    if (uri.scheme == 'sqlite') {
      try {
        final broker = await SqliteBroker.open(
          File(sqliteFilePathFromUri(uri)),
        );
        final caps = broker.capabilities;
        await broker.close();
        return _HealthCheckResult(
          component: 'broker',
          success: true,
          message: 'Connected to $url',
          context: _capabilityContext('sqlite', caps),
        );
      } on Object catch (error) {
        return _HealthCheckResult(
          component: 'broker',
          success: false,
          message: 'Connection failed for $url: $error',
        );
      }
    }

    try {
      final broker = await RedisStreamsBroker.connect(
        url,
        tls: tls,
        blockTime: const Duration(seconds: 1),
      );
      final caps = broker.capabilities;
      await broker.close();
      return _HealthCheckResult(
        component: 'broker',
        success: true,
        message: 'Connected to $url',
        context: _capabilityContext('redis', caps),
      );
    } on HandshakeException catch (error) {
      return _HealthCheckResult(
        component: 'broker',
        success: false,
        message: 'TLS handshake failed for $url: $error',
        context: _tlsFailureContext(tls),
      );
    } on Object catch (error) {
      return _HealthCheckResult(
        component: 'broker',
        success: false,
        message: 'Connection failed for $url: $error',
      );
    }
  }

  Future<_HealthCheckResult> _checkBackendHealth(
    String url,
    TlsConfig tls,
  ) async {
    final uri = Uri.parse(url);
    if (uri.scheme == 'memory') {
      return _HealthCheckResult(
        component: 'backend',
        success: true,
        message: 'In-memory backend (process-local; no durability)',
      );
    }

    try {
      if (isPostgresScheme(uri.scheme)) {
        final backend = await PostgresResultBackend.connect(
          connectionString: url,
        );
        await backend.close();
        return _HealthCheckResult(
          component: 'backend',
          success: true,
          message: 'Connected to $url',
        );
      } else if (uri.scheme == 'sqlite') {
        final backend = await SqliteResultBackend.connect(
          connectionString: url,
        );
        await backend.close();
        return _HealthCheckResult(
          component: 'backend',
          success: true,
          message: 'Connected to $url',
        );
      } else {
        // Redis or rediss
        final backend = await RedisResultBackend.connect(url, tls: tls);
        await backend.close();
        return _HealthCheckResult(
          component: 'backend',
          success: true,
          message: 'Connected to $url',
        );
      }
    } on HandshakeException catch (error) {
      return _HealthCheckResult(
        component: 'backend',
        success: false,
        message: 'TLS handshake failed for $url: $error',
        context: _tlsFailureContext(tls),
      );
    } on Object catch (error) {
      return _HealthCheckResult(
        component: 'backend',
        success: false,
        message: 'Connection failed for $url: $error',
      );
    }
  }

  Future<_HealthCheckResult> _runSmokeCheck(Duration timeout) async {
    CliContext? ctx;
    Worker? worker;
    try {
      ctx = await dependencies.createCliContext();
      final backend = ctx.backend;
      if (backend == null) {
        return _HealthCheckResult(
          component: 'smoke',
          success: false,
          message:
              'Smoke probe requires a result backend; configure '
              'STEM_RESULT_BACKEND_URL.',
        );
      }
      final registry = ctx.registry ?? InMemoryTaskRegistry();
      registry.register(
        FunctionTaskHandler<Map<String, Object?>>.inline(
          name: 'stem.health.probe',
          entrypoint: (context, args) async => {'ok': true},
        ),
      );
      final probeQueue =
          'stem-health-smoke-${DateTime.now().microsecondsSinceEpoch}';
      worker = Worker(
        broker: ctx.broker,
        registry: registry,
        backend: backend,
        queue: probeQueue,
        consumerName: 'stem-health-smoke',
        concurrency: 1,
        prefetchMultiplier: 1,
        lifecycle: const WorkerLifecycleConfig(installSignalHandlers: false),
      );
      await worker.start();
      final stem = Stem(
        broker: ctx.broker,
        registry: registry,
        backend: backend,
        routing: ctx.routing,
      );
      final stopwatch = Stopwatch()..start();
      final taskId = await stem.enqueue(
        'stem.health.probe',
        args: const {'probe': 'stem-health'},
        options: TaskOptions(queue: probeQueue),
      );
      final deadline = DateTime.now().add(timeout);
      while (DateTime.now().isBefore(deadline)) {
        final status = await backend.get(taskId);
        if (status != null) {
          if (status.state == TaskState.succeeded) {
            return _HealthCheckResult(
              component: 'smoke',
              success: true,
              message:
                  'Probe task completed end-to-end in '
                  '${stopwatch.elapsedMilliseconds}ms (temporary in-process '
                  'worker on dedicated queue $probeQueue)',
            );
          }
          if (status.state == TaskState.failed) {
            return _HealthCheckResult(
              component: 'smoke',
              success: false,
              message:
                  'Probe task failed: ${status.error?.message ?? 'unknown error'}',
            );
          }
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      return _HealthCheckResult(
        component: 'smoke',
        success: false,
        message:
            'Probe task did not complete within ${timeout.inMilliseconds}ms.',
      );
    } on Object catch (error) {
      return _HealthCheckResult(
        component: 'smoke',
        success: false,
        message: 'Smoke probe error: $error',
      );
    } finally {
      await worker?.shutdown();
      await ctx?.dispose();
    }
  }

  Map<String, Object?> _tlsFailureContext(TlsConfig tls) => {
    'tls': {
      'caCertificate': tls.caCertificateFile ?? 'system',
      'clientCertificate': tls.clientCertificateFile ?? 'not provided',
      'allowInsecure': tls.allowInsecure,
    },
    'hints': tls.allowInsecure
        ? const [
            'TLS verification is disabled (STEM_TLS_ALLOW_INSECURE=true); ensure this is intentional.',
          ]
        : const [
            'Verify certificate paths or temporarily set STEM_TLS_ALLOW_INSECURE=true to bypass validation while debugging.',
          ],
  };
}

/// Adapter capability snapshot for the broker health result.
///
/// Mirrors Temporal's `operator cluster system` split: connectivity
/// ("broker: connected") stays separate from advertised capabilities
/// (adapter kind + contract-relevant flags), so "empty queue" support
/// questions can be answered from one health screen. These are the
/// broker's declared `BrokerCapabilities` — the same snapshot the
/// `stem_adapter_tests` contract suites verify in CI — not a live
/// suite run.
Map<String, Object?> _capabilityContext(
  String adapter,
  BrokerCapabilities caps,
) => {
  'adapter': adapter,
  'supportsDelayedDelivery': caps.supportsDelayedDelivery,
  'supportsPriorityOrdering': caps.supportsPriorityOrdering,
  'deliveryGuarantee': caps.deliveryGuarantee.name,
  'supportsBroadcastFanout': caps.supportsBroadcastFanout,
  'supportsDurableBroadcastFanout': caps.supportsDurableBroadcastFanout,
  'supportsQueueInspection': caps.supportsQueueInspection,
  'supportsLeaseExtension': caps.supportsLeaseExtension,
  'supportsDeadLettering': caps.supportsDeadLettering,
  'supportsDeadLetterReplay': caps.supportsDeadLetterReplay,
};

String _capabilitySummary(Map<String, Object?> context) {
  String yn(Object? value) => value == true ? 'yes' : 'no';
  return 'adapter: ${context['adapter']}; '
      'delayed=${yn(context['supportsDelayedDelivery'])} '
      'priority=${yn(context['supportsPriorityOrdering'])} '
      'guarantee=${context['deliveryGuarantee']} '
      'fanout=broadcast:${yn(context['supportsBroadcastFanout'])} '
      'durable:${yn(context['supportsDurableBroadcastFanout'])} '
      'inspect=${yn(context['supportsQueueInspection'])} '
      'lease-ext=${yn(context['supportsLeaseExtension'])} '
      'dlq=${yn(context['supportsDeadLettering'])} '
      'replay=${yn(context['supportsDeadLetterReplay'])}';
}

class _HealthCheckResult {
  _HealthCheckResult({
    required this.component,
    required this.success,
    required this.message,
    Map<String, Object?>? context,
  }) : context = context ?? const {};

  final String component;
  final bool success;
  final String message;
  final Map<String, Object?> context;

  Map<String, Object?> toJson() => {
    'component': component,
    'status': success ? 'ok' : 'error',
    'message': message,
    if (context.isNotEmpty) 'context': context,
  };
}

/// `stem dev`: run the local development loop (worker + embedded
/// schedule runner) for a fully registered [StemApp].
///
/// The standalone binary cannot embed user handlers, so this only works
/// when the embedder passed `devAppBuilder` to `runStemCli` from their
/// own entrypoint. Without one it prints the library-entrypoint recipe
/// (`runStemDev(app)` in `package:stem`) and exits 64.
class DevCommand extends Command<int> {
  DevCommand(this.dependencies);

  final StemCommandDependencies dependencies;

  @override
  final String name = 'dev';

  @override
  final String description =
      'Run the local dev loop for a registered app (requires an embedder '
      'entrypoint; see runStemDev in package:stem).';

  @override
  Future<int> run() async {
    final builder = dependencies.devAppBuilder;
    if (builder == null) {
      dependencies.err.writeln(
        'stem dev needs your handlers in-process: the standalone CLI '
        'binary cannot embed them.\n'
        'Run the dev loop from your own entrypoint instead:\n\n'
        '  final dev = await runStemDev(await StemApp.memory(...));\n'
        '  await dev.done;',
      );
      return 64;
    }
    final app = await builder();
    final dev = await runStemDev(app);
    dependencies.out.writeln(dev.banner);
    dependencies.out.writeln(
      'stem dev: executing tasks and due schedules. '
      'Close the app to stop.',
    );
    try {
      await Future.any<void>([dev.done, _untilStopped(app)]);
    } finally {
      await dev.stop();
    }
    return 0;
  }

  Future<void> _untilStopped(StemApp app) async {
    while (app.isStarted) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }
}

class CliContext {
  CliContext({
    required this.broker,
    this.backend,
    this.revokeStore,
    required this.routing,
    required this.dispose,
    this.registry,
  });

  final Broker broker;
  final ResultBackend? backend;
  final RevokeStore? revokeStore;
  final RoutingRegistry routing;
  final Future<void> Function() dispose;
  final TaskRegistry? registry;
}
