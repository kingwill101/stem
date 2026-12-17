import 'dart:async';

import 'package:stem/memory.dart';
import 'package:stem/stem.dart';
import 'package:test/test.dart';

void main() {
  group('StemWorkflowApp.workflow', () {
    test('closure body with named steps produces a typed result', () async {
      final app = await StemWorkflowApp.memory();
      addTearDown(app.close);

      final echo = app.workflow<String, String>(
        'echo',
        (ctx, input) async => ctx.step('echo', () => input),
      );
      addTearDown(echo.close);

      expect(
        await echo.run('hello').timeout(const Duration(seconds: 10)),
        'hello',
      );
    });

    test('void steps checkpoint and complete', () async {
      // Fire-and-forget steps are the common side-effect shape; a missing
      // void codec used to hang the run instead of completing it.
      final app = await StemWorkflowApp.memory();
      addTearDown(app.close);

      final notified = app.workflow<String, String>('notify', (
        ctx,
        input,
      ) async {
        await ctx.step<void>('send-welcome', () async {});
        return ctx.step('echo', () => input);
      });
      addTearDown(notified.close);

      expect(
        await notified.run('hello').timeout(const Duration(seconds: 10)),
        'hello',
      );
    });

    test('inline compensations run in reverse step order', () async {
      final app = await StemWorkflowApp.memory();
      addTearDown(app.close);

      final cleaned = <String>[];
      final workflow = app.workflow<String, String>('compensate.inline', (
        ctx,
        input,
      ) async {
        await ctx.step('a', () => '$input:a', compensate: cleaned.add);
        await ctx.step('b', () => '$input:b', compensate: cleaned.add);
        return ctx.step<String>(
          'fail',
          () => throw StateError('final failure'),
          retry: const WorkflowRetryPolicy(),
        );
      });
      addTearDown(workflow.close);

      await expectLater(
        workflow.run('snapshot').timeout(const Duration(seconds: 10)),
        throwsA(isA<HostedWorkflowFailure>()),
      );
      expect(cleaned, ['snapshot:b', 'snapshot:a']);
    });

    test('compensations do not run when the workflow suspends', () async {
      // Regression (PR review P1): suspension is control flow, not
      // failure — a compensated step followed by sleep must not refund.
      final clock = FakeWorkflowClock(DateTime.utc(2026));
      final app = await StemWorkflowApp.memory(clock: clock);
      addTearDown(app.close);

      final cleaned = <String>[];
      final workflow = app.workflow<String, String>('compensate.suspend', (
        ctx,
        input,
      ) async {
        await ctx.step(
          'charge',
          () => '$input:charged',
          compensate: cleaned.add,
        );
        await ctx.sleep(const Duration(days: 1));
        return ctx.step('echo', () => input);
      });
      addTearDown(workflow.close);

      final result = workflow.run('order-1');
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(cleaned, isEmpty, reason: 'suspension must not compensate');

      clock.advance(const Duration(days: 1));
      expect(await result.timeout(const Duration(seconds: 10)), 'order-1');
      expect(cleaned, isEmpty);
    });

    test('sleep suspends durably and then continues', () async {
      final app = await StemWorkflowApp.memory();
      addTearDown(app.close);

      final workflow = app.workflow<String, String>('sleep.then-echo', (
        ctx,
        input,
      ) async {
        await ctx.sleep(const Duration(milliseconds: 300));
        return ctx.step('echo', () => input);
      });
      addTearDown(workflow.close);

      final stopwatch = Stopwatch()..start();
      final result = await workflow
          .run('awake')
          .timeout(const Duration(seconds: 15));
      expect(result, 'awake');
      expect(
        stopwatch.elapsed,
        greaterThanOrEqualTo(const Duration(milliseconds: 300)),
      );
    });

    test('waitSignal resolves when the event is emitted', () async {
      final app = await StemWorkflowApp.memory();
      addTearDown(app.close);

      final workflow = app.workflow<String, String>('wait.for-paid', (
        ctx,
        input,
      ) async {
        final signal = await ctx.waitSignal<String>(
          'paid',
          timeout: const Duration(seconds: 20),
        );
        return ctx.step('combine', () => '$input:$signal');
      });
      addTearDown(workflow.close);

      final result = workflow.run('order-1');
      // Events are not buffered, so keep emitting until the watcher is
      // registered and the run resolves.
      var emitted = false;
      final deadline = DateTime.now().add(const Duration(seconds: 15));
      while (!emitted && DateTime.now().isBefore(deadline)) {
        await app.emitSignal('paid', 'yes');
        try {
          final value = await result.timeout(const Duration(milliseconds: 400));
          expect(value, 'order-1:yes');
          emitted = true;
        } on TimeoutException {
          // Watcher not registered yet (or run still executing); retry.
        }
      }
      expect(emitted, isTrue, reason: 'run never resolved from the signal');
    });

    test('waitSignal delivers an explicit null payload', () async {
      final app = await StemWorkflowApp.memory();
      addTearDown(app.close);

      final workflow = app.workflow<String, String>('wait.for-maybe', (
        ctx,
        input,
      ) async {
        final signal = await ctx.waitSignal<String?>(
          'maybe',
          timeout: const Duration(seconds: 20),
        );
        return ctx.step('combine', () => signal ?? 'was-null');
      });
      addTearDown(workflow.close);

      final result = workflow.run('order-2');
      var emitted = false;
      final deadline = DateTime.now().add(const Duration(seconds: 15));
      while (!emitted && DateTime.now().isBefore(deadline)) {
        await app.emitSignal<String?>('maybe', null);
        try {
          final value = await result.timeout(const Duration(milliseconds: 400));
          expect(value, 'was-null');
          emitted = true;
        } on TimeoutException {
          // Watcher not registered yet; retry the emit.
        }
      }
      expect(emitted, isTrue, reason: 'null signal never resolved the wait');
    });

    test(
      'virtual clock makes a day-long sleep finish in milliseconds',
      () async {
        final clock = FakeWorkflowClock(DateTime.utc(2026));
        final app = await StemWorkflowApp.memory(clock: clock);
        addTearDown(app.close);

        final workflow = app.workflow<String, String>('sleep.a-day', (
          ctx,
          input,
        ) async {
          await ctx.sleep(const Duration(days: 1));
          return ctx.step('echo', () => input);
        });
        addTearDown(workflow.close);

        final result = workflow.run('tomorrow');
        // Let the run register its wake-up, then jump virtual time forward.
        await Future<void>.delayed(const Duration(milliseconds: 200));
        clock.advance(const Duration(days: 1));

        expect(await result.timeout(const Duration(seconds: 10)), 'tomorrow');
      },
    );

    test('replay does not re-execute completed steps', () async {
      final app = await StemWorkflowApp.memory();
      addTearDown(app.close);

      var firstRuns = 0;
      var flakyRuns = 0;
      final workflow = app.workflow<String, String>('replay.tolerance', (
        ctx,
        input,
      ) async {
        final first = await ctx.step('first', () {
          firstRuns++;
          return '$input:first';
        });
        final second = await ctx.step<String>('flaky', () {
          flakyRuns++;
          if (flakyRuns == 1) throw StateError('transient');
          return '$first:second';
        }, retry: const WorkflowRetryPolicy(maxAttempts: 2));
        return second;
      });
      addTearDown(workflow.close);

      expect(
        await workflow.run('input').timeout(const Duration(seconds: 15)),
        'input:first:second',
      );
      expect(firstRuns, 1);
      expect(flakyRuns, 2);
    });

    test(
      'replay soak: restart over same store does not re-execute steps',
      () async {
        final sharedStore = InMemoryWorkflowStore();
        WorkflowStoreFactory sharedFactory() => WorkflowStoreFactory(
          create: () async => sharedStore,
        );

        final executed = <String>[];
        String? capturedRunId;

        Future<String> body(StemWorkflowContext ctx, String input) async {
          capturedRunId = ctx.runId;
          final first = await ctx.step('first', () {
            executed.add('first');
            return '$input:first';
          });
          final signal = await ctx.waitSignal<String>(
            'go',
            timeout: const Duration(seconds: 30),
          );
          return ctx.step('second', () {
            executed.add('second');
            return '$first:$signal:second';
          });
        }

        final app1 = await StemWorkflowApp.create(
          storeFactory: sharedFactory(),
        );
        final handle1 = app1.workflow<String, String>('soak.restart', body);
        final abandoned = handle1.run('input');
        // The first process "dies" mid-run; its run future is abandoned.
        unawaited(abandoned.then((_) {}, onError: (_) {}));

        final deadline = DateTime.now().add(const Duration(seconds: 15));
        while (executed.isEmpty && DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        expect(executed, ['first']);
        await Future<void>.delayed(const Duration(milliseconds: 300));
        await handle1.close();
        await app1.close();

        final app2 = await StemWorkflowApp.create(
          storeFactory: sharedFactory(),
        );
        addTearDown(app2.close);
        final handle2 = app2.workflow<String, String>('soak.restart', body);
        addTearDown(handle2.close);

        final runId = capturedRunId;
        expect(runId, isNotNull);
        // Events are not buffered: keep emitting until the resumed run,
        // re-executing its body over the checkpointed prefix, resolves.
        String? result;
        while (DateTime.now().isBefore(deadline)) {
          await app2.emitSignal<String>('go', 'v2');
          try {
            result = await handle2.observe(
              runId!,
              timeout: const Duration(milliseconds: 500),
            );
            break;
          } on Object catch (error) {
            // Timeout surfaces as StateError('...produced no result...');
            // anything else is a real failure and must not be retried.
            if (error is! StateError ||
                !error.message.contains('produced no result')) {
              rethrow;
            }
          }
        }
        expect(result, 'input:first:v2:second');
        // Loud divergence check: each step body ran exactly once across
        // the restart; a replay that re-executes a completed step or
        // changes the result fails here with both sides visible.
        expect(executed, ['first', 'second']);
        if (result != null) return;
        fail(
          'soak run did not complete after restart; executed=$executed '
          'status=${(await sharedStore.get(runId!))?.status}',
        );
      },
    );

    test(
      'mockSteps substitutes step results without executing bodies',
      () async {
        final app = await StemWorkflowApp.memory();
        addTearDown(app.close);

        var chargeExecutions = 0;
        final workflow = app.workflow<String, String>(
          'mock.steps',
          (ctx, input) async {
            final charge = await ctx.step('charge', () {
              chargeExecutions++;
              return 'real-charge';
            });
            return ctx.step('receipt', () => '$input:$charge');
          },
          mockSteps: const {'charge': 'canned-charge'},
        );
        addTearDown(workflow.close);

        expect(
          await workflow.run('order-3').timeout(const Duration(seconds: 10)),
          'order-3:canned-charge',
        );
        expect(chargeExecutions, 0);
      },
    );

    test('mockSteps with a wrong value type fails loudly', () async {
      final app = await StemWorkflowApp.memory();
      addTearDown(app.close);

      final workflow = app.workflow<String, String>(
        'mock.steps.wrong-type',
        (ctx, input) async => ctx.step(
          'charge',
          () => input,
          retry: const WorkflowRetryPolicy(),
        ),
        mockSteps: const {'charge': 42},
      );
      addTearDown(workflow.close);

      await expectLater(
        workflow.run('order-4').timeout(const Duration(seconds: 10)),
        throwsA(
          isA<HostedWorkflowFailure>().having(
            (error) => error.toString(),
            'message',
            contains('mockSteps["charge"] expected a String value but got int'),
          ),
        ),
      );
    });

    test('unsupported input shapes fail fast at registration', () async {
      final app = await StemWorkflowApp.memory();
      addTearDown(app.close);

      expect(
        () => app.workflow<(String, int), String>(
          'record-input',
          (ctx, input) async => input.$1,
        ),
        throwsStateError,
      );
    });
  });
}
