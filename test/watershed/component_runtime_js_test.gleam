@target(javascript)
import gleam/dict.{type Dict}
@target(javascript)
import gleam/dynamic/decode
@target(javascript)
import gleam/json
@target(javascript)
import gleam/list
@target(javascript)
import gleam/option.{type Option, None, Some}
@target(javascript)
import gleam/string
@target(javascript)
import test_support/expect
@target(javascript)
import watershed
@target(javascript)
import watershed/component
@target(javascript)
import watershed/component_runtime_js
@target(javascript)
import watershed/port
@target(javascript)
import watershed/port_graph
@target(javascript)
import watershed/runtime as document_runtime
@target(javascript)
import watershed/schema.{type ChildField}
@target(javascript)
import watershed/sluice_js
@target(javascript)
import watershed/transport_js.{type Cell}
@target(javascript)
import watershed/workspace
@target(javascript)
import watershed/workspace_js

@target(javascript)
pub type Root

@target(javascript)
type Running {
  Tasks(stops: Cell(List(String)), output: component.OutputEmitter)
  Notes(focus: Option(String), stops: Cell(List(String)))
  Activity(entries: List(String), stops: Cell(List(String)))
  Delayed(stops: Cell(List(String)))
}

@target(javascript)
type Context {
  Context(
    instance_id: String,
    starts: Cell(List(String)),
    stops: Cell(List(String)),
    output: component.OutputEmitter,
  )
}

@target(javascript)
fn workspace_field() -> ChildField(Root, workspace.WorkspaceSchema) {
  schema.child_field("workspace")
}

@target(javascript)
fn selected_output() -> port.Output(String) {
  port.output("selected", "task-id@1", json.string)
}

@target(javascript)
fn completed_output() -> port.Output(String) {
  port.output("completed", "task-id@1", json.string)
}

@target(javascript)
fn undeclared_output() -> port.Output(String) {
  port.output("undeclared", "task-id@1", json.string)
}

@target(javascript)
fn focus_input() -> port.Input(String) {
  port.local_input("focus", "task-id@1", decode.string)
}

@target(javascript)
fn append_input() -> port.Input(String) {
  port.collaborative_input("append", "task-id@1", decode.string, [
    "sequence:insert",
  ])
}

@target(javascript)
fn catalog() -> component.Catalog(Context, Running) {
  let assert Ok(with_tasks) =
    component.register(component.new_catalog(), tasks_descriptor())
  let assert Ok(with_notes) = component.register(with_tasks, notes_descriptor())
  let assert Ok(full) = component.register(with_notes, activity_descriptor())
  full
}

@target(javascript)
fn tasks_descriptor() -> component.Descriptor(Context, Running) {
  component.executable_descriptor(
    kind: "tasks",
    version: 1,
    config_decoder: decode.string,
    start: fn(context: Context, _, done) {
      record(context.starts, context.instance_id)
      done(Ok(Tasks(context.stops, context.output)))
    },
    inputs: [],
    stop: stop_running,
    ports: [
      port.output_descriptor(selected_output()),
      port.output_descriptor(completed_output()),
    ],
  )
}

@target(javascript)
fn notes_descriptor() -> component.Descriptor(Context, Running) {
  notes_descriptor_with_hooks(fn() { Nil }, fn() { Nil })
}

@target(javascript)
fn notes_descriptor_with_hooks(
  on_input: fn() -> Nil,
  on_stop: fn() -> Nil,
) -> component.Descriptor(Context, Running) {
  component.executable_descriptor(
    kind: "notes",
    version: 1,
    config_decoder: decode.string,
    start: fn(context: Context, _, done) {
      record(context.starts, context.instance_id)
      done(Ok(Notes(None, context.stops)))
    },
    inputs: [
      component.input_handler(focus_input(), fn(running, task_id) {
        on_input()
        case running {
          Notes(_, stops) -> Ok(#(Notes(Some(task_id), stops), []))
          _ -> Error("focus reached the wrong component")
        }
      }),
    ],
    stop: fn(running) {
      on_stop()
      stop_running(running)
    },
    ports: [port.input_descriptor(focus_input())],
  )
}

@target(javascript)
fn activity_descriptor() -> component.Descriptor(Context, Running) {
  component.executable_descriptor(
    kind: "activity",
    version: 1,
    config_decoder: decode.string,
    start: fn(context: Context, _, done) {
      record(context.starts, context.instance_id)
      done(Ok(Activity([], context.stops)))
    },
    inputs: [
      component.input_handler(append_input(), fn(running, task_id) {
        case running {
          Activity(entries, stops) ->
            Ok(#(Activity(list.append(entries, [task_id]), stops), []))
          _ -> Error("append reached the wrong component")
        }
      }),
    ],
    stop: stop_running,
    ports: [port.input_descriptor(append_input())],
  )
}

@target(javascript)
fn stop_running(running: Running) -> Result(Nil, String) {
  let #(name, stops) = case running {
    Tasks(stops, _) -> #("tasks", stops)
    Notes(_, stops) -> #("notes", stops)
    Activity(_, stops) -> #("activity", stops)
    Delayed(stops) -> #("delayed", stops)
  }
  record(stops, name)
  Ok(Nil)
}

@target(javascript)
fn record(cell: Cell(List(value)), value: value) -> Nil {
  transport_js.set_cell(cell, [value, ..transport_js.get_cell(cell)])
}

@target(javascript)
fn started_runtime(
  name: String,
) -> #(
  sluice_js.Sluice,
  workspace_js.Workspace(Root),
  component_runtime_js.Runtime(Root, Context, Running),
  Cell(List(String)),
  Cell(List(String)),
  Cell(List(component_runtime_js.DispatchReport)),
) {
  started_runtime_with_hooks(name, fn() { Nil }, fn() { Nil }, fn(_) { Nil })
}

@target(javascript)
fn started_runtime_with_hooks(
  name: String,
  on_input: fn() -> Nil,
  on_stop: fn() -> Nil,
  on_report: fn(component_runtime_js.DispatchReport) -> Nil,
) -> #(
  sluice_js.Sluice,
  workspace_js.Workspace(Root),
  component_runtime_js.Runtime(Root, Context, Running),
  Cell(List(String)),
  Cell(List(String)),
  Cell(List(component_runtime_js.DispatchReport)),
) {
  started_runtime_with_observers(name, on_input, on_stop, on_report, fn() {
    Nil
  })
}

@target(javascript)
fn started_runtime_with_observers(
  name: String,
  on_input: fn() -> Nil,
  on_stop: fn() -> Nil,
  on_report: fn(component_runtime_js.DispatchReport) -> Nil,
  on_change: fn() -> Nil,
) -> #(
  sluice_js.Sluice,
  workspace_js.Workspace(Root),
  component_runtime_js.Runtime(Root, Context, Running),
  Cell(List(String)),
  Cell(List(String)),
  Cell(List(component_runtime_js.DispatchReport)),
) {
  started_runtime_with_scheduler(
    name,
    on_input,
    on_stop,
    on_report,
    on_change,
    sluice_js.scheduler,
  )
}

@target(javascript)
fn started_runtime_with_scheduler(
  name: String,
  on_input: fn() -> Nil,
  on_stop: fn() -> Nil,
  on_report: fn(component_runtime_js.DispatchReport) -> Nil,
  on_change: fn() -> Nil,
  scheduler_for: fn(sluice_js.Sluice) -> transport_js.Scheduler,
) -> #(
  sluice_js.Sluice,
  workspace_js.Workspace(Root),
  component_runtime_js.Runtime(Root, Context, Running),
  Cell(List(String)),
  Cell(List(String)),
  Cell(List(component_runtime_js.DispatchReport)),
) {
  let sluice = sluice_js.start(tenant: "default", document: name)
  let document = sluice_js.connect(sluice, "user-a")
  sluice_js.settle(sluice)
  let store = ensure_workspace(sluice, document)
  let assert Ok(catalog) =
    component.new_catalog()
    |> component.register(tasks_descriptor())
  let assert Ok(catalog) =
    component.register(catalog, notes_descriptor_with_hooks(on_input, on_stop))
  let assert Ok(catalog) = component.register(catalog, activity_descriptor())
  let assert Ok(_) =
    workspace_js.add_instance(
      store,
      catalog,
      "tasks",
      "tasks",
      1,
      json.string("tasks"),
    )
  let assert Ok(_) =
    workspace_js.add_instance(
      store,
      catalog,
      "notes",
      "notes",
      1,
      json.string("notes"),
    )
  let assert Ok(_) =
    workspace_js.add_instance(
      store,
      catalog,
      "activity",
      "activity",
      1,
      json.string("activity"),
    )
  let assert Ok(_) =
    workspace_js.add_connection(
      store,
      catalog,
      port_graph.connection(
        "selected-focus",
        port_graph.PortRef("tasks", "selected"),
        port_graph.PortRef("notes", "focus"),
      ),
    )
  let assert Ok(_) =
    workspace_js.add_connection(
      store,
      catalog,
      port_graph.connection(
        "completed-append",
        port_graph.PortRef("tasks", "completed"),
        port_graph.PortRef("activity", "append"),
      ),
    )
  let starts = transport_js.new_cell([])
  let stops = transport_js.new_cell([])
  let reports = transport_js.new_cell([])
  sluice_js.settle(sluice)
  let runtime =
    component_runtime_js.start(
      document: document,
      root: watershed.root_typed(document),
      field: workspace_field(),
      store: store,
      catalog: catalog,
      context_for: fn(entry, _, _, output) {
        Context(entry.instance_id, starts, stops, output)
      },
      scheduler: scheduler_for(sluice),
      on_change: on_change,
      on_report: fn(report) {
        record(reports, report)
        on_report(report)
      },
    )
  sluice_js.advance(sluice, 0)
  // Sync confirmation, winner resolution, and reconciliation use three turns.
  sluice_js.advance(sluice, 0)
  sluice_js.advance(sluice, 0)
  // Deliver the startup notification before the fixture starts application work.
  sluice_js.advance(sluice, 0)
  #(sluice, store, runtime, starts, stops, reports)
}

@target(javascript)
fn ensure_workspace(
  sluice: sluice_js.Sluice,
  document: watershed.Document(Root),
) -> workspace_js.Workspace(Root) {
  sluice_js.settle(sluice)
  let opened = begin_workspace(document)
  sluice_js.settle(sluice)
  sluice_js.advance(sluice, 200)
  let assert [Ok(store)] = transport_js.get_cell(opened)
  store
}

@target(javascript)
fn begin_workspace(
  document: watershed.Document(Root),
) -> Cell(
  List(Result(workspace_js.Workspace(Root), workspace_js.WorkspaceError)),
) {
  let opened = transport_js.new_cell([])
  workspace_js.ensure(
    document,
    watershed.root_typed(document),
    workspace_field(),
    fn(result) { record(opened, result) },
  )
  opened
}

