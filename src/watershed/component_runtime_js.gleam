//// Stateful JavaScript runtime for persisted component workspaces.
////
//// The runtime observes workspace topology, starts prepared instances, and
//// executes typed port deliveries. It owns no view framework. A browser host
//// reads running values and turns the change callback into its own message.
////
//// An exception in an action, input, context factory, or starter stops the
//// runtime. Cleanup continues after a stop hook throws. Observer exceptions
//// are reported without invalidating component state.
//// Subscriptions and queued work belong to the mutable runtime state.
//// Shutdown cancels queued work. Retired output generations cannot dispatch.

@target(javascript)
import gleam/bool
@target(javascript)
import gleam/dict.{type Dict}
@target(javascript)
import gleam/int
@target(javascript)
import gleam/list
@target(javascript)
import gleam/option.{type Option, None, Some}
@target(javascript)
import gleam/result
@target(javascript)
import gleam/string
@target(javascript)
import watershed
@target(javascript)
import watershed/callback_js
@target(javascript)
import watershed/component
@target(javascript)
import watershed/component_runtime
@target(javascript)
import watershed/dispatch
@target(javascript)
import watershed/internal/bootstrap
@target(javascript)
import watershed/map_kernel
@target(javascript)
import watershed/port
@target(javascript)
import watershed/port_graph
@target(javascript)
import watershed/schema.{type ChildField, child_key}
@target(javascript)
import watershed/transport_js.{type Cell, type Scheduler}
@target(javascript)
import watershed/workspace
@target(javascript)
import watershed/workspace_js

@target(javascript)
/// A runtime or component lifecycle failure.
pub type RuntimeError {
  RuntimeBusy
  RuntimeStopped
  DuplicateStartCompletion(instance_id: String)
  /// Host-wide hooks use an empty instance ID.
  HookThrew(instance_id: String, hook: String, reason: String)
  InstanceNotReady(instance_id: String)
  ActionFailed(instance_id: String, reason: String)
  ComponentFailed(instance_id: String, reason: component.ComponentError)
  PreparationFailed(instance_id: String, reason: workspace.PreparationError)
  CatalogChanged(instance_id: String, reason: component.LookupError)
  WorkspaceFailed(reason: workspace_js.WorkspaceError)
}

@target(javascript)
/// The local lifecycle state of one stored instance.
pub type LifecycleState {
  Loading(entry: workspace.ManifestEntry, reason: String)
  Starting(entry: workspace.ManifestEntry)
  Ready(entry: workspace.ManifestEntry)
  Unavailable(entry: workspace.ManifestEntry, reason: component.LookupError)
  Failed(instance_id: String, reason: RuntimeError)
}

@target(javascript)
/// A reason one output or delivery could not run.
pub type DispatchFailure {
  PlanningFailed(reason: dispatch.DispatchError)
  SourceNotReady(instance_id: String)
  SourceOutputRejected(instance_id: String, reason: component.ComponentError)
  TargetNotReady(instance_id: String)
  TargetInputRejected(instance_id: String, reason: component.ComponentError)
}

@target(javascript)
/// One observable stage of an origin-side dispatch.
///
/// `MutationSubmitted` reports target acceptance on this client. It does not
/// acknowledge server sequencing. A delivery failure does not undo source
/// state or channel mutations.
pub type DispatchReport {
  Triggered(trace_id: String, source: port_graph.PortRef)
  LocalDelivered(trace_id: String, edge_id: String, target: port_graph.PortRef)
  MutationSubmitted(
    trace_id: String,
    edge_id: String,
    target: port_graph.PortRef,
  )
  DispatchFailed(
    trace_id: String,
    edge_id: Option(String),
    reason: DispatchFailure,
  )
  RuntimeFailed(reason: RuntimeError)
}

@target(javascript)
type RunningInstance(context, running) {
  RunningInstance(
    entry: workspace.ManifestEntry,
    identity: component_runtime.InstanceIdentity,
    generation: Int,
    descriptor: component.Descriptor(context, running),
    running: running,
    disable_output: fn() -> Nil,
  )
}

@target(javascript)
type PendingStart {
  PendingStart(
    entry: workspace.ManifestEntry,
    identity: component_runtime.InstanceIdentity,
    generation: Int,
    disable_output: fn() -> Nil,
  )
}

