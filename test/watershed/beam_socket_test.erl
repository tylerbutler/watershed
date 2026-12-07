-module(beam_socket_test).
-export([with_socket/3, with_owned_workers/1, await_join/1, await_closed/1,
         kill_runtime/1, kill_current_worker/0]).

kill_current_worker() -> exit(self(), kill).

with_socket(Ready, Connected, Work) ->
    {ok, Listener} = gen_tcp:listen(0, [binary, {active, false},
        {reuseaddr, true}, {ip, {127, 0, 0, 1}}]),
    {ok, {_, Port}} = inet:sockname(Listener),
    Parent = self(),
    Server = spawn_link(fun() -> serve(Listener, Parent, Ready, Connected) end),
    try with_owned_workers(fun() -> Work(Port, Server) end)
    after
        unlink(Server),
        Ref = monitor(process, Server),
        gen_tcp:close(Listener),
        exit(Server, shutdown),
        receive {'DOWN', Ref, process, Server, _} -> ok
        after 1000 -> error(socket_fixture_cleanup_timeout)
        end
    end.

with_owned_workers(Work) ->
    Tracer = spawn_link(fun() -> trace_loop([]) end),
    erlang:trace(self(), true, [procs, set_on_spawn, {tracer, Tracer}]),
    try
        Work(),
        Tracer ! {await_stopped, self(), erlang:monotonic_time(millisecond) + 1000},
        receive
            {owned_stopped, {ok, nil}} -> nil;
            {owned_stopped, {error, Live}} -> error({default_transport_workers_alive, Live})
        after 1500 -> error(default_transport_worker_check_timeout)
        end
    after
        erlang:trace(self(), false, [procs, set_on_spawn]),
        Tracer ! {cleanup, self()},
        receive {unlink_owned, Pids} ->
            lists:foreach(fun unlink/1, Pids),
            Tracer ! unlink_complete
        after 1000 -> error(trace_unlink_timeout)
        end,
        receive trace_cleaned -> ok after 1000 -> error(trace_cleanup_timeout) end
    end.

trace_loop(Pids) ->
    receive
        {trace, _, spawn, Pid, _} -> trace_loop([Pid | Pids]);
        {await_stopped, From, Deadline} = Check ->
            Live = [Pid || Pid <- Pids, is_process_alive(Pid)],
            case Live of
                [] -> From ! {owned_stopped, {ok, nil}};
                _ ->
                    case erlang:monotonic_time(millisecond) >= Deadline of
                        true -> From ! {owned_stopped, {error, [
                            {Pid, process_info(Pid, current_function)} || Pid <- Live]}};
                        false -> erlang:send_after(10, self(), Check)
                    end
            end,
            trace_loop(Pids);
        {cleanup, From} ->
            From ! {unlink_owned, Pids},
            receive unlink_complete -> ok
            after 1000 -> error(trace_unlink_timeout)
            end,
            lists:foreach(fun(Pid) ->
                case is_process_alive(Pid) of
                    true ->
                        try erlang:trace(Pid, false, [procs, set_on_spawn])
                        catch error:badarg -> ok end,
                        exit(Pid, kill);
                    false -> ok
                end
            end, Pids),
            From ! trace_cleaned;
        _ -> trace_loop(Pids)
    end.

kill_runtime(Pid) ->
    unlink(Pid),
    Ref = monitor(process, Pid),
    exit(Pid, kill),
    receive {'DOWN', Ref, process, Pid, _} -> nil
    after 1000 -> error(runtime_did_not_exit)
    end.

await_join(Server) ->
    receive {joined, Server} -> {ok, nil}
    after 1000 -> {error, <<"default receiver did not join">>}
    end.

await_closed(Server) ->
    Server ! check_closed,
    receive {closed, Server, Result} -> Result
    after 1500 -> {error, <<"default transport socket did not close">>}
    end.

serve(Listener, Parent, Ready, Connected) ->
    {ok, Socket} = gen_tcp:accept(Listener),
    try
        ok = inet:setopts(Socket, [{packet, http_bin}]),
        {ok, {http_request, 'GET', _, _}} = gen_tcp:recv(Socket, 0, 1000),
        Key = headers(Socket, undefined),
        Accept = base64:encode(crypto:hash(sha, <<Key/binary,
            "258EAFA5-E914-47DA-95CA-C5AB0DC85B11">>)),
        ok = gen_tcp:send(Socket, [
            <<"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n",
              "Connection: Upgrade\r\nSec-WebSocket-Accept: ">>,
            Accept, <<"\r\n\r\n">>]),
        ok = inet:setopts(Socket, [{packet, raw}]),
        {ok, _Join} = receive_frame(Socket),
        Parent ! {joined, self()},
        case Ready of
            true ->
                send_frame(Socket,
                    <<"[\"1\",\"1\",\"document:default:summary\",\"phx_reply\",",
                      "{\"status\":\"ok\",\"response\":{}}]">>),
                {ok, _Connect} = receive_frame(Socket),
                send_frame(Socket,
                    <<"[\"1\",\"2\",\"document:default:summary\",",
                      "\"connect_document_success\",", Connected/binary, "]">>);
            false -> ok
        end,
        receive check_closed ->
            Parent ! {closed, self(), consume_close(Socket)}
        end
    after gen_tcp:close(Socket)
    end.

headers(Socket, Key) ->
    case gen_tcp:recv(Socket, 0, 1000) of
        {ok, {http_header, _, Name, _, Value}} ->
            Next = case string:lowercase(binary_to_list(
                case Name of
                    Atom when is_atom(Atom) -> atom_to_binary(Atom, utf8);
                    Bin -> Bin
                end)) of
                "sec-websocket-key" -> Value;
                _ -> Key
            end,
            headers(Socket, Next);
        {ok, http_eoh} -> Key
    end.

receive_frame(Socket) ->
    case gen_tcp:recv(Socket, 2, 1000) of
        {ok, <<_Fin:1, _Rsv:3, _Op:4, Masked:1, Short:7>>} ->
            Length = case Short of
                126 -> {ok, <<N:16>>} = gen_tcp:recv(Socket, 2, 1000), N;
                127 -> {ok, <<N:64>>} = gen_tcp:recv(Socket, 8, 1000), N;
                _ -> Short
            end,
            case Masked of
                1 -> {ok, _Mask} = gen_tcp:recv(Socket, 4, 1000);
                0 -> ok
            end,
            case Length of
                0 -> {ok, <<>>};
                _ -> gen_tcp:recv(Socket, Length, 1000)
            end;
        Other -> Other
    end.

send_frame(Socket, Body) ->
    Length = byte_size(Body),
    Header = case Length of
        N when N < 126 -> <<16#81, N>>;
        N -> <<16#81, 126, N:16>>
    end,
    ok = gen_tcp:send(Socket, [Header, Body]).

consume_close(Socket) ->
    case receive_frame(Socket) of
        {error, closed} -> {ok, nil};
        {ok, _} ->
            % A close frame alone is not socket or receiver teardown.
            consume_close(Socket);
        Other -> {error, iolist_to_binary(io_lib:format("~tp", [Other]))}
    end.
