import 'package:stem/stem.dart';
import 'package:test/test.dart';

void main() {
  group('StemTaskHandle.fromDefinition', () {
    test(
      'binds a generated-style definition to the full handle surface',
      () async {
        final app = await StemApp.memory();
        addTearDown(app.close);

        // The shape `stem_builder` emits: a standalone TaskDefinition plus a
        // handler registered through the module/tasks list.
        final definition = TaskDefinition<String, String>(
          name: 'generated.greet',
          encodeArgs: (name) => {'name': name},
          decodeArgs: (args) => args['name']! as String,
        );
        final registeredApp = await StemApp.memory(
          tasks: [
            definition.handler(
              entrypoint: (context, name) async => 'Hello, $name!',
            ),
          ],
        );
        addTearDown(registeredApp.close);

        final handle = StemTaskHandle<String, String>.fromDefinition(
          registeredApp,
          definition,
        );
        expect(handle.name, 'generated.greet');
        expect(
          await handle.run('Ada', timeout: const Duration(seconds: 5)),
          'Hello, Ada!',
        );
        expect(app.isStarted, isTrue);
      },
    );

    test(
      'closure and definition handles encode identical call payloads',
      () async {
        final app = await StemApp.memory();
        addTearDown(app.close);

        final closureHandle = app.task<String, String>(
          'equiv.closure',
          (name) async => name,
        );
        final definition = TaskDefinition<String, String>(
          name: 'equiv.closure',
          encodeArgs: (name) => {'value': name},
          decodeArgs: (args) => args['value']! as String,
        );
        final boundHandle = StemTaskHandle<String, String>.fromDefinition(
          app,
          definition,
        );

        expect(
          boundHandle.call('Ada').args,
          closureHandle.call('Ada').args,
        );
      },
    );
  });

  group('unified StemWorkflowHandle type', () {
    test('closure and ref handles share one type and vocabulary', () async {
      final app = await StemWorkflowApp.memory();
      addTearDown(app.close);

      final closure = app.workflow<String, String>(
        'unified.closure',
        (ctx, input) async => ctx.step('echo', () => input),
      );
      addTearDown(closure.close);
      // Both factories return StemWorkflowHandle (compile-time), pinned
      // here at runtime as well.
      expect(closure, isA<StemWorkflowHandle<String, String>>());
      final asClosure = closure;
      expect(asClosure.workflow, isNotNull);
      expect(asClosure.ref, isNull);
      final runId = await asClosure.submit('ping');
      expect(
        await asClosure.observe(runId, timeout: const Duration(seconds: 10)),
        'ping',
      );

      final ref = WorkflowRef<String, String>(
        name: 'unified.missing',
        encodeParams: (params) => {'input': params},
        decodeResult: (payload) => payload! as String,
      );
      final asRef = app.workflowRef(ref);
      expect(asRef.workflow, isNull);
      expect(asRef.ref, same(ref));
      expect(asRef.name, 'unified.missing');
    });
  });

  group('StemWorkflowApp.workflowRef', () {
    test('runs a registered definition through the ref handle', () async {
      final app = await StemWorkflowApp.memory();
      addTearDown(app.close);

      final codecs = PayloadCodecRegistry().snapshot();
      final stringCodec = PayloadCodec<String>(
        encode: (value) => value,
        decode: (payload) => payload! as String,
      );
      final hosted = HostedWorkflow<String, String>(
        name: 'ref.greet',
        inputCodec: stringCodec,
        run: (context, name) async =>
            context.step('greet', () => 'Hello, $name!'),
      );
      app.registerWorkflow(hosted.bind(codecs));

      final ref = WorkflowRef<String, String>.codec(
        name: 'ref.greet',
        paramsCodec: PayloadCodec<String>(
          encode: (value) => {'input': value},
          decode: (payload) => (payload! as Map)['input']! as String,
        ),
        resultCodec: PayloadCodec<String>(
          encode: (value) => value,
          decode: (payload) => (payload! as Map)['value']! as String,
        ),
      );

      final handle = app.workflowRef<String, String>(ref);
      expect(handle.name, 'ref.greet');
      expect(
        await handle.run('Ada', timeout: const Duration(seconds: 10)),
        'Hello, Ada!',
      );
    });

    test('submit/observe round-trips through the store', () async {
      final app = await StemWorkflowApp.memory();
      addTearDown(app.close);

      final codecs = PayloadCodecRegistry().snapshot();
      final stringCodec = PayloadCodec<String>(
        encode: (value) => value,
        decode: (payload) => payload! as String,
      );
      final hosted = HostedWorkflow<String, String>(
        name: 'ref.echo',
        inputCodec: stringCodec,
        run: (context, value) async => context.step('echo', () => value),
      );
      app.registerWorkflow(hosted.bind(codecs));

      final ref = WorkflowRef<String, String>.codec(
        name: 'ref.echo',
        paramsCodec: PayloadCodec<String>(
          encode: (value) => {'input': value},
          decode: (payload) => (payload! as Map)['input']! as String,
        ),
        resultCodec: PayloadCodec<String>(
          encode: (value) => value,
          decode: (payload) => (payload! as Map)['value']! as String,
        ),
      );
      final handle = app.workflowRef<String, String>(ref);

      final runId = await handle.submit('ping');
      expect(
        await handle.observe(runId, timeout: const Duration(seconds: 10)),
        'ping',
      );
    });

    test('golden: closure and hosted-bind definitions agree', () async {
      // Same step logic expressed two ways must checkpoint identically:
      // the closure ctx and the hosted context share step semantics, so
      // generated/hosted definitions and closure workflows are
      // interchangeable at the storage layer.
      final closureApp = await StemWorkflowApp.memory();
      addTearDown(closureApp.close);
      final closure = closureApp.workflow<String, String>(
        'golden.shared',
        (ctx, input) async {
          final first = await ctx.step('first', () => '$input:first');
          return ctx.step('second', () => '$first:second');
        },
      );
      addTearDown(closure.close);
      final closureResult = await closure
          .run('in')
          .timeout(const Duration(seconds: 10));

      final hostedApp = await StemWorkflowApp.memory();
      addTearDown(hostedApp.close);
      final codecs = PayloadCodecRegistry().snapshot();
      final stringCodec = PayloadCodec<String>(
        encode: (value) => value,
        decode: (payload) => payload! as String,
      );
      final hosted = HostedWorkflow<String, String>(
        name: 'golden.shared',
        inputCodec: stringCodec,
        run: (context, input) async {
          final first = await context.step('first', () => '$input:first');
          return context.step('second', () => '$first:second');
        },
      );
      hostedApp.registerWorkflow(hosted.bind(codecs));
      final ref = WorkflowRef<String, String>.codec(
        name: 'golden.shared',
        paramsCodec: PayloadCodec<String>(
          encode: (value) => {'input': value},
          decode: (payload) => (payload! as Map)['input']! as String,
        ),
        resultCodec: PayloadCodec<String>(
          encode: (value) => value,
          decode: (payload) => (payload! as Map)['value']! as String,
        ),
      );
      final hostedResult = await hostedApp
          .workflowRef<String, String>(ref)
          .run('in', timeout: const Duration(seconds: 10));

      expect(hostedResult, closureResult);
      // Checkpoint names must match exactly across both surfaces —
      // renaming a step on either side is what would break replay.
      final closureSteps = await closureApp.store.listSteps(
        (await closureApp.store.listRuns(limit: 1)).first.id,
      );
      final hostedSteps = await hostedApp.store.listSteps(
        (await hostedApp.store.listRuns(limit: 1)).first.id,
      );
      expect(
        hostedSteps.map((step) => step.name),
        closureSteps.map((step) => step.name),
      );
    });

    test('unregistered ref fails loudly instead of hanging', () async {
      final app = await StemWorkflowApp.memory();
      addTearDown(app.close);

      final ref = WorkflowRef<String, String>(
        name: 'ref.missing',
        encodeParams: (params) => {'input': params},
        decodeResult: (payload) => payload! as String,
      );
      final handle = app.workflowRef<String, String>(ref);

      await expectLater(
        handle.run('x', timeout: const Duration(seconds: 10)),
        throwsA(
          predicate(
            (Object? error) =>
                error is ArgumentError &&
                error.toString().contains('ref.missing'),
            'ArgumentError naming the unregistered workflow',
          ),
        ),
      );
    });
  });
}
