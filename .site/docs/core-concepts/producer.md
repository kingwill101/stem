---
title: Producer API
sidebar_label: Producer API
sidebar_position: 2
slug: /core-concepts/producer
---

Enqueue tasks from your Dart services through a typed task handle
(`StemApp.task(...)` for closures, `StemTaskHandle.fromDefinition(...)` for
generated definitions), or through a `TaskEnqueuer` surface such as
`StemClient`, `StemApp`, or `StemWorkflowApp` when you only have task names.
Start with the in-memory broker, then opt into Redis/Postgres as needed.

For adapter-backed deployments, prefer `StemClient.fromUrl(...)` or
`StemStack.fromUrl(...).createClient(...)`. Keep `StemClient.create(...)` for
the rarer case where you must provide custom factories directly.

import Tabs from '@theme/Tabs';
import TabItem from '@theme/TabItem';

## Raw Enqueue

<Tabs>
<TabItem value="in-memory" label="In-memory (bin/producer.dart)">

```dart file=<rootDir>/../packages/stem/example/docs_snippets/lib/producer.dart#producer-in-memory

```

</TabItem>
<TabItem value="redis" label="Redis + Result Backend (bin/producer_redis.dart)">

```dart file=<rootDir>/../packages/stem/example/docs_snippets/lib/producer.dart#producer-redis

```

</TabItem>
<TabItem value="signed" label="Signed Payloads (bin/producer_signed.dart)">

```dart file=<rootDir>/../packages/stem/example/docs_snippets/lib/producer.dart#producer-signed

```

</TabItem>
</Tabs>

## Typed Enqueue Helpers

For the common producer path, prefer `TaskDefinition<TArgs, TResult>`. The
definition owns argument encoding, result decoding, and default publish
metadata, while exposing direct helpers and a fluent builder for overrides
(headers, meta, options, scheduling):

```dart title="bin/producer_typed.dart" file=<rootDir>/../packages/stem/example/docs_snippets/lib/producer.dart#producer-typed

```

Typed helpers are also available on `Canvas` (`definition.toSignature`) so
group/chain/chord APIs produce strongly typed `TaskResult<T>` streams. Need to
tweak headers/meta/queue at call sites? Start from
`definition.buildCall(args, ...)` when you need the explicit advanced
transport path.

Raw task-name strings still work, but they are the lower-level interop path.
Reach for them when the task name is truly dynamic or you are crossing a
boundary that does not have the generated/manual `TaskDefinition`. When those
calls already have typed DTO args, prefer
`enqueuer.enqueueValue(name, dto, codec: ...)` over hand-building an `args`
map.
If you later inspect the raw `Envelope`, prefer `envelope.argsJson(...)`,
`envelope.argsVersionedJson(...)`, `envelope.metaJson(...)`, or
`envelope.metaVersionedJson(...)` over manual map casts.

## Split process roles

When a process only publishes or observes work, depend on the narrow role
interfaces rather than passing around a full `StemApp`:

```dart
Future<void> publish(StemProducer producer) async {
  await producer.enqueue('tasks.email', args: {'to': 'ops@example.com'});
}

Future<TaskStatus?> inspect(StemObserver observer, String taskId) {
  return observer.getTaskStatus(taskId);
}
```

`StemWorkerHost` is only exposed by managed application wrappers and owns the
explicit `start()`/`shutdown()` lifecycle. A producer or observer reference
does not provide worker lifecycle methods, which keeps API and dashboard
processes from accidentally becoming consumers.

## Enqueue options

Use `TaskEnqueueOptions` to override scheduling, routing, retry behavior, and
callbacks for a single publish. Common fields include `countdown`, `eta`,
`expires`, `queue`, `exchange`, `routingKey`, `priority`, `serializer`,
`compression`, `ignoreResult`, `taskId`, `retry`, `retryPolicy`, `link`, and
`linkError`.

Adapter support varies; for example, not every broker honors priorities or
delayed delivery. Stem falls back to best-effort behavior when a capability is
unsupported.

Example:

```dart
await enqueuer.enqueue(
  'tasks.email',
  args: {'to': 'ops@example.com'},
  enqueueOptions: TaskEnqueueOptions(
    countdown: const Duration(seconds: 30),
    queue: 'critical',
    retry: true,
    retryPolicy: TaskRetryPolicy(
      backoff: true,
      defaultDelay: const Duration(seconds: 2),
      maxRetries: 5,
    ),
  ),
);
```

## Tips

- Reuse a single `TaskEnqueuer` implementation; in most apps that means
  `StemClient`, `StemApp`, or `StemWorkflowApp`.
- Capture the returned task id when you need to poll status from the result backend.
- Use `TaskOptions` to set queue, retries, priority, isolation, and visibility timeouts.
- `meta` is stored with result backend entries—great for audit trails.
- `headers` travel with the envelope and can carry tracing information.
- To schedule tasks in the future, set `notBefore`.
- For signing configuration, see [Payload Signing](./signing.md).

## Configuring Payload Encoders

Every `Stem`, `StemApp`, `StemWorkflowApp`, and `Canvas` now accepts a
`TaskPayloadEncoderRegistry` or explicit `argsEncoder`/`resultEncoder` values.
Encoders run exactly once in each direction: producers encode arguments, workers
decode them before invoking handlers, and handler return values are encoded
before hitting the result backend. Example:

```dart title="lib/bootstrap_typed_encoders.dart" file=<rootDir>/../packages/stem/example/docs_snippets/lib/producer.dart#producer-encoders

```

Handlers needing different encoders can override `TaskMetadata.argsEncoder` and
`TaskMetadata.resultEncoder`. The worker automatically stamps every task status
with the encoder id (`__stemResultEncoder`), so downstream consumers and
adapters always know how to decode stored payloads.

Continue with the [Worker guide](../workers/programmatic-integration.md) to
consume the tasks you enqueue.
