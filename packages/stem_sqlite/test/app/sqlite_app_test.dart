import 'dart:io';

import 'package:stem/stem.dart';
import 'package:stem_sqlite/stem_sqlite.dart';
import 'package:test/test.dart';

void main() {
  group('sqliteStemApp', () {
    late Directory tempDir;
    late File dbFile;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('stem_sqlite_app_test');
      dbFile = File('${tempDir.path}/app.db');
    });

    tearDown(() {
      if (dbFile.existsSync()) {
        dbFile.deleteSync();
      }
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('auto-starts the embedded worker and executes', () async {
      final handler = FunctionTaskHandler<String>(
        name: 'test.sqlite-greet',
        entrypoint: (context, args) async => 'Hello, ${args['name']}',
        runInIsolate: false,
      );

      final app = await sqliteStemApp(dbFile, tasks: [handler]);
      try {
        expect(app.isStarted, isTrue);

        final taskId = await app.enqueue(
          'test.sqlite-greet',
          args: const {'name': 'Ada'},
        );
        final completed = await app.waitForTask<String>(
          taskId,
          timeout: const Duration(seconds: 5),
        );
        expect(completed?.value, 'Hello, Ada');
      } finally {
        await app.close();
      }
      expect(app.isStarted, isFalse);
    });

    test('with autoStart false does not start the worker', () async {
      final app = await sqliteStemApp(dbFile, autoStart: false);
      try {
        expect(app.isStarted, isFalse);
      } finally {
        await app.close();
      }
    });
  });
}
