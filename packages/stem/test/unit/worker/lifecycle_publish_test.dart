import 'dart:async';

import 'package:stem/stem.dart';
import 'package:test/test.dart';

void main() {
  group('WorkerLifecycleConfig.publishLifecycleEvents', () {
    test('terminal events are published to broker queue events', () async {
      final app = await StemApp.memory(
        workerConfig: const StemWorkerConfig(
          lifecycle: WorkerLifecycleConfig(publishLifecycleEvents: true),
        ),
      );
      addTearDown(app.close);

      final listener = QueueEvents(broker: app.broker, queue: 'default');
      await listener.start();
      addTearDown(listener.close);

      final echo = app.task<String, String>(
        'lifecycle.echo',
        (value) async => value,
      );
      // Subscribe before running: the event stream is broadcast without
      // replay, so a late firstWhere would miss the completion.
      final received = listener.events
          .firstWhere((event) => event.name == 'stem.task.completed')
          .timeout(const Duration(seconds: 10));
      final result = await echo.run(
        'ping',
        timeout: const Duration(seconds: 10),
      );
      expect(result, 'ping');

      final event = await received;
      expect(event.payload['task'], 'lifecycle.echo');
      expect(event.payload['queue'], 'default');
      expect(event.payload['type'], 'completed');
      expect(event.payload['taskId'], isA<String>());
    });

    test('publishing is off by default', () async {
      final app = await StemApp.memory();
      addTearDown(app.close);

      final listener = QueueEvents(broker: app.broker, queue: 'default');
      await listener.start();
      addTearDown(listener.close);

      final echo = app.task<String, String>(
        'lifecycle.quiet',
        (value) async => value,
      );
      await echo.run('ping', timeout: const Duration(seconds: 10));

      await expectLater(
        listener.events
            .firstWhere((event) => event.name == 'stem.task.completed')
            .timeout(const Duration(milliseconds: 800)),
        throwsA(isA<TimeoutException>()),
      );
    });
  });
}