@target(javascript)
type OwnedTimer {
  OwnedTimer(
    owner: Option(#(String, Int)),
    cancel: fn() -> List(#(String, component.ComponentError)),
  )
}

@target(javascript)
type State(root, context, running) {
  State(
    root_subscription: Option(watershed.SubscriptionToken),
    workspace: Option(workspace_js.Workspace(root)),
    workspace_subscription: Option(workspace_js.Subscription),
    timers: Dict(Int, OwnedTimer),
    next_timer: Int,
    instances: Dict(String, RunningInstance(context, running)),
    pending: Dict(String, PendingStart),
    failed: Dict(String, component_runtime.InstanceIdentity),
    lifecycle: Dict(String, LifecycleState),
    snapshot: Option(workspace.Snapshot),
    next_generation: Int,
    next_trace: Int,
    workspace_generation: Int,
    reconcile_armed: Bool,
    notify_armed: Bool,
    operation_active: Bool,
    stopped: Bool,
  )
}

@target(javascript)
/// A running component workspace.
pub opaque type Runtime(root, context, running) {
  Runtime(
    document: watershed.Document(root),
    root: watershed.TypedMap(root),
    field: ChildField(root, workspace.WorkspaceSchema),
    catalog: component.Catalog(context, running),
    context_for: fn(
      workspace.ManifestEntry,
      watershed.SharedMap,
      fn() -> Nil,
      component.OutputEmitter,
    ) -> context,
    scheduler: Scheduler,
    on_change: fn() -> Nil,
    on_report: fn(DispatchReport) -> Nil,
    state: Cell(State(root, context, running)),
  )
}

@target(javascript)
/// Start observing and running one ensured workspace.
///
/// Use the supplied store after synchronization. Root changes reopen the
/// workspace. Stale open completions cannot replace the current workspace.
pub fn start(
  document document: watershed.Document(root),
  root root: watershed.TypedMap(root),
  field field: ChildField(root, workspace.WorkspaceSchema),
  store store: workspace_js.Workspace(root),
  catalog catalog: component.Catalog(context, running),
  context_for context_for: fn(
    workspace.ManifestEntry,
    watershed.SharedMap,
    fn() -> Nil,
    component.OutputEmitter,
  ) -> context,
  scheduler scheduler: Scheduler,
  on_change on_change: fn() -> Nil,
  on_report on_report: fn(DispatchReport) -> Nil,
) -> Runtime(root, context, running) {
  let state =
    transport_js.new_cell(State(
      root_subscription: None,
      workspace: None,
      workspace_subscription: None,
      timers: dict.new(),
      next_timer: 0,
      instances: dict.new(),
      pending: dict.new(),
      failed: dict.new(),
      lifecycle: dict.new(),
      snapshot: None,
      next_generation: 0,
      next_trace: 0,
      workspace_generation: 0,
      reconcile_armed: False,
      notify_armed: False,
      operation_active: False,
      stopped: False,
    ))
  let runtime =
    Runtime(
      document: document,
      root: root,
      field: field,
      catalog: catalog,
      context_for: context_for,
      scheduler: scheduler,
      on_change: on_change,
      on_report: on_report,
      state: state,
    )
  let workspace_key = child_key(field)
  let root_subscription =
    watershed.subscribe_typed(root, fn(event) {
      use <- capture_lifecycle_callback(runtime)
      case event {
        map_kernel.ValueChanged(key, _, _, _) if key == workspace_key ->
          reopen_workspace(runtime)
        map_kernel.Cleared(_) -> reopen_workspace(runtime)
        map_kernel.ValueChanged(_, _, _, _) -> Nil
      }
    })
  set_state(
    runtime,
    State(..get_state(runtime), root_subscription: Some(root_subscription)),
  )
  own_lifecycle(runtime, fn() {
    bootstrap.await_synced_js(
      fn() { watershed.is_synced(document) },
      fn(work, delay) {
        use <- bool.guard(
          get_state(runtime).stopped
            || get_state(runtime).workspace_generation != 0,
          Nil,
        )
        schedule_owned(runtime, None, work, delay, fn() { [] })
      },
      fn(synchronized) {
        case synchronized {
          Error(reason) ->
            finish_reopen(runtime, 0, Error(workspace_js.StorageError(reason)))
          Ok(Nil) -> resolve_initial_workspace(runtime, store)
        }
      },
    )
  })
  runtime
}

@target(javascript)
fn resolve_initial_workspace(
  runtime: Runtime(root, context, running),
  store: workspace_js.Workspace(root),
) -> Nil {
  use <- bool.guard(
    get_state(runtime).stopped || get_state(runtime).workspace_generation != 0,
    Nil,
  )
  bootstrap.resolve_with_retry_js(
    fn() {
      workspace_js.resolve(runtime.document, runtime.root, runtime.field)
      |> result.map(Some)
      |> result.map_error(fn(reason) {
        case reason {
          workspace_js.StorageError(reason) -> reason
          other -> string.inspect(other)
        }
      })
    },
    fn(work, delay) {
      use <- bool.guard(
        get_state(runtime).stopped
          || get_state(runtime).workspace_generation != 0,
        Nil,
      )
      schedule_owned(runtime, None, work, delay, fn() { [] })
    },
    fn(resolved) {
      use <- bool.guard(
        get_state(runtime).stopped
          || get_state(runtime).workspace_generation != 0,
        Nil,
      )
      use <- own_lifecycle(runtime)
      case resolved {
        Ok(current) if current != store -> reopen_workspace(runtime)
        Ok(_) -> finish_reopen(runtime, 0, Ok(store))
        Error(reason) ->
          finish_reopen(runtime, 0, Error(workspace_js.StorageError(reason)))
      }
    },
  )
}

@target(javascript)
/// The lifecycle states, sorted by instance ID.
pub fn lifecycle(
  runtime: Runtime(root, context, running),
) -> List(#(String, LifecycleState)) {
  get_state(runtime).lifecycle
  |> dict.to_list
  |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
}

@target(javascript)
/// The latest effective workspace layout.
pub fn layout(runtime: Runtime(root, context, running)) -> List(String) {
  case get_state(runtime).snapshot {
    Some(snapshot) -> workspace.layout(snapshot)
    None -> []
  }
}

@target(javascript)
/// The latest effective connection graph.
pub fn graph(
  runtime: Runtime(root, context, running),
) -> Option(port_graph.EffectiveGraph) {
  option.map(get_state(runtime).snapshot, workspace.graph)
}

@target(javascript)
/// Read one ready instance's running value.
pub fn running(
  runtime: Runtime(root, context, running),
  instance_id: String,
) -> Result(running, Nil) {
  dict.get(get_state(runtime).instances, instance_id)
  |> result.map(fn(instance) { instance.running })
}

@target(javascript)
/// Apply one host action and route its typed output events.
///
/// Nested commands return `RuntimeBusy`. A stopped runtime returns
/// `RuntimeStopped`. Reads remain available during an operation.
///
/// `Ok(Nil)` accepts the source state and output batch. Delivery failures are
/// reported separately. Acceptance does not acknowledge sequencing or undo
/// channel mutations that the action has already submitted.
/// A stop during dispatch does not reject an accepted source batch.
pub fn command(
  runtime: Runtime(root, context, running),
  instance_id: String,
  action: fn(running) -> Result(#(running, List(component.OutputEvent)), String),
) -> Result(Nil, RuntimeError) {
  use _ <- result.try(check_running(runtime))
  let state = get_state(runtime)
  case state.operation_active {
    True -> Error(RuntimeBusy)
    False -> {
      set_state(runtime, State(..state, operation_active: True))
      let accepted = transport_js.new_cell(False)
      let outcome =
        callback_js.capture(fn() {
          command_owned(runtime, instance_id, action, accepted)
        })
      release_operation(runtime)
      case outcome {
        Ok(outcome) -> outcome
        Error(reason) -> {
          let fault = fail_hook(runtime, instance_id, "command", reason)
          case transport_js.get_cell(accepted) {
            True -> Ok(Nil)
            False -> Error(fault)
          }
        }
      }
    }
  }
}

@target(javascript)
fn command_owned(
  runtime: Runtime(root, context, running),
  instance_id: String,
  action: fn(running) -> Result(#(running, List(component.OutputEvent)), String),
  accepted: Cell(Bool),
) -> Result(Nil, RuntimeError) {
  let state = get_state(runtime)
  use instance <- result.try(
    dict.get(state.instances, instance_id)
    |> result.map_error(fn(_) { InstanceNotReady(instance_id) }),
  )
  use outcome <- result.try(
    invoke_hook(runtime, instance_id, "action", fn() {
      action(instance.running)
    }),
  )
  use _ <- result.try(check_running(runtime))
  use outcome <- result.try(
    outcome
    |> result.map_error(fn(reason) { ActionFailed(instance_id, reason) }),
  )
  use _ <- result.try(
    validate_outputs(instance, outcome.1)
    |> result.map_error(fn(reason) { ComponentFailed(instance_id, reason) }),
  )
  use _ <- result.try(check_running(runtime))
  use _ <- result.try(case state.snapshot, outcome.1 {
    None, [_, ..] -> Error(InstanceNotReady(instance_id))
    _, _ -> Ok(Nil)
  })
  let instance = RunningInstance(..instance, running: outcome.0)
  let output_count = list.length(outcome.1)
  let state = get_state(runtime)
  let state =
    State(
      ..state,
      instances: dict.insert(state.instances, instance_id, instance),
      next_trace: state.next_trace + output_count,
    )
  set_state(runtime, state)
  transport_js.set_cell(accepted, True)
  notify(runtime)

  case state.snapshot, outcome.1 {
    _, [] | None, _ -> Nil
    Some(snapshot), outputs -> {
      let graph = workspace.graph(snapshot)
      dispatch_outputs(
        runtime,
        graph,
        instance_id,
        outputs,
        state.next_trace - output_count + 1,
      )
    }
  }
  Ok(Nil)
}

@target(javascript)
/// Stop the runtime and every running component.
///
/// Cleanup errors are returned after all instances and subscriptions have had
/// a chance to stop. The runtime is terminal before cleanup starts. A stop
/// during an action prevents the action from committing its returned state.
pub fn stop(
  runtime: Runtime(root, context, running),
) -> List(component.ComponentError) {
  stop_owned(runtime) |> list.map(fn(failure) { failure.1 })
}

@target(javascript)
fn stop_owned(
  runtime: Runtime(root, context, running),
) -> List(#(String, component.ComponentError)) {
  let state = get_state(runtime)
  case state.stopped {
    True -> []
    False -> {
      set_state(
        runtime,
        State(
          ..state,
          root_subscription: None,
          workspace_subscription: None,
          timers: dict.new(),
          instances: dict.new(),
          pending: dict.new(),
          failed: dict.new(),
          lifecycle: dict.new(),
          notify_armed: False,
          reconcile_armed: False,
          stopped: True,
        ),
      )
      dict.values(state.instances)
      |> list.each(fn(instance) { instance.disable_output() })
      dict.values(state.pending)
      |> list.each(fn(pending) { pending.disable_output() })
      let timer_errors =
        dict.values(state.timers) |> list.flat_map(fn(timer) { timer.cancel() })
      case state.root_subscription {
        Some(subscription) -> watershed.unsubscribe(subscription)
        None -> Nil
      }
      case state.workspace_subscription {
        Some(subscription) -> workspace_js.unsubscribe(subscription)
        None -> Nil
      }
      let errors =
        dict.values(state.instances)
        |> list.filter_map(fn(instance) {
          case stop_component(instance.descriptor, instance.running) {
            Ok(Nil) -> Error(Nil)
            Error(reason) -> Ok(#(instance.entry.instance_id, reason))
          }
        })
      list.append(timer_errors, errors)
    }
  }
}

@target(javascript)
fn arm_reconcile(runtime: Runtime(root, context, running)) -> Nil {
  let state = get_state(runtime)
  case state.stopped || state.reconcile_armed {
    True -> Nil
    False -> {
      set_state(runtime, State(..state, reconcile_armed: True))
      schedule_owned(runtime, None, fn() { reconcile_now(runtime) }, 0, fn() {
        []
      })
    }
  }
}

@target(javascript)
fn reconcile_now(runtime: Runtime(root, context, running)) -> Nil {
  use <- bool.guard(get_state(runtime).stopped, Nil)
  use <- own_lifecycle(runtime)
  let state = get_state(runtime)
  set_state(runtime, State(..state, reconcile_armed: False))
  case state.stopped, state.workspace {
    True, _ | _, None -> Nil
    False, Some(store) -> {
      let snapshot = workspace_js.read(store, runtime.catalog)
      let prepared = workspace_js.prepare(store, runtime.catalog)
      let active =
        list.append(
          dict.to_list(state.instances)
            |> list.map(fn(pair) {
              component_runtime.CurrentInstance(pair.0, pair.1.identity)
            }),
          dict.to_list(state.pending)
            |> list.map(fn(pair) {
              component_runtime.CurrentInstance(pair.0, pair.1.identity)
            }),
        )
      let current =
        list.append(
          active,
          dict.to_list(state.failed)
            |> list.map(fn(pair) {
              component_runtime.CurrentInstance(pair.0, pair.1)
            }),
        )
      let plan = component_runtime.reconcile(current, prepared)
      list.each(component_runtime.stops(plan), fn(instance_id) {
        stop_instance(runtime, instance_id)
      })
      let state = get_state(runtime)
      use <- bool.guard(state.stopped, Nil)
      let lifecycle = lifecycle_for_plan(state, plan)
      set_state(
        runtime,
        State(..state, snapshot: Some(snapshot), lifecycle: lifecycle),
      )
      list.each(component_runtime.starts(plan), fn(starting) {
        start_instance(runtime, starting)
      })
      notify(runtime)
    }
  }
}

@target(javascript)
fn lifecycle_for_plan(
  state: State(root, context, running),
  plan: component_runtime.ReconcilePlan(watershed.SharedMap),
) -> Dict(String, LifecycleState) {
  let kept =
    list.fold(component_runtime.keeps(plan), dict.new(), fn(states, id) {
      case dict.get(state.instances, id), dict.get(state.pending, id) {
        Ok(instance), _ -> dict.insert(states, id, Ready(instance.entry))
        _, Ok(pending) -> dict.insert(states, id, Starting(pending.entry))
        _, _ ->
          case dict.get(state.lifecycle, id) {
            Ok(Failed(_, _) as failed) -> dict.insert(states, id, failed)
            _ -> states
          }
      }
    })
  let blocked =
    list.fold(component_runtime.blocked(plan), kept, fn(states, blocked) {
      case blocked {
        component_runtime.Loading(entry, reason) ->
          dict.insert(states, entry.instance_id, Loading(entry, reason))
        component_runtime.Unavailable(entry, reason) ->
          dict.insert(states, entry.instance_id, Unavailable(entry, reason))
        component_runtime.Failed(instance_id, reason) ->
          dict.insert(
            states,
            instance_id,
            Failed(instance_id, PreparationFailed(instance_id, reason)),
          )
      }
    })
  list.fold(component_runtime.starts(plan), blocked, fn(states, starting) {
    let component_runtime.StartInstance(entry:, ..) = starting
    dict.insert(states, entry.instance_id, Starting(entry))
  })
}

@target(javascript)
fn start_instance(
  runtime: Runtime(root, context, running),
  starting: component_runtime.StartInstance(watershed.SharedMap),
) -> Nil {
  use <- bool.guard(get_state(runtime).stopped, Nil)
  let component_runtime.StartInstance(entry, identity, subtree) = starting
  case component.find(runtime.catalog, entry.kind, entry.version) {
    Error(reason) -> {
      let state = get_state(runtime)
      set_state(
        runtime,
        State(
          ..state,
          lifecycle: dict.insert(
            state.lifecycle,
            entry.instance_id,
            Failed(entry.instance_id, CatalogChanged(entry.instance_id, reason)),
          ),
        ),
      )
      notify(runtime)
    }
    Ok(descriptor) -> {
      let state = get_state(runtime)
      let generation = state.next_generation + 1
      let #(emitter, disable_output) =
        output_emitter(runtime, entry.instance_id, generation)
      let pending = PendingStart(entry, identity, generation, disable_output)
      set_state(
        runtime,
        State(
          ..state,
          pending: dict.insert(state.pending, entry.instance_id, pending),
          next_generation: generation,
        ),
      )
      let _ = start_prepared(runtime, descriptor, pending, subtree, emitter)
      Nil
    }
  }
}

@target(javascript)
fn start_prepared(
  runtime: Runtime(root, context, running),
  descriptor: component.Descriptor(context, running),
  pending: PendingStart,
  subtree: watershed.SharedMap,
  emitter: component.OutputEmitter,
) -> Result(Nil, RuntimeError) {
  let entry = pending.entry
  use context <- result.try(
    invoke_hook(runtime, entry.instance_id, "context", fn() {
      runtime.context_for(entry, subtree, fn() { notify(runtime) }, emitter)
    }),
  )
  use _ <- result.try(check_running(runtime))
  let inline_completions = transport_js.new_cell(Some([]))
  let completed = transport_js.new_cell(False)
  let outcome =
    invoke_hook(runtime, entry.instance_id, "start", fn() {
      component.start(descriptor, context, entry.config, fn(started) {
        let duplicate = transport_js.get_cell(completed)
        transport_js.set_cell(completed, True)
        let synchronous =
          option.is_some(transport_js.get_cell(inline_completions))
        let finish = fn() {
          case duplicate {
            True -> {
              use <- bool.guard(get_state(runtime).stopped, Nil)
              report(
                runtime,
                RuntimeFailed(DuplicateStartCompletion(entry.instance_id)),
              )
            }
            False ->
              finish_start(runtime, descriptor, pending, started, synchronous)
          }
        }
        case transport_js.get_cell(inline_completions) {
          Some(completions) ->
            transport_js.set_cell(
              inline_completions,
              Some([finish, ..completions]),
            )
          None ->
            own_lifecycle_work(
              runtime,
              case duplicate {
                True -> None
                False -> Some(#(entry.instance_id, pending.generation))
              },
              on_cancel: fn() {
                case duplicate {
                  True -> []
                  False -> cleanup_start(descriptor, pending, started)
                }
              },
              work: finish,
            )
        }
      })
    })
  let assert Some(completions) = transport_js.get_cell(inline_completions)
  transport_js.set_cell(inline_completions, None)
  // Process host transitions outside the application exception boundary.
  completions |> list.reverse |> list.each(fn(finish) { finish() })
  outcome
}

@target(javascript)
fn finish_start(
  runtime: Runtime(root, context, running),
  descriptor: component.Descriptor(context, running),
  pending: PendingStart,
  started: Result(running, component.ComponentError),
  synchronous: Bool,
) -> Nil {
  let state = get_state(runtime)
  let active = case dict.get(state.pending, pending.entry.instance_id) {
    Ok(found) -> found.generation == pending.generation && !state.stopped
    Error(Nil) -> False
  }
  case active, started {
    False, Ok(_) -> {
      let errors = cleanup_start(descriptor, pending, started)
      case state.stopped && !synchronous {
        True -> Nil
        False -> report_cleanup_errors(runtime, errors)
      }
    }
    False, Error(_) -> pending.disable_output()
    True, Error(reason) -> {
      pending.disable_output()
      set_state(
        runtime,
        State(
          ..state,
          pending: dict.delete(state.pending, pending.entry.instance_id),
          failed: dict.insert(
            state.failed,
            pending.entry.instance_id,
            pending.identity,
          ),
          lifecycle: dict.insert(
            state.lifecycle,
            pending.entry.instance_id,
            Failed(
              pending.entry.instance_id,
              ComponentFailed(pending.entry.instance_id, reason),
            ),
          ),
        ),
      )
      cancel_instance_timers(runtime, pending.entry.instance_id)
      notify(runtime)
    }
    True, Ok(running) -> {
      let instance =
        RunningInstance(
          entry: pending.entry,
          identity: pending.identity,
          generation: pending.generation,
          descriptor: descriptor,
          running: running,
          disable_output: pending.disable_output,
        )
      set_state(
        runtime,
        State(
          ..state,
          pending: dict.delete(state.pending, pending.entry.instance_id),
          failed: dict.delete(state.failed, pending.entry.instance_id),
          instances: dict.insert(
            state.instances,
            pending.entry.instance_id,
            instance,
          ),
          lifecycle: dict.insert(
            state.lifecycle,
            pending.entry.instance_id,
            Ready(pending.entry),
          ),
        ),
      )
      notify(runtime)
    }
  }
}

@target(javascript)
fn cleanup_start(
  descriptor: component.Descriptor(context, running),
  pending: PendingStart,
  started: Result(running, component.ComponentError),
) -> List(#(String, component.ComponentError)) {
  pending.disable_output()
  case started {
    Error(_) -> []
    Ok(running) ->
      case stop_component(descriptor, running) {
        Ok(Nil) -> []
        Error(reason) -> [#(pending.entry.instance_id, reason)]
      }
  }
}

@target(javascript)
fn stop_instance(
  runtime: Runtime(root, context, running),
  instance_id: String,
) -> Nil {
  let state = get_state(runtime)
  set_state(
    runtime,
    State(
      ..state,
      instances: dict.delete(state.instances, instance_id),
      pending: dict.delete(state.pending, instance_id),
      failed: dict.delete(state.failed, instance_id),
    ),
  )
  cancel_instance_timers(runtime, instance_id)
  case dict.get(state.pending, instance_id) {
    Ok(pending) -> pending.disable_output()
    Error(Nil) -> Nil
  }
  case dict.get(state.instances, instance_id) {
    Error(Nil) -> Nil
    Ok(instance) -> {
      instance.disable_output()
      case stop_component(instance.descriptor, instance.running) {
        Ok(Nil) -> Nil
        Error(reason) ->
          report(runtime, RuntimeFailed(ComponentFailed(instance_id, reason)))
      }
    }
  }
}

@target(javascript)
fn reopen_workspace(runtime: Runtime(root, context, running)) -> Nil {
  use <- bool.guard(get_state(runtime).stopped, Nil)
  use <- own_lifecycle(runtime)
  let state = get_state(runtime)
  case state.stopped {
    True -> Nil
    False -> {
      let generation = state.workspace_generation + 1
      set_state(runtime, State(..state, workspace_generation: generation))
      workspace_js.ensure(
        runtime.document,
        runtime.root,
        runtime.field,
        fn(opened) {
          use <- capture_lifecycle_callback(runtime)
          finish_reopen(runtime, generation, opened)
        },
      )
    }
  }
}

@target(javascript)
fn finish_reopen(
  runtime: Runtime(root, context, running),
  generation: Int,
  opened: Result(workspace_js.Workspace(root), workspace_js.WorkspaceError),
) -> Nil {
  use <- bool.guard(
    get_state(runtime).stopped
      || generation != get_state(runtime).workspace_generation,
    Nil,
  )
  use <- own_lifecycle(runtime)
  let state = get_state(runtime)
  use <- bool.guard(state.stopped, Nil)
  case state.stopped || generation != state.workspace_generation, opened {
    True, _ -> Nil
    False, Error(reason) -> {
      case state.workspace_subscription {
        Some(subscription) -> workspace_js.unsubscribe(subscription)
        None -> Nil
      }
      dict.keys(state.instances)
      |> list.each(fn(instance_id) { stop_instance(runtime, instance_id) })
      dict.values(state.pending)
      |> list.each(fn(pending) { pending.disable_output() })
      let state = get_state(runtime)
      use <- bool.guard(state.stopped, Nil)
      set_state(
        runtime,
        State(
          ..state,
          workspace: None,
          workspace_subscription: None,
          instances: dict.new(),
          pending: dict.new(),
          failed: dict.new(),
          lifecycle: dict.new(),
          snapshot: None,
        ),
      )
      report(runtime, RuntimeFailed(WorkspaceFailed(reason)))
      notify(runtime)
    }
    False, Ok(store) -> {
      case state.workspace_subscription {
        Some(subscription) -> workspace_js.unsubscribe(subscription)
        None -> Nil
      }
      let subscription =
        workspace_js.subscribe(store, fn() {
          use <- capture_lifecycle_callback(runtime)
          arm_reconcile(runtime)
        })
      set_state(
        runtime,
        State(
          ..state,
          workspace: Some(store),
          workspace_subscription: Some(subscription),
        ),
      )
      arm_reconcile(runtime)
    }
  }
}

@target(javascript)
fn output_emitter(
  runtime: Runtime(root, context, running),
  instance_id: String,
  generation: Int,
) -> #(component.OutputEmitter, fn() -> Nil) {
  let enabled = transport_js.new_cell(True)
  let emitter =
    component.output_emitter(fn(outputs) {
      case transport_js.get_cell(enabled), outputs {
        True, [_, ..] -> {
          schedule_owned(
            runtime,
            Some(#(instance_id, generation)),
            fn() {
              dispatch_async_outputs(runtime, instance_id, generation, outputs)
            },
            0,
            fn() { [] },
          )
        }
        _, _ -> Nil
      }
    })
  #(emitter, fn() { transport_js.set_cell(enabled, False) })
}

@target(javascript)
fn dispatch_async_outputs(
  runtime: Runtime(root, context, running),
  instance_id: String,
  generation: Int,
  outputs: List(component.OutputEvent),
) -> Nil {
  use <- bool.guard(get_state(runtime).stopped, Nil)
  use <- own_lifecycle_work(
    runtime,
    Some(#(instance_id, generation)),
    on_cancel: fn() { [] },
  )
  let state = get_state(runtime)
  case state.stopped, dict.get(state.instances, instance_id) {
    True, _ -> Nil
    False, Error(Nil) ->
      report_async_failure(runtime, SourceNotReady(instance_id))
    False, Ok(instance) if instance.generation != generation -> Nil
    False, Ok(instance) ->
      case validate_outputs(instance, outputs) {
        Error(reason) ->
          report_async_failure(
            runtime,
            SourceOutputRejected(instance_id, reason),
          )
        Ok(Nil) ->
          case state.snapshot {
            None -> report_async_failure(runtime, SourceNotReady(instance_id))
            Some(snapshot) -> {
              let output_count = list.length(outputs)
              let first_trace = state.next_trace + 1
              set_state(
                runtime,
                State(..state, next_trace: state.next_trace + output_count),
              )
              dispatch_outputs(
                runtime,
                workspace.graph(snapshot),
                instance_id,
                outputs,
                first_trace,
              )
            }
          }
      }
  }
}

@target(javascript)
fn report_async_failure(
  runtime: Runtime(root, context, running),
  reason: DispatchFailure,
) -> Nil {
  use <- bool.guard(get_state(runtime).stopped, Nil)
  let state = get_state(runtime)
  let trace_number = state.next_trace + 1
  set_state(runtime, State(..state, next_trace: trace_number))
  report(
    runtime,
    DispatchFailed("trace-" <> int.to_string(trace_number), None, reason),
  )
}

@target(javascript)
fn validate_outputs(
  instance: RunningInstance(context, running),
  outputs: List(component.OutputEvent),
) -> Result(Nil, component.ComponentError) {
  list.try_fold(outputs, Nil, fn(_, event) {
    component.validate_output(instance.descriptor, event)
  })
}

@target(javascript)
fn dispatch_outputs(
  runtime: Runtime(root, context, running),
  graph: port_graph.EffectiveGraph,
  instance_id: String,
  outputs: List(component.OutputEvent),
  trace_number: Int,
) -> Nil {
  use <- bool.guard(get_state(runtime).stopped, Nil)
  case outputs {
    [] -> Nil
    [event, ..rest] -> {
      let trace =
        enqueue_output(
          runtime,
          graph,
          component_runtime.new_trace("trace-" <> int.to_string(trace_number)),
          instance_id,
          event,
        )
      drain(runtime, graph, trace)
      dispatch_outputs(runtime, graph, instance_id, rest, trace_number + 1)
    }
  }
}

@target(javascript)
fn enqueue_output(
  runtime: Runtime(root, context, running),
  graph: port_graph.EffectiveGraph,
  trace: component_runtime.DispatchTrace,
  instance_id: String,
  event: component.OutputEvent,
) -> component_runtime.DispatchTrace {
  use <- bool.guard(get_state(runtime).stopped, trace)
  let source = port_graph.PortRef(instance_id, component.output_id(event))
  report(runtime, Triggered(component_runtime.trace_id(trace), source))
  use <- bool.guard(get_state(runtime).stopped, trace)
  let plan =
    dispatch.plan(
      trace_id: component_runtime.trace_id(trace),
      origin: dispatch.LocalIntent,
      source: source,
      payload: component.output_payload(event),
      graph: graph,
      ports_for: fn(id) { ports_for(runtime, id) },
    )
  list.each(dispatch.errors(plan), fn(reason) {
    use <- bool.guard(get_state(runtime).stopped, Nil)
    report(
      runtime,
      DispatchFailed(
        component_runtime.trace_id(trace),
        None,
        PlanningFailed(reason),
      ),
    )
  })
  component_runtime.enqueue(trace, dispatch.deliveries(plan))
}

@target(javascript)
fn drain(
  runtime: Runtime(root, context, running),
  graph: port_graph.EffectiveGraph,
  trace: component_runtime.DispatchTrace,
) -> Nil {
  use <- bool.guard(get_state(runtime).stopped, Nil)
  let #(next, trace) = component_runtime.next(trace)
  case next {
    None -> Nil
    Some(delivery) -> {
      let dispatch.Delivery(
        edge_id: edge_id,
        target: target,
        input_class: input_class,
        payload: payload,
        ..,
      ) = delivery
      let state = get_state(runtime)
      let trace = case dict.get(state.instances, target.instance_id) {
        Error(Nil) -> {
          report(
            runtime,
            DispatchFailed(
              component_runtime.trace_id(trace),
              Some(edge_id),
              TargetNotReady(target.instance_id),
            ),
          )
          trace
        }
        Ok(instance) -> {
          let delivered =
            invoke_hook(runtime, target.instance_id, "input", fn() {
              component.deliver(
                instance.descriptor,
                instance.running,
                target.port_id,
                payload,
              )
            })
          use <- bool.guard(get_state(runtime).stopped, trace)
          let assert Ok(delivered) = delivered
          case delivered {
            Error(reason) -> {
              report(
                runtime,
                DispatchFailed(
                  component_runtime.trace_id(trace),
                  Some(edge_id),
                  TargetInputRejected(target.instance_id, reason),
                ),
              )
              trace
            }
            Ok(delivered) -> {
              let instance = RunningInstance(..instance, running: delivered.0)
              let state = get_state(runtime)
              set_state(
                runtime,
                State(
                  ..state,
                  instances: dict.insert(
                    state.instances,
                    target.instance_id,
                    instance,
                  ),
                ),
              )
              notify(runtime)
              case input_class {
                port.LocalInput ->
                  report(
                    runtime,
                    LocalDelivered(
                      component_runtime.trace_id(trace),
                      edge_id,
                      target,
                    ),
                  )
                port.CollaborativeInput(_) ->
                  report(
                    runtime,
                    MutationSubmitted(
                      component_runtime.trace_id(trace),
                      edge_id,
                      target,
                    ),
                  )
              }
              list.fold(delivered.1, trace, fn(trace, event) {
                use <- bool.guard(get_state(runtime).stopped, trace)
                case component.validate_output(instance.descriptor, event) {
                  Ok(Nil) ->
                    enqueue_output(
                      runtime,
                      graph,
                      trace,
                      target.instance_id,
                      event,
                    )
                  Error(reason) -> {
                    report(
                      runtime,
                      DispatchFailed(
                        component_runtime.trace_id(trace),
                        Some(edge_id),
                        SourceOutputRejected(target.instance_id, reason),
                      ),
                    )
                    trace
                  }
                }
              })
            }
          }
        }
      }
      drain(runtime, graph, trace)
    }
  }
}

@target(javascript)
fn ports_for(
  runtime: Runtime(root, context, running),
  instance_id: String,
) -> Result(List(port.Descriptor), Nil) {
  dict.get(get_state(runtime).instances, instance_id)
  |> result.map(fn(instance) { component.ports(instance.descriptor) })
}

@target(javascript)
fn notify(runtime: Runtime(root, context, running)) -> Nil {
  let state = get_state(runtime)
  case state.stopped || state.notify_armed {
    True -> Nil
    False -> {
      set_state(runtime, State(..state, notify_armed: True))
      schedule_owned(
        runtime,
        None,
        fn() { flush_notification(runtime) },
        0,
        fn() { [] },
      )
    }
  }
}

@target(javascript)
fn flush_notification(runtime: Runtime(root, context, running)) -> Nil {
  use <- bool.guard(get_state(runtime).stopped, Nil)
  use <- own_lifecycle(runtime)
  let state = get_state(runtime)
  set_state(runtime, State(..state, notify_armed: False))
  case state.stopped {
    True -> Nil
    False ->
      case callback_js.capture(runtime.on_change) {
        Ok(Nil) -> Nil
        Error(reason) ->
          report(runtime, RuntimeFailed(HookThrew("", "on_change", reason)))
      }
  }
}

@target(javascript)
fn report(
  runtime: Runtime(root, context, running),
  event: DispatchReport,
) -> Nil {
  case callback_js.capture(fn() { runtime.on_report(event) }) {
    Ok(Nil) -> Nil
    Error(reason) ->
      callback_js.report("component runtime on_report: " <> reason)
  }
}

@target(javascript)
fn stop_component(
  descriptor: component.Descriptor(context, running),
  running: running,
) -> Result(Nil, component.ComponentError) {
  case callback_js.capture(fn() { component.stop(descriptor, running) }) {
    Ok(outcome) -> outcome
    Error(reason) ->
      Error(component.StopFailed(
        component.kind(descriptor),
        component.version(descriptor),
        reason,
      ))
  }
}

@target(javascript)
fn invoke_hook(
  runtime: Runtime(root, context, running),
  instance_id: String,
  hook: String,
  work: fn() -> value,
) -> Result(value, RuntimeError) {
  case callback_js.capture(work) {
    Ok(value) -> Ok(value)
    Error(reason) -> {
      Error(fail_hook(runtime, instance_id, hook, reason))
    }
  }
}

@target(javascript)
fn fail_hook(
  runtime: Runtime(root, context, running),
  instance_id: String,
  hook: String,
  reason: String,
) -> RuntimeError {
  let fault = HookThrew(instance_id, hook, reason)
  let cleanup_errors = stop_owned(runtime)
  report(runtime, RuntimeFailed(fault))
  report_cleanup_errors(runtime, cleanup_errors)
  fault
}

@target(javascript)
fn report_cleanup_errors(
  runtime: Runtime(root, context, running),
  cleanup_errors: List(#(String, component.ComponentError)),
) -> Nil {
  list.each(cleanup_errors, fn(failure) {
    report(runtime, RuntimeFailed(ComponentFailed(failure.0, failure.1)))
  })
}

@target(javascript)
fn check_running(
  runtime: Runtime(root, context, running),
) -> Result(Nil, RuntimeError) {
  case get_state(runtime).stopped {
    True -> Error(RuntimeStopped)
    False -> Ok(Nil)
  }
}

@target(javascript)
fn release_operation(runtime: Runtime(root, context, running)) -> Nil {
  set_state(runtime, State(..get_state(runtime), operation_active: False))
}

@target(javascript)
fn own_lifecycle(
  runtime: Runtime(root, context, running),
  work: fn() -> Nil,
) -> Nil {
  own_lifecycle_work(runtime, None, fn() { [] }, work)
}

@target(javascript)
fn capture_lifecycle_callback(
  runtime: Runtime(root, context, running),
  work: fn() -> Nil,
) -> Nil {
  use <- bool.guard(get_state(runtime).stopped, Nil)
  case callback_js.capture(work) {
    Ok(Nil) -> Nil
    Error(reason) -> {
      let _ = fail_hook(runtime, "", "lifecycle", reason)
      Nil
    }
  }
}

@target(javascript)
fn own_lifecycle_work(
  runtime: Runtime(root, context, running),
  owner: Option(#(String, Int)),
  on_cancel on_cancel: fn() -> List(#(String, component.ComponentError)),
  work work: fn() -> Nil,
) -> Nil {
  let state = get_state(runtime)
  case state.stopped || !current_owner(state, owner), state.operation_active {
    True, _ -> cancel_work(runtime, on_cancel)
    False, True ->
      schedule_owned(
        runtime,
        owner,
        fn() { own_lifecycle_work(runtime, owner, on_cancel, work) },
        0,
        on_cancel,
      )
    False, False -> {
      set_state(runtime, State(..state, operation_active: True))
      let outcome = callback_js.capture(work)
      release_operation(runtime)
      case outcome {
        Ok(Nil) -> Nil
        Error(reason) -> {
          let _ = fail_hook(runtime, "", "lifecycle", reason)
          Nil
        }
      }
    }
  }
}

@target(javascript)
fn current_owner(
  state: State(root, context, running),
  owner: Option(#(String, Int)),
) -> Bool {
  case owner {
    None -> True
    Some(#(instance_id, generation)) ->
      case
        dict.get(state.instances, instance_id),
        dict.get(state.pending, instance_id)
      {
        Ok(instance), _ -> instance.generation == generation
        _, Ok(pending) -> pending.generation == generation
        _, _ -> False
      }
  }
}

@target(javascript)
fn schedule_owned(
  runtime: Runtime(root, context, running),
  owner: Option(#(String, Int)),
  work: fn() -> Nil,
  delay: Int,
  on_cancel: fn() -> List(#(String, component.ComponentError)),
) -> Nil {
  case get_state(runtime).operation_active {
    True -> schedule_owned_active(runtime, owner, work, delay, on_cancel)
    False ->
      own_lifecycle(runtime, fn() {
        schedule_owned_active(runtime, owner, work, delay, on_cancel)
      })
  }
}

@target(javascript)
fn schedule_owned_active(
  runtime: Runtime(root, context, running),
  owner: Option(#(String, Int)),
  work: fn() -> Nil,
  delay: Int,
  on_cancel: fn() -> List(#(String, component.ComponentError)),
) -> Nil {
  let state = get_state(runtime)
  case state.stopped || !current_owner(state, owner) {
    True -> cancel_work(runtime, on_cancel)
    False -> {
      let timer_id = state.next_timer
      // Retain cleanup if scheduling throws before it returns a canceller.
      set_state(
        runtime,
        State(
          ..state,
          next_timer: timer_id + 1,
          timers: dict.insert(
            state.timers,
            timer_id,
            OwnedTimer(owner, on_cancel),
          ),
        ),
      )
      let transport_js.Scheduler(schedule:, ..) = runtime.scheduler
      let cancel =
        schedule(
          fn() {
            let state = get_state(runtime)
            case dict.get(state.timers, timer_id) {
              Error(Nil) -> Nil
              Ok(timer) -> {
                set_state(
                  runtime,
                  State(..state, timers: dict.delete(state.timers, timer_id)),
                )
                case state.stopped || !current_owner(state, timer.owner) {
                  True -> cancel_work(runtime, on_cancel)
                  False ->
                    case callback_js.capture(work) {
                      Ok(Nil) -> Nil
                      Error(reason) -> {
                        let _ = fail_hook(runtime, "", "timer", reason)
                        Nil
                      }
                    }
                }
              }
            }
          },
          delay,
        )
      let state = get_state(runtime)
      case dict.get(state.timers, timer_id) {
        Error(Nil) -> cancel()
        Ok(_) ->
          set_state(
            runtime,
            State(
              ..state,
              timers: dict.insert(
                state.timers,
                timer_id,
                OwnedTimer(owner, fn() {
                  cancel()
                  on_cancel()
                }),
              ),
            ),
          )
      }
    }
  }
}

@target(javascript)
fn cancel_instance_timers(
  runtime: Runtime(root, context, running),
  instance_id: String,
) -> Nil {
  let state = get_state(runtime)
  let #(retired, kept) =
    dict.to_list(state.timers)
    |> list.partition(fn(pair) {
      case pair.1.owner {
        Some(#(id, _)) -> id == instance_id
        None -> False
      }
    })
  set_state(runtime, State(..state, timers: dict.from_list(kept)))
  list.each(retired, fn(pair) { cancel_work(runtime, pair.1.cancel) })
}

@target(javascript)
fn cancel_work(
  runtime: Runtime(root, context, running),
  cleanup: fn() -> List(#(String, component.ComponentError)),
) -> Nil {
  let stopped = get_state(runtime).stopped
  let errors = cleanup()
  case stopped {
    True -> Nil
    False -> report_cleanup_errors(runtime, errors)
  }
}

@target(javascript)
fn get_state(
  runtime: Runtime(root, context, running),
) -> State(root, context, running) {
  transport_js.get_cell(runtime.state)
}

@target(javascript)
fn set_state(
  runtime: Runtime(root, context, running),
  state: State(root, context, running),
) -> Nil {
  transport_js.set_cell(runtime.state, state)
}
