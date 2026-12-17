/// Flutter bootstrap for the ordinary Stem application API.
///
/// Use `StemFlutter.createApp` to create a core `StemApp`, then explicitly
/// start its worker. Tasks, execution, results, and diagnostics use Stem APIs.
///
/// Platform limits, stated plainly:
///
/// * Defaults are conservative: concurrency 1, prefetch multiplier 1, no
///   desktop signal handlers. The worker coordinator runs in the calling
///   isolate; an isolate is not an Android service or an iOS background
///   task, and the OS may suspend or kill the process without a shutdown
///   callback. There is **no background guarantee** — background execution
///   is app-owned OS scheduling (e.g. Workmanager) delegating to Stem.
/// * `StemApp.runUntilIdle` is admission-bounded: it stops admitting new
///   work at its budget/idle/cancellation boundary, drains active work,
///   and grants no OS execution time.
/// * Named-timezone schedules need one registration call:
///   `initializeTimeZones()` from `package:timezone/data/latest.dart`
///   (pure-Dart embedded data; works on VM, Flutter, and web — no
///   `rootBundle` asset needed for Stem's calculator), then pass
///   `timezoneResolver: ScheduleTimezoneResolver(tz.getLocation)` to
///   `StemFlutter.createApp`. Without it, named non-UTC zones fail loudly
///   at registration instead of silently firing in UTC.
library;

export 'package:stem/stable.dart';

export 'src/runtime/stem_flutter.dart' show StemFlutter;
export 'src/workflow/hosted_run_builder.dart' show HostedRunBuilder;
export 'src/workflow/workflow_host_controller.dart'
    show WorkflowHostController, WorkflowHostFactory;
export 'src/workflow/workflow_host_scope.dart' show WorkflowHostScope;
