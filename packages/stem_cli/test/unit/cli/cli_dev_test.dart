import 'dart:async';

import 'package:stem/stem.dart';
import 'package:stem_cli/stem_cli.dart';
import 'package:test/test.dart';

void main() {
  test(
    'stem dev without an embedder entrypoint guides to runStemDev',
    () async {
      final out = StringBuffer();
      final err = StringBuffer();

      final exitCode = await runStemCli(
        ['dev'],
        out: out,
        err: err,
        environment: const {},
      );

      expect(exitCode, 64);
      expect(err.toString(), contains('runStemDev'));
      expect(err.toString(), contains('cannot embed them'));
    },
  );

  test('stem dev with a builder runs the loop until the app closes', () async {
    final definition = TaskDefinition<String, String>(
      name: 'cli.dev.greet',
      encodeArgs: (name) => {'value': name},
      decodeArgs: (args) => args['value']! as String,
    );
    StemApp? captured;
    final out = StringBuffer();
    final err = StringBuffer();

    final exitFuture = runStemCli(
      ['dev'],
      out: out,
      err: err,
      environment: const {},
      devAppBuilder: () async {
        final app = await StemApp.memory(
          tasks: [
            definition.handler(
              entrypoint: (context, name) async => 'Hello, $name!',
            ),
          ],
        );
        captured = app;
        return app;
      },
    );

    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (captured == null && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(captured, isNotNull);
    addTearDown(() async => captured?.shutdown());

    final handle = StemTaskHandle<String, String>.fromDefinition(
      captured!,
      definition,
    );
    expect(
      await handle.run('Ada', timeout: const Duration(seconds: 5)),
      'Hello, Ada!',
    );
    expect(out.toString(), contains('Stem dev running'));

    await captured!.shutdown();
    expect(await exitFuture.timeout(const Duration(seconds: 10)), 0);
  });
}
