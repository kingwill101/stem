// Golden equivalence: programs emitted by stem_builder and their closure
// equivalents must checkpoint identically — same results, same step-name
// sequences — so replay state is interchangeable between surfaces.
// Renaming a step on either side breaks these tests on purpose.
import 'package:stem/stem.dart';
import 'package:stem_builder_example/definitions.dart';
import 'package:test/test.dart';

void main() {
  group('generated vs closure golden equivalence', () {
    test('script: generated signup checkpoints match closure signup', () async {
      final generatedApp = await StemWorkflowApp.inMemory(module: stemModule);
      addTearDown(generatedApp.close);
      await generatedApp.start();
      final generatedResult = await generatedApp
          .workflowRef(StemWorkflowDefinitions.userSignup)
          .run('ada@example.com', timeout: const Duration(seconds: 10));
      final generatedSteps = await generatedApp.store.listSteps(
        (await generatedApp.store.listRuns(limit: 1)).first.id,
      );

      final closureApp = await StemWorkflowApp.memory();
      addTearDown(closureApp.close);
      final closure = closureApp.workflow<String, Map<String, Object?>>(
        'builder.example.user_signup',
        (ctx, email) async {
          final user = await ctx.step<Map<String, Object?>>(
            'create-user',
            () async => {'id': 'user:$email'},
          );
          await ctx.step<void>('send-welcome-email', () async {});
          await ctx.step<void>('send-one-week-check-in-email', () async {});
          return {'userId': user['id'], 'status': 'done'};
        },
      );
      addTearDown(closure.close);
      final closureResult = await closure
          .run('ada@example.com')
          .timeout(const Duration(seconds: 10));
      final closureSteps = await closureApp.store.listSteps(
        (await closureApp.store.listRuns(limit: 1)).first.id,
      );

      expect(
        generatedResult,
        {'userId': 'user:ada@example.com', 'status': 'done'},
      );
      expect(generatedResult, closureResult);
      expect(
        generatedSteps.map((step) => step.name),
        closureSteps.map((step) => step.name),
      );
      expect(closureSteps.map((step) => step.name), [
        'create-user',
        'send-welcome-email',
        'send-one-week-check-in-email',
      ]);
    });

    test('flow: generated flow step matches closure step', () async {
      final generatedApp = await StemWorkflowApp.inMemory(module: stemModule);
      addTearDown(generatedApp.close);
      await generatedApp.start();
      final generatedResult = await generatedApp
          .workflowRef(StemWorkflowDefinitions.flow)
          .run('Ada', timeout: const Duration(seconds: 10));
      final generatedSteps = await generatedApp.store.listSteps(
        (await generatedApp.store.listRuns(limit: 1)).first.id,
      );

      final closureApp = await StemWorkflowApp.memory();
      addTearDown(closureApp.close);
      final closure = closureApp.workflow<String, String>(
        'builder.example.flow',
        (ctx, name) => ctx.step('greet', () async => 'hello $name'),
      );
      addTearDown(closure.close);
      final closureResult = await closure
          .run('Ada')
          .timeout(const Duration(seconds: 10));
      final closureSteps = await closureApp.store.listSteps(
        (await closureApp.store.listRuns(limit: 1)).first.id,
      );

      expect(generatedResult, 'hello Ada');
      expect(generatedResult, closureResult);
      expect(
        generatedSteps.map((step) => step.name),
        closureSteps.map((step) => step.name),
      );
      expect(closureSteps.map((step) => step.name), ['greet']);
    });
  });
}
