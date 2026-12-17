import 'dart:io';

import 'package:stem/stem.dart';
import 'package:stem_sqlite/src/backend/sqlite_result_backend.dart';
import 'package:stem_sqlite/src/broker/sqlite_broker.dart';
import 'package:stem_sqlite/src/control/sqlite_revoke_store.dart';
import 'package:stem_sqlite/src/workflow/sqlite_workflow_store.dart';

/// Creates a [StemBrokerFactory] backed by SQLite.
StemBrokerFactory sqliteBrokerFactory(
  File file, {
  Duration defaultVisibilityTimeout = const Duration(seconds: 30),
  Duration pollInterval = const Duration(milliseconds: 250),
  Duration sweeperInterval = const Duration(seconds: 10),
  Duration deadLetterRetention = const Duration(days: 7),
}) {
  return StemBrokerFactory(
    create: () async => SqliteBroker.open(
      file,
      defaultVisibilityTimeout: defaultVisibilityTimeout,
      pollInterval: pollInterval,
      sweeperInterval: sweeperInterval,
      deadLetterRetention: deadLetterRetention,
    ),
    dispose: (broker) async {
      if (broker is SqliteBroker) {
        await broker.close();
      }
    },
  );
}

/// Creates a [StemBackendFactory] backed by SQLite.
StemBackendFactory sqliteResultBackendFactory(
  File file, {
  Duration defaultTtl = const Duration(days: 1),
  Duration groupDefaultTtl = const Duration(days: 1),
  Duration heartbeatTtl = const Duration(minutes: 1),
}) {
  return StemBackendFactory(
    create: () async => SqliteResultBackend.open(
      file,
      defaultTtl: defaultTtl,
      groupDefaultTtl: groupDefaultTtl,
      heartbeatTtl: heartbeatTtl,
    ),
    dispose: (backend) async {
      if (backend is SqliteResultBackend) {
        await backend.close();
      }
    },
  );
}

/// Creates a [WorkflowStoreFactory] backed by SQLite.
WorkflowStoreFactory sqliteWorkflowStoreFactory(File file) {
  return WorkflowStoreFactory(
    create: () async => SqliteWorkflowStore.open(file),
    dispose: (store) async {
      if (store is SqliteWorkflowStore) {
        await store.close();
      }
    },
  );
}

/// Creates a single-process [StemApp] backed by SQLite files and, by
/// default, starts its embedded worker immediately.
///
/// This is the zero-configuration application starting point: broker and
/// result backend share the given [file] (matching `StemSqliteAdapter`'s
/// single-file convention) unless [backendFile] is given, migrations run
/// on open, and producer/worker share registration and serialization by
/// construction. No server, environment variable, or Docker is needed.
///
/// Delivery is at-least-once, not exactly-once — external effects still
/// need idempotency keys. Pass [autoStart] `false` for producer-only
/// processes that must not embed a worker.
Future<StemApp> sqliteStemApp(
  File file, {
  File? backendFile,
  Iterable<TaskHandler<Object?>> tasks = const [],
  StemModule? module,
  StemWorkerConfig workerConfig = const StemWorkerConfig(),
  Duration defaultVisibilityTimeout = const Duration(seconds: 30),
  Duration pollInterval = const Duration(milliseconds: 250),
  Duration sweeperInterval = const Duration(seconds: 10),
  Duration deadLetterRetention = const Duration(days: 7),
  Duration backendDefaultTtl = const Duration(days: 1),
  Duration backendGroupDefaultTtl = const Duration(days: 1),
  Duration backendHeartbeatTtl = const Duration(minutes: 1),
  ScheduleTimezoneResolver? timezoneResolver,
  bool autoStart = true,
}) async {
  final app = await StemApp.create(
    module: module,
    tasks: tasks,
    broker: sqliteBrokerFactory(
      file,
      defaultVisibilityTimeout: defaultVisibilityTimeout,
      pollInterval: pollInterval,
      sweeperInterval: sweeperInterval,
      deadLetterRetention: deadLetterRetention,
    ),
    backend: sqliteResultBackendFactory(
      backendFile ?? file,
      defaultTtl: backendDefaultTtl,
      groupDefaultTtl: backendGroupDefaultTtl,
      heartbeatTtl: backendHeartbeatTtl,
    ),
    workerConfig: workerConfig,
    timezoneResolver: timezoneResolver,
  );
  if (!autoStart) return app;
  try {
    await app.start();
  } on Object {
    await app.shutdown();
    rethrow;
  }
  return app;
}

/// Creates a [RevokeStoreFactory] backed by SQLite.
RevokeStoreFactory sqliteRevokeStoreFactory(
  File file, {
  String namespace = 'stem',
}) {
  return RevokeStoreFactory(
    create: () async => SqliteRevokeStore.open(file, namespace: namespace),
    dispose: (store) async {
      if (store is SqliteRevokeStore) {
        await store.close();
      }
    },
  );
}
