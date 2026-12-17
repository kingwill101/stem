import 'dart:async';
import 'dart:io';

import 'package:artisanal/artisanal.dart';
import 'package:stem/memory.dart';
import 'package:stem/stem.dart';
import 'package:stem_cli/src/cli/cli_runner.dart';
import 'package:stem_cli/src/cli/schedule.dart';
// import 'package:stem_cloud_worker/stem_cloud_worker.dart';
import 'package:stem_redis/stem_redis.dart';

import 'file_schedule_repository.dart';
import 'utilities.dart';
import 'workflow_context.dart';

typedef ScheduleContextBuilder = Future<ScheduleCliContext> Function();
typedef WorkflowContextBuilder = Future<WorkflowCliContext> Function();

/// Builds the fully registered app for `stem dev`. Only embedders who
/// call `runStemCli(devAppBuilder: ...)` from their own entrypoint can
/// provide this; the standalone binary has no user handlers to run.
typedef DevAppBuilder = Future<StemApp> Function();

class StemCommandDependencies {
  StemCommandDependencies({
    required this.out,
    required this.err,
    required this.environment,
    required this.scheduleFilePath,
    required CliContextBuilder cliContextBuilder,
    ScheduleContextBuilder? scheduleContextBuilder,
    WorkflowContextBuilder? workflowContextBuilder,
    DevAppBuilder? devAppBuilder,
  }) : _devAppBuilder = devAppBuilder,
       console = Console(
         out: (line) => out.writeln(line),
         err: (line) => err.writeln(line),
         interactive: stdin.hasTerminal,
       ),
       _cliContextBuilder = cliContextBuilder,
       _scheduleContextBuilder = scheduleContextBuilder,
       _workflowContextBuilder = workflowContextBuilder;

  final StringSink out;
  final StringSink err;
  final Console console;
  final Map<String, String> environment;
  final String? scheduleFilePath;

  final CliContextBuilder _cliContextBuilder;
  final ScheduleContextBuilder? _scheduleContextBuilder;
  final WorkflowContextBuilder? _workflowContextBuilder;
  final DevAppBuilder? _devAppBuilder;

  /// Builder for the `stem dev` command's app, when the embedder
  /// provided one via `runStemCli(devAppBuilder: ...)`.
  DevAppBuilder? get devAppBuilder => _devAppBuilder;

  Future<CliContext> createCliContext() => _cliContextBuilder();

  Future<ScheduleCliContext> createScheduleContext() {
    if (_scheduleContextBuilder != null) {
      return _scheduleContextBuilder();
    }
    return _createScheduleCliContext(
      repoPath: scheduleFilePath,
      environment: environment,
    );
  }

  Future<WorkflowCliContext> createWorkflowContext() {
    final builder = _workflowContextBuilder;
    if (builder != null) {
      return builder();
    }
    return createDefaultWorkflowContext(environment: environment);
  }
}

Future<ScheduleCliContext> _createScheduleCliContext({
  String? repoPath,
  Map<String, String>? environment,
}) async {
  final env = environment ?? Platform.environment;
  final url = env['STEM_SCHEDULE_STORE_URL']?.trim();
  final tls = TlsConfig.fromEnvironment(env);
  if (url == null || url.isEmpty) {
    return ScheduleCliContext.file(
      repo: FileScheduleRepository(path: repoPath),
    );
  }

  final uri = Uri.parse(url);
  final disposables = <Future<void> Function()>[];
  ScheduleStore store;
  switch (uri.scheme) {
    case 'redis':
    case 'rediss':
      final redisStore = await RedisScheduleStore.connect(url, tls: tls);
      store = redisStore;
      disposables.add(() => redisStore.close());
      break;
    case 'http':
    case 'https':
      throw StateError(
        'HTTP schedule stores are not supported yet. '
        'Use redis://, memory://, or omit STEM_SCHEDULE_STORE_URL.',
      );
    case 'memory':
      store = InMemoryScheduleStore();
      break;
    default:
      throw StateError('Unsupported schedule store scheme: ${uri.scheme}');
  }

  return ScheduleCliContext.store(
    storeInstance: store,
    dispose: () async {
      for (final disposer in disposables.reversed) {
        await disposer();
      }
    },
  );
}
