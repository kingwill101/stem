import 'dart:async';

import 'package:routed_testing/routed_testing.dart';
import 'package:server_testing/server_testing.dart';
import 'package:server_testing/src/browser/bootstrap/driver/driver_manager.dart'
    as driver_manager;
import 'package:server_testing/src/browser/interfaces/browser_type.dart'
    show BrowserLaunchOptions;
import 'package:stem/stem.dart'
    show DeadLetterEntry, DeadLetterReplayResult, TaskState;
import 'package:stem_dashboard/src/server.dart';
import 'package:stem_dashboard/src/services/models.dart';
import 'package:stem_dashboard/src/services/stem_service.dart';
import 'package:stem_dashboard/src/state/dashboard_state.dart';
import 'package:stem_dashboard/src/stem/control_messages.dart';

class _FakeDashboardService implements DashboardDataSource {
  _FakeDashboardService({
    required List<QueueSummary> queues,
    required List<WorkerStatus> workers,
    List<DashboardTaskStatusEntry> taskStatuses = const [],
  }) : _queues = queues,
       _workers = workers,
       _taskStatuses = taskStatuses;

  @override
  Stream<DashboardEvent> get liveEvents => const Stream.empty();

  List<QueueSummary> _queues;
  List<WorkerStatus> _workers;
  List<DashboardTaskStatusEntry> _taskStatuses;
  EnqueueRequest? lastEnqueue;
  final List<ControlCommandMessage> controlCommands = [];
  String? lastReplayQueue;
  int? lastReplayLimit;
  bool? lastReplayDryRun;
  String? lastReplayTaskId;
  String? lastRevokeTaskId;
  bool replayTaskSuccess = true;
  bool revokeTaskSuccess = true;
  DeadLetterReplayResult replayResult = const DeadLetterReplayResult(
    entries: <DeadLetterEntry>[],
    dryRun: false,
  );

  List<QueueSummary> get queues => _queues;
  set queues(List<QueueSummary> values) {
    _queues = List.unmodifiable(values);
  }

  List<WorkerStatus> get workers => _workers;

  set workers(List<WorkerStatus> values) {
    _workers = List.unmodifiable(values);
  }

  List<DashboardTaskStatusEntry> get taskStatuses => _taskStatuses;
  set taskStatuses(List<DashboardTaskStatusEntry> values) {
    _taskStatuses = List.unmodifiable(values);
  }

  @override
  Future<List<QueueSummary>> fetchQueueSummaries() async =>
      List<QueueSummary>.from(_queues);

  @override
  Future<List<WorkerStatus>> fetchWorkerStatuses() async =>
      List<WorkerStatus>.from(_workers);

  @override
  Future<List<DashboardTaskStatusEntry>> fetchTaskStatuses({
    TaskState? state,
    String? queue,
    int limit = 100,
    int offset = 0,
  }) async {
    final matches = _taskStatuses.where((entry) {
      if (state != null && entry.state != state) return false;
      if (queue != null && queue.isNotEmpty && entry.queue != queue) {
        return false;
      }
      return true;
    });
    return matches.skip(offset).take(limit).toList(growable: false);
  }

  @override
  Future<DashboardTaskStatusEntry?> fetchTaskStatus(String taskId) async {
    for (final entry in _taskStatuses) {
      if (entry.id == taskId) {
        return entry;
      }
    }
    return null;
  }

  @override
  Future<List<DashboardTaskStatusEntry>> fetchTaskStatusesForRun(
    String runId, {
    int limit = 200,
  }) async {
    final matches = _taskStatuses.where((entry) => entry.runId == runId);
    return matches.take(limit).toList(growable: false);
  }

  @override
  Future<DashboardWorkflowRunSnapshot?> fetchWorkflowRun(String runId) async =>
      null;

  @override
  Future<List<DashboardWorkflowCheckpointSnapshot>> fetchWorkflowCheckpoints(
    String runId,
  ) async => const [];

  @override
  Future<void> enqueueTask(EnqueueRequest request) async {
    lastEnqueue = request;
  }

  @override
  Future<DeadLetterReplayResult> replayDeadLetters(
    String queue, {
    int limit = 50,
    bool dryRun = false,
  }) async {
    lastReplayQueue = queue;
    lastReplayLimit = limit;
    lastReplayDryRun = dryRun;
    return replayResult;
  }

  @override
  Future<bool> replayTaskById(String taskId, {String? queue}) async {
    lastReplayTaskId = taskId;
    if (queue != null && queue.isNotEmpty) {
      lastReplayQueue = queue;
    }
    return replayTaskSuccess;
  }

  @override
  Future<bool> revokeTask(
    String taskId, {
    bool terminate = false,
    String? reason,
  }) async {
    lastRevokeTaskId = taskId;
    return revokeTaskSuccess;
  }

  @override
  Future<List<ControlReplyMessage>> sendControlCommand(
    ControlCommandMessage command, {
    Duration timeout = const Duration(seconds: 5),
  }) async {
    controlCommands.add(command);
    return const [];
  }

  @override
  Future<void> close() async {}

  void reset() {
    lastEnqueue = null;
    controlCommands.clear();
    lastReplayQueue = null;
    lastReplayLimit = null;
    lastReplayDryRun = null;
    lastReplayTaskId = null;
    lastRevokeTaskId = null;
    replayTaskSuccess = true;
    revokeTaskSuccess = true;
    replayResult = const DeadLetterReplayResult(
      entries: <DeadLetterEntry>[],
      dryRun: false,
    );
  }
}

Future<T> _withPrintFilter<T>(Future<T> Function() action) {
  return runZoned(
    action,
    zoneSpecification: ZoneSpecification(
      print: (self, parent, zone, line) {
        if (line.startsWith('exited with code:')) {
          return;
        }
        parent.print(zone, line);
      },
    ),
  );
}

