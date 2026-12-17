import 'dart:io';
import 'dart:math' as math;

import 'package:stem_adapter_tests/stem_adapter_tests.dart';
import 'package:stem_redis/stem_redis.dart';
import 'package:test/test.dart';

void main() {
  final random = math.Random();

  final redisUrl =
      Platform.environment['STEM_TEST_REDIS_URL'] ??
      Platform.environment['REDIS_URL'];
  if (redisUrl == null || redisUrl.isEmpty) {
    test(
      'redis workflow store contract requires STEM_TEST_REDIS_URL',
      () {},
      skip:
          'Set STEM_TEST_REDIS_URL (or REDIS_URL) to run redis '
          'workflow-store contract tests.',
    );
    return;
  }
  final redisFactory = WorkflowStoreContractFactory(
    create: (clock) async => RedisWorkflowStore.connect(
      redisUrl,
      namespace:
          'wf_contract_'
          '${DateTime.now().microsecondsSinceEpoch}_'
          '${random.nextInt(999999)}',
      clock: clock,
    ),
    dispose: (store) async {
      if (store is RedisWorkflowStore) {
        await store.close();
      }
    },
  );
  runWorkflowStoreContractTests(adapterName: 'redis', factory: redisFactory);
  runWorkflowConcurrencyContractTests(
    adapterName: 'redis',
    factory: redisFactory,
  );
  runWorkflowTerminalContractTests(
    adapterName: 'redis',
    factory: redisFactory,
  );
  runWorkflowJournalContractTests(
    adapterName: 'redis',
    factory: redisFactory,
  );
  runWorkflowExecutionFenceContractTests(
    adapterName: 'redis',
    factory: redisFactory,
  );
  runWorkflowScriptFacadeTests(adapterName: 'redis', factory: redisFactory);
}
