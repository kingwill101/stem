import 'package:stem/stem.dart';
import 'package:test/test.dart';

void main() {
  group('StemApp canvas facade', () {
    test('typed chain passes each result to the next handle', () async {
      final app = await StemApp.memory();
      addTearDown(app.close);

      final upper = app.task<String, String>(
        'chain.upper',
        (name) async => name.toUpperCase(),
      );
      final length = app.task<String, int>(
        'chain.length',
        (value) async => value.length,
      );

      final result = await app
          .chain(upper, 'ada')
          .then(length)
          .run()
          .timeout(const Duration(seconds: 10));

      expect(result.value, 3);
      expect(result.isCompleted, isTrue);
    });

    test('group fans one handle out over many args', () async {
      final app = await StemApp.memory();
      addTearDown(app.close);

      final echo = app.task<String, String>(
        'group.echo',
        (value) async => value,
      );

      final dispatch = await app.group(echo, ['a', 'b']);
      addTearDown(dispatch.dispose);
      final values = await dispatch.results
          .map((result) => result.value)
          .toList()
          .timeout(const Duration(seconds: 10));

      expect(values, containsAll(<String?>['a', 'b']));
      expect(values, hasLength(2));
    });

    test('batch submits once and inspects to succeeded', () async {
      final app = await StemApp.memory();
      addTearDown(app.close);

      final echo = app.task<String, String>(
        'batch.echo',
        (value) async => value,
      );

      final submission = await app.batch(echo, ['a', 'b']);
      expect(submission.taskIds, hasLength(2));

      BatchStatus? status;
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (DateTime.now().isBefore(deadline)) {
        status = await app.inspectBatch(submission.batchId);
        if (status?.isTerminal ?? false) break;
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(status?.state, BatchLifecycleState.succeeded);
      expect(status?.succeededCount, 2);
    });

    test('chord fires the callback after the header group', () async {
      final app = await StemApp.memory();
      addTearDown(app.close);

      final fired = <String>[];
      final echo = app.task<String, String>(
        'chord.echo',
        (value) async => value,
      );
      final callback = app.task<Map<String, Object?>, String>(
        'chord.callback',
        (args) async {
          fired.add('done');
          return 'ok';
        },
      );

      final result = await app
          .chord(echo, ['a', 'b'], callback, const {})
          .timeout(const Duration(seconds: 15));

      expect(result.values, ['a', 'b']);
      expect(fired, ['done']);
    });
  });

  group('workflow triggerAndWait', () {
    test('awaits a task handle as one checkpoint', () async {
      final app = await StemWorkflowApp.memory();
      addTearDown(app.close);

      final echo = app.app.task<String, String>(
        'trigger.echo',
        (value) async => value,
        options: const TaskOptions(queue: 'workflow'),
      );
      final workflow = app.workflow<String, String>(
        'trigger.echo.workflow',
        (ctx, input) => ctx.triggerAndWait(echo, input),
      );
      addTearDown(workflow.close);

      expect(
        await workflow.run('hi').timeout(const Duration(seconds: 15)),
        'hi',
      );
    });

    test('batchTriggerAndWait preserves argument order', () async {
      final app = await StemWorkflowApp.memory();
      addTearDown(app.close);

      final echo = app.app.task<String, String>(
        'trigger.batch-echo',
        (value) async => value,
        options: const TaskOptions(queue: 'workflow'),
      );
      final listCodec = PayloadCodec<List<String>>(
        encode: (value) => value,
        decode: (payload) => (payload! as List).cast<String>(),
      );
      final workflow = app.workflow<List<String>, List<String>>(
        'trigger.batch.workflow',
        (ctx, input) => ctx.batchTriggerAndWait(echo, input),
        inputCodec: listCodec,
        resultCodec: listCodec,
      );
      addTearDown(workflow.close);

      expect(
        await workflow
            .run(['a', 'b', 'c'])
            .timeout(const Duration(seconds: 15)),
        ['a', 'b', 'c'],
      );
    });
  });
}