void _dashboardBrowserTest(
  String description,
  Future<void> Function(Browser browser) callback,
) {
  test(description, () async {
    final config = TestBootstrap.currentConfig;
    final type = TestBootstrap.browserTypes[config.browserName];
    if (type == null) {
      throw ArgumentError(
        'Could not find BrowserType for ${config.browserName}. '
        'Ensure testBootstrap is configured correctly and the browser name is '
        'supported.',
      );
    }

    final launchOptions = BrowserLaunchOptions(
      headless: config.headless,
      baseUrl: config.baseUrl,
      proxy: config.proxy,
    );

    await _withPrintFilter(() async {
      final browser = await type.launch(launchOptions);
      try {
        await callback(browser);
      } finally {
        await browser.quit();
      }
    });
  });
}

Future<void> main() async {
  final service = _FakeDashboardService(
    queues: const [
      QueueSummary(queue: 'default', pending: 42, inflight: 3, deadLetters: 1),
      QueueSummary(queue: 'critical', pending: 7, inflight: 1, deadLetters: 0),
    ],
    workers: [
      WorkerStatus(
        workerId: 'worker-1',
        namespace: 'stem',
        timestamp: DateTime.now().toUtc(),
        isolateCount: 2,
        inflight: 1,
        queues: const [WorkerQueueInfo(name: 'default', inflight: 1)],
      ),
    ],
  );

  final state = DashboardState(
    service: service,
    pollInterval: const Duration(minutes: 5),
  );
  await state.start();

  final engine = buildDashboardEngine(service: service, state: state);
  final handler = RoutedRequestHandler(engine, true);
  final port = await handler.startServer();

  try {
    await testBootstrap(
      BrowserConfig(
        baseUrl: 'http://127.0.0.1:$port',
      ),
    );
  } on BrowserException catch (error) {
    // CI runners without browser binaries (e.g., Ubuntu 24.04) do not have
    // Playwright downloads available yet. Rather than failing the entire
    // suite, surface a message and skip the browser tests.
    // Local environments that have browsers installed will run as usual.
    // ignore: avoid_print
    print('Skipping dashboard browser tests: $error');
    await handler.close();
    await state.dispose();
    await service.close();
    return;
  }

  tearDownAll(() async {
    await handler.close();
    await state.dispose();
    await service.close();
    await _withPrintFilter(() async {
      await driver_manager.DriverManager.stopAll();
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
  });

  _dashboardBrowserTest('overview renders metrics from backend', (
    browser,
  ) async {
    await browser.visit('/');
    await browser.waiter.waitFor('.cards');
    await browser.assertSee('Overview');
    await browser.assertSee('Pending');
    await browser.assertSee('42');
    await browser.assertSee('critical');
  });

  _dashboardBrowserTest('tasks form enqueues payload', (browser) async {
    service.reset();

    await browser.visit('/tasks');
    await browser.waiter.waitFor('.enqueue-form');

    await browser.executeScript('''
return fetch('/tasks/enqueue', {
  method: 'POST',
  headers: {'Content-Type': 'application/x-www-form-urlencoded'},
  body: new URLSearchParams({
    queue: 'alpha',
    task: 'example.echo',
    priority: '4',
    maxRetries: '3',
    payload: '{"userId":123}'
  })
}).then(() => true);
''');

    await browser.waitUntil(() async => service.lastEnqueue != null);

    await browser.visit('/tasks?flash=queued');
    await browser.waiter.waitFor('.flash.success');
    expect(service.lastEnqueue, isNotNull);
    expect(service.lastEnqueue!.queue, 'alpha');
    expect(service.lastEnqueue!.task, 'example.echo');
    expect(service.lastEnqueue!.priority, 4);
    expect(service.lastEnqueue!.maxRetries, 3);
    expect(service.lastEnqueue!.args, {'userId': 123});
  });

  _dashboardBrowserTest('workers control endpoint posts commands', (
    browser,
  ) async {
    service.reset();

    await browser.visit('/workers');
    await browser.waiter.waitFor('.control-panel');

    await browser.executeScript('''
return fetch('/workers/control', {
  method: 'POST',
  headers: {'Content-Type': 'application/x-www-form-urlencoded'},
  body: new URLSearchParams({worker: 'worker-1', action: 'pause'})
}).then(() => true);
''');

    await browser.waitUntil(() async => service.controlCommands.isNotEmpty);
    final command = service.controlCommands.single;
    expect(command.type, 'shutdown');
    expect(command.targets, ['worker-1']);
    expect(command.payload['mode'], 'soft');
  });

  _dashboardBrowserTest('queue replay form replays dead letters', (
    browser,
  ) async {
    service.reset();

    await browser.visit('/workers');
    await browser.waiter.waitFor('.table-card');

    await browser.executeScript('''
return fetch('/queues/replay', {
  method: 'POST',
  headers: {'Content-Type': 'application/x-www-form-urlencoded'},
  body: new URLSearchParams({queue: 'default', limit: '5'})
}).then(() => true);
''');

    await browser.waitUntil(() async => service.lastReplayQueue != null);
    expect(service.lastReplayQueue, 'default');
    expect(service.lastReplayLimit, 5);
    expect(service.lastReplayDryRun, isFalse);
  });

  _dashboardBrowserTest('search page renders saved views and query results', (
    browser,
  ) async {
    await browser.visit('/search?q=default&scope=all');
    await browser.waiter.waitFor('.table-card');
    await browser.assertSee('Search');
    await browser.assertSee('Saved Views');
    await browser.assertSee('Backlog hotspots');
  });
}
