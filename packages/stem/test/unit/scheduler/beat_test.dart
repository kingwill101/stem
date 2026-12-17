import 'dart:async';
import 'dart:convert';

import 'package:stem/memory.dart';
import 'package:stem/stem.dart';
import 'package:stem/testing.dart';
import 'package:test/test.dart';

class _BlockingScheduleStore extends InMemoryScheduleStore {
  final entered = Completer<void>();
  final release = Completer<void>();
  final recovered = Completer<void>();
  int calls = 0;

  @override
  Future<List<ScheduleEntry>> due(DateTime now, {int limit = 100}) async {
    calls++;
    if (calls == 1) {
      entered.complete();
      await release.future;
      throw StateError('store unavailable');
    }
    if (!recovered.isCompleted) recovered.complete();
    return [];
  }
}

void main() {
  Future<void> waitForEvents(
    List<WorkerEvent> events, {
    required int completed,
    Duration timeout = const Duration(seconds: 1),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      final done = events
          .where((event) => event.type == WorkerEventType.completed)
          .length;
      if (done >= completed) return;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  group('Beat', () {
    test('periodic passes do not overlap and recover after errors', () async {
      final store = _BlockingScheduleStore();
      final broker = InMemoryBroker();
      final beat = Beat(
        store: store,
        broker: broker,
        tickInterval: const Duration(milliseconds: 1),
      );
      addTearDown(() async {
        await beat.stop();
        broker.dispose();
      });
      await beat.start();
      await store.entered.future;
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(store.calls, 1);
      store.release.complete();
      await store.recovered.future.timeout(const Duration(seconds: 2));
      expect(store.calls, greaterThanOrEqualTo(2));
    });

    test('fires schedule once per interval', () async {
      final broker = InMemoryBroker();
      final backend = InMemoryResultBackend();
      final registry = InMemoryTaskRegistry()..register(_NoopTask());
      final store = InMemoryScheduleStore();
      final beat = Beat(
        store: store,
        broker: broker,
        lockStore: InMemoryLockStore(),
        tickInterval: const Duration(milliseconds: 10),
      );
      await beat.start();

      await store.upsert(
        ScheduleEntry(
          id: 'cleanup',
          taskName: 'noop',
          queue: 'default',
          spec: IntervalScheduleSpec(every: const Duration(milliseconds: 100)),
        ),
      );

      final events = <WorkerEvent>[];
      final worker = Worker(
        broker: broker,
        registry: registry,
        backend: backend,
        consumerName: 'worker-beat',
        concurrency: 1,
        prefetchMultiplier: 1,
      );
      worker.events.listen(events.add);
      await worker.start();

      await waitForEvents(events, completed: 2);
      expect(
        events.where((e) => e.type == WorkerEventType.completed).length,
        greaterThanOrEqualTo(2),
      );

      await worker.shutdown();
      await beat.stop();
      broker.dispose();
    });

    test('signs scheduled tasks when signer provided', () async {
      final secret = base64.encode(utf8.encode('beat-secret'));
      final signingConfig = SigningConfig.fromEnvironment({
        'STEM_SIGNING_KEYS': 'primary:$secret',
        'STEM_SIGNING_ACTIVE_KEY': 'primary',
      });

      final broker = InMemoryBroker();
      final backend = InMemoryResultBackend();
      final registry = InMemoryTaskRegistry()..register(_NoopTask());
      final store = InMemoryScheduleStore();
      final beat = Beat(
        store: store,
        broker: broker,
        lockStore: InMemoryLockStore(),
        tickInterval: const Duration(milliseconds: 10),
        signer: PayloadSigner(signingConfig),
      );
      await beat.start();

      await store.upsert(
        ScheduleEntry(
          id: 'signed-cleanup',
          taskName: 'noop',
          queue: 'default',
          spec: IntervalScheduleSpec(every: const Duration(milliseconds: 100)),
        ),
      );

      final events = <WorkerEvent>[];
      final worker = Worker(
        broker: broker,
        registry: registry,
        backend: backend,
        consumerName: 'worker-beat-signed',
        concurrency: 1,
        prefetchMultiplier: 1,
        signer: PayloadSigner(signingConfig),
      );
      worker.events.listen(events.add);
      await worker.start();

      await waitForEvents(events, completed: 2);

      expect(
        events.where((e) => e.type == WorkerEventType.completed).length,
        greaterThanOrEqualTo(2),
      );
      expect(
        events.where((e) => e.type == WorkerEventType.failed).length,
        equals(0),
      );

      await worker.shutdown();
      await beat.stop();
      broker.dispose();
    });

    test(
      'propagates the scheduler fencing token to scheduled envelopes',
      () async {
        final broker = InMemoryBroker();
        final store = InMemoryScheduleStore();
        final beat = Beat(
          store: store,
          broker: broker,
          lockStore: InMemoryLockStore(),
          tickInterval: const Duration(milliseconds: 10),
        );
        final deliveryFuture = broker
            .consume(
              RoutingSubscription.singleQueue('default'),
              consumerName: 'beat-fencing-test',
            )
            .first
            .timeout(const Duration(seconds: 1));

        await store.upsert(
          ScheduleEntry(
            id: 'fenced-schedule',
            taskName: 'fenced.task',
            queue: 'default',
            spec: ClockedScheduleSpec(runAt: DateTime.now()),
          ),
        );
        await beat.start();

        final delivery = await deliveryFuture;
        expect(delivery.envelope.headers['stem-lock-fencing-token'], '1');
        await broker.ack(delivery);
        await beat.stop();
        broker.dispose();
      },
    );

    test('zone fake clock drives due schedules without real waiting', () async {
      // Uniform virtual time: Beat/ScheduleRunner and the in-memory store
      // read stemNow(), so a zone fake clock makes a schedule due a day
      // in the future fire under a manual tick — no real timers involved.
      final broker = InMemoryBroker();
      final store = InMemoryScheduleStore();
      final beat = Beat(
        store: store,
        broker: broker,
        lockStore: InMemoryLockStore(),
      );
      addTearDown(() async {
        await beat.stop();
        broker.dispose();
      });

      final t0 = DateTime.utc(2030);
      final clock = FakeStemClock(t0);
      await withStemClock(clock, () async {
        await store.upsert(
          ScheduleEntry(
            id: 'virtual-once',
            taskName: 'noop',
            queue: 'default',
            spec: ClockedScheduleSpec(
              runAt: t0.add(const Duration(days: 1)),
            ),
          ),
        );
        final deliveryFuture = broker
            .consume(
              RoutingSubscription.singleQueue('default'),
              consumerName: 'virtual-clock-test',
            )
            .first
            .timeout(const Duration(seconds: 2));

        await beat.runOnce();
        final pending = await store.get('virtual-once');
        expect(pending!.nextRunAt, t0.add(const Duration(days: 1)));

        clock.advance(const Duration(days: 1, seconds: 1));
        await beat.runOnce();

        final delivery = await deliveryFuture;
        expect(delivery.envelope.name, 'noop');
        await broker.ack(delivery);
      });
    });

    test('disables one-shot schedules after execution', () async {
      final broker = InMemoryBroker();
      final registry = InMemoryTaskRegistry()..register(_NoopTask());
      final backend = InMemoryResultBackend();
      final store = InMemoryScheduleStore();
      final beat = Beat(
        store: store,
        broker: broker,
        lockStore: InMemoryLockStore(),
        tickInterval: const Duration(milliseconds: 10),
      );

      final runAt = DateTime.now().add(const Duration(milliseconds: 100));
      await store.upsert(
        ScheduleEntry(
          id: 'once',
          taskName: 'noop',
          queue: 'default',
          spec: ClockedScheduleSpec(runAt: runAt),
        ),
      );

      await beat.start();
      final worker = Worker(
        broker: broker,
        registry: registry,
        backend: backend,
        consumerName: 'worker-once',
        concurrency: 1,
      );
      await worker.start();

      await Future<void>.delayed(const Duration(milliseconds: 400));

      final entry = await store.get('once');
      expect(entry, isNotNull);
      expect(entry!.enabled, isFalse);

      await worker.shutdown();
      await beat.stop();
      broker.dispose();
    });

    test('only one beat instance dispatches when locks used', () async {
      final broker = InMemoryBroker();
      final backend = InMemoryResultBackend();
      final registry = InMemoryTaskRegistry()..register(_NoopTask());
      final store = InMemoryScheduleStore();
      final lockStore = InMemoryLockStore();
      final beatA = Beat(
        store: store,
        broker: broker,
        lockStore: lockStore,
        tickInterval: const Duration(milliseconds: 10),
      );
      final beatB = Beat(
        store: store,
        broker: broker,
        lockStore: lockStore,
        tickInterval: const Duration(milliseconds: 10),
      );

      await store.upsert(
        ScheduleEntry(
          id: 'unique',
          taskName: 'noop',
          queue: 'default',
          spec: IntervalScheduleSpec(every: const Duration(milliseconds: 100)),
        ),
      );

      final completions = <String>[];
      final worker = Worker(
        broker: broker,
        registry: registry,
        backend: backend,
        consumerName: 'worker-lock',
        concurrency: 1,
        prefetchMultiplier: 1,
      );
      worker.events.listen((e) {
        if (e.type == WorkerEventType.completed && e.envelope != null) {
          completions.add(e.envelope!.id);
        }
      });
      await worker.start();

      await beatA.runOnce();
      await beatB.runOnce();

      await Future<void>.delayed(const Duration(milliseconds: 200));

      expect(completions.toSet().length, equals(completions.length));

      await worker.shutdown();
      await beatA.stop();
      await beatB.stop();
      broker.dispose();
    });

    test('does not publish after losing the schedule lease', () async {
      final broker = InMemoryBroker();
      final store = InMemoryScheduleStore();
      final beat = Beat(
        store: store,
        broker: broker,
        lockStore: _LeaseLossLockStore(),
      );
      await store.upsert(
        ScheduleEntry(
          id: 'lease-loss',
          taskName: 'noop',
          queue: 'default',
          spec: IntervalScheduleSpec(every: const Duration(seconds: 1)),
          nextRunAt: DateTime.now().subtract(const Duration(seconds: 1)),
        ),
      );

      await beat.runOnce();

      expect(await broker.pendingCount('default'), equals(0));
      expect((await store.get('lease-loss'))?.lastError, contains('lock'));
      await beat.stop();
      broker.dispose();
    });

    test('emits scheduler signals on successful dispatch', () async {
      StemSignals.configure(configuration: const StemSignalConfiguration());
      final broker = InMemoryBroker();
      final store = InMemoryScheduleStore();
      final beat = Beat(
        store: store,
        broker: broker,
        lockStore: InMemoryLockStore(),
      );

      await store.upsert(
        ScheduleEntry(
          id: 'demo',
          taskName: 'noop',
          queue: 'default',
          spec: IntervalScheduleSpec(every: const Duration(milliseconds: 10)),
        ),
      );

      final due = Completer<void>();
      final dispatched = Completer<ScheduleEntryDispatchedPayload>();
      final subs = <SignalSubscription>[
        StemSignals.onScheduleEntryDue((payload, _) {
          if (payload.entry.id == 'demo' && !due.isCompleted) {
            due.complete();
          }
        }),
        StemSignals.onScheduleEntryDispatched((payload, _) {
          if (payload.entry.id == 'demo' && !dispatched.isCompleted) {
            dispatched.complete(payload);
          }
        }),
      ];

      await Future<void>.delayed(const Duration(milliseconds: 20));
      await beat.runOnce();

      await due.future.timeout(const Duration(seconds: 1));
      final dispatchedPayload = await dispatched.future.timeout(
        const Duration(seconds: 1),
      );
      expect(dispatchedPayload.entry.id, 'demo');

      for (final sub in subs) {
        sub.cancel();
      }
      await beat.stop();
      broker.dispose();
    });

    test('emits scheduler failure signal when publish fails', () async {
      StemSignals.configure(configuration: const StemSignalConfiguration());
      final broker = _ThrowingBroker();
      final store = InMemoryScheduleStore();
      final beat = Beat(
        store: store,
        broker: broker,
        lockStore: InMemoryLockStore(),
      );

      await store.upsert(
        ScheduleEntry(
          id: 'failing',
          taskName: 'noop',
          queue: 'default',
          spec: IntervalScheduleSpec(every: const Duration(milliseconds: 10)),
        ),
      );

      final failure = Completer<ScheduleEntryFailedPayload>();
      final subs = <SignalSubscription>[
        StemSignals.onScheduleEntryFailed((payload, _) {
          if (payload.entry.id == 'failing' && !failure.isCompleted) {
            failure.complete(payload);
          }
        }),
      ];

      await Future<void>.delayed(const Duration(milliseconds: 20));
      await beat.runOnce();

      final failedPayload = await failure.future.timeout(
        const Duration(seconds: 1),
      );
      expect(failedPayload.entry.id, 'failing');
      expect(failedPayload.error, isA<StateError>());

      for (final sub in subs) {
        sub.cancel();
      }
      await beat.stop();
      broker.dispose();
    });
  });
}

class _NoopTask implements TaskHandler<void> {
  @override
  String get name => 'noop';

  @override
  TaskOptions get options => const TaskOptions();

  @override
  TaskMetadata get metadata => const TaskMetadata();

  @override
  TaskEntrypoint? get isolateEntrypoint => null;

  @override
  Future<void> call(TaskContext context, Map<String, Object?> args) async {}
}

class _ThrowingBroker extends InMemoryBroker {
  bool _throwOnce = true;

  @override
  Future<void> publish(Envelope envelope, {RoutingInfo? routing}) {
    if (_throwOnce) {
      _throwOnce = false;
      return Future.error(StateError('publish failed'));
    }
    return super.publish(envelope, routing: routing);
  }
}

class _LeaseLossLockStore implements LockStore {
  @override
  Future<Lock?> acquire(
    String key, {
    Duration ttl = const Duration(seconds: 30),
    String? owner,
  }) async {
    return _LeaseLossLock(key, owner ?? 'lease-loss-owner');
  }

  @override
  Future<String?> ownerOf(String key) async => 'lease-loss-owner';

  @override
  Future<bool> release(String key, String owner) async => true;

  @override
  Future<bool> renew(String key, String owner, Duration ttl) async => false;
}

class _LeaseLossLock implements Lock {
  _LeaseLossLock(this.key, this.owner);

  @override
  final String key;

  @override
  final String owner;

  @override
  Future<bool> renew(Duration ttl) async => false;

  @override
  Future<void> release() async {}
}
