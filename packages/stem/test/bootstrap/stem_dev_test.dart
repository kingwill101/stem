import 'package:stem/stem.dart';
import 'package:test/test.dart';

void main() {
  test('runStemDev executes work and stop() ends the loop', () async {
    final definition = TaskDefinition<String, String>(
      name: 'dev.greet',
      encodeArgs: (name) => {'value': name},
      decodeArgs: (args) => args['value']! as String,
    );
    final app = await StemApp.memory(
      tasks: [
        definition.handler(
          entrypoint: (context, name) async => 'Hello, $name!',
        ),
      ],
    );
    final dev = await runStemDev(app);
    addTearDown(dev.stop);

    expect(dev.banner, contains('Stem dev running'));
    expect(dev.isStopped, isFalse);

    final handle = StemTaskHandle<String, String>.fromDefinition(
      app,
      definition,
    );
    expect(
      await handle.run('Ada', timeout: const Duration(seconds: 5)),
      'Hello, Ada!',
    );

    await dev.stop();
    expect(dev.isStopped, isTrue);
    await dev.done;
    expect(app.isStarted, isFalse);
  });
}
