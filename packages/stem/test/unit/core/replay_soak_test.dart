import 'package:stem/testing.dart';
import 'package:test/test.dart';

void main() {
  group('replaySoakWorkflow', () {
    test(
      'deterministic workflow survives restart with identical result',
      () async {
        final result = await replaySoakWorkflow<String, String, String>(
          name: 'soak.deterministic',
          input: 'order-7',
          signalTopic: 'paid',
          signalValue: 'yes',
          body: (ctx, input) async {
            final first = await ctx.step('first', () => '$input:first');
            final signal = await ctx.waitSignal<String>(
              'paid',
              timeout: const Duration(seconds: 20),
            );
            return ctx.step('second', () => '$first:$signal:second');
          },
        );

        expect(result, 'order-7:first:yes:second');
      },
    );

    test('nondeterministic step value fails loudly naming the step', () async {
      var counter = 0;
      await expectLater(
        replaySoakWorkflow<String, String, String>(
          name: 'soak.nondeterministic',
          input: 'order-9',
          signalTopic: 'paid',
          signalValue: 'yes',
          body: (ctx, input) async {
            // Impure checkpoint: value changes every execution.
            final first = await ctx.step('first', () => 'run-${counter++}');
            final signal = await ctx.waitSignal<String>(
              'paid',
              timeout: const Duration(seconds: 20),
            );
            return ctx.step('second', () => '$first:$signal');
          },
        ),
        throwsA(
          isA<ReplaySoakDivergenceError>().having(
            (error) => error.message,
            'message',
            contains('step "first"'),
          ),
        ),
      );
    });

    test(
      'body that never suspends on the signal fails with guidance',
      () async {
        await expectLater(
          replaySoakWorkflow<String, String, String>(
            name: 'soak.no-suspend',
            input: 'order-1',
            signalTopic: 'paid',
            signalValue: 'yes',
            timeout: const Duration(seconds: 15),
            body: (ctx, input) async => ctx.step('only', () => input),
          ),
          throwsA(
            isA<StateError>().having(
              (error) => error.message,
              'message',
              contains('before suspending'),
            ),
          ),
        );
      },
    );
  });
}
