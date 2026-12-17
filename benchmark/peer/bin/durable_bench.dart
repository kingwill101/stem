import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:durable_queue/durable_queue.dart';

/// Hello-world throughput: enqueue [tasks] trivial echo tasks into a
/// `DurableQueue` with in-memory storage at [concurrency] and wait for
/// every handler completion. Prints one JSON line; the runner labels
/// JIT vs AOT via BENCH_RUNTIME.
Future<void> main(List<String> args) async {
  final tasks = _intArg(args, '--tasks', 2000);
  final concurrency = _intArg(args, '--concurrency', 8);
  final warmup = _intArg(args, '--warmup', 200);
  final runtime = Platform.environment['BENCH_RUNTIME'] ?? 'jit';

  final queue = DurableQueue(
    storage: MemoryQueueStorage(),
    maxConcurrentTasks: concurrency,
  );
  var completed = 0;
  var expected = 0;
  Completer<void>? allDone;
  queue.register<EchoTask>(
    type: 'echo',
    decoder: EchoTask.fromJson,
    handler: (task, context) async {
      completed++;
      if (allDone != null && completed >= expected && !allDone!.isCompleted) {
        allDone!.complete();
      }
    },
  );
  await queue.start();

  Future<void> runBatch(int count) async {
    completed = 0;
    expected = count;
    allDone = Completer<void>();
    for (var i = 0; i < count; i++) {
      await queue.enqueue(EchoTask(i));
    }
    await allDone!.future.timeout(const Duration(seconds: 120));
  }

  await runBatch(warmup);
  final sw = Stopwatch()..start();
  await runBatch(tasks);
  sw.stop();
  await queue.stop();

  if (completed != tasks) {
    stderr.writeln('expected $tasks completions, got $completed');
    exit(3);
  }
  final seconds = sw.elapsedMicroseconds / Duration.microsecondsPerSecond;
  print(
    jsonEncode({
      'engine': 'durable_queue-memory',
      'runtime': runtime,
      'tasks': tasks,
      'concurrency': concurrency,
      'seconds': double.parse(seconds.toStringAsFixed(3)),
      'opsPerSecond': double.parse((tasks / seconds).toStringAsFixed(1)),
      'dart': Platform.version,
    }),
  );
}

final class EchoTask extends DurableTask {
  EchoTask(this.n);

  final int n;

  @override
  String get type => 'echo';

  @override
  Map<String, dynamic> toJson() => {'n': n};

  static EchoTask fromJson(Map<String, dynamic> json) =>
      EchoTask(json['n'] as int);
}

int _intArg(List<String> args, String name, int fallback) {
  final index = args.indexOf(name);
  if (index < 0 || index + 1 >= args.length) return fallback;
  return int.parse(args[index + 1]);
}
