import 'package:stem/stem.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;

void main() {
  group('StemTaskHandle scheduling', () {
    test('scheduleEvery fires through the embedded Beat', () async {
      final app = await StemApp.memory();
      addTearDown(app.close);

      final seen = <String>[];
      final greet = app.task<String, String>(
        'sched.greet',
        (name) async {
          seen.add(name);
          return name;
        },
      );

      final entry = await greet.scheduleEvery(
        const Duration(milliseconds: 100),
        'Ada',
        id: 'greet-every',
      );
      expect(entry.id, 'greet-every');
      expect(entry.spec.kind, ScheduleSpecKind.interval);

      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (seen.isEmpty && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(seen, contains('Ada'));
    });

    test('scheduleDailyAt builds a daily cron entry', () async {
      final app = await StemApp.memory();
      addTearDown(app.close);

      final greet = app.task<String, String>(
        'sched.daily',
        (name) async => name,
      );

      final entry = await greet.scheduleDailyAt(9, 30, 'Ada', id: 'daily-9');
      final spec = entry.spec as CronScheduleSpec;

      expect(spec.expression, '30 9 * * *');
      expect(entry.timezone, isNull);
    });

    test('non-UTC cron timezone fails loudly without a resolver', () async {
      final app = await StemApp.memory();
      addTearDown(app.close);

      final greet = app.task<String, String>(
        'sched.tz',
        (name) async => name,
      );

      await expectLater(
        greet.scheduleCron(
          '0 9 * * *',
          'Ada',
          timezone: 'Europe/London',
        ),
        throwsStateError,
      );
      final stored = await app.scheduleStore.list();
      expect(stored.where((entry) => entry.taskName == 'sched.tz'), isEmpty);
    });

    test(
      'named timezone schedules work when a resolver is configured',
      () async {
        tzdata.initializeTimeZones();
        final app = await StemApp.memory(
          timezoneResolver: ScheduleTimezoneResolver(tz.getLocation),
        );
        addTearDown(app.close);

        final greet = app.task<String, String>(
          'sched.tz.ok',
          (name) async => name,
        );

        final entry = await greet.scheduleCron(
          '0 9 * * *',
          'Ada',
          timezone: 'Europe/London',
          id: 'tz-ok-1',
        );

        expect(entry.id, 'tz-ok-1');
        expect(entry.timezone, 'Europe/London');
        expect(entry.nextRunAt, isNotNull);
      },
    );

    test('scheduleAt registers a one-shot clocked entry', () async {
      final app = await StemApp.memory();
      addTearDown(app.close);

      final greet = app.task<String, String>(
        'sched.once',
        (name) async => name,
      );
      final when = DateTime.now().add(const Duration(hours: 1));

      final entry = await greet.scheduleAt(when, 'Ada', id: 'once-1');
      final spec = entry.spec as ClockedScheduleSpec;

      expect(spec.runOnce, isTrue);
      expect(spec.runAt, when);
    });

    test('scheduleDailyAt validates hour and minute', () async {
      final app = await StemApp.memory();
      addTearDown(app.close);

      final greet = app.task<String, String>(
        'sched.invalid',
        (name) async => name,
      );

      expect(
        () => greet.scheduleDailyAt(24, 0, 'Ada'),
        throwsArgumentError,
      );
    });
  });
}
