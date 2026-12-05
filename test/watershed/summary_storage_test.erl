-module(summary_storage_test).
-export([with_storage/1]).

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
