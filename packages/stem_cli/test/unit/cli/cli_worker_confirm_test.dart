import 'dart:async';

import 'package:test/test.dart';
import 'package:stem/memory.dart';
import 'package:stem_cli/src/cli/cli_runner.dart';
import 'package:stem/stem.dart';

void main() {
  group('stem worker mutating commands require --yes', () {
    late InMemoryBroker broker;
    late InMemoryResultBackend backend;
    late bool contextCreated;

    setUp(() {
      broker = InMemoryBroker();
      backend = InMemoryResultBackend();
      contextCreated = false;
    });

    tearDown(() {
      broker.dispose();
    });

    Future<CliContext> buildContext() async {
      contextCreated = true;
      return CliContext(
        broker: broker,
        backend: backend,
        routing: RoutingRegistry(RoutingConfig.legacy()),
        dispose: () async {},
        registry: InMemoryTaskRegistry(),
      );
    }

    test('revoke without --yes refuses before touching any store', () async {
      final out = StringBuffer();
      final err = StringBuffer();
      final code = await runStemCli(
        ['worker', 'revoke', '--task', 'task-1'],
        out: out,
        err: err,
        contextBuilder: buildContext,
      );

      expect(code, equals(64));
      expect(err.toString(), contains('--yes'));
      expect(contextCreated, isFalse);
    });

    test('shutdown without --yes refuses before touching any store', () async {
      final out = StringBuffer();
      final err = StringBuffer();
      final code = await runStemCli(
        ['worker', 'shutdown', '--worker', 'worker-1'],
        out: out,
        err: err,
        contextBuilder: buildContext,
      );

      expect(code, equals(64));
      expect(err.toString(), contains('--yes'));
      expect(contextCreated, isFalse);
    });

    test('pause without --yes refuses before touching any store', () async {
      final out = StringBuffer();
      final err = StringBuffer();
      final code = await runStemCli(
        ['worker', 'pause', '--queue', 'default'],
        out: out,
        err: err,
        contextBuilder: buildContext,
      );

      expect(code, equals(64));
      expect(err.toString(), contains('--yes'));
      expect(contextCreated, isFalse);
    });

    test('resume without --yes refuses before touching any store', () async {
      final out = StringBuffer();
      final err = StringBuffer();
      final code = await runStemCli(
        ['worker', 'resume', '--queue', 'default'],
        out: out,
        err: err,
        contextBuilder: buildContext,
      );

      expect(code, equals(64));
      expect(err.toString(), contains('--yes'));
      expect(contextCreated, isFalse);
    });
  });
}
