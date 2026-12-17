---
title: Getting Started
sidebar_position: 1
---

Workflows start as plain async functions. `ctx.step` creates durable
checkpoints, `ctx.sleep` suspends, and `ctx.waitSignal` waits for events:

```dart
import 'package:stem/stem.dart';

Future<void> main() async {
  final app = await StemWorkflowApp.memory();

  final greet = app.workflow<String, String>(
    'greet',
    (ctx, name) async => ctx.step('normalize-name', () => name.trim()),
  );

  final cleaned = await greet.run(' Ada ');
  print('Hello, $cleaned!'); // Hello, Ada!

  await greet.close();
  await app.close();
}
```

This snippet is runnable as-is in this repository:
`packages/stem/example/simple_workflow_app.dart`.

`memory()` creates, starts, and owns the app. `run` submits one execution
and waits for its typed terminal result. Closing neither deletes nor
cancels a run.

Checkpoint rules that matter on replay:

- Completed steps are restored by name instead of re-executing; code
  outside steps may run again, so keep it deterministic.
- Step names must stay stable across deploys — renaming a step makes the
  runtime treat it as new work.
- `ctx.sleep(duration)` creates a durable timer checkpoint;
  `ctx.waitSignal(topic)` waits for a topic event emitted with
  `app.emitSignal(...)`. Events are not buffered before a watcher exists.
- Task delivery, replay, and external effects are at least once; use
  idempotency keys. Inline `compensate:` callbacks run in reverse step
  order when the body throws (in-process only; durable compensations use
  registered `HostedCompensation` handlers).

## Advanced: HostedWorkflow

For explicit input/result codecs, `attach` to a running app, or typed
`HostedRun` submission/observation, the hosted surface remains fully
supported with the same checkpoint semantics:

```dart
import 'package:stem/stem.dart';

final workflow = HostedWorkflow<String, String>(
  name: 'welcome',
  run: (context, name) async {
    final cleaned = await context.step('normalize', () => name.trim());
    return 'Welcome, $cleaned!';
  },
);

Future<void> main() async {
  final host = await WorkflowHost.inMemory(workflows: [workflow]);
  try {
    final run = await host.submit(workflow, 'Ada');
    print(await run.result);
  } finally {
    await host.close();
  }
}
```

For production, use a persistent app factory (`StemWorkflowApp.create`
with durable stores, or `WorkflowHost.create`). After a restart,
re-register compatible definitions and reattach with
`host.observe(workflow, savedRunId)`; this does not submit another
execution. `recover(limit: 100)` re-enqueues a bounded batch of runnable
runs, and duplicate delivery remains possible.
