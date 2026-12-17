import 'dart:async';

import 'package:stem/stem.dart'
    show DeadLetterEntry, DeadLetterReplayResult, TaskState;
import 'package:stem_dashboard/src/services/models.dart';
import 'package:stem_dashboard/src/services/stem_service.dart';
import 'package:stem_dashboard/src/state/dashboard_state.dart';
import 'package:stem_dashboard/src/stem/control_messages.dart';
import 'package:test/test.dart';

class _LiveFakeService implements DashboardDataSource {
  final StreamController<DashboardEvent> _live =
      StreamController<DashboardEvent>.broadcast();

  void emit(DashboardEvent event) => _live.add(event);

  @override
  Stream<DashboardEvent> get liveEvents => _live.stream;

  @override
  Future<List<QueueSummary>> fetchQueueSummaries() async => const [];

  @override
  Future<List<WorkerStatus>> fetchWorkerStatuses() async => const [];

  @override
  Future<List<DashboardTaskStatusEntry>> fetchTaskStatuses({
    TaskState? state,
    String? queue,
    int limit = 100,
    int offset = 0,
  }) async => const [];

  @override
  Future<DashboardTaskStatusEntry?> fetchTaskStatus(String taskId) async =>
      null;

  @override
  Future<List<DashboardTaskStatusEntry>> fetchTaskStatusesForRun(
    String runId, {
    int limit = 200,
  }) async => const [];

  @override
  Future<DashboardWorkflowRunSnapshot?> fetchWorkflowRun(String runId) async =>
      null;

  @override
  Future<List<DashboardWorkflowCheckpointSnapshot>> fetchWorkflowCheckpoints(
    String runId,
  ) async => const [];

  @override
  Future<void> enqueueTask(EnqueueRequest request) async {}

  @override
  Future<DeadLetterReplayResult> replayDeadLetters(
    String queue, {
    int limit = 50,
    bool dryRun = false,
  }) async =>
      const DeadLetterReplayResult(entries: <DeadLetterEntry>[], dryRun: false);

  @override
  Future<bool> replayTaskById(String taskId, {String? queue}) async => false;

  @override
  Future<bool> revokeTask(
    String taskId, {
    bool terminate = false,
    String? reason,
  }) async => false;

  @override
  Future<List<ControlReplyMessage>> sendControlCommand(
    ControlCommandMessage command, {
    Duration timeout = const Duration(seconds: 5),
  }) async => const [];

  @override
  Future<void> close() async {
    await _live.close();
  }
}

void main() {
  group('DashboardState live events', () {
    test('live broker events enter the feed without a poll', () async {
      final service = _LiveFakeService();
      final state = DashboardState(service: service);
      addTearDown(() async {
        await state.dispose();
        await service.close();
      });

      await state.start();
      service.emit(
        DashboardEvent(
          title: 'Task completed',
          timestamp: DateTime.utc(2026),
          summary: 'echo on default',
          metadata: const {'source': 'live', 'task': 'echo'},
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(state.events, isNotEmpty);
      expect(state.events.first.title, 'Task completed');
      expect(state.events.first.metadata['source'], 'live');
    });

    test('sources without live events keep polling synthesis', () async {
      final service = _LiveFakeService();
      final state = DashboardState(service: service);
      addTearDown(() async {
        await state.dispose();
        await service.close();
      });

      await state.start();
      await state.runOnce();
      // No crash, no phantom events from an empty live stream.
      expect(
        state.events.where((event) => event.metadata['source'] == 'live'),
        isEmpty,
      );
    });
  });
}
