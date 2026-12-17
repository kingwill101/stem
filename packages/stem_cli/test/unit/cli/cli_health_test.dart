import 'dart:convert';

import 'package:stem/memory.dart';
import 'package:stem/stem.dart';
import 'package:stem_cli/src/cli/cli_runner.dart';
import 'package:test/test.dart';

void main() {
  test('health command reports missing broker configuration', () async {
    final stdoutBuffer = StringBuffer();
    final stderrBuffer = StringBuffer();

    final exitCode = await runStemCli(
      ['health'],
      out: stdoutBuffer,
      err: stderrBuffer,
      environment: const {},
    );

    expect(exitCode, 64);
    expect(stderrBuffer.toString(), contains('STEM_BROKER_URL'));
  });

  test('health command surfaces connection failures', () async {
    final stdoutBuffer = StringBuffer();
    final stderrBuffer = StringBuffer();

    final exitCode = await runStemCli(
      ['health'],
      out: stdoutBuffer,
      err: stderrBuffer,
      environment: const {
        'STEM_BROKER_URL': 'redis://127.0.0.1:64000',
        'STEM_RESULT_BACKEND_URL': '',
      },
    );

    expect(exitCode, 70);
    expect(stdoutBuffer.toString(), contains('broker'));
    expect(stdoutBuffer.toString(), contains('Connection failed'));
  });

  test('health command surfaces backend connection failures', () async {
    final stdoutBuffer = StringBuffer();
    final stderrBuffer = StringBuffer();

    final exitCode = await runStemCli(
      ['health'],
      out: stdoutBuffer,
      err: stderrBuffer,
      environment: const {
        'STEM_BROKER_URL': 'redis://127.0.0.1:64000',
        'STEM_RESULT_BACKEND_URL': 'postgres://127.0.0.1:65432/stem',
      },
    );

    expect(exitCode, 70);
    final output = stdoutBuffer.toString();
    expect(output, contains('backend'));
    expect(output, contains('Connection failed'));
  });

  test('health --smoke proves enqueue to result end-to-end', () async {
    final broker = InMemoryBroker();
    final backend = InMemoryResultBackend();
    addTearDown(() async {
      await backend.dispose();
      broker.dispose();
    });

    final stdoutBuffer = StringBuffer();
    final stderrBuffer = StringBuffer();
    final exitCode = await runStemCli(
      ['health', '--smoke', '--json'],
      out: stdoutBuffer,
      err: stderrBuffer,
      environment: const {
        'STEM_BROKER_URL': 'memory://',
        'STEM_RESULT_BACKEND_URL': 'memory://',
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
    expect(output, contains('"component":"smoke"'));
    expect(output, contains('"status":"ok"'));
    expect(output, contains('Probe task completed end-to-end'));
    // Connectivity checks stay labelled distinctly from the smoke result.
    expect(output, contains('"component":"broker"'));
    expect(output, contains('"component":"backend"'));
  });

  test('health command supports postgres brokers', () async {
    final stdoutBuffer = StringBuffer();
    final stderrBuffer = StringBuffer();

    final exitCode = await runStemCli(
      ['health'],
      out: stdoutBuffer,
      err: stderrBuffer,
      environment: const {
        'STEM_BROKER_URL': 'postgres://127.0.0.1:65432/stem',
        'STEM_RESULT_BACKEND_URL': '',
      },
    );

    expect(exitCode, 70);
    expect(stdoutBuffer.toString(), contains('broker'));
    expect(stdoutBuffer.toString(), contains('Connection failed'));
  });

  test('health surfaces broker adapter capabilities', () async {
    final stdoutBuffer = StringBuffer();
    final stderrBuffer = StringBuffer();

    final exitCode = await runStemCli(
      ['health'],
      out: stdoutBuffer,
      err: stderrBuffer,
      environment: const {
        'STEM_BROKER_URL': 'memory://',
        'STEM_RESULT_BACKEND_URL': '',
      },
    );

    expect(exitCode, 0);
    final output = stdoutBuffer.toString();
    expect(output, contains('adapter: memory'));
    expect(output, contains('durable:no'));

    final jsonBuffer = StringBuffer();
    final jsonExit = await runStemCli(
      ['health', '--json'],
      out: jsonBuffer,
      err: StringBuffer(),
      environment: const {
        'STEM_BROKER_URL': 'memory://',
        'STEM_RESULT_BACKEND_URL': '',
      },
    );
    expect(jsonExit, 0);
    final results = jsonDecode(jsonBuffer.toString()) as List;
    final broker = results.singleWhere(
      (r) => (r as Map)['component'] == 'broker',
    ) as Map;
    final context = broker['context'] as Map;
    expect(context['adapter'], 'memory');
    expect(context['supportsDurableBroadcastFanout'], isFalse);
    expect(context['supportsBroadcastFanout'], isTrue);
  });
}
