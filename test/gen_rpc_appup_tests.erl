%%% -*- mode: erlang;coding:utf-8;tab-width:4;c-basic-offset:4;indent-tabs-mode:()-*-
%%% ex: set ft=erlang fenc=utf-8 sts=4 ts=4 sw=4 et:
%%%
%%% Copyright (c) 2026 EMQ Technologies Co., Ltd. All Rights Reserved.
%%%

-module(gen_rpc_appup_tests).

-include_lib("eunit/include/eunit.hrl").

appup_reloads_changed_modules_test() ->
    TargetVsn = "3.0.7",
    {ok, {TargetVsn, Up, Down}} = file:script("src/gen_rpc.appup.src", [{'VSN', TargetVsn}]),
    lists:foreach(
      fun(Blocks) ->
              ?assertEqual(["3.0.6", "3.0.5", "3.0.4", "3.0.3", <<"3.0.[1-2]">>, <<".*">>],
                           [Vsn || {Vsn, _} <- Blocks]),
              lists:foreach(fun({Vsn, Actions}) -> assert_block(Vsn, Actions) end, Blocks)
      end, [Up, Down]).

assert_block(<<".*">>, Actions) ->
    ?assertEqual([{restart_application, gen_rpc}], Actions);
assert_block("3.0.6", Actions) ->
    ?assertEqual([load_module(gen_rpc_dispatcher), load_client([]) | load_transport()], Actions);
assert_block(Vsn, Actions) ->
    %% Older clients must load the keepalive helper before migrating their callback.
    Required = [load_module(gen_rpc_keepalive), load_module(gen_rpc_dispatcher),
                load_client([gen_rpc_keepalive]), load_module(gen_rpc) | load_transport()],
    ?assertEqual([], Required -- Actions, Vsn).

load_transport() ->
    [load_module(gen_rpc_auth), load_module(gen_rpc_driver),
     load_module(gen_rpc_driver_ssl), load_module(gen_rpc_driver_tcp)].

load_client(Deps) ->
    {load_module, gen_rpc_client, brutal_purge, soft_purge, Deps ++ [gen_rpc_dispatcher]}.

load_module(Module) ->
    {load_module, Module, brutal_purge, soft_purge, []}.