@target(javascript)
pub fn local_and_collaborative_deliveries_update_the_targets_test() -> Nil {
  let #(_sluice, _store, runtime, starts, _stops, reports) =
    started_runtime("component-runtime-delivery")

  component_runtime_js.command(runtime, "tasks", fn(running) {
    case running {
      Tasks(_, _) ->
        Ok(#(running, [component.emit(selected_output(), "task-1")]))
      _ -> Error("wrong source")
    }
  })
  |> expect.to_equal(Ok(Nil))

  let assert Ok(Notes(focus, _)) =
    component_runtime_js.running(runtime, "notes")
  focus |> expect.to_equal(Some("task-1"))

  component_runtime_js.command(runtime, "tasks", fn(running) {
    case running {
      Tasks(_, _) ->
        Ok(#(running, [component.emit(completed_output(), "task-1")]))
      _ -> Error("wrong source")
    }
  })
  |> expect.to_equal(Ok(Nil))

  let assert Ok(Activity(entries, _)) =
    component_runtime_js.running(runtime, "activity")
  entries |> expect.to_equal(["task-1"])
  transport_js.get_cell(starts)
  |> list.sort(string.compare)
  |> expect.to_equal(["activity", "notes", "tasks"])
  transport_js.get_cell(reports)
  |> list.any(fn(report) {
    case report {
      component_runtime_js.LocalDelivered(_, "selected-focus", _) -> True
      _ -> False
    }
  })
  |> expect.to_equal(True)
  transport_js.get_cell(reports)
  |> list.any(fn(report) {
    case report {
      component_runtime_js.MutationSubmitted(_, "completed-append", _) -> True
      _ -> False
    }
  })
  |> expect.to_equal(True)
}

@target(javascript)
pub fn separate_source_events_on_one_port_are_not_collapsed_test() -> Nil {
  let #(_sluice, _store, runtime, _starts, _stops, reports) =
    started_runtime("component-runtime-repeated-output")

  component_runtime_js.command(runtime, "tasks", fn(running) {
    case running {
      Tasks(_, _) ->
        Ok(
          #(running, [
            component.emit(selected_output(), "task-1"),
            component.emit(selected_output(), "task-2"),
          ]),
        )
      _ -> Error("wrong source")
    }
  })
  |> expect.to_equal(Ok(Nil))

  let assert Ok(Notes(focus, _)) =
    component_runtime_js.running(runtime, "notes")
  focus |> expect.to_equal(Some("task-2"))
  transport_js.get_cell(reports)
  |> list.filter(fn(report) {
    case report {
      component_runtime_js.LocalDelivered(_, "selected-focus", _) -> True
      _ -> False
    }
  })
  |> list.length
  |> expect.to_equal(2)
}

