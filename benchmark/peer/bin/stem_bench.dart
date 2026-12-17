import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:stem/stem.dart';

/// Hello-world throughput: submit [tasks] trivial echo tasks to a
/// `StemApp.memory()` worker at [concurrency] and wait for every result.
/// Prints one JSON line; the runner labels JIT vs AOT via BENCH_RUNTIME.
Future<void> main(List<String> args) async {
  final tasks = _intArg(args, '--tasks', 2000);
  final concurrency = _intArg(args, '--concurrency', 8);
  final warmup = _intArg(args, '--warmup', 200);
  final runtime = Platform.environment['BENCH_RUNTIME'] ?? 'jit';

  final app = await StemApp.memory();
  var executed = 0;
  final handle = app.task<int, int>('peer.echo', (n) async {
    executed++;
    return n;
  });

  Future<void> runBatch(int count) async {
    for (var i = 0; i < count; i += concurrency) {
      final end = min(i + concurrency, count);
      await Future.wait([
        for (var j = i; j < end; j++)
          handle.run(j, timeout: const Duration(seconds: 60)),
      ]);
    }
  }

  await runBatch(warmup);
  executed = 0;
  final sw = Stopwatch()..start();
  await runBatch(tasks);
  sw.stop();
  await app.close();

  if (executed != tasks) {
    stderr.writeln('expected $tasks executions, got $executed');
    exit(3);
  }
  final seconds = sw.elapsedMicroseconds / Duration.microsecondsPerSecond;
  print(jsonEncode(_result('stem-memory', runtime, tasks, concurrency, seconds)));
}

Map<String, Object?> _result(
  String engine,
  String runtime,
  int tasks,
  int concurrency,
  double seconds,
) => {
  'engine': engine,
  'runtime': runtime,
  'tasks': tasks,
  'concurrency': concurrency,
  'seconds': double.parse(seconds.toStringAsFixed(3)),
  'opsPerSecond': double.parse((tasks / seconds).toStringAsFixed(1)),
  'dart': Platform.version,
};

int _intArg(List<String> args, String name, int fallback) {
  final index = args.indexOf(name);
  if (index < 0 || index + 1 >= args.length) return fallback;
  return int.parse(args[index + 1]);
}
