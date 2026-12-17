import 'dart:io';
import 'dart:math' as math;

import 'package:stem_adapter_tests/stem_adapter_tests.dart';
import 'package:stem_postgres/stem_postgres.dart';
import 'package:test/test.dart';

void main() {
  final random = math.Random();
  final postgresUrl =
      Platform.environment['STEM_TEST_POSTGRES_URL'] ??
      Platform.environment['POSTGRES_URL'];
  if (postgresUrl == null || postgresUrl.isEmpty) {
    test(
      'postgres workflow store contract requires STEM_TEST_POSTGRES_URL',
      () {},
      skip:
          'Set STEM_TEST_POSTGRES_URL (or POSTGRES_URL) to run postgres '
          'workflow-store contract tests.',
    );
    return;
  }
  final postgresFactory = WorkflowStoreContractFactory(
    create: (clock) async => PostgresWorkflowStore.connect(
      postgresUrl,
      namespace:
          'wf_contract_'
          '${DateTime.now().microsecondsSinceEpoch}_'
          '${random.nextInt(999999)}',
      clock: clock,
    ),
    dispose: (store) async {
      if (store is PostgresWorkflowStore) {
        await store.close();
      }
    },
  );
  runWorkflowStoreContractTests(
    adapterName: 'postgres',
    factory: postgresFactory,
  );
  runWorkflowConcurrencyContractTests(
    adapterName: 'postgres',
    factory: postgresFactory,
  );
  runWorkflowTerminalContractTests(
    adapterName: 'postgres',
    factory: postgresFactory,
  );
  runWorkflowJournalContractTests(
    adapterName: 'postgres',
    factory: postgresFactory,
  );
  runWorkflowExecutionFenceContractTests(
    adapterName: 'postgres',
    factory: postgresFactory,
  );
  runWorkflowScriptFacadeTests(
    adapterName: 'postgres',
    factory: postgresFactory,
  );
}
