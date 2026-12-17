// GENERATED CODE - DO NOT MODIFY BY HAND
// ignore_for_file: unused_element, unnecessary_lambdas, omit_local_variable_types, unused_import

part of "definitions.dart";

final List<Flow> _stemFlows = <Flow>[
  Flow(
    name: "builder.example.flow",
    build: (flow) {
      final impl = BuilderExampleFlow();
      flow.step<String>(
        "greet",
        (ctx) => impl.greet((_stemRequireArg(ctx.params, "name") as String)),
        kind: WorkflowStepKind.task,
        taskNames: [],
      );
    },
  ),
];

class _StemScriptProxy0 extends BuilderUserSignupWorkflow {
  _StemScriptProxy0(this._script);
  final WorkflowScriptContext _script;
  @override
  Future<Map<String, Object?>> createUser(String email) {
    return _script.step<Map<String, Object?>>(
      "create-user",
      (context) => super.createUser(email),
    );
  }

  @override
  Future<void> sendWelcomeEmail(String email) {
    return _script.step<void>(
      "send-welcome-email",
      (context) => super.sendWelcomeEmail(email),
    );
  }

  @override
  Future<void> sendOneWeekCheckInEmail(String email) {
    return _script.step<void>(
      "send-one-week-check-in-email",
      (context) => super.sendOneWeekCheckInEmail(email),
    );
  }
}

final List<WorkflowScript> _stemScripts = <WorkflowScript>[
  WorkflowScript(
    name: "builder.example.user_signup",
    checkpoints: [
      WorkflowCheckpoint(
        name: "create-user",
        kind: WorkflowStepKind.task,
        taskNames: [],
      ),
      WorkflowCheckpoint(
        name: "send-welcome-email",
        kind: WorkflowStepKind.task,
        taskNames: [],
      ),
      WorkflowCheckpoint(
        name: "send-one-week-check-in-email",
        kind: WorkflowStepKind.task,
        taskNames: [],
      ),
    ],
    run: (script) =>
        _StemScriptProxy0(script)
            .run((_stemRequireArg(script.params, "email") as String)),
  ),
];

abstract final class StemWorkflowDefinitions {
  static final WorkflowRef<String, String> flow = WorkflowRef<String, String>(
    name: "builder.example.flow",
    encodeParams: (params) => <String, Object?>{"name": params},
  );
  static final WorkflowRef<String, Map<String, Object?>> userSignup =
      WorkflowRef<String, Map<String, Object?>>(
        name: "builder.example.user_signup",
        encodeParams: (params) => <String, Object?>{"email": params},
      );
}

Object? _stemRequireArg(Map<String, Object?> args, String name) {
  if (!args.containsKey(name)) {
    throw ArgumentError('Missing required argument "$name".');
  }
  return args[name];
}

TaskInvocationContext _stemTaskInvocationContext(
  TaskExecutionContext context,
  Map<String, Object?> args,
) {
  if (context case final TaskInvocationContext value) {
    return value;
  }
  return TaskInvocationContext.local(
    id: context.id,
    args: args,
    headers: context.headers,
    meta: context.meta,
    attempt: context.attempt,
    heartbeat: context.heartbeat,
    extendLease: context.extendLease,
    progress: (percent, {data}) => context.progress(percent, data: data),
    cancellation: context.cancellation,
    enqueuer: context,
    workflows: context,
    workflowEvents: context,
  );
}

Future<Object?> _stemTaskAdapter0(
  TaskInvocationContext context,
  Map<String, Object?> args,
) async {
  return await Future<Object?>.sync(() => builderPingTask());
}

abstract final class StemTaskDefinitions {
  static final TaskDefinition<Map<String, Object?>, Object?>
  builderExampleTask = TaskDefinition<Map<String, Object?>, Object?>(
    name: "builder.example.task",
    encodeArgs: (args) => args,
    decodeArgs: (args) => args,
    defaultOptions: const TaskOptions(),
    metadata: const TaskMetadata(),
  );
  static final NoArgsTaskDefinition<String> builderExamplePing =
      NoArgsTaskDefinition<String>(
        name: "builder.example.ping",
        defaultOptions: const TaskOptions(),
        metadata: const TaskMetadata(),
      );
}

final List<TypedTaskHandler<Object?, Object?>> _stemTasks =
    <TypedTaskHandler<Object?, Object?>>[
      StemTaskDefinitions.builderExampleTask.handler(
        entrypoint: (context, args) => Future<Object?>.sync(
          () => builderExampleTask(
            _stemTaskInvocationContext(
              context,
              StemTaskDefinitions.builderExampleTask.encodeArgs(args),
            ),
            args,
          ),
        ),
        executionMode: TaskExecutionMode.isolate,
        isolateEntrypoint: builderExampleTask,
      ),
      StemTaskDefinitions.builderExamplePing.asDefinition.handler(
        entrypoint: (context, args) =>
            Future<String>.sync(() => builderPingTask()),
        executionMode: TaskExecutionMode.isolate,
        isolateEntrypoint: _stemTaskAdapter0,
      ),
    ];

final List<WorkflowManifestEntry> _stemWorkflowManifest =
    <WorkflowManifestEntry>[
      ..._stemFlows.map((flow) => flow.definition.toManifestEntry()),
      ..._stemScripts.map((script) => script.definition.toManifestEntry()),
    ];

final StemModule stemModule = StemModule(
  flows: _stemFlows,
  scripts: _stemScripts,
  tasks: _stemTasks,
  workflowManifest: _stemWorkflowManifest,
);
