-module(summary_storage_test).
-export([with_storage/1, with_held_storage/1, await_held/1, release/2,
         await_closed/1, with_failure_log/1, await_failure_log/0, log/2,
         late_completion/3]).

late_completion(Subject, Generation, Attempt) ->
    'gleam@erlang@process':send(Subject,
        {summary_stored, Generation, Attempt, {ok, <<"retired-tree">>}}).

with_failure_log(Work) ->
    Name = watershed_issue29_summary_log,
    ok = logger:add_handler(Name, ?MODULE, #{config => #{owner => self()}}),
    try Work()
    after logger:remove_handler(Name)
    end.

log(#{msg := {"Watershed summary upload failed: ~ts", [Reason]}},
    #{config := #{owner := Owner}}) ->
    Owner ! {summary_upload_failed, Reason},
    ok;
log(_, _) -> ok.

await_failure_log() ->
    receive {summary_upload_failed, Reason} -> {ok, Reason}
    after 1000 -> {error, <<"automatic upload failure was not reported">>}
    end.

with_held_storage(Work) ->
    {ok, Listener} = gen_tcp:listen(0, [binary, {active, false}, {reuseaddr, true},
                                      {ip, {127, 0, 0, 1}}]),
    {ok, {_, Port}} = inet:sockname(Listener),
    Parent = self(),
    Server = spawn_link(fun() -> accept_held(Listener, Parent) end),
    try Work(Port, Server)
    after
        unlink(Server),
        Monitor = monitor(process, Server),
        gen_tcp:close(Listener),
        exit(Server, shutdown),
        receive {'DOWN', Monitor, process, Server, _} -> ok
        after 1000 -> error(summary_storage_did_not_stop)
        end
    end.

await_held(Server) ->
    receive {storage_held, Server} -> {ok, nil}
    after 1000 -> {error, <<"storage request was not held">>}
    end.

release(Server, Status) -> Server ! {release, Status}, nil.

await_closed(Server) ->
    Server ! check_closed,
    receive {storage_closed, Server, Result} -> Result
    after 1000 -> {error, <<"storage socket did not close">>}
    end.

accept_held(Listener, Parent) ->
    {ok, Socket} = gen_tcp:accept(Listener),
    try
        ok = inet:setopts(Socket, [{packet, http_bin}]),
        {ok, {http_request, 'POST', {abs_path, _}, _}} =
            gen_tcp:recv(Socket, 0, 1000),
        Length = headers(Socket, 0),
        ok = inet:setopts(Socket, [{packet, raw}]),
        {ok, _} = gen_tcp:recv(Socket, Length, 1000),
        Parent ! {storage_held, self()},
        receive
            {release, Status} ->
                Body = <<"{\"sha\":\"tree\"}">>,
                ok = gen_tcp:send(Socket, [
                    <<"HTTP/1.1 ">>, integer_to_binary(Status),
                    <<" Response\r\nContent-Type: application/json\r\n",
                      "Connection: close\r\nContent-Length: ">>,
                    integer_to_binary(byte_size(Body)), <<"\r\n\r\n">>, Body
                ]);
            check_closed ->
                Result = case gen_tcp:recv(Socket, 0, 500) of
                    {error, closed} -> {ok, nil};
                    Other -> {error, iolist_to_binary(io_lib:format("~tp", [Other]))}
                end,
                Parent ! {storage_closed, self(), Result}
        end
    after gen_tcp:close(Socket)
    end,
    accept(Listener).

with_storage(Work) ->
    {ok, Listener} = gen_tcp:listen(0, [binary, {active, false}, {reuseaddr, true},
                                      {ip, {127, 0, 0, 1}}]),
    {ok, {_, Port}} = inet:sockname(Listener),
    Server = spawn_link(fun() -> accept(Listener) end),
    try Work(Port)
    after
        unlink(Server),
        Monitor = monitor(process, Server),
        gen_tcp:close(Listener),
        exit(Server, shutdown),
        receive {'DOWN', Monitor, process, Server, _} -> ok
        after 1000 -> error(summary_storage_did_not_stop)
        end
    end.

accept(Listener) ->
    case gen_tcp:accept(Listener) of
        {ok, Socket} ->
            try
                ok = inet:setopts(Socket, [{packet, http_bin}]),
                {ok, {http_request, 'POST', {abs_path, Path}, _}} =
                    gen_tcp:recv(Socket, 0, 1000),
                true = Path =:= <<"/repos/default/git/blobs">> orelse
                       Path =:= <<"/repos/default/git/trees">>,
                Length = headers(Socket, 0),
                ok = inet:setopts(Socket, [{packet, raw}]),
                {ok, _Body} = gen_tcp:recv(Socket, Length, 1000),
                Body = <<"{\"sha\":\"tree\"}">>,
                ok = gen_tcp:send(Socket, [
                    <<"HTTP/1.1 201 Created\r\nContent-Type: application/json\r\n",
                      "Connection: close\r\nContent-Length: ">>,
                    integer_to_binary(byte_size(Body)), <<"\r\n\r\n">>, Body
                ])
            after gen_tcp:close(Socket)
            end,
            accept(Listener);
        {error, closed} -> ok
    end.

headers(Socket, Length) ->
    case gen_tcp:recv(Socket, 0, 1000) of
        {ok, {http_header, _, 'Content-Length', _, Value}} ->
            headers(Socket, binary_to_integer(Value));
        {ok, {http_header, _, _, _, _}} -> headers(Socket, Length);
        {ok, http_eoh} -> Length
    end.
