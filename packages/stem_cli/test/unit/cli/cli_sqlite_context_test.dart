import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:stem/memory.dart';
import 'package:stem/stem.dart';
import 'package:stem_cli/src/cli/cli_runner.dart';
import 'package:stem_cli/src/cli/utilities.dart';
import 'package:stem_sqlite/stem_sqlite.dart';

void main() {
  group('sqlite default CLI context', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('stem_cli_sqlite_');
    });

    tearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test(
      'createDefaultContext opens a SqliteBroker from a sqlite URL',
      () async {
        final dbPath = p.join(tempDir.path, 'app.db');
        final ctx = await createDefaultContext(
          environment: {
            'STEM_BROKER_URL': 'sqlite://$dbPath',
            'STEM_RESULT_BACKEND_URL': 'sqlite://$dbPath',
          },
        );
        addTearDown(ctx.dispose);

        expect(ctx.broker, isA<SqliteBroker>());
        expect(File(dbPath).existsSync(), isTrue);
      },
    );

    test('health reports a sqlite broker as connected', () async {
      final dbPath = p.join(tempDir.path, 'health.db');
      final stdoutBuffer = StringBuffer();
      final stderrBuffer = StringBuffer();

      final exitCode = await runStemCli(
        ['health'],
        out: stdoutBuffer,
        err: stderrBuffer,
        environment: {
          'STEM_BROKER_URL': 'sqlite://$dbPath',
          'STEM_RESULT_BACKEND_URL': '',
        },
      );

      expect(exitCode, equals(0), reason: stderrBuffer.toString());
      expect(stdoutBuffer.toString(), contains('broker'));
      expect(stdoutBuffer.toString(), contains('Connected'));
    });

    test('observe queues prints live broker/namespace provenance', () async {
      final broker = InMemoryBroker();
      final backend = InMemoryResultBackend();
      addTearDown(() async {
        await backend.dispose();
        broker.dispose();
      });

      final stdoutBuffer = StringBuffer();
      final stderrBuffer = StringBuffer();
      final exitCode = await runStemCli(
        ['observe', 'queues'],
        out: stdoutBuffer,
        err: stderrBuffer,
        environment: const {
          'STEM_BROKER_URL': 'memory://',
          'STEM_RESULT_BACKEND_URL': 'memory://',
          'STEM_NAMESPACE': 'tenant-a',
        },
        contextBuilder: () async => CliContext(
          broker: broker,
          backend: backend,
          routing: RoutingRegistry(RoutingConfig.legacy()),
          dispose: () async {},
          registry: InMemoryTaskRegistry(),
        ),
      );

      expect(exitCode, equals(0), reason: stderrBuffer.toString());
      final output = stdoutBuffer.toString();
      expect(output, contains('Broker: memory://'));
      expect(output, contains('Namespace: tenant-a'));
      // Adapter capability truth in the same header (plan 08/11): the
      // in-memory broker fans out ephemerally, never durably.
      expect(output, contains('Fanout: broadcast=yes durable=no'));
    });
  });
}