@target(javascript)
pub fn asynchronous_outputs_use_the_graph_and_distinct_traces_test() -> Nil {
  let #(sluice, _store, runtime, _starts, _stops, reports) =
    started_runtime("component-runtime-async-output")

  component_runtime_js.command(runtime, "tasks", fn(running) {
    case running {
      Tasks(_, _) ->
        Ok(#(running, [component.emit(selected_output(), "command")]))
      _ -> Error("wrong source")
    }
  })
  |> expect.to_equal(Ok(Nil))

  let assert Ok(Tasks(_, output)) =
    component_runtime_js.running(runtime, "tasks")
  component.publish(output, [component.emit(selected_output(), "async")])

  let assert Ok(Notes(Some("command"), _)) =
    component_runtime_js.running(runtime, "notes")

  sluice_js.advance(sluice, 0)

  let assert Ok(Notes(Some("async"), _)) =
    component_runtime_js.running(runtime, "notes")
  transport_js.get_cell(reports)
  |> list.filter_map(fn(report) {
    case report {
      component_runtime_js.Triggered(trace_id, _) -> Ok(trace_id)
      _ -> Error(Nil)
    }
  })
  |> list.reverse
  |> expect.to_equal(["trace-1", "trace-2"])
}

@target(javascript)
pub fn asynchronous_output_batches_are_validated_before_dispatch_test() -> Nil {
  let #(sluice, _store, runtime, _starts, _stops, reports) =
    started_runtime("component-runtime-async-validation")
  let assert Ok(Tasks(_, output)) =
    component_runtime_js.running(runtime, "tasks")

  component.publish(output, [
    component.emit(selected_output(), "must-not-deliver"),
    component.emit(undeclared_output(), "invalid"),
  ])
  sluice_js.advance(sluice, 0)

  let assert Ok(Notes(None, _)) = component_runtime_js.running(runtime, "notes")
  transport_js.get_cell(reports)
  |> list.any(fn(report) {
    case report {
      component_runtime_js.DispatchFailed(
        _,
        None,
        component_runtime_js.SourceOutputRejected("tasks", _),
      ) -> True
      _ -> False
    }
  })
  |> expect.to_equal(True)
}

@target(javascript)
pub fn a_replaced_generation_disables_its_old_output_emitter_test() -> Nil {
  let #(sluice, store, runtime, _starts, _stops, reports) =
    started_runtime("component-runtime-stale-output")
  let assert Ok(Tasks(_, old_output)) =
    component_runtime_js.running(runtime, "tasks")
  let room_catalog = catalog()

  let assert Ok(Nil) =
    workspace_js.delete_instance(store, room_catalog, "tasks")
  sluice_js.advance(sluice, 0)
  component_runtime_js.running(runtime, "tasks") |> expect.to_be_error()

  let assert Ok(_) =
    workspace_js.add_instance(
      store,
      room_catalog,
      "tasks",
      "tasks",
      1,
      json.string("replacement"),
    )
  let assert Ok(_) =
    workspace_js.add_connection(
      store,
      room_catalog,
      port_graph.connection(
        "selected-focus",
        port_graph.PortRef("tasks", "selected"),
        port_graph.PortRef("notes", "focus"),
      ),
    )
  sluice_js.advance(sluice, 0)

  let assert Ok(Tasks(_, new_output)) =
    component_runtime_js.running(runtime, "tasks")
  let report_count = list.length(transport_js.get_cell(reports))
  component.publish(old_output, [
    component.emit(selected_output(), "stale-late"),
  ])
  sluice_js.advance(sluice, 0)
  list.length(transport_js.get_cell(reports))
  |> expect.to_equal(report_count)

  component.publish(new_output, [
    component.emit(selected_output(), "replacement"),
  ])
  sluice_js.advance(sluice, 0)
  let assert Ok(Notes(Some("replacement"), _)) =
    component_runtime_js.running(runtime, "notes")
  Nil
}

@target(javascript)
pub fn a_queued_output_from_a_stopped_runtime_is_suppressed_test() -> Nil {
  let #(sluice, _store, runtime, _starts, _stops, reports) =
    started_runtime("component-runtime-stopped-output")
  let assert Ok(Tasks(_, output)) =
    component_runtime_js.running(runtime, "tasks")

  component.publish(output, [component.emit(selected_output(), "stale")])
  let before_stop = transport_js.get_cell(reports)
  let _errors = component_runtime_js.stop(runtime)
  sluice_js.advance(sluice, 0)

  transport_js.get_cell(reports)
  |> expect.to_equal(before_stop)

  let report_count = list.length(transport_js.get_cell(reports))
  component.publish(output, [component.emit(selected_output(), "late")])
  sluice_js.advance(sluice, 0)
  list.length(transport_js.get_cell(reports))
  |> expect.to_equal(report_count)
}

@target(javascript)
pub fn layout_and_graph_edits_do_not_restart_components_test() -> Nil {
  let #(sluice, store, runtime, starts, stops, _reports) =
    started_runtime("component-runtime-topology")

  let assert Ok(Nil) =
    workspace_js.move_instance(store, catalog(), "activity", 0)
  let assert Ok(Nil) =
    workspace_js.remove_connection(store, catalog(), "selected-focus")
  sluice_js.advance(sluice, 0)

  transport_js.get_cell(starts)
  |> list.sort(string.compare)
  |> expect.to_equal(["activity", "notes", "tasks"])
  transport_js.get_cell(stops) |> expect.to_equal([])

  let assert Ok(Nil) = workspace_js.delete_instance(store, catalog(), "notes")
  sluice_js.advance(sluice, 0)

  component_runtime_js.running(runtime, "notes") |> expect.to_be_error()
  transport_js.get_cell(stops) |> expect.to_equal(["notes"])
}

@target(javascript)
pub fn a_late_start_is_stopped_after_its_instance_is_deleted_test() -> Nil {
  let sluice =
    sluice_js.start(tenant: "default", document: "component-runtime-late-start")
  let document = sluice_js.connect(sluice, "user-a")
  sluice_js.settle(sluice)
  let store = ensure_workspace(sluice, document)
  let starts = transport_js.new_cell([])
  let stops = transport_js.new_cell([])
  let deferred: Cell(Option(fn(Result(Running, String)) -> Nil)) =
    transport_js.new_cell(None)
  let descriptor =
    component.executable_descriptor(
      kind: "delayed",
      version: 1,
      config_decoder: decode.string,
      start: fn(context: Context, _, done) {
        record(context.starts, context.instance_id)
        transport_js.set_cell(deferred, Some(done))
      },
      inputs: [],
      stop: stop_running,
      ports: [],
    )
  let assert Ok(catalog) =
    component.register(component.new_catalog(), descriptor)
  let assert Ok(_) =
    workspace_js.add_instance(
      store,
      catalog,
      "delayed",
      "delayed",
      1,
      json.string("delayed"),
    )
  sluice_js.settle(sluice)
  let runtime =
    component_runtime_js.start(
      document: document,
      root: watershed.root_typed(document),
      field: workspace_field(),
      store: store,
      catalog: catalog,
      context_for: fn(entry, _, _, output) {
        Context(entry.instance_id, starts, stops, output)
      },
      scheduler: sluice_js.scheduler(sluice),
      on_change: fn() { Nil },
      on_report: fn(_) { Nil },
    )
  sluice_js.advance(sluice, 0)
  sluice_js.advance(sluice, 0)
  sluice_js.advance(sluice, 0)
  let assert [#("delayed", component_runtime_js.Starting(_))] =
    component_runtime_js.lifecycle(runtime)

  let assert Ok(Nil) = workspace_js.delete_instance(store, catalog, "delayed")
  sluice_js.advance(sluice, 0)
  let assert Some(done) = transport_js.get_cell(deferred)
  done(Ok(Delayed(stops)))

  component_runtime_js.running(runtime, "delayed") |> expect.to_be_error()
  transport_js.get_cell(stops) |> expect.to_equal(["delayed"])
}

@target(javascript)
pub fn a_failed_identity_is_not_retried_by_unrelated_topology_changes_test() -> Nil {
  let sluice =
    sluice_js.start(tenant: "default", document: "component-runtime-failed")
  let document = sluice_js.connect(sluice, "user-a")
  sluice_js.settle(sluice)
  let store = ensure_workspace(sluice, document)
  let starts = transport_js.new_cell([])
  let stops = transport_js.new_cell([])
  let broken =
    component.executable_descriptor(
      kind: "broken",
      version: 1,
      config_decoder: decode.string,
      start: fn(context: Context, _, done) {
        record(context.starts, context.instance_id)
        done(Error("bootstrap failed"))
      },
      inputs: [],
      stop: stop_running,
      ports: [],
    )
  let assert Ok(with_broken) =
    component.register(component.new_catalog(), broken)
  let assert Ok(catalog) = component.register(with_broken, tasks_descriptor())
  let assert Ok(_) =
    workspace_js.add_instance(
      store,
      catalog,
      "broken",
      "broken",
      1,
      json.string("broken"),
    )
  sluice_js.settle(sluice)
  let runtime =
    component_runtime_js.start(
      document: document,
      root: watershed.root_typed(document),
      field: workspace_field(),
      store: store,
      catalog: catalog,
      context_for: fn(entry, _, _, output) {
        Context(entry.instance_id, starts, stops, output)
      },
      scheduler: sluice_js.scheduler(sluice),
      on_change: fn() { Nil },
      on_report: fn(_) { Nil },
    )
  sluice_js.advance(sluice, 0)
  // Resolve the initial winner and reconcile before editing unrelated topology.
  sluice_js.advance(sluice, 0)
  sluice_js.advance(sluice, 0)

  let assert Ok(_) =
    workspace_js.add_instance(
      store,
      catalog,
      "tasks",
      "tasks",
      1,
      json.string("tasks"),
    )
  sluice_js.advance(sluice, 0)

  transport_js.get_cell(starts)
  |> list.filter(fn(instance_id) { instance_id == "broken" })
  |> list.length
  |> expect.to_equal(1)
  let assert [
    #("broken", component_runtime_js.Failed(_, _)),
    #("tasks", component_runtime_js.Ready(_)),
  ] = component_runtime_js.lifecycle(runtime)
  Nil
}

@target(javascript)
pub fn cold_workspace_runtimes_reopen_the_same_winner_test() -> Nil {
  let sluice =
    sluice_js.start(tenant: "default", document: "component-runtime-cold-race")
  let document_a = sluice_js.connect(sluice, "user-a")
  let document_b = sluice_js.connect(sluice, "user-b")
  sluice_js.settle(sluice)

  let opened_a = begin_workspace(document_a)
  let opened_b = begin_workspace(document_b)
  transport_js.get_cell(opened_a) |> expect.to_equal([])
  transport_js.get_cell(opened_b) |> expect.to_equal([])
  let assert Ok(store_a) =
    workspace_js.resolve(
      document_a,
      watershed.root_typed(document_a),
      workspace_field(),
    )
  let assert Ok(store_b) =
    workspace_js.resolve(
      document_b,
      watershed.root_typed(document_b),
      workspace_field(),
    )
  let distinct_candidates =
    watershed.get(watershed.root(document_a), "workspace")
    != watershed.get(watershed.root(document_b), "workspace")
  distinct_candidates |> expect.to_be_true()
  let catalog = catalog()
  let assert Ok(_) =
    workspace_js.add_instance(
      store_a,
      catalog,
      "tasks",
      "tasks",
      1,
      json.string("tasks"),
    )
  let assert Ok(_) =
    workspace_js.add_instance(
      store_b,
      catalog,
      "activity",
      "activity",
      1,
      json.string("activity"),
    )
  let starts_a = transport_js.new_cell([])
  let stops_a = transport_js.new_cell([])
  let starts_b = transport_js.new_cell([])
  let stops_b = transport_js.new_cell([])
  let runtime_a =
    runtime_for(sluice, document_a, store_a, catalog, starts_a, stops_a)
  let runtime_b =
    runtime_for(sluice, document_b, store_b, catalog, starts_b, stops_b)
  sluice_js.advance(sluice, 0)
  transport_js.get_cell(starts_a) |> expect.to_equal([])
  transport_js.get_cell(starts_b) |> expect.to_equal([])

  sluice_js.settle(sluice)
  sluice_js.advance(sluice, 200)
  sluice_js.settle(sluice)
  sluice_js.advance(sluice, 0)
  // Reconciliation from the winning workspace runs on the following turn.
  sluice_js.advance(sluice, 0)

  let winner = component_runtime_js.layout(runtime_a)
  winner |> expect.to_equal(component_runtime_js.layout(runtime_b))
  let assert [Ok(adopted_a)] = transport_js.get_cell(opened_a)
  let assert [Ok(adopted_b)] = transport_js.get_cell(opened_b)
  workspace.layout(workspace_js.read(adopted_a, catalog))
  |> expect.to_equal(winner)
  workspace.layout(workspace_js.read(adopted_b, catalog))
  |> expect.to_equal(winner)
  case winner {
    ["tasks"] -> {
      component_runtime_js.running(runtime_a, "tasks")
      |> expect.to_be_ok()
      component_runtime_js.running(runtime_b, "tasks")
      |> expect.to_be_ok()
    }
    ["activity"] -> {
      component_runtime_js.running(runtime_a, "activity")
      |> expect.to_be_ok()
      component_runtime_js.running(runtime_b, "activity")
      |> expect.to_be_ok()
    }
    other -> panic as { "unexpected winning layout: " <> string.inspect(other) }
  }
  list.length(transport_js.get_cell(stops_a))
  + list.length(transport_js.get_cell(stops_b))
  |> expect.to_equal(0)
}

@target(javascript)
pub fn startup_opens_a_winner_replaced_before_subscription_test() -> Nil {
  let sluice =
    sluice_js.start(
      tenant: "default",
      document: "component-runtime-stale-start",
    )
  let document_a = sluice_js.connect(sluice, "user-a")
  let document_b = sluice_js.connect(sluice, "user-b")
  sluice_js.settle(sluice)

  let stale_store = ensure_workspace(sluice, document_b)
  let room_catalog = catalog()
  let assert Ok(_) =
    workspace_js.add_instance(
      stale_store,
      room_catalog,
      "tasks",
      "tasks",
      1,
      json.string("tasks"),
    )
  sluice_js.settle(sluice)

  watershed.delete(watershed.root(document_a), "workspace")
  let winning_store = ensure_workspace(sluice, document_a)
  let assert Ok(_) =
    workspace_js.add_instance(
      winning_store,
      room_catalog,
      "activity",
      "activity",
      1,
      json.string("activity"),
    )
  sluice_js.settle(sluice)

  let starts = transport_js.new_cell([])
  let stops = transport_js.new_cell([])
  let runtime =
    runtime_for(sluice, document_b, stale_store, room_catalog, starts, stops)
  sluice_js.advance(sluice, 0)
  sluice_js.advance(sluice, 0)
  sluice_js.advance(sluice, 0)
  // Reopening the replacement winner schedules another resolve and reconcile.
  sluice_js.advance(sluice, 0)
  sluice_js.advance(sluice, 0)
  sluice_js.advance(sluice, 0)

  component_runtime_js.layout(runtime) |> expect.to_equal(["activity"])
  component_runtime_js.running(runtime, "activity") |> expect.to_be_ok()
  component_runtime_js.running(runtime, "tasks") |> expect.to_be_error()
}

@target(javascript)
fn runtime_for(
  sluice: sluice_js.Sluice,
  document: watershed.Document(Root),
  store: workspace_js.Workspace(Root),
  catalog: component.Catalog(Context, Running),
  starts: Cell(List(String)),
  stops: Cell(List(String)),
) -> component_runtime_js.Runtime(Root, Context, Running) {
  component_runtime_js.start(
    document: document,
    root: watershed.root_typed(document),
    field: workspace_field(),
    store: store,
    catalog: catalog,
    context_for: fn(entry, _, _, output) {
      Context(entry.instance_id, starts, stops, output)
    },
    scheduler: sluice_js.scheduler(sluice),
    on_change: fn() { Nil },
    on_report: fn(_) { Nil },
  )
}

@target(javascript)
pub fn nested_commands_are_rejected_before_the_action_runs_test() -> Nil {
  let #(_, _, runtime, _, _, _) = started_runtime("nested-command")
  let nested_results = transport_js.new_cell([])
  let nested_calls = transport_js.new_cell([])
  list.each(["tasks", "notes"], fn(target) {
    component_runtime_js.command(runtime, "tasks", fn(running) {
      record(
        nested_results,
        component_runtime_js.command(runtime, target, fn(inner) {
          record(nested_calls, "called")
          Ok(#(inner, []))
        }),
      )
      component_runtime_js.running(runtime, "tasks") |> expect.to_be_ok()
      component_runtime_js.layout(runtime)
      |> expect.to_equal(["tasks", "notes", "activity"])
      component_runtime_js.lifecycle(runtime)
      |> list.length
      |> expect.to_equal(3)
      let assert Some(_) = component_runtime_js.graph(runtime)
      Ok(#(running, []))
    })
    |> expect.to_equal(Ok(Nil))
  })
  transport_js.get_cell(nested_results)
  |> list.all(fn(outcome) { outcome == Error(component_runtime_js.RuntimeBusy) })
  |> expect.to_equal(True)
  transport_js.get_cell(nested_calls) |> expect.to_equal([])
  component_runtime_js.command(runtime, "notes", fn(running) {
    Ok(#(running, []))
  })
  |> expect.to_equal(Ok(Nil))
}

@target(javascript)
pub fn nested_input_and_report_commands_are_rejected_test() -> Nil {
  let reference = transport_js.new_cell(None)
  let results = transport_js.new_cell([])
  let calls = transport_js.new_cell([])
  let nested = fn() {
    let assert Some(runtime) = transport_js.get_cell(reference)
    record(
      results,
      component_runtime_js.command(runtime, "notes", fn(running) {
        record(calls, "called")
        Ok(#(running, []))
      }),
    )
  }
  let #(sluice, _, runtime, _, _, _) =
    started_runtime_with_hooks("nested-delivery", nested, fn() { Nil }, fn(_) {
      nested()
    })
  transport_js.set_cell(reference, Some(runtime))
  component_runtime_js.command(runtime, "tasks", fn(running) {
    Ok(#(running, [component.emit(selected_output(), "outer")]))
  })
  |> expect.to_equal(Ok(Nil))
  let assert Ok(Notes(Some("outer"), _)) =
    component_runtime_js.running(runtime, "notes")
  let assert Ok(Tasks(_, output)) =
    component_runtime_js.running(runtime, "tasks")
  component.publish(output, [component.emit(selected_output(), "async")])
  sluice_js.advance(sluice, 0)
  let assert Ok(Notes(Some("async"), _)) =
    component_runtime_js.running(runtime, "notes")
  transport_js.get_cell(results) |> list.length |> expect.to_equal(6)
  transport_js.get_cell(results)
  |> list.all(fn(outcome) { outcome == Error(component_runtime_js.RuntimeBusy) })
  |> expect.to_equal(True)
  transport_js.get_cell(calls) |> expect.to_equal([])
  component_runtime_js.command(runtime, "notes", fn(running) {
    Ok(#(running, []))
  })
  |> expect.to_equal(Ok(Nil))
}

@target(javascript)
pub fn stop_is_terminal_before_cleanup_and_reentrant_stop_test() -> Nil {
  let reference = transport_js.new_cell(None)
  let cleanup_calls = transport_js.new_cell([])
  let results = transport_js.new_cell([])
  let #(sluice, _, runtime, _, stops, reports) =
    started_runtime_with_hooks(
      "nested-stop",
      fn() { Nil },
      fn() {
        let assert Some(runtime) = transport_js.get_cell(reference)
        record(cleanup_calls, "cleanup")
        record(
          results,
          component_runtime_js.command(runtime, "tasks", fn(running) {
            Ok(#(running, []))
          }),
        )
        // Limit recursion so the regression fails without exhausting the stack.
        case transport_js.get_cell(cleanup_calls) {
          [_] -> component_runtime_js.stop(runtime) |> expect.to_equal([])
          _ -> Nil
        }
      },
      fn(_) { Nil },
    )
  transport_js.set_cell(reference, Some(runtime))
  let assert Ok(Tasks(_, output)) =
    component_runtime_js.running(runtime, "tasks")
  component_runtime_js.stop(runtime) |> expect.to_equal([])
  transport_js.get_cell(cleanup_calls) |> expect.to_equal(["cleanup"])
  transport_js.get_cell(results)
  |> list.all(fn(outcome) {
    outcome == Error(component_runtime_js.RuntimeStopped)
  })
  |> expect.to_equal(True)
  transport_js.get_cell(stops)
  |> list.sort(string.compare)
  |> expect.to_equal(["activity", "notes", "tasks"])
  component.publish(output, [component.emit(selected_output(), "stopped")])
  sluice_js.advance(sluice, 0)
  transport_js.get_cell(reports) |> expect.to_equal([])
}

@target(javascript)
pub fn stop_during_action_cannot_restore_instances_test() -> Nil {
  let #(sluice, _, runtime, _, stops, reports) = started_runtime("stop-action")
  component_runtime_js.command(runtime, "tasks", fn(running) {
    component_runtime_js.stop(runtime) |> expect.to_equal([])
    Ok(#(running, [component.emit(selected_output(), "stopped")]))
  })
  |> expect.to_equal(Error(component_runtime_js.RuntimeStopped))
  component_runtime_js.running(runtime, "tasks") |> expect.to_be_error()
  component_runtime_js.lifecycle(runtime) |> expect.to_equal([])
  sluice_js.advance(sluice, 0)
  transport_js.get_cell(reports) |> expect.to_equal([])
  transport_js.get_cell(stops) |> list.length |> expect.to_equal(3)
  component_runtime_js.command(runtime, "tasks", fn(running) {
    Ok(#(running, []))
  })
  |> expect.to_equal(Error(component_runtime_js.RuntimeStopped))
  Nil
}

@target(javascript)
pub fn stop_during_input_or_report_prevents_later_deliveries_test() -> Nil {
  list.each([True, False], fn(stop_in_input) {
    let reference = transport_js.new_cell(None)
    let stop = fn() {
      let assert Some(runtime) = transport_js.get_cell(reference)
      let _ = component_runtime_js.stop(runtime)
      Nil
    }
    let #(_, store, runtime, _, stops, reports) =
      started_runtime_with_hooks(
        "stop-delivery",
        fn() {
          case stop_in_input {
            True -> stop()
            False -> Nil
          }
        },
        fn() { Nil },
        fn(_) {
          case stop_in_input {
            False -> stop()
            True -> Nil
          }
        },
      )
    transport_js.set_cell(reference, Some(runtime))
    component_runtime_js.command(runtime, "tasks", fn(running) {
      let assert Ok(Nil) =
        workspace_js.move_instance(store, catalog(), "tasks", 2)
      Ok(
        #(running, [
          component.emit(selected_output(), "stopped"),
          component.emit(completed_output(), "not-delivered"),
        ]),
      )
    })
    |> expect.to_equal(Ok(Nil))
    component_runtime_js.running(runtime, "notes") |> expect.to_be_error()
    component_runtime_js.running(runtime, "activity") |> expect.to_be_error()
    transport_js.get_cell(stops) |> list.length |> expect.to_equal(3)
    transport_js.get_cell(reports) |> list.length |> expect.to_equal(1)
    workspace.layout(workspace_js.read(store, catalog()))
    |> expect.to_equal(["notes", "activity", "tasks"])
  })
}

@target(javascript)
pub fn rejected_commands_release_execution_ownership_test() -> Nil {
  let #(_, _, runtime, _, _, _) = started_runtime("command-errors")
  component_runtime_js.command(runtime, "missing", fn(running) {
    Ok(#(running, []))
  })
  |> expect.to_be_error()
  component_runtime_js.command(runtime, "tasks", fn(_) { Error("rejected") })
  |> expect.to_be_error()
  component_runtime_js.command(runtime, "tasks", fn(running) {
    Ok(#(running, [component.emit(undeclared_output(), "invalid")]))
  })
  |> expect.to_be_error()
  component_runtime_js.command(runtime, "notes", fn(running) {
    let assert Notes(_, stops) = running
    Ok(
      #(Notes(Some("rejected"), stops), [
        component.emit(undeclared_output(), "invalid"),
      ]),
    )
  })
  |> expect.to_be_error()
  let assert Ok(Notes(None, _)) = component_runtime_js.running(runtime, "notes")
  component_runtime_js.command(runtime, "tasks", fn(running) {
    Ok(#(running, []))
  })
  |> expect.to_equal(Ok(Nil))
}

@target(javascript)
type DeferredRuntime {
  DeferredRuntime(
    sluice: sluice_js.Sluice,
    store: workspace_js.Workspace(Root),
    catalog: component.Catalog(Context, Running),
    runtime: component_runtime_js.Runtime(Root, Context, Running),
    done: fn(Result(Running, String)) -> Nil,
    output: component.OutputEmitter,
    stops: Cell(List(String)),
    reports: Cell(List(component_runtime_js.DispatchReport)),
  )
}

@target(javascript)
fn deferred_runtime(name: String) -> DeferredRuntime {
  deferred_runtime_with_scheduler(name, sluice_js.scheduler)
}

@target(javascript)
fn deferred_runtime_with_scheduler(
  name: String,
  scheduler_for: fn(sluice_js.Sluice) -> transport_js.Scheduler,
) -> DeferredRuntime {
  deferred_runtime_with_stop(name, scheduler_for, stop_running)
}

@target(javascript)
fn deferred_runtime_with_stop(
  name: String,
  scheduler_for: fn(sluice_js.Sluice) -> transport_js.Scheduler,
  stop: fn(Running) -> Result(Nil, String),
) -> DeferredRuntime {
  let sluice = sluice_js.start(tenant: "default", document: name)
  let document = sluice_js.connect(sluice, "user-a")
  sluice_js.settle(sluice)
  let store = ensure_workspace(sluice, document)
  let starts = transport_js.new_cell([])
  let stops = transport_js.new_cell([])
  let reports = transport_js.new_cell([])
  let deferred = transport_js.new_cell(None)
  let emitter = transport_js.new_cell(None)
  let descriptor =
    component.executable_descriptor(
      kind: "delayed",
      version: 1,
      config_decoder: decode.string,
      start: fn(context: Context, _, done) {
        transport_js.set_cell(deferred, Some(done))
        transport_js.set_cell(emitter, Some(context.output))
      },
      inputs: [],
      stop: stop,
      ports: [port.output_descriptor(selected_output())],
    )
  let assert Ok(catalog) = component.register(catalog(), descriptor)
  list.each(["tasks", "notes", "delayed"], fn(id) {
    let assert Ok(_) =
      workspace_js.add_instance(store, catalog, id, id, 1, json.string(id))
    Nil
  })
  let assert Ok(_) =
    workspace_js.add_connection(
      store,
      catalog,
      port_graph.connection(
        "delayed-focus",
        port_graph.PortRef("delayed", "selected"),
        port_graph.PortRef("notes", "focus"),
      ),
    )
  sluice_js.settle(sluice)
  let runtime =
    component_runtime_js.start(
      document: document,
      root: watershed.root_typed(document),
      field: workspace_field(),
      store: store,
      catalog: catalog,
      context_for: fn(entry, _, _, output) {
        Context(entry.instance_id, starts, stops, output)
      },
      scheduler: scheduler_for(sluice),
      on_change: fn() { Nil },
      on_report: fn(report) { record(reports, report) },
    )
  sluice_js.advance(sluice, 0)
  // Resolve, reconcile, then deliver the initial notification in separate turns.
  sluice_js.advance(sluice, 0)
  sluice_js.advance(sluice, 0)
  sluice_js.advance(sluice, 0)
  let assert Some(done) = transport_js.get_cell(deferred)
  let assert Some(output) = transport_js.get_cell(emitter)
  DeferredRuntime(sluice, store, catalog, runtime, done, output, stops, reports)
}

@target(javascript)
pub fn external_start_completion_waits_for_the_current_command_test() -> Nil {
  let fixture = deferred_runtime("deferred-ownership")
  component_runtime_js.command(fixture.runtime, "tasks", fn(running) {
    fixture.done(Ok(Delayed(fixture.stops)))
    component_runtime_js.running(fixture.runtime, "delayed")
    |> expect.to_be_error()
    Ok(#(running, []))
  })
  |> expect.to_equal(Ok(Nil))
  sluice_js.advance(fixture.sluice, 0)
  component_runtime_js.running(fixture.runtime, "delayed") |> expect.to_be_ok()
  Nil
}

@target(javascript)
pub fn deferred_completion_rechecks_shutdown_before_installing_test() -> Nil {
  let fixture = deferred_runtime("deferred-stop")
  component_runtime_js.command(fixture.runtime, "tasks", fn(running) {
    fixture.done(Ok(Delayed(fixture.stops)))
    component_runtime_js.stop(fixture.runtime) |> expect.to_equal([])
    Ok(#(running, []))
  })
  |> expect.to_equal(Error(component_runtime_js.RuntimeStopped))
  sluice_js.advance(fixture.sluice, 0)
  component_runtime_js.running(fixture.runtime, "delayed")
  |> expect.to_be_error()
  transport_js.get_cell(fixture.stops)
  |> list.sort(string.compare)
  |> expect.to_equal(["delayed", "notes", "tasks"])
}

@target(javascript)
pub fn stop_during_reconcile_cleanup_cannot_restart_instances_test() -> Nil {
  let reference = transport_js.new_cell(None)
  let #(sluice, store, runtime, starts, stops, _) =
    started_runtime_with_hooks(
      "stop-reconcile",
      fn() { Nil },
      fn() {
        let assert Some(runtime) = transport_js.get_cell(reference)
        component_runtime_js.stop(runtime) |> expect.to_equal([])
      },
      fn(_) { Nil },
    )
  transport_js.set_cell(reference, Some(runtime))
  let assert Ok(Nil) = workspace_js.delete_instance(store, catalog(), "notes")
  let assert Ok(_) =
    workspace_js.add_instance(
      store,
      catalog(),
      "replacement",
      "notes",
      1,
      json.string("new"),
    )
  sluice_js.advance(sluice, 0)
  component_runtime_js.running(runtime, "replacement") |> expect.to_be_error()
  component_runtime_js.lifecycle(runtime) |> expect.to_equal([])
  transport_js.get_cell(starts) |> list.length |> expect.to_equal(3)
  transport_js.get_cell(stops)
  |> list.sort(string.compare)
  |> expect.to_equal(["activity", "notes", "tasks"])
}

@target(javascript)
pub fn duplicate_start_completion_preserves_the_live_emitter_test() -> Nil {
  let fixture = deferred_runtime("duplicate-start")
  let value = Delayed(fixture.stops)
  fixture.done(Ok(value))
  fixture.done(Ok(value))
  transport_js.get_cell(fixture.stops) |> expect.to_equal([])
  component.publish(fixture.output, [
    component.emit(selected_output(), "accepted"),
  ])
  sluice_js.advance(fixture.sluice, 0)
  let assert Ok(Notes(Some("accepted"), _)) =
    component_runtime_js.running(fixture.runtime, "notes")
  transport_js.get_cell(fixture.reports)
  |> list.filter(fn(report) {
    case report {
      component_runtime_js.RuntimeFailed(component_runtime_js.DuplicateStartCompletion(
        "delayed",
      )) -> True
      _ -> False
    }
  })
  |> list.length
  |> expect.to_equal(1)
  component_runtime_js.stop(fixture.runtime) |> expect.to_equal([])
  transport_js.get_cell(fixture.stops)
  |> list.sort(string.compare)
  |> expect.to_equal(["delayed", "notes", "tasks"])
}

@target(javascript)
pub fn only_the_first_start_result_transfers_ownership_test() -> Nil {
  list.each([True, False], fn(first_succeeds) {
    let fixture = deferred_runtime("duplicate-results")
    case first_succeeds {
      True -> {
        fixture.done(Ok(Delayed(fixture.stops)))
        fixture.done(Error("duplicate error"))
        component_runtime_js.running(fixture.runtime, "delayed")
        |> expect.to_be_ok()
        Nil
      }
      False -> {
        fixture.done(Error("first error"))
        fixture.done(Ok(Delayed(fixture.stops)))
        component_runtime_js.running(fixture.runtime, "delayed")
        |> expect.to_be_error()
        Nil
      }
    }
    transport_js.get_cell(fixture.stops) |> expect.to_equal([])
    transport_js.get_cell(fixture.reports) |> list.length |> expect.to_equal(1)
    component_runtime_js.stop(fixture.runtime) |> expect.to_equal([])
    transport_js.get_cell(fixture.stops)
    |> list.length
    |> expect.to_equal(case first_succeeds {
      True -> 3
      False -> 2
    })
  })
}

@target(javascript)
pub fn duplicate_completion_after_removal_never_cleans_up_twice_test() -> Nil {
  list.each([True, False], fn(complete_before_removal) {
    let fixture = deferred_runtime("duplicate-late-start")
    let value = Delayed(fixture.stops)
    case complete_before_removal {
      True -> fixture.done(Ok(value))
      False -> Nil
    }
    let assert Ok(Nil) =
      workspace_js.delete_instance(fixture.store, fixture.catalog, "delayed")
    sluice_js.advance(fixture.sluice, 0)
    fixture.done(Ok(value))
    case complete_before_removal {
      True -> Nil
      False -> fixture.done(Ok(value))
    }
    component_runtime_js.running(fixture.runtime, "delayed")
    |> expect.to_be_error()
    transport_js.get_cell(fixture.stops) |> expect.to_equal(["delayed"])
    transport_js.get_cell(fixture.reports) |> list.length |> expect.to_equal(1)
  })
}

@target(javascript)
@external(javascript, "./callback_test_ffi.mjs", "withReporter")
fn with_reporter(
  fallback: Bool,
  work: fn(fn() -> Int, fn() -> String) -> Nil,
) -> Nil

@target(javascript)
@external(javascript, "./callback_test_ffi.mjs", "subscriberCount")
fn subscriber_count(runtime: document_runtime.Runtime) -> Int

@target(javascript)
@external(javascript, "./callback_test_ffi.mjs", "operationActive")
fn operation_active(
  runtime: component_runtime_js.Runtime(root, context, running),
) -> Bool

@target(javascript)
pub fn throwing_action_stops_the_host_and_preserves_the_fault_test() -> Nil {
  let #(_, _, runtime, _, stops, reports) =
    started_runtime_with_hooks(
      "throw-action",
      fn() { Nil },
      fn() { panic as "cleanup fault" },
      fn(_) { Nil },
    )
  let assert Error(component_runtime_js.HookThrew("tasks", "action", reason)) =
    component_runtime_js.command(runtime, "tasks", fn(_) {
      panic as "action fault"
    })
  string.contains(reason, "action fault") |> expect.to_equal(True)
  component_runtime_js.command(runtime, "tasks", fn(running) {
    Ok(#(running, []))
  })
  |> expect.to_equal(Error(component_runtime_js.RuntimeStopped))
  transport_js.get_cell(stops)
  |> list.sort(string.compare)
  |> expect.to_equal(["activity", "tasks"])
  transport_js.get_cell(reports) |> list.length |> expect.to_equal(2)
  let assert [
    component_runtime_js.RuntimeFailed(component_runtime_js.ComponentFailed(
      "notes",
      component.StopFailed("notes", 1, _),
    )),
    component_runtime_js.RuntimeFailed(component_runtime_js.HookThrew(
      "tasks",
      "action",
      _,
    )),
  ] = transport_js.get_cell(reports)
  Nil
}

@target(javascript)
pub fn throwing_input_stops_dispatch_without_rejecting_the_source_test() -> Nil {
  let #(sluice, _, runtime, _, stops, reports) =
    started_runtime_with_hooks(
      "throw-input",
      fn() { panic as "input fault" },
      fn() { Nil },
      fn(_) { Nil },
    )
  let assert Ok(Tasks(_, output)) =
    component_runtime_js.running(runtime, "tasks")
  component_runtime_js.command(runtime, "tasks", fn(running) {
    Ok(
      #(running, [
        component.emit(selected_output(), "throws"),
        component.emit(completed_output(), "not-delivered"),
      ]),
    )
  })
  |> expect.to_equal(Ok(Nil))
  component_runtime_js.lifecycle(runtime) |> expect.to_equal([])
  transport_js.get_cell(stops) |> list.length |> expect.to_equal(3)
  transport_js.get_cell(reports) |> list.length |> expect.to_equal(2)
  component.publish(output, [component.emit(selected_output(), "disabled")])
  sluice_js.advance(sluice, 0)
  transport_js.get_cell(reports) |> list.length |> expect.to_equal(2)
}

@target(javascript)
pub fn throwing_stop_does_not_skip_other_cleanup_test() -> Nil {
  let #(_, _, runtime, _, stops, _) =
    started_runtime_with_hooks(
      "throw-stop",
      fn() { Nil },
      fn() { panic as "stop fault" },
      fn(_) { Nil },
    )
  let assert [component.StopFailed("notes", 1, reason)] =
    component_runtime_js.stop(runtime)
  string.contains(reason, "stop fault") |> expect.to_equal(True)
  transport_js.get_cell(stops)
  |> list.sort(string.compare)
  |> expect.to_equal(["activity", "tasks"])
  component_runtime_js.stop(runtime) |> expect.to_equal([])
}

@target(javascript)
pub fn throwing_observers_do_not_interrupt_valid_component_work_test() -> Nil {
  list.each([False, True], fn(fallback) {
    use count, details <- with_reporter(fallback)
    let enabled = transport_js.new_cell(False)
    let #(sluice, _, runtime, _, _, reports) =
      started_runtime_with_observers(
        "throw-observers",
        fn() { Nil },
        fn() { Nil },
        fn(_) { panic as "report fault" },
        fn() {
          case transport_js.get_cell(enabled) {
            True -> panic as "change fault"
            False -> Nil
          }
        },
      )
    transport_js.set_cell(enabled, True)
    component_runtime_js.command(runtime, "tasks", fn(running) {
      Ok(#(running, [component.emit(selected_output(), "delivered")]))
    })
    |> expect.to_equal(Ok(Nil))
    sluice_js.advance(sluice, 0)
    let assert Ok(Notes(Some("delivered"), _)) =
      component_runtime_js.running(runtime, "notes")
    count() |> expect.to_equal(3)
    string.contains(details(), "report fault") |> expect.to_equal(True)
    transport_js.get_cell(reports) |> list.length |> expect.to_equal(3)
    component_runtime_js.command(runtime, "notes", fn(running) {
      Ok(#(running, []))
    })
    |> expect.to_equal(Ok(Nil))
  })
}

@target(javascript)
pub fn throwing_context_or_start_terminates_and_releases_owned_values_test() -> Nil {
  list.each(
    ["context", "start", "after-done", "after-done-stop-throws"],
    fn(stage) {
      let sluice =
        sluice_js.start(tenant: "default", document: "throw-start-" <> stage)
      let document = sluice_js.connect(sluice, "user-a")
      sluice_js.settle(sluice)
      let store = ensure_workspace(sluice, document)
      let stops = transport_js.new_cell([])
      let reports = transport_js.new_cell([])
      let outputs = transport_js.new_cell(None)
      let descriptor =
        component.executable_descriptor(
          kind: "broken",
          version: 1,
          config_decoder: decode.string,
          start: fn(context: Context, _, done) {
            case stage {
              "after-done" | "after-done-stop-throws" ->
                done(Ok(Delayed(context.stops)))
              _ -> Nil
            }
            panic as "start fault"
          },
          stop: fn(running) {
            let result = stop_running(running)
            case stage {
              "after-done-stop-throws" -> panic as "inline cleanup fault"
              _ -> result
            }
          },
          inputs: [],
          ports: [port.output_descriptor(selected_output())],
        )
      let assert Ok(catalog) = component.register(catalog(), descriptor)
      let assert Ok(_) =
        workspace_js.add_instance(
          store,
          catalog,
          "broken",
          "broken",
          1,
          json.string("broken"),
        )
      sluice_js.settle(sluice)
      let runtime =
        component_runtime_js.start(
          document: document,
          root: watershed.root_typed(document),
          field: workspace_field(),
          store: store,
          catalog: catalog,
          context_for: fn(entry, _, _, output) {
            transport_js.set_cell(outputs, Some(output))
            case stage {
              "context" -> panic as "context fault"
              _ ->
                Context(
                  entry.instance_id,
                  transport_js.new_cell([]),
                  stops,
                  output,
                )
            }
          },
          scheduler: sluice_js.scheduler(sluice),
          on_change: fn() { Nil },
          on_report: fn(report) { record(reports, report) },
        )
      sluice_js.advance(sluice, 0)
      sluice_js.advance(sluice, 0)
      sluice_js.advance(sluice, 0)
      operation_active(runtime) |> expect.to_equal(False)
      component_runtime_js.command(runtime, "broken", fn(running) {
        Ok(#(running, []))
      })
      |> expect.to_equal(Error(component_runtime_js.RuntimeStopped))
      component_runtime_js.lifecycle(runtime) |> expect.to_equal([])
      transport_js.get_cell(stops)
      |> expect.to_equal(case stage {
        "after-done" | "after-done-stop-throws" -> ["delayed"]
        _ -> []
      })
      let assert Some(output) = transport_js.get_cell(outputs)
      component.publish(output, [component.emit(selected_output(), "disabled")])
      sluice_js.advance(sluice, 0)
      case stage {
        "after-done-stop-throws" -> {
          let assert [
            component_runtime_js.RuntimeFailed(component_runtime_js.ComponentFailed(
              "broken",
              component.StopFailed("broken", 1, reason),
            )),
            component_runtime_js.RuntimeFailed(component_runtime_js.HookThrew(
              "broken",
              "start",
              _,
            )),
          ] = transport_js.get_cell(reports)
          string.contains(reason, "inline cleanup fault")
          |> expect.to_equal(True)
        }
        _ -> transport_js.get_cell(reports) |> list.length |> expect.to_equal(1)
      }
    },
  )
}

@target(javascript)
type TimerProbe {
  TimerProbe(
    pending: Cell(Dict(Int, fn() -> Nil)),
    callbacks: Cell(List(fn() -> Nil)),
    cancelled: Cell(List(Int)),
    next_id: Cell(Int),
    fail_schedule: Cell(Bool),
    on_cancel: Cell(fn() -> Nil),
  )
}

@target(javascript)
fn timer_probe() -> TimerProbe {
  TimerProbe(
    transport_js.new_cell(dict.new()),
    transport_js.new_cell([]),
    transport_js.new_cell([]),
    transport_js.new_cell(0),
    transport_js.new_cell(False),
    transport_js.new_cell(fn() { Nil }),
  )
}

@target(javascript)
fn probed_scheduler(
  probe: TimerProbe,
  sluice: sluice_js.Sluice,
) -> transport_js.Scheduler {
  let transport_js.Scheduler(now_milliseconds:, schedule:) =
    sluice_js.scheduler(sluice)
  transport_js.Scheduler(
    now_milliseconds: now_milliseconds,
    schedule: fn(work, delay) {
      case transport_js.get_cell(probe.fail_schedule) {
        True -> {
          transport_js.set_cell(probe.fail_schedule, False)
          panic as "scheduler fault"
        }
        False -> Nil
      }
      let id = transport_js.get_cell(probe.next_id)
      transport_js.set_cell(probe.next_id, id + 1)
      let callback = fn() {
        transport_js.set_cell(
          probe.pending,
          dict.delete(transport_js.get_cell(probe.pending), id),
        )
        work()
      }
      let cancel = schedule(callback, delay)
      transport_js.set_cell(
        probe.pending,
        dict.insert(transport_js.get_cell(probe.pending), id, callback),
      )
      record(probe.callbacks, callback)
      fn() {
        record(probe.cancelled, id)
        transport_js.set_cell(
          probe.pending,
          dict.delete(transport_js.get_cell(probe.pending), id),
        )
        cancel()
        transport_js.get_cell(probe.on_cancel)()
      }
    },
  )
}

@target(javascript)
pub fn stop_cancels_output_reconcile_notification_and_retry_work_test() -> Nil {
  let probe = timer_probe()
  let changes = transport_js.new_cell([])
  let #(sluice, store, runtime, _, stops, reports) =
    started_runtime_with_scheduler(
      "owned-stop-timers",
      fn() { Nil },
      fn() { Nil },
      fn(_) { Nil },
      fn() { record(changes, "changed") },
      fn(sluice) { probed_scheduler(probe, sluice) },
    )
  dict.size(transport_js.get_cell(probe.pending)) |> expect.to_equal(0)
  operation_active(runtime) |> expect.to_equal(False)
  let assert Ok(Tasks(_, output)) =
    component_runtime_js.running(runtime, "tasks")
  let changes_before = transport_js.get_cell(changes)
  let reports_before = transport_js.get_cell(reports)
  component_runtime_js.command(runtime, "tasks", fn(running) {
    component.publish(output, [component.emit(selected_output(), "pending")])
    let assert [callback] = dict.values(transport_js.get_cell(probe.pending))
    let assert Ok(Nil) =
      workspace_js.move_instance(store, catalog(), "tasks", 2)
    // Execute the queued output while the command owns execution.
    callback()
    let pending_count = dict.size(transport_js.get_cell(probe.pending))
    pending_count |> expect.to_equal(2)
    Ok(#(running, []))
  })
  |> expect.to_equal(Ok(Nil))
  component.publish(output, [component.emit(selected_output(), "also-pending")])
  let assert [stale, ..] = transport_js.get_cell(probe.callbacks)
  dict.size(transport_js.get_cell(probe.pending)) |> expect.to_equal(4)
  component_runtime_js.stop(runtime) |> expect.to_equal([])
  dict.size(transport_js.get_cell(probe.pending)) |> expect.to_equal(0)
  stale()
  sluice_js.advance(sluice, 0)
  transport_js.get_cell(changes) |> expect.to_equal(changes_before)
  transport_js.get_cell(reports) |> expect.to_equal(reports_before)
  transport_js.get_cell(stops) |> list.length |> expect.to_equal(3)
  component_runtime_js.stop(runtime) |> expect.to_equal([])
  dict.size(transport_js.get_cell(probe.pending)) |> expect.to_equal(0)
}

@target(javascript)
pub fn completed_timers_are_not_cancelled_again_at_stop_test() -> Nil {
  let probe = timer_probe()
  let #(sluice, _, runtime, _, _, _) =
    started_runtime_with_scheduler(
      "completed-timers",
      fn() { Nil },
      fn() { Nil },
      fn(_) { Nil },
      fn() { Nil },
      fn(sluice) { probed_scheduler(probe, sluice) },
    )
  let assert Ok(Tasks(_, output)) =
    component_runtime_js.running(runtime, "tasks")
  component.publish(output, [component.emit(selected_output(), "complete")])
  sluice_js.advance(sluice, 0)
  let assert Ok(Notes(Some("complete"), _)) =
    component_runtime_js.running(runtime, "notes")
  // The delivery schedules its notification for the next timer turn.
  sluice_js.advance(sluice, 0)
  dict.size(transport_js.get_cell(probe.pending)) |> expect.to_equal(0)
  component_runtime_js.stop(runtime) |> expect.to_equal([])
  transport_js.get_cell(probe.cancelled) |> expect.to_equal([])
}

@target(javascript)
pub fn retired_output_timers_are_cancelled_and_stale_callbacks_are_inert_test() -> Nil {
  let probe = timer_probe()
  let #(sluice, store, runtime, _, _, reports) =
    started_runtime_with_scheduler(
      "retired-timers",
      fn() { Nil },
      fn() { Nil },
      fn(_) { Nil },
      fn() { Nil },
      fn(sluice) { probed_scheduler(probe, sluice) },
    )
  let assert Ok(Tasks(_, output)) =
    component_runtime_js.running(runtime, "tasks")
  let assert Ok(Nil) = workspace_js.delete_instance(store, catalog(), "tasks")
  let assert [reconcile] = dict.values(transport_js.get_cell(probe.pending))
  component.publish(output, [component.emit(selected_output(), "retired")])
  let assert [stale, ..] = transport_js.get_cell(probe.callbacks)
  reconcile()
  sluice_js.advance(sluice, 0)
  transport_js.get_cell(probe.cancelled) |> list.length |> expect.to_equal(1)
  let reports_before = transport_js.get_cell(reports)
  stale()
  transport_js.get_cell(reports) |> expect.to_equal(reports_before)
  let assert Ok(_) =
    workspace_js.add_instance(
      store,
      catalog(),
      "tasks",
      "tasks",
      1,
      json.string("replacement"),
    )
  sluice_js.advance(sluice, 0)
  let assert Ok(Tasks(_, replacement)) =
    component_runtime_js.running(runtime, "tasks")
  component.publish(replacement, [component.emit(selected_output(), "live")])
  sluice_js.advance(sluice, 0)
  transport_js.get_cell(reports)
  |> list.filter_map(fn(report) {
    case report {
      component_runtime_js.Triggered(trace, _) -> Ok(trace)
      _ -> Error(Nil)
    }
  })
  |> expect.to_equal(["trace-1"])
  component_runtime_js.stop(runtime) |> expect.to_equal([])
}

@target(javascript)
pub fn unexpected_command_exceptions_respect_the_source_commit_test() -> Nil {
  list.each([False, True], fn(after_commit) {
    let probe = timer_probe()
    let #(sluice, store, runtime, _, stops, reports) =
      started_runtime_with_scheduler(
        "unexpected-command",
        fn() { Nil },
        fn() { Nil },
        fn(_) { Nil },
        fn() { Nil },
        fn(sluice) { probed_scheduler(probe, sluice) },
      )
    let assert Ok(Tasks(_, output)) =
      component_runtime_js.running(runtime, "tasks")
    transport_js.set_cell(probe.fail_schedule, True)
    let outcome =
      component_runtime_js.command(runtime, "tasks", fn(running) {
        case after_commit {
          False ->
            component.publish(output, [
              component.emit(selected_output(), "not-accepted"),
            ])
          True -> {
            transport_js.set_cell(probe.fail_schedule, False)
            let assert Ok(Nil) =
              workspace_js.move_instance(store, catalog(), "tasks", 2)
            transport_js.set_cell(probe.fail_schedule, True)
            Nil
          }
        }
        Ok(#(running, [component.emit(selected_output(), "accepted")]))
      })
    case after_commit {
      False -> {
        let assert Error(component_runtime_js.HookThrew("tasks", "action", _)) =
          outcome
        Nil
      }
      True -> {
        outcome |> expect.to_equal(Ok(Nil))
        workspace.layout(workspace_js.read(store, catalog()))
        |> expect.to_equal(["notes", "activity", "tasks"])
      }
    }
    operation_active(runtime) |> expect.to_equal(False)
    dict.size(transport_js.get_cell(probe.pending)) |> expect.to_equal(0)
    component_runtime_js.command(runtime, "tasks", fn(running) {
      Ok(#(running, []))
    })
    |> expect.to_equal(Error(component_runtime_js.RuntimeStopped))
    sluice_js.advance(sluice, 0)
    transport_js.get_cell(stops) |> list.length |> expect.to_equal(3)
    transport_js.get_cell(reports) |> list.length |> expect.to_equal(1)
  })
}

@target(javascript)
pub fn unexpected_lifecycle_exceptions_release_and_cancel_owned_work_test() -> Nil {
  let probe = timer_probe()
  let #(sluice, store, runtime, _, stops, reports) =
    started_runtime_with_scheduler(
      "unexpected-lifecycle",
      fn() { Nil },
      fn() { Nil },
      fn(_) { Nil },
      fn() { Nil },
      fn(sluice) { probed_scheduler(probe, sluice) },
    )
  let assert Ok(Nil) = workspace_js.move_instance(store, catalog(), "tasks", 2)
  transport_js.set_cell(probe.fail_schedule, True)
  sluice_js.advance(sluice, 0)
  let assert [
    component_runtime_js.RuntimeFailed(component_runtime_js.HookThrew(
      "",
      "lifecycle",
      reason,
    )),
  ] = transport_js.get_cell(reports)
  string.contains(reason, "scheduler fault") |> expect.to_equal(True)
  operation_active(runtime) |> expect.to_equal(False)
  dict.size(transport_js.get_cell(probe.pending)) |> expect.to_equal(0)
  component_runtime_js.command(runtime, "tasks", fn(running) {
    Ok(#(running, []))
  })
  |> expect.to_equal(Error(component_runtime_js.RuntimeStopped))
  sluice_js.advance(sluice, 0)
  transport_js.get_cell(stops) |> list.length |> expect.to_equal(3)
  transport_js.get_cell(reports) |> list.length |> expect.to_equal(1)
}

@target(javascript)
pub fn cancelled_start_completion_retry_releases_the_returned_value_test() -> Nil {
  let probe = timer_probe()
  let fixture =
    deferred_runtime_with_scheduler("cancelled-completion", fn(sluice) {
      probed_scheduler(probe, sluice)
    })
  component_runtime_js.command(fixture.runtime, "tasks", fn(running) {
    fixture.done(Ok(Delayed(fixture.stops)))
    dict.size(transport_js.get_cell(probe.pending)) |> expect.to_equal(1)
    component_runtime_js.stop(fixture.runtime) |> expect.to_equal([])
    dict.size(transport_js.get_cell(probe.pending)) |> expect.to_equal(0)
    Ok(#(running, []))
  })
  |> expect.to_equal(Error(component_runtime_js.RuntimeStopped))
  sluice_js.advance(fixture.sluice, 0)
  transport_js.get_cell(fixture.stops)
  |> list.sort(string.compare)
  |> expect.to_equal(["delayed", "notes", "tasks"])
  transport_js.get_cell(fixture.reports) |> expect.to_equal([])
}

@target(javascript)
pub fn throwing_start_completion_retry_schedule_cleans_up_once_test() -> Nil {
  let probe = timer_probe()
  let fixture =
    deferred_runtime_with_scheduler("throwing-completion-schedule", fn(sluice) {
      probed_scheduler(probe, sluice)
    })
  transport_js.set_cell(probe.fail_schedule, True)
  let assert Error(component_runtime_js.HookThrew("tasks", "action", reason)) =
    component_runtime_js.command(fixture.runtime, "tasks", fn(running) {
      fixture.done(Ok(Delayed(fixture.stops)))
      Ok(#(running, []))
    })
  string.contains(reason, "scheduler fault") |> expect.to_equal(True)
  operation_active(fixture.runtime) |> expect.to_equal(False)
  transport_js.get_cell(fixture.stops)
  |> list.sort(string.compare)
  |> expect.to_equal(["delayed", "notes", "tasks"])
  dict.size(transport_js.get_cell(probe.pending)) |> expect.to_equal(0)
  let assert [
    component_runtime_js.RuntimeFailed(component_runtime_js.HookThrew(
      "tasks",
      "action",
      _,
    )),
  ] = transport_js.get_cell(fixture.reports)
  component_runtime_js.command(fixture.runtime, "tasks", fn(running) {
    Ok(#(running, []))
  })
  |> expect.to_equal(Error(component_runtime_js.RuntimeStopped))
  fixture.done(Ok(Delayed(fixture.stops)))
  component.publish(fixture.output, [
    component.emit(selected_output(), "disabled"),
  ])
  sluice_js.advance(fixture.sluice, 0)
  component_runtime_js.stop(fixture.runtime) |> expect.to_equal([])
  component_runtime_js.stop(fixture.runtime) |> expect.to_equal([])
  transport_js.get_cell(fixture.stops)
  |> list.sort(string.compare)
  |> expect.to_equal(["delayed", "notes", "tasks"])
  transport_js.get_cell(fixture.reports) |> list.length |> expect.to_equal(1)
  dict.size(transport_js.get_cell(probe.pending)) |> expect.to_equal(0)
}

@target(javascript)
pub fn throwing_pending_cleanup_is_reported_during_fatal_shutdown_test() -> Nil {
  let probe = timer_probe()
  let cleanup_calls = transport_js.new_cell([])
  let fixture =
    deferred_runtime_with_stop(
      "throwing-pending-cleanup",
      fn(sluice) { probed_scheduler(probe, sluice) },
      fn(_) {
        record(cleanup_calls, "delayed")
        panic as "pending cleanup fault"
      },
    )
  transport_js.set_cell(probe.fail_schedule, True)
  let assert Error(component_runtime_js.HookThrew("tasks", "action", reason)) =
    component_runtime_js.command(fixture.runtime, "tasks", fn(running) {
      fixture.done(Ok(Delayed(fixture.stops)))
      Ok(#(running, []))
    })
  string.contains(reason, "scheduler fault") |> expect.to_equal(True)
  operation_active(fixture.runtime) |> expect.to_equal(False)
  let assert [
    component_runtime_js.RuntimeFailed(component_runtime_js.ComponentFailed(
      "delayed",
      component.StopFailed("delayed", 1, cleanup_reason),
    )),
    component_runtime_js.RuntimeFailed(component_runtime_js.HookThrew(
      "tasks",
      "action",
      _,
    )),
  ] = transport_js.get_cell(fixture.reports)
  string.contains(cleanup_reason, "pending cleanup fault")
  |> expect.to_equal(True)
  fixture.done(Ok(Delayed(fixture.stops)))
  component_runtime_js.stop(fixture.runtime) |> expect.to_equal([])
  sluice_js.advance(fixture.sluice, 0)
  transport_js.get_cell(cleanup_calls) |> expect.to_equal(["delayed"])
  transport_js.get_cell(fixture.reports) |> list.length |> expect.to_equal(2)
  dict.size(transport_js.get_cell(probe.pending)) |> expect.to_equal(0)
}

@target(javascript)
pub fn pending_cleanup_failure_is_returned_by_synchronous_stop_test() -> Nil {
  let probe = timer_probe()
  let fixture =
    deferred_runtime_with_stop(
      "returned-pending-cleanup",
      fn(sluice) { probed_scheduler(probe, sluice) },
      fn(_) { Error("pending stop rejected") },
    )
  let failures = transport_js.new_cell([])
  component_runtime_js.command(fixture.runtime, "tasks", fn(running) {
    fixture.done(Ok(Delayed(fixture.stops)))
    transport_js.set_cell(failures, component_runtime_js.stop(fixture.runtime))
    Ok(#(running, []))
  })
  |> expect.to_equal(Error(component_runtime_js.RuntimeStopped))
  let assert [component.StopFailed("delayed", 1, reason)] =
    transport_js.get_cell(failures)
  string.contains(reason, "pending stop rejected") |> expect.to_equal(True)
  operation_active(fixture.runtime) |> expect.to_equal(False)
  transport_js.get_cell(fixture.reports) |> expect.to_equal([])
  component_runtime_js.stop(fixture.runtime) |> expect.to_equal([])
  dict.size(transport_js.get_cell(probe.pending)) |> expect.to_equal(0)
}

@target(javascript)
pub fn late_throwing_start_cleanup_does_not_report_after_stop_test() -> Nil {
  let cleanup_calls = transport_js.new_cell([])
  let fixture =
    deferred_runtime_with_stop(
      "late-throwing-cleanup",
      sluice_js.scheduler,
      fn(_) {
        record(cleanup_calls, "delayed")
        panic as "late cleanup fault"
      },
    )
  component_runtime_js.stop(fixture.runtime) |> expect.to_equal([])
  fixture.done(Ok(Delayed(fixture.stops)))
  fixture.done(Ok(Delayed(fixture.stops)))
  sluice_js.advance(fixture.sluice, 0)
  transport_js.get_cell(cleanup_calls) |> expect.to_equal(["delayed"])
  transport_js.get_cell(fixture.reports) |> expect.to_equal([])
  operation_active(fixture.runtime) |> expect.to_equal(False)
}

@target(javascript)
pub fn timer_cancellation_reentrancy_does_not_repeat_pending_cleanup_test() -> Nil {
  let probe = timer_probe()
  let fixture =
    deferred_runtime_with_scheduler("reentrant-cancellation", fn(sluice) {
      probed_scheduler(probe, sluice)
    })
  let reentrant_stops = transport_js.new_cell([])
  let reentrant_commands = transport_js.new_cell([])
  transport_js.set_cell(probe.on_cancel, fn() {
    record(reentrant_stops, component_runtime_js.stop(fixture.runtime))
    record(
      reentrant_commands,
      component_runtime_js.command(fixture.runtime, "tasks", fn(running) {
        Ok(#(running, []))
      }),
    )
  })
  component_runtime_js.command(fixture.runtime, "tasks", fn(running) {
    component.publish(fixture.output, [
      component.emit(selected_output(), "queued"),
    ])
    fixture.done(Ok(Delayed(fixture.stops)))
    dict.size(transport_js.get_cell(probe.pending)) |> expect.to_equal(2)
    component_runtime_js.stop(fixture.runtime) |> expect.to_equal([])
    Ok(#(running, []))
  })
  |> expect.to_equal(Error(component_runtime_js.RuntimeStopped))
  operation_active(fixture.runtime) |> expect.to_equal(False)
  transport_js.get_cell(reentrant_stops) |> expect.to_equal([[], []])
  transport_js.get_cell(reentrant_commands)
  |> expect.to_equal([
    Error(component_runtime_js.RuntimeStopped),
    Error(component_runtime_js.RuntimeStopped),
  ])
  transport_js.get_cell(fixture.stops)
  |> list.sort(string.compare)
  |> expect.to_equal(["delayed", "notes", "tasks"])
  sluice_js.advance(fixture.sluice, 0)
  fixture.done(Ok(Delayed(fixture.stops)))
  component_runtime_js.stop(fixture.runtime) |> expect.to_equal([])
  dict.size(transport_js.get_cell(probe.pending)) |> expect.to_equal(0)
  transport_js.get_cell(fixture.reports) |> expect.to_equal([])
  transport_js.get_cell(fixture.stops) |> list.length |> expect.to_equal(3)
}

@target(javascript)
pub fn subscription_schedule_failure_terminates_instead_of_stalling_test() -> Nil {
  use fallback_count, _ <- with_reporter(False)
  let probe = timer_probe()
  let #(sluice, store, runtime, _, stops, reports) =
    started_runtime_with_scheduler(
      "subscription-schedule-fault",
      fn() { Nil },
      fn() { Nil },
      fn(_) { Nil },
      fn() { Nil },
      fn(sluice) { probed_scheduler(probe, sluice) },
    )
  transport_js.set_cell(probe.fail_schedule, True)
  let assert Ok(Nil) = workspace_js.move_instance(store, catalog(), "tasks", 2)
  let assert [
    component_runtime_js.RuntimeFailed(component_runtime_js.HookThrew(
      "",
      "lifecycle",
      reason,
    )),
  ] = transport_js.get_cell(reports)
  string.contains(reason, "scheduler fault") |> expect.to_equal(True)
  fallback_count() |> expect.to_equal(0)
  operation_active(runtime) |> expect.to_equal(False)
  dict.size(transport_js.get_cell(probe.pending)) |> expect.to_equal(0)
  let assert Ok(Nil) = workspace_js.move_instance(store, catalog(), "tasks", 0)
  sluice_js.advance(sluice, 0)
  component_runtime_js.lifecycle(runtime) |> expect.to_equal([])
  transport_js.get_cell(stops) |> list.length |> expect.to_equal(3)
  transport_js.get_cell(reports) |> list.length |> expect.to_equal(1)
  component_runtime_js.command(runtime, "tasks", fn(running) {
    Ok(#(running, []))
  })
  |> expect.to_equal(Error(component_runtime_js.RuntimeStopped))
}

@target(javascript)
pub fn subscription_schedule_failure_inside_command_is_not_swallowed_test() -> Nil {
  use fallback_count, _ <- with_reporter(False)
  let probe = timer_probe()
  let #(sluice, store, runtime, _, stops, reports) =
    started_runtime_with_scheduler(
      "command-subscription-schedule-fault",
      fn() { Nil },
      fn() { Nil },
      fn(_) { Nil },
      fn() { Nil },
      fn(sluice) { probed_scheduler(probe, sluice) },
    )
  component_runtime_js.command(runtime, "tasks", fn(running) {
    transport_js.set_cell(probe.fail_schedule, True)
    let assert Ok(Nil) =
      workspace_js.move_instance(store, catalog(), "tasks", 2)
    Ok(#(running, []))
  })
  |> expect.to_equal(Error(component_runtime_js.RuntimeStopped))
  let assert [
    component_runtime_js.RuntimeFailed(component_runtime_js.HookThrew(
      "",
      "lifecycle",
      reason,
    )),
  ] = transport_js.get_cell(reports)
  string.contains(reason, "scheduler fault") |> expect.to_equal(True)
  fallback_count() |> expect.to_equal(0)
  operation_active(runtime) |> expect.to_equal(False)
  workspace.layout(workspace_js.read(store, catalog()))
  |> expect.to_equal(["notes", "activity", "tasks"])
  let assert Ok(Nil) = workspace_js.move_instance(store, catalog(), "tasks", 0)
  sluice_js.advance(sluice, 0)
  component_runtime_js.lifecycle(runtime) |> expect.to_equal([])
  transport_js.get_cell(stops) |> list.length |> expect.to_equal(3)
  transport_js.get_cell(reports) |> list.length |> expect.to_equal(1)
  dict.size(transport_js.get_cell(probe.pending)) |> expect.to_equal(0)
}

@target(javascript)
pub fn root_callback_retry_schedule_failure_inside_command_is_captured_test() -> Nil {
  use fallback_count, _ <- with_reporter(False)
  let sluice =
    sluice_js.start(tenant: "default", document: "root-callback-schedule-fault")
  let document = sluice_js.connect(sluice, "user-a")
  let store = ensure_workspace(sluice, document)
  let room_catalog = catalog()
  let assert Ok(_) =
    workspace_js.add_instance(
      store,
      room_catalog,
      "tasks",
      "tasks",
      1,
      json.string("tasks"),
    )
  sluice_js.settle(sluice)
  let starts = transport_js.new_cell([])
  let stops = transport_js.new_cell([])
  let reports = transport_js.new_cell([])
  let probe = timer_probe()
  let baseline = subscriber_count(watershed.runtime_of(document))
  let runtime =
    component_runtime_js.start(
      document: document,
      root: watershed.root_typed(document),
      field: workspace_field(),
      store: store,
      catalog: room_catalog,
      context_for: fn(entry, _, _, output) {
        Context(entry.instance_id, starts, stops, output)
      },
      scheduler: probed_scheduler(probe, sluice),
      on_change: fn() { Nil },
      on_report: fn(report) { record(reports, report) },
    )
  sluice_js.advance(sluice, 0)
  sluice_js.advance(sluice, 0)
  sluice_js.advance(sluice, 0)
  sluice_js.advance(sluice, 0)
  component_runtime_js.command(runtime, "tasks", fn(running) {
    transport_js.set_cell(probe.fail_schedule, True)
    watershed.delete(watershed.root(document), "workspace")
    Ok(#(running, []))
  })
  |> expect.to_equal(Error(component_runtime_js.RuntimeStopped))
  let assert [
    component_runtime_js.RuntimeFailed(component_runtime_js.HookThrew(
      "",
      "lifecycle",
      reason,
    )),
  ] = transport_js.get_cell(reports)
  string.contains(reason, "scheduler fault") |> expect.to_equal(True)
  fallback_count() |> expect.to_equal(0)
  operation_active(runtime) |> expect.to_equal(False)
  subscriber_count(watershed.runtime_of(document)) |> expect.to_equal(baseline)
  sluice_js.advance(sluice, 0)
  transport_js.get_cell(stops) |> expect.to_equal(["tasks"])
  transport_js.get_cell(reports) |> list.length |> expect.to_equal(1)
  dict.size(transport_js.get_cell(probe.pending)) |> expect.to_equal(0)
}

@target(javascript)
pub fn throwing_reopened_context_releases_root_and_workspace_subscriptions_test() -> Nil {
  let sluice =
    sluice_js.start(tenant: "default", document: "reopened-subscriptions")
  let document = sluice_js.connect(sluice, "user-a")
  let document_runtime = watershed.runtime_of(document)
  let store = ensure_workspace(sluice, document)
  let baseline = subscriber_count(document_runtime)
  let room_catalog = catalog()
  let assert Ok(_) =
    workspace_js.add_instance(
      store,
      room_catalog,
      "tasks",
      "tasks",
      1,
      json.string("tasks"),
    )
  sluice_js.settle(sluice)
  let starts = transport_js.new_cell([])
  let stops = transport_js.new_cell([])
  let reports = transport_js.new_cell([])
  let changes = transport_js.new_cell([])
  let probe = timer_probe()
  let throw_context = transport_js.new_cell(False)
  let runtime =
    component_runtime_js.start(
      document: document,
      root: watershed.root_typed(document),
      field: workspace_field(),
      store: store,
      catalog: room_catalog,
      context_for: fn(entry, _, _, output) {
        case transport_js.get_cell(throw_context) {
          True -> panic as "reopened context fault"
          False -> Context(entry.instance_id, starts, stops, output)
        }
      },
      scheduler: probed_scheduler(probe, sluice),
      on_change: fn() { record(changes, "changed") },
      on_report: fn(report) { record(reports, report) },
    )
  sluice_js.advance(sluice, 0)
  sluice_js.advance(sluice, 0)
  sluice_js.advance(sluice, 0)
  sluice_js.advance(sluice, 0)
  subscriber_count(document_runtime) |> expect.to_equal(baseline + 4)
  component_runtime_js.running(runtime, "tasks") |> expect.to_be_ok()
  watershed.delete(watershed.root(document), "workspace")
  let replacement = ensure_workspace(sluice, document)
  sluice_js.advance(sluice, 0)
  subscriber_count(document_runtime) |> expect.to_equal(baseline + 4)
  transport_js.set_cell(throw_context, True)
  let assert Ok(_) =
    workspace_js.add_instance(
      replacement,
      room_catalog,
      "notes",
      "notes",
      1,
      json.string("notes"),
    )
  sluice_js.advance(sluice, 0)
  let assert [
    component_runtime_js.RuntimeFailed(component_runtime_js.HookThrew(
      "notes",
      "context",
      reason,
    )),
  ] = transport_js.get_cell(reports)
  string.contains(reason, "reopened context fault") |> expect.to_equal(True)
  subscriber_count(document_runtime) |> expect.to_equal(baseline)
  transport_js.get_cell(stops) |> expect.to_equal(["tasks"])
  let changes_before = transport_js.get_cell(changes)
  let reports_before = transport_js.get_cell(reports)
  component_runtime_js.stop(runtime) |> expect.to_equal([])
  component_runtime_js.stop(runtime) |> expect.to_equal([])
  subscriber_count(document_runtime) |> expect.to_equal(baseline)
  watershed.delete(watershed.root(document), "workspace")
  sluice_js.settle(sluice)
  sluice_js.advance(sluice, 200)
  dict.size(transport_js.get_cell(probe.pending)) |> expect.to_equal(0)
  transport_js.get_cell(changes) |> expect.to_equal(changes_before)
  transport_js.get_cell(reports) |> expect.to_equal(reports_before)
}

@target(javascript)
pub fn supplied_store_startup_wait_is_owned_and_cancelled_on_stop_test() -> Nil {
  let sluice =
    sluice_js.start(tenant: "default", document: "owned-initial-store")
  let document = sluice_js.connect(sluice, "user-a")
  sluice_js.settle(sluice)
  let opened = begin_workspace(document)
  transport_js.get_cell(opened) |> expect.to_equal([])
  let assert Ok(store) =
    workspace_js.resolve(
      document,
      watershed.root_typed(document),
      workspace_field(),
    )
  let room_catalog = catalog()
  let assert Ok(_) =
    workspace_js.add_instance(
      store,
      room_catalog,
      "tasks",
      "tasks",
      1,
      json.string("tasks"),
    )
  let baseline = subscriber_count(watershed.runtime_of(document))
  let probe = timer_probe()
  let starts = transport_js.new_cell([])
  let stops = transport_js.new_cell([])
  let reports = transport_js.new_cell([])
  let runtime =
    component_runtime_js.start(
      document: document,
      root: watershed.root_typed(document),
      field: workspace_field(),
      store: store,
      catalog: room_catalog,
      context_for: fn(entry, _, _, output) {
        Context(entry.instance_id, starts, stops, output)
      },
      scheduler: probed_scheduler(probe, sluice),
      on_change: fn() { Nil },
      on_report: fn(report) { record(reports, report) },
    )
  dict.size(transport_js.get_cell(probe.pending)) |> expect.to_equal(1)
  transport_js.get_cell(starts) |> expect.to_equal([])
  component_runtime_js.stop(runtime) |> expect.to_equal([])
  dict.size(transport_js.get_cell(probe.pending)) |> expect.to_equal(0)
  subscriber_count(watershed.runtime_of(document)) |> expect.to_equal(baseline)
  sluice_js.settle(sluice)
  sluice_js.advance(sluice, 200)
  transport_js.get_cell(starts) |> expect.to_equal([])
  transport_js.get_cell(stops) |> expect.to_equal([])
  transport_js.get_cell(reports) |> expect.to_equal([])
}

@target(javascript)
pub fn post_commit_fault_cleanup_receives_the_accepted_source_state_test() -> Nil {
  let sluice =
    sluice_js.start(tenant: "default", document: "accepted-source-cleanup")
  let document = sluice_js.connect(sluice, "user-a")
  let store = ensure_workspace(sluice, document)
  let starts = transport_js.new_cell([])
  let stops = transport_js.new_cell([])
  let cleaned_focus = transport_js.new_cell([])
  let reports = transport_js.new_cell([])
  let descriptor =
    component.executable_descriptor(
      kind: "notes",
      version: 1,
      config_decoder: decode.string,
      start: fn(context: Context, _, done) {
        done(Ok(Notes(None, context.stops)))
      },
      stop: fn(running) {
        let assert Notes(focus, _) = running
        record(cleaned_focus, focus)
        stop_running(running)
      },
      inputs: [],
      ports: [],
    )
  let assert Ok(room_catalog) =
    component.register(component.new_catalog(), descriptor)
  let assert Ok(_) =
    workspace_js.add_instance(
      store,
      room_catalog,
      "notes",
      "notes",
      1,
      json.string("notes"),
    )
  sluice_js.settle(sluice)
  let probe = timer_probe()
  let runtime =
    component_runtime_js.start(
      document: document,
      root: watershed.root_typed(document),
      field: workspace_field(),
      store: store,
      catalog: room_catalog,
      context_for: fn(entry, _, _, output) {
        Context(entry.instance_id, starts, stops, output)
      },
      scheduler: probed_scheduler(probe, sluice),
      on_change: fn() { Nil },
      on_report: fn(report) { record(reports, report) },
    )
  sluice_js.advance(sluice, 0)
  sluice_js.advance(sluice, 0)
  sluice_js.advance(sluice, 0)
  sluice_js.advance(sluice, 0)
  transport_js.set_cell(probe.fail_schedule, True)
  component_runtime_js.command(runtime, "notes", fn(running) {
    let assert Notes(_, stops) = running
    Ok(#(Notes(Some("accepted"), stops), []))
  })
  |> expect.to_equal(Ok(Nil))
  transport_js.get_cell(cleaned_focus) |> expect.to_equal([Some("accepted")])
  transport_js.get_cell(stops) |> expect.to_equal(["notes"])
  let assert [
    component_runtime_js.RuntimeFailed(component_runtime_js.HookThrew(
      "notes",
      "command",
      _,
    )),
  ] = transport_js.get_cell(reports)
  dict.size(transport_js.get_cell(probe.pending)) |> expect.to_equal(0)
}
