import 'dart:async';

import 'package:stem/src/memory/scheduler/in_memory_lock_store.dart';
import 'package:stem/stem.dart';
import 'package:test/test.dart';

class _Dto {
  const _Dto({required this.name, required this.n});

  factory _Dto.fromJson(Map<String, dynamic> json) =>
      _Dto(name: json['name']! as String, n: json['n']! as int);

  final String name;
  final int n;

  Map<String, dynamic> toJson() => {'name': name, 'n': n};
}

void main() {
  group('StemApp.task', () {
    test('primitive args and result need no codec', () async {
      final app = await StemApp.memory();
      addTearDown(app.close);

      final greet = app.task<String, String>(
        'greet',
        (name) async => 'Hello, $name',
      );

      expect(
        await greet.run('Ada', timeout: const Duration(seconds: 5)),
        'Hello, Ada',
      );
    });

    test('untyped map args need no codec', () async {
      final app = await StemApp.memory();
      addTearDown(app.close);

      final sum = app.task<Map<String, Object?>, int>(
        'sum',
        (args) async => (args['a']! as int) + (args['b']! as int),
      );

      expect(
        await sum.run(
          const {'a': 2, 'b': 3},
          timeout: const Duration(seconds: 5),
        ),
        5,
      );
    });

    test('delay enqueues without waiting', () async {
      final app = await StemApp.memory();
      addTearDown(app.close);

      final greet = app.task<String, String>(
        'greet.delay',
        (name) async => 'Hello, $name',
      );

      final taskId = await greet.delay('Ada');
      final result = await app.waitForTask<String>(
        taskId,
        timeout: const Duration(seconds: 5),
        decode: (payload) => payload! as String,
      );
      expect(result?.value, 'Hello, Ada');
    });

    test('countdown defers execution', () async {
      final app = await StemApp.memory();
      addTearDown(app.close);

      final greet = app.task<String, String>(
        'greet.countdown',
        (name) async => 'Hello, $name',
      );

      final taskId = await greet.delay(
        'Ada',
        countdown: const Duration(milliseconds: 400),
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final early = await app.getTaskStatus(taskId);
      expect(early?.state, isNot(TaskState.succeeded));

      final result = await app.waitForTask<String>(
        taskId,
        timeout: const Duration(seconds: 5),
        decode: (payload) => payload! as String,
      );
      expect(result?.value, 'Hello, Ada');
    });

    test('queue override lands on the built call options', () async {
      final app = await StemApp.memory();
      addTearDown(app.close);

      final greet = app.task<String, String>(
        'greet.queue',
        (name) async => 'Hello, $name',
      );

      expect(greet.call('Ada', queue: 'mail').resolveOptions().queue, 'mail');
      expect(greet.call('Ada').resolveOptions().queue, 'default');
    });

    test(
      'unique/rateLimit sugar lands on definition and call options',
      () async {
        final app = await StemApp.memory();
        addTearDown(app.close);

        final handle = app.task<String, String>(
          'sugar.options',
          (value) async => value,
          unique: true,
          uniqueFor: const Duration(minutes: 5),
          rateLimit: const RateLimit.perMinute(60),
        );

        expect(handle.definition.defaultOptions.unique, isTrue);
        expect(
          handle.definition.defaultOptions.uniqueFor,
          const Duration(minutes: 5),
        );
        expect(handle.definition.defaultOptions.rateLimit?.tokens, 60);

        // Per-call sugar merges over an explicit TaskOptions without
        // dropping unrelated fields.
        final callOptions = handle
            .call('x', options: const TaskOptions(priority: 7), unique: true)
            .options;
        expect(callOptions?.unique, isTrue);
        expect(callOptions?.priority, 7);
      },
    );

    test('DTO args round-trip with an explicit codec', () async {
      final app = await StemApp.memory();
      addTearDown(app.close);

      final describe = app.task<_Dto, String>(
        'describe',
        (dto) async => '${dto.name}:${dto.n}',
        argsCodec: const PayloadCodec<_Dto>.json(decode: _Dto.fromJson),
      );

      expect(
        await describe.run(
          const _Dto(name: 'Ada', n: 1),
          timeout: const Duration(seconds: 5),
        ),
        'Ada:1',
      );
    });

    test('DTO result round-trips through an explicit result codec', () async {
      // The custom codec's wire shape ({'wrapped': ...}) differs from
      // the JSON default, so this only passes when the codec's encoder
      // is wired into worker serialization (not just handle decoding).
      final app = await StemApp.memory();
      addTearDown(app.close);

      final make = app.task<String, _Dto>(
        'make-dto',
        (s) async => _Dto(name: s, n: s.length),
        resultCodec: PayloadCodec<_Dto>(
          encode: (dto) => {'wrapped': dto.toJson()},
          decode: (payload) => _Dto.fromJson(
            Map<String, dynamic>.from((payload! as Map)['wrapped'] as Map),
          ),
        ),
      );

      final dto = await make.run(
        'Ada',
        timeout: const Duration(seconds: 5),
      );
      expect(dto.name, 'Ada');
      expect(dto.n, 3);
    });

    test('nullable and void results complete without value errors', () async {
      final app = await StemApp.memory();
      addTearDown(app.close);

      final maybe = app.task<String, String?>(
        'maybe-null',
        (s) async => null,
      );
      expect(
        await maybe.run('x', timeout: const Duration(seconds: 5)),
        isNull,
      );

      final sink = app.task<String, void>('sink-void', (s) async {});
      await sink.run('x', timeout: const Duration(seconds: 5));
    });

    test('records and typed collections require an explicit codec', () async {
      final app = await StemApp.memory();
      addTearDown(app.close);

      expect(
        () => app.task<(String, int), String>(
          'record-task',
          (args) async => '${args.$1}:${args.$2}',
        ),
        throwsStateError,
      );
      expect(
        () => app.task<List<String>, int>(
          'list-task',
          (args) async => args.length,
        ),
        throwsStateError,
      );
    });

    test('unique options deduplicate through the handle', () async {
      final app = await StemApp.create(
        uniqueTaskCoordinator: UniqueTaskCoordinator(
          lockStore: InMemoryLockStore(),
        ),
      );
      addTearDown(app.close);
      await app.start();

      final unique = app.task<String, String>(
        'unique.echo',
        (value) async {
          // Hold the unique lock briefly so the duplicate enqueue below
          // deterministically lands while the first task is running.
          await Future<void>.delayed(const Duration(milliseconds: 500));
          return value;
        },
        options: const TaskOptions(
          unique: true,
          uniqueFor: Duration(minutes: 1),
        ),
      );

      final first = await unique.delay('x');
      final second = await unique.delay('x');
      expect(second, first);

      expect(
        await unique.wait(first, timeout: const Duration(seconds: 10)),
        'x',
      );
    });

    test('a failing handler surfaces as a StateError from run', () async {
      final app = await StemApp.memory();
      addTearDown(app.close);

      final boom = app.task<String, String>(
        'boom',
        (name) async => throw Exception('boom'),
        // Default options already mean zero retries, so failures are fast.
      );

      await expectLater(
        boom.run('Ada', timeout: const Duration(seconds: 5)),
        throwsStateError,
      );
    });
  });
}
