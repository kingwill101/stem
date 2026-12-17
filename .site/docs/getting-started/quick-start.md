---
title: Quick Start
sidebar_label: Quick Start
sidebar_position: 2
slug: /getting-started/quick-start
---

Stem's front door is one app object: create it, define a task or workflow as
a plain closure, run it, close it. No JSON plumbing, no code generation, no
separate worker process to wire up. Everything below runs locally with the
in-memory broker/backend — safe for demos and tests, but process-local:
nothing survives a restart (see [Choosing a backend](./choosing-a-backend.md)
for durable stores).

```bash
dart create quickstart_demo
cd quickstart_demo
dart pub add stem
```

Replace `bin/quickstart_demo.dart` with a task first:

```dart
import 'package:stem/stem.dart';

Future<void> main() async {
  final app = await StemApp.memory();

  final greet = app.task<String, String>(
    'greet',
    (name) async => 'Hello, $name',
  );

  final greeting = await greet.run(
    'Ada',
    timeout: const Duration(seconds: 5),
  );
  print(greeting); // Hello, Ada

  await app.close();
}
```

Run it:

```bash
dart run
```

Workflows are the same shape — a plain async function with a `ctx` for
durable steps, sleeps, and signal waits:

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

Both snippets are runnable as-is in this repository:
`packages/stem/example/simple_memory_app.dart` and
`packages/stem/example/simple_workflow_app.dart`.

## Advanced layers

The typed core underneath is unchanged and remains fully supported:

- `HostedWorkflow` + `WorkflowHost` for hand-written workflow definitions
  with explicit codecs and compensations.
- `stem_builder` code generation (`@WorkflowDefn`/`@TaskDefn`) for
  annotation-driven registration — an opt-in, not a prerequisite.
- Redis/Postgres/SQLite adapters behind the same app API when you outgrow
  the in-memory default.

## Important boundaries

The in-memory broker, backend, and workflow store are process-local. They are
excellent for a demo and tests, but nothing can be recovered after a restart.
For restart durability, follow [Choosing a backend](./choosing-a-backend.md)
and create the app through a durable factory.

Each `ctx.step` callback executes in the local worker process. It is not a
remote activity, and closing an app is not cancellation: owned-app shutdown
waits for admitted operations and may drain an active handler. Delivery is
at-least-once everywhere — make external effects idempotent.

## Continue

- Add independent queued work with [First Steps](./first-steps.md).
- Learn the full workflow lifecycle in
  [Workflow getting started](../workflows/getting-started.md).
- For persistence and restart recovery, read
  [Next Steps](./next-steps.md).
