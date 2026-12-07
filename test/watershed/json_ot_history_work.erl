-module(json_ot_history_work).
-export([measure/2]).

measure(Size, Run) ->
    {module, 'watershed@json_ot_kernel'} =
        code:ensure_loaded('watershed@json_ot_kernel'),
    {module, 'watershed@json_ot'} = code:ensure_loaded('watershed@json_ot'),
    {module, 'gleam@list'} = code:ensure_loaded('gleam@list'),
    Functions = [
        {'gleam@list', take, 2},
        {'watershed@json_ot_kernel', mask_history_path, 2},
        {'watershed@json_ot', preimages_equal, 2},
        {'gleam@list', find_map, 2},
        {'gleam@list', filter_loop, 3}
    ],
    try
        lists:foreach(
            fun(Function) ->
                case erlang:trace_pattern(Function, true, [local, call_count]) of
                    1 -> ok;
                    Matched ->
                        erlang:error({missing_trace_function, Function, Matched})
                end
            end,
            Functions
        ),
        Result = Run(),
        [Paths, Masks, Preimages, Lookups, Filters] = [
            begin
                {call_count, Count} = erlang:trace_info(Function, call_count),
                Count
            end
            || Function <- Functions
        ],
        io:format(
            standard_error,
            "history_work size=~p prefix_take_calls=~p mask_visits=~p "
            "preimage_checks=~p lookup_visits=~p filter_visits=~p~n",
            [Size, Paths, Masks, Preimages, Lookups, Filters]
        ),
        {Result, Paths, Masks, Preimages, Lookups, Filters}
    after
        lists:foreach(
            fun(Function) ->
                erlang:trace_pattern(Function, false, [local, call_count])
            end,
            Functions
        )
    end.
