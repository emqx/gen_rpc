%%% -*-mode:erlang;coding:utf-8;tab-width:4;c-basic-offset:4;indent-tabs-mode:()-*-
%%% ex: set ft=erlang fenc=utf-8 sts=4 ts=4 sw=4 et:
%%%
%%% Copyright 2015 Panagiotis Papadomitsos. All Rights Reserved.
%%%
%%% Dispatcher is a serialization trick to prevent starting up
%%% multiple children for one connection

-module(gen_rpc_dispatcher).

%%% Behaviour
-behaviour(gen_server).

-include("logger.hrl").
-include_lib("snabbkaffe/include/trace.hrl").
%%% Include this library's name macro
-include("app.hrl").
%%% Include helpful guard macros
-include("guards.hrl").
%%% Include helpful guard macros
-include("types.hrl").

%%% Supervisor functions
-export([start_link/0, stop/0]).

%%% Server functions
-export([start_client/1]).

%%% Behaviour callbacks
-export([init/1, handle_call/3, handle_cast/2,
        handle_info/2, terminate/2, code_change/3]).

%%% ===================================================
%%% Public API
%%% ===================================================
-spec start_link() -> gen_server:startlink_ret().
start_link() ->
    gen_server:start_link({local,?MODULE}, ?MODULE, [], []).

-spec stop() -> ok.
stop() ->
    gen_server:stop(?MODULE, normal, infinity).

-spec start_client(node_or_tuple()) -> {ok, pid()} | {error, any()}.
start_client(NodeOrTuple) when ?is_node_or_tuple(NodeOrTuple) ->
    gen_server:call(?MODULE, {start_client,NodeOrTuple}, infinity).

%%% ===================================================
%%% Behaviour callbacks
%%% ===================================================
init([]) ->
    ?tp(info, gen_rpc_dispatcher_start, #{}),
    {ok, undefined}.

handle_call({start_client, NodeOrTuple}, _Caller, undefined) ->
    PidName = {client, NodeOrTuple},
    Reply = case gen_rpc_registry:whereis_name(PidName) of
        undefined ->
            start_client_once(NodeOrTuple);
        Pid ->
            ?tp(debug, gen_rpc_client_already_stated, #{target => NodeOrTuple}),
            {ok, Pid}
    end,
    {reply, Reply, undefined};

%% Catch-all for calls - die if we get a message we don't expect
handle_call(Msg, _Caller, undefined) ->
    ?log(error, "event=uknown_call_received message=\"~p\" action=stopping", [Msg]),
    {stop, {unknown_call, Msg}, undefined}.

%% Catch-all for casts - die if we get a message we don't expect
handle_cast(Msg, undefined) ->
    ?log(error, "event=uknown_cast_received message=\"~p\" action=stopping", [Msg]),
    {stop, {unknown_cast, Msg}, undefined}.

handle_info({forget_failure, Dest}, State) ->
    erase({start_failure, Dest}),
    {noreply, State};

%% Catch-all for info - our protocol is strict so die!
handle_info(Msg, undefined) ->
    ?log(error, "event=uknown_message_received message=\"~p\" action=stopping", [Msg]),
    {stop, {unknown_info, Msg}, undefined}.

code_change(_OldVersion, undefined, _Extra) ->
    {ok, undefined}.

terminate(_Reason, undefined) ->
    ok.

start_client_once(Dest) ->
    case get({start_failure, Dest}) of
        undefined ->
            ?tp(debug, gen_rpc_start_client, #{target => Dest}),
            case gen_rpc_client_sup:start_child(Dest) of
                {error, _} = Error -> handle_start_error(Dest, Error);
                Started -> Started
            end;
        Error -> Error
    end.

handle_start_error(Dest, Error) ->
    case gen_rpc_registry:whereis_name({client, Dest}) of
        undefined ->
            %% Only requests already ahead of this marker share the failure.
            put({start_failure, Dest}, Error),
            self() ! {forget_failure, Dest},
            Error;
        Pid ->
            {ok, Pid}
    end.
