-module(watershed_beam_work_ffi).
-export([start/2, cancel/1, with_cleanup/2, notify/1, report_summary_failure/1]).

start(Owner, Run) ->
    Caller = self(),
    Ref = make_ref(),
    Guardian = spawn(fun() ->
        OwnerRef = monitor(process, Owner),
        Guard = self(),
        {Worker, WorkerRef} = spawn_monitor(fun() ->
            put(watershed_work_guardian, Guard),
            receive run -> Run() end
        end),
        Caller ! {Ref, Worker},
        Worker ! run,
        guard(OwnerRef, Worker, WorkerRef, #{})
    end),
    receive {Ref, Worker} -> {work, Worker, Guardian} end.

cancel({work, Worker, _Guardian}) ->
    exit(Worker, kill),
    nil.

with_cleanup(Cleanup, Run) ->
    case get(watershed_work_guardian) of
        undefined ->
            try Run() after notify(Cleanup) end;
        Guardian ->
            Ref = make_ref(),
            Guardian ! {register, self(), Ref, Cleanup},
            receive {registered, Ref} -> ok end,
            try Run()
            after
                % Cleanup runs in the guardian, including on an untrappable kill.
                Guardian ! {release, self(), Ref},
                receive {released, Ref} -> ok end
            end
    end.

guard(OwnerRef, Worker, WorkerRef, Cleanups) ->
    receive
        {register, Worker, Ref, Cleanup} ->
            Worker ! {registered, Ref},
            guard(OwnerRef, Worker, WorkerRef, Cleanups#{Ref => Cleanup});
        {release, Worker, Ref} ->
            notify(maps:get(Ref, Cleanups)),
            Worker ! {released, Ref},
            guard(OwnerRef, Worker, WorkerRef, maps:remove(Ref, Cleanups));
        {'DOWN', OwnerRef, process, _, _} ->
            exit(Worker, kill),
            drain(Worker, WorkerRef, Cleanups);
        {'DOWN', WorkerRef, process, Worker, _} ->
            maps:foreach(fun(_, Cleanup) -> notify(Cleanup) end, Cleanups),
            demonitor(OwnerRef, [flush])
    end.

drain(Worker, WorkerRef, Cleanups) ->
    receive
        {register, Worker, Ref, Cleanup} ->
            drain(Worker, WorkerRef, Cleanups#{Ref => Cleanup});
        {release, Worker, Ref} ->
            notify(maps:get(Ref, Cleanups)),
            drain(Worker, WorkerRef, maps:remove(Ref, Cleanups));
        {'DOWN', WorkerRef, process, Worker, _} ->
            maps:foreach(fun(_, Cleanup) -> notify(Cleanup) end, Cleanups)
    end.

notify(Callback) ->
    watershed_callback_ffi:capture(Callback, fun(_) -> nil end,
        fun(Reason) ->
            logger:warning("Watershed callback or cleanup failed: ~ts", [Reason]),
            nil
        end).

report_summary_failure(Reason) ->
    logger:warning("Watershed summary upload failed: ~ts", [Reason]),
    nil.
