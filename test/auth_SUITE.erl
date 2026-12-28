%%--------------------------------------------------------------------
%% Copyright (c) 2022-2023 EMQ Technologies Co., Ltd. All Rights Reserved.
%%
%% Licensed under the Apache License, Version 2.0 (the "License");
%% you may not use this file except in compliance with the License.
%% You may obtain a copy of the License at
%%
%%     http://www.apache.org/licenses/LICENSE-2.0
%%
%% Unless required by applicable law or agreed to in writing, software
%% distributed under the License is distributed on an "AS IS" BASIS,
%% WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
%% See the License for the specific language governing permissions and
%% limitations under the License.
%%--------------------------------------------------------------------

-module(auth_SUITE).

%%% CT Macros
-include_lib("test/include/ct.hrl").
-include_lib("snabbkaffe/include/snabbkaffe.hrl").
-include_lib("stdlib/include/assert.hrl").

%%% No need to export anything, everything is automatically exported
%%% as part of the test profile

%%% ===================================================
%%% CT callback functions
%%% ===================================================
all() ->
    [{group, tcp}, {group, ssl}].

suite() ->
    [{timetrap, {minutes, 1}}].

old_tags() ->
    ['2.8.1', '3.0.0', '3.1.0'].

groups() ->
    {Compat, Regular} =
        lists:foldl(
          fun({Fun, _Arity}, {Comp, Reg}) ->
                  case atom_to_list(Fun) of
                      "t_compat_" ++ _ -> {[Fun|Comp], Reg};
                      "t_"        ++ _ -> {Comp, [Fun|Reg]};
                      _                -> {Comp, Reg}
                  end
          end,
          {[], []},
          ?MODULE:module_info(exports)),
    CompatGroups = [{OldTag, [], Compat} || OldTag <- old_tags()],
    SSL = [handshake_in_acceptor, handshake_timeout, retry_accept, closed_listener],
    [{tcp, [], Regular ++ CompatGroups}, {ssl, [], SSL ++ Regular ++ CompatGroups}].

init_per_suite(Config) ->
    Config.

end_per_suite(Config) ->
    Config.

init_per_group(Group, Config) when Group =:= tcp; Group =:= ssl ->
    % Our group name is the name of the driver
    Driver = Group,
    %% Starting Distributed Erlang on local node
    {ok, _Pid} = gen_rpc_test_helper:start_distribution(?MASTER),
    %% Save the driver in the state
    gen_rpc_test_helper:store_driver_in_config(Driver, Config);
init_per_group(CompatGroupTag, Config) ->
    %% Build old versions of gen_rpc to test backward/forward compatibility:
    Dir = build_old_rel(CompatGroupTag, Config),
    [{old_rel_dir, Dir}, {old_tag, CompatGroupTag} | Config].

end_per_group(_Driver, Config) ->
    Config.

init_per_testcase(Testcase, Config) ->
    snabbkaffe:fix_ct_logging(),
    logger:notice("Running ~p", [Testcase]),
    application:load(?APP),
    PrevEnv = application:get_all_env(?APP),
    %% Save environment variables, so they can be restored later:
    [{prev_env, PrevEnv}|Config].

end_per_testcase(_Testcase, Config) ->
    %% Restore environment variables:
    ok = gen_rpc_test_helper:stop_slave(),
    ok = application:stop(?APP),
    snabbkaffe:stop(),
    meck:unload(),
    %% Reset application env:
    OldEnv = proplists:get_value(prev_env, Config),
    lists:foreach(fun({K, V}) -> application:set_env(?APP, K, V) end, OldEnv),
    NewKeys = proplists:get_keys(application:get_all_env(?APP)) --
         proplists:get_keys(OldEnv),
    lists:foreach(fun(K) -> application:unset_env(?APP, K) end, NewKeys),
    ok.

%%% ===================================================
%%% Test cases
%%% ===================================================
%% Test main functions

%% Hold one handshake at the SSL boundary while a second RPC completes.
handshake_in_acceptor(_Config) ->
    Test = self(),
    meck:new(ssl, [passthrough]),
    meck:expect(ssl, handshake, 2,
        meck:seq([
            meck:exec(fun(_Socket, Timeout) ->
                Test ! {handshake, self(), Timeout},
                receive finish -> {error, timeout} end
            end),
            meck:passthrough()
        ])),
    ok = gen_rpc_test_helper:start_master(ssl),
    ok = gen_rpc_test_helper:start_slave(ssl),
    ok = application:set_env(?APP, connect_timeout, 10000),
    Timeout = 2000,
    ok = application:set_env(?APP, authentication_timeout, Timeout),
    Server = whereis(gen_rpc_server_ssl),
    spawn_link(fun() ->
        Test ! {connect, gen_rpc_driver_ssl:connect(?MASTER, ?MASTER_PORT)}
    end),
    receive
        {handshake, Acceptor, Timeout} ->
            Ref = monitor(process, Acceptor),
            try
                ?assertNotEqual(Server, Acceptor),
                ?assertEqual(?MASTER, rpc:call(?SLAVE, gen_rpc, call, [?MASTER, erlang, node, []]))
            after
                Acceptor ! finish
            end,
            receive {'DOWN', Ref, process, Acceptor, Reason} -> ?assertEqual(normal, Reason) end
    after 2000 ->
        ct:fail(missing_acceptor_handshake)
    end,
    receive {connect, Result} -> ?assertEqual({error, {badtcp, closed}}, Result) end,
    ?assertEqual(Server, whereis(gen_rpc_server_ssl)).

%% Exercise the deadline on a private pair of sockets.
handshake_timeout(_Config) ->
    ok = gen_rpc_test_helper:start_master(ssl),
    ok = application:set_env(?APP, authentication_timeout, 100),
    {ok, Listen} = raw_listen(ssl, 0),
    {ok, {_, Port}} = ssl:sockname(Listen),
    {ok, Client} = raw_connect(tcp, Port),
    try
        {ok, Socket} = ssl:transport_accept(Listen, 1000),
        {ok, Peer} = ssl:peername(Socket),
        {ok, Acceptor} = gen_rpc_acceptor_sup:start_child(ssl, Peer),
        Ref = monitor(process, Acceptor),
        ok = ssl:controlling_process(Socket, Acceptor),
        ok = gen_rpc_acceptor:accept_socket(Acceptor, Socket),
        ?assertEqual({error, closed}, gen_tcp:recv(Client, 0, 2000)),
        receive {'DOWN', Ref, process, Acceptor, Reason} -> ?assertEqual(normal, Reason) end
    after
        gen_tcp:close(Client),
        ssl:close(Listen)
    end.

retry_accept(_Config) ->
    Test = self(),
    meck:new(ssl, [passthrough]),
    meck:expect(ssl, transport_accept, 2,
        meck:seq([
            meck:raise(error, unexpected_transport_error),
            meck:exec(fun(_, _) ->
                Test ! {accept, self()},
                {error, econnaborted}
            end),
            meck:val({error, closed}),
            meck:val({error, emfile}),
            meck:passthrough()
        ])),
    ?assertEqual({error, transport_accept}, gen_rpc_driver_ssl:transport_accept(mock_socket)),
    ok = gen_rpc_test_helper:start_master(ssl),
    ok = gen_rpc_test_helper:start_slave(ssl),
    receive
        {accept, Server} ->
            ?assertEqual(?MASTER, rpc:call(?SLAVE, gen_rpc, call, [?MASTER, erlang, node, []])),
            ?assertEqual(Server, whereis(gen_rpc_server_ssl))
    end.

closed_listener(_Config) ->
    Test = self(),
    meck:new(ssl, [passthrough]),
    meck:expect(ssl, transport_accept, 2,
        meck:seq([
            meck:exec(fun(ListenSocket, Timeout) ->
                Test ! {accept, self()},
                ok = ssl:close(ListenSocket),
                meck:passthrough([ListenSocket, Timeout])
            end),
            meck:passthrough()
        ])),
    ok = gen_rpc_test_helper:start_master(ssl),
    ok = gen_rpc_test_helper:start_slave(ssl),
    receive
        {accept, OldServer} ->
            ?assertEqual(?MASTER, rpc:call(?SLAVE, gen_rpc, call, [?MASTER, erlang, node, []])),
            ?assertNotEqual(OldServer, whereis(gen_rpc_server_ssl))
    end.

t_client_connect_check(Config) ->
    Driver = gen_rpc_test_helper:get_driver_from_config(Config),
    ok = gen_rpc_test_helper:start_master(Driver),
    %% Use a separate control channel so the peer can run without a dist connection.
    [Name, Host] = string:split(atom_to_list(?SLAVE), "@"),
    Opts = #{name => Name, host => Host, longnames => true, connection => standard_io},
    {ok, Peer, ?SLAVE} = peer:start_link(Opts),
    try
        ok = peer:call(Peer, code, add_pathsz, [code:get_path()]),
        ok = peer:call(Peer, gen_rpc_test_helper, set_application_environment, [?SLAVE]),
        ok = peer:call(Peer, gen_rpc_test_helper, set_driver_configuration, [Driver, ?SLAVE]),
        {ok, _} = peer:call(Peer, application, ensure_all_started, [?APP]),
        ?assertNot(lists:member(?SLAVE, nodes(connected))),
        ?assertEqual(?SLAVE, gen_rpc:call({?SLAVE, direct}, erlang, node, [])),
        ok = application:unset_env(?APP, client_connect_check),
        ?assertEqual(?SLAVE, gen_rpc:call({?SLAVE, unset}, erlang, node, [])),
        %% A callback can allow direct connections without distribution.
        Test = self(),
        Allow = fun(Node) -> Test ! {checked, self(), Node}, Node =:= ?SLAVE end,
        ok = application:set_env(?APP, client_connect_check, Allow),
        ?assertEqual(?SLAVE, gen_rpc:call({?SLAVE, allowed}, erlang, node, [])),
        Client = gen_rpc_client:where_is({?SLAVE, allowed}),
        ?assertEqual({ok, Client}, gen_rpc_client_sup:start_child({?SLAVE, allowed})),
        receive {checked, Client, ?SLAVE} -> ok after 1000 -> ct:fail(check_not_called) end,
        %% Changing the policy does not recheck an existing client.
        ok = application:set_env(?APP, client_connect_check, fun ?MODULE:allow_visible/1),
        ?assertEqual(?SLAVE, gen_rpc:call({?SLAVE, allowed}, erlang, node, [])),
        receive {checked, _, _} -> ct:fail(repeated_check) after 0 -> ok end,
        ?assertEqual({badrpc, connect_not_allowed}, gen_rpc:call(?SLAVE, erlang, node, [])),
        ?assertEqual(true, gen_rpc:ordered_cast({?SLAVE, cast}, erlang, node, [])),
        ?assertEqual(undefined, gen_rpc_client:where_is({?SLAVE, cast})),
        ?assertNot(lists:member(?SLAVE, nodes(connected))),
        true = net_kernel:hidden_connect_node(?SLAVE),
        Ref = gen_rpc:async_call({?SLAVE, key}, erlang, node, []),
        ?assertEqual({badrpc, connect_not_allowed}, gen_rpc:yield(Ref)),
        true = erlang:disconnect_node(?SLAVE),
        true = net_kernel:connect_node(?SLAVE),
        ?assertEqual(?SLAVE, gen_rpc:call({?SLAVE, key}, erlang, node, [])),
        %% A synchronous call to self would skip the client entirely.
        ?assertEqual(?MASTER, gen_rpc:yield(gen_rpc:async_call(?MASTER, erlang, node, []))),
        %% Lose distribution during client configuration, before the socket opens.
        ok = application:set_env(?APP, client_config_per_node, {external, ?MODULE}),
        ?assertEqual({badrpc, connect_not_allowed}, gen_rpc:call(?SLAVE, erlang, node, [])),
        ?assertNot(lists:member(?SLAVE, nodes(connected)))
    after
        peer:stop(Peer)
    end.

allow_visible(Node) ->
    Node =:= node() orelse lists:member(Node, erlang:nodes()).

t_client_connect_check_rejected(Config) ->
    Driver = gen_rpc_test_helper:get_driver_from_config(Config),
    ok = gen_rpc_test_helper:start_master(Driver),
    {DriverMod, _, _} = gen_rpc_helper:get_client_driver_options(Driver),
    meck:new(DriverMod, [passthrough]),
    Checks = [
        fun(_) -> false end,
        fun(_) -> ok end,
        fun(_) -> throw(true) end,
        fun(_) -> exit(true) end,
        fun(_) -> error(bad_check) end,
        fun ?MODULE:missing_callback/1,
        {erlang, is_atom},
        fun() -> true end,
        malformed
    ],
    lists:foreach(fun(Check) ->
        ok = application:set_env(?APP, client_connect_check, Check),
        ?assertEqual({badrpc, connect_not_allowed}, gen_rpc:call(?SLAVE, erlang, node, []))
    end, Checks),
    ok = application:set_env(?APP, client_connect_check, fun(_) -> false end),
    Ref = gen_rpc:async_call(?MASTER, erlang, node, []),
    ?assertEqual({badrpc, connect_not_allowed}, gen_rpc:yield(Ref)),
    ?assertNot(meck:called(DriverMod, connect, '_')).

get_config(?SLAVE) ->
    true = erlang:disconnect_node(?SLAVE),
    {application:get_env(?APP, default_client_driver, tcp), ?SLAVE_PORT}.

%% Check normal flow:
t_challenge_response_ok(Config) ->
    Driver = gen_rpc_test_helper:get_driver_from_config(Config),
    ?check_trace(
       #{timetrap => 5000},
       begin
           ok = gen_rpc_test_helper:start_master(Driver),
           ok = gen_rpc_test_helper:start_slave(Driver),
           ?assertMatch(?SLAVE, gen_rpc:call(?SLAVE, erlang, node, [])),
           ?assertMatch(?SLAVE, gen_rpc:call({?SLAVE, destination}, erlang, node, []))
       end,
       fun(Trace) ->
               ?assertMatch([], ?of_kind(gen_rpc_insecure_fallback, Trace)),
               Stages = ?of_kind(gen_rpc_authentication_stage, Trace),
               ?assertMatch([1, 2, 3, 4, 1, 2, 3, 4], ?projection(stage, Stages))
       end).

%% In this testcase we don't test auth, but the rest of the gen_rpc library.
%%
%% We mock authentication to always fail and verify that it prevents access.
t_auth_server_fail(Config) ->
    Driver = gen_rpc_test_helper:get_driver_from_config(Config),
    ?check_trace(
       #{timetrap => 5000},
       begin
           meck:new(gen_rpc_auth, [passthrough]),
           meck:expect(gen_rpc_auth, connect_with_auth,
                       fun(_Driver, _Node, _Port) ->
                               {error, {badrpc, invalid_cookie}}
                       end),
           ok = gen_rpc_test_helper:start_master(Driver),
           ok = gen_rpc_test_helper:start_slave(Driver),
           ?assert(
               begin
                   Res = gen_rpc:call(?SLAVE, ?MODULE, canary, []),
                   Res =:= {badrpc, invalid_cookie} orelse match_unknown_call_error(Res)
               end
           )
       end,
       [ fun ?MODULE:prop_canary/1
       , fun ?MODULE:prop_client_authentication_failed_trace/1
       ]).

%% In this testcase we don't test auth, but the rest of the gen_rpc library.
%%
%% We mock authentication to always fail and verify that it prevents access.
t_auth_client_fail(Config) ->
    Driver = gen_rpc_test_helper:get_driver_from_config(Config),
    ?check_trace(
       #{timetrap => 5000},
       begin
           meck:new(gen_rpc_auth, [passthrough]),
           meck:expect(gen_rpc_auth, authenticate_client,
                       fun(_Driver, _Socket, _Peer) ->
                               {error, {badrpc, invalid_cookie}}
                       end),
           ok = gen_rpc_test_helper:start_master(Driver),
           ok = gen_rpc_test_helper:start_slave(Driver),
           Node = node(),
           ?assertNotMatch(canary_is_dead,
                           erpc:call(?SLAVE, gen_rpc, call, [Node, ?MODULE, canary, []]))
       end,
       [ fun ?MODULE:prop_canary/1
       ]).

%% The client has invalid cookie:
t_challenge_response_invalid_cookie_client(Config) ->
    Driver = gen_rpc_test_helper:get_driver_from_config(Config),
    ?check_trace(
       #{timetrap => 5000},
       try
           application:set_env(?APP, secret_cookie, <<"wrong">>),
           ok = gen_rpc_test_helper:start_master(Driver),
           ok = gen_rpc_test_helper:start_slave(Driver),
           ?assertMatch({badrpc, invalid_cookie}, gen_rpc:call(?SLAVE, ?MODULE, canary, []))
       after
           application:unset_env(?APP, secret_cookie)
       end,
       [ fun ?MODULE:prop_canary/1
       , fun ?MODULE:prop_no_fallback/1
       ]).

%% The server has invalid cookie:
t_challenge_response_invalid_cookie_server(Config) ->
    Driver = gen_rpc_test_helper:get_driver_from_config(Config),
    ?check_trace(
       #{timetrap => 5000},
       begin
           ok = gen_rpc_test_helper:start_master(Driver),
           ok = gen_rpc_test_helper:start_slave(Driver),
           erpc:call(?SLAVE, application, set_env, [?APP, secret_cookie, <<"wrong">>]),
           ?assertMatch({badrpc, invalid_cookie},
                        gen_rpc:call(?SLAVE, ?MODULE, canary, []))
       end,
       [ fun ?MODULE:prop_canary/1
       , fun ?MODULE:prop_no_fallback/1
       ]).

%% Invalid client port mapping configuration that points to the wrong node:
t_cr_invalid_server(Config) ->
    application:set_env(?APP, port_discovery, manual),
    Driver = gen_rpc_test_helper:get_driver_from_config(Config),
    ?check_trace(
       #{timetrap => 5000},
       begin
           ok = gen_rpc_test_helper:start_master(Driver),
           ok = gen_rpc_test_helper:start_slave(Driver),
           ?assertMatch({badrpc, badnode},
                        gen_rpc:call(?BAD_NODE, ?MODULE, canary, [])),
           %% Check with destination:
           ?assertMatch({badrpc, badnode},
                        gen_rpc:call({?BAD_NODE, foo}, ?MODULE, canary, []))
       end,
       [ fun ?MODULE:prop_canary/1
       , fun ?MODULE:prop_no_fallback/1
       ]).

%% Regression test for the removed insecure auth fallback: the peer
%% closes the connection during challenge-response.  Before 4.0.0 this
%% made the client (with `insecure_auth_fallback_allowed' set) open a
%% second connection and send the raw cookie.  Capture every byte the
%% client sends and assert the cookie is never transmitted.
t_no_cookie_on_wire_peer_closes(Config) ->
    no_cookie_on_wire(Config, close_on_challenge, {badrpc, {badtcp, closed}}).

%% Regression test for the removed insecure auth fallback: the peer
%% rejects challenge-response with a bad response (the other condition
%% that used to trigger the fallback).  Capture every byte the client
%% sends and assert the cookie is never transmitted.
t_no_cookie_on_wire_peer_rejects(Config) ->
    no_cookie_on_wire(Config, reject_challenge, {badrpc, invalid_cookie}).

no_cookie_on_wire(Config, Mode, ExpectedResult) ->
    Driver = gen_rpc_test_helper:get_driver_from_config(Config),
    Cookie = <<"super_secret_cookie_must_not_leak">>,
    ?check_trace(
       #{timetrap => 5000},
       begin
           ok = gen_rpc_test_helper:start_master(Driver),
           ok = application:set_env(?APP, secret_cookie, Cookie),
           {FakePeer, Port} = start_fake_peer(Driver, Mode),
           %% Point the client configuration for ?SLAVE at the fake peer:
           ok = application:set_env(?APP, client_config_per_node,
                                    {internal, #{?SLAVE => Port}}),
           Result = gen_rpc:call(?SLAVE, ?MODULE, canary, []),
           {Connections, Packets} = stop_fake_peer(FakePeer),
           %% The core property: no captured byte sequence contains
           %% the cookie:
           lists:foreach(
             fun(Packet) ->
                     ?assertEqual(nomatch, binary:match(Packet, Cookie), Packet)
             end,
             Packets),
           %% The call failed.  The client process may stop before the
           %% caller's request reaches it; the error is then wrapped
           %% in unknown_error:
           ?assert(Result =:= ExpectedResult orelse match_unknown_call_error(Result),
                   {unexpected_result, Result}),
           %% The client must not open a second connection to retry
           %% with a downgraded protocol:
           ?assertEqual(1, Connections),
           %% The only packet the client sends is the CR challenge:
           ?assertMatch([_], Packets),
           [ChallengePacket] = Packets,
           ?assertMatch({gen_rpc_authenticate_c, _},
                        binary_to_term(ChallengePacket))
       end,
       [ fun ?MODULE:prop_canary/1
       , fun ?MODULE:prop_no_fallback/1
       ]).

%% An unauthenticated peer announces a frame larger than the authentication
%% limit. The acceptor drops the connection without waiting for the body.
t_auth_packet_size_acceptor(Config) ->
    Driver = gen_rpc_test_helper:get_driver_from_config(Config),
    ?check_trace(
       #{timetrap => 10000},
       begin
           ok = gen_rpc_test_helper:start_master(Driver),
           {ok, Socket} = raw_connect(Driver, ?MASTER_PORT),
           ?assertMatch(
              {ok, {ok, _}},
              ?wait_async_action(
                 raw_send(Driver, Socket, oversized_frame_header()),
                 #{?snk_kind := gen_rpc_client_auth_timeout},
                 3000)),
           ?assertMatch({error, Reason} when Reason =/= timeout,
                        raw_recv(Driver, Socket, 3000))
       end,
       fun(Trace) ->
               ?assertMatch([_], ?of_kind(gen_rpc_client_auth_timeout, Trace)),
               [#{error := Error}] = ?of_kind(gen_rpc_client_auth_timeout, Trace),
               ?assert(is_packet_size_error(Error), Error)
       end).

%% A responder announces a frame larger than the authentication limit in reply
%% to the dialer's challenge. The dialer gives up without waiting for the body.
t_auth_packet_size_dialer(Config) ->
    Driver = gen_rpc_test_helper:get_driver_from_config(Config),
    ?check_trace(
       #{timetrap => 10000},
       begin
           ok = gen_rpc_test_helper:start_master(Driver),
           {ok, ListenSocket} = raw_listen(Driver, ?SLAVE_PORT),
           try
               _ = spawn_link(fun() -> oversized_responder(Driver, ListenSocket) end),
               ?assertMatch({badrpc, _}, gen_rpc:call(?SLAVE, ?MODULE, canary, []))
           after
               raw_close(Driver, ListenSocket)
           end
       end,
       fun(Trace) ->
               ?assertMatch([_ | _], ?of_kind(gen_rpc_authentication_badtcp, Trace)),
               [#{action := Action, reason := Reason} | _] =
                   ?of_kind(gen_rpc_authentication_badtcp, Trace),
               ?assertEqual(recv, Action),
               ?assert(is_packet_size_error(Reason), Reason)
       end).

%% Once the peer is authenticated the limit no longer applies: requests and
%% replies larger than the authentication limit pass in both directions.
t_large_payload_after_auth(Config) ->
    Driver = gen_rpc_test_helper:get_driver_from_config(Config),
    Size = 2 * 1024 * 1024,
    ?check_trace(
       #{timetrap => 20000},
       begin
           ok = gen_rpc_test_helper:start_master(Driver),
           ok = gen_rpc_test_helper:start_slave(Driver),
           Request = crypto:strong_rand_bytes(Size),
           ?assertEqual(Size, gen_rpc:call(?SLAVE, erlang, byte_size, [Request])),
           ?assertMatch(<<_:Size/binary>>,
                        gen_rpc:call(?SLAVE, crypto, strong_rand_bytes, [Size]))
       end,
       []).

%% Compatibility: a peer that speaks challenge-response (gen_rpc 3.0.0
%% and later) authenticates normally.  A peer that predates
%% challenge-response must fail to authenticate: the insecure auth
%% fallback was removed in 4.0.0, so this node never reveals the
%% cookie to such a peer.
t_compat_old_server(Config) ->
    Driver = gen_rpc_test_helper:get_driver_from_config(Config),
    ?check_trace(
       #{timetrap => 5000},
       begin
           ok = gen_rpc_test_helper:start_master(Driver),
           ok = gen_rpc_test_helper:start_slave(Driver, old_path(Config)),
           case peer_speaks_cr(Config) of
               true ->
                   ?assertMatch(?SLAVE, gen_rpc:call(?SLAVE, erlang, node, []));
               false ->
                   ?assertMatch({badrpc, _}, gen_rpc:call(?SLAVE, ?MODULE, canary, []))
           end
       end,
       [ fun ?MODULE:prop_canary/1
       , fun ?MODULE:prop_no_insecure_fallback/1
       ]).

%% Compatibility: same as t_compat_old_server, but the old peer is the
%% client.  An old client that sends the legacy cookie packet must be
%% rejected.
t_compat_old_client(Config) ->
    Driver = gen_rpc_test_helper:get_driver_from_config(Config),
    ?check_trace(
       #{timetrap => 5000},
       begin
           ok = gen_rpc_test_helper:start_master(Driver),
           ok = gen_rpc_test_helper:start_slave(Driver, old_path(Config)),
           Result = erpc:call(?SLAVE, gen_rpc, call, [?MASTER, ?MODULE, canary, []]),
           case peer_speaks_cr(Config) of
               true ->
                   ?assertMatch(canary_is_dead, Result);
               false ->
                   %% The 2.8.1 client reports the closed connection
                   %% as {badtcp, closed}:
                   ?assertMatch({Err, _} when Err =:= badrpc orelse Err =:= badtcp,
                                Result)
           end,
           Config
       end,
       [ fun ?MODULE:prop_compat_client_canary/2
       , fun ?MODULE:prop_no_insecure_fallback/1
       ]).

%% Compatibility (bad cookie): authentication must fail for every peer
%% version.
t_compat_old_server_invalid_cookie(Config) ->
    Driver = gen_rpc_test_helper:get_driver_from_config(Config),
    ?check_trace(
       #{timetrap => 5000},
       begin
           application:set_env(?APP, secret_cookie, <<"wrong_cookie">>),
           ok = gen_rpc_test_helper:start_master(Driver),
           ok = gen_rpc_test_helper:start_slave(Driver, old_path(Config)),
           case peer_speaks_cr(Config) of
               true ->
                   ?assertMatch({badrpc, invalid_cookie},
                                gen_rpc:call(?SLAVE, ?MODULE, canary, []));
               false ->
                   ?assertMatch({badrpc, _},
                                gen_rpc:call(?SLAVE, ?MODULE, canary, []))
           end
       end,
       [ fun ?MODULE:prop_canary/1
       , fun ?MODULE:prop_no_insecure_fallback/1
       ]).

%% Compatibility (bad cookie): same as above, but the old peer is the
%% client.
t_compat_old_client_invalid_cookie(Config) ->
    Driver = gen_rpc_test_helper:get_driver_from_config(Config),
    ?check_trace(
       #{timetrap => 5000},
       begin
           application:set_env(?APP, secret_cookie, <<"wrong_cookie">>),
           ok = gen_rpc_test_helper:start_master(Driver),
           ok = gen_rpc_test_helper:start_slave(Driver, old_path(Config)),
           Result = erpc:call(?SLAVE, gen_rpc, call, [?MASTER, ?MODULE, canary, []]),
           case peer_speaks_cr(Config) of
               true ->
                   ?assertMatch({badrpc, invalid_cookie}, Result);
               false ->
                   %% The 2.8.1 client reports the closed connection
                   %% as {badtcp, closed}:
                   ?assertMatch({Err, _} when Err =:= badrpc orelse Err =:= badtcp,
                                Result)
           end
       end,
       [ fun ?MODULE:prop_canary/1
       , fun ?MODULE:prop_no_insecure_fallback/1
       ]).

%%% ===================================================
%%% Auxiliary functions for test cases
%%% ===================================================

canary() ->
    ?tp(gen_rpc_canary, #{}),
    canary_is_dead.

prop_canary(Trace) ->
    ?assertMatch([], ?of_kind(gen_rpc_canary, Trace)).

prop_client_authentication_failed_trace(Trace) ->
    Events = ?of_kind(client_authentication_failed, Trace),
    ?assertMatch([_ | _], Events),
    ?assert(
        lists:any(
            fun
                (#{cause := {badrpc, invalid_cookie}}) ->
                    true;
                (_) ->
                    false
            end,
            Events
        )
    ).

%% A {packet, 4} length header announcing a 64 MiB frame, without its body.
oversized_frame_header() ->
    <<(64 * 1024 * 1024):32>>.

%% The tcp driver reports `emsgsize', the ssl driver `{invalid_packet, _}'.
is_packet_size_error(emsgsize) -> true;
is_packet_size_error({invalid_packet, _}) -> true;
is_packet_size_error(_) -> false.

%% Accept dialers, wait for the challenge and announce an oversized reply.
oversized_responder(Driver, ListenSocket) ->
    case raw_accept(Driver, ListenSocket) of
        {ok, Socket} ->
            {ok, _Challenge} = raw_recv(Driver, Socket, 5000),
            ok = raw_send(Driver, Socket, oversized_frame_header()),
            %% Hold the connection until the dialer drops it:
            _ = raw_recv(Driver, Socket, 5000),
            _ = raw_close(Driver, Socket),
            oversized_responder(Driver, ListenSocket);
        {error, _} ->
            ok
    end.

%% Plain sockets that speak neither the framing nor the handshake of gen_rpc.
raw_socket_opts() ->
    [binary, {packet, raw}, {active, false}].

raw_tls_opts() ->
    Dir = filename:join(code:priv_dir(?APP), "ssl"),
    Prefix = filename:join(Dir, atom_to_list(?SLAVE)),
    [ {certfile, Prefix ++ ".cert.pem"}
    , {keyfile, Prefix ++ ".key.pem"}
    , {cacertfile, filename:join(Dir, "ca.cert.pem")}
    , {verify, verify_none}
    ].

raw_connect(tcp, Port) ->
    gen_tcp:connect({127, 0, 0, 1}, Port, raw_socket_opts(), 5000);
raw_connect(ssl, Port) ->
    ssl:connect({127, 0, 0, 1}, Port, raw_socket_opts() ++ raw_tls_opts(), 5000).

raw_listen(tcp, Port) ->
    gen_tcp:listen(Port, [{reuseaddr, true}, {ip, {127, 0, 0, 1}} | raw_socket_opts()]);
raw_listen(ssl, Port) ->
    ssl:listen(Port, [{reuseaddr, true}, {ip, {127, 0, 0, 1}} | raw_socket_opts()] ++ raw_tls_opts()).

raw_accept(tcp, ListenSocket) ->
    gen_tcp:accept(ListenSocket);
raw_accept(ssl, ListenSocket) ->
    case ssl:transport_accept(ListenSocket) of
        {ok, Socket} -> ssl:handshake(Socket, 5000);
        {error, _} = Error -> Error
    end.

raw_send(tcp, Socket, Data) -> gen_tcp:send(Socket, Data);
raw_send(ssl, Socket, Data) -> ssl:send(Socket, Data).

raw_recv(tcp, Socket, Timeout) -> gen_tcp:recv(Socket, 0, Timeout);
raw_recv(ssl, Socket, Timeout) -> ssl:recv(Socket, 0, Timeout).

raw_close(tcp, Socket) -> gen_tcp:close(Socket);
raw_close(ssl, Socket) -> ssl:close(Socket).

prop_no_fallback(Trace) ->
    ?assertMatch([], ?of_kind([gen_rpc_insecure_fallback, gen_rpc_auth_cr_v1_fallback], Trace)).

%% The insecure auth fallback was removed in 4.0.0.  The trace point is
%% gone from the code; this property is a tripwire in case it is ever
%% reintroduced.
prop_no_insecure_fallback(Trace) ->
    ?assertMatch([], ?of_kind(gen_rpc_insecure_fallback, Trace)).

prop_compat_client_canary(Config, Trace) ->
    case peer_speaks_cr(Config) of
        true ->
            ?assertMatch([_], ?of_kind(gen_rpc_canary, Trace));
        false ->
            ?assertMatch([], ?of_kind(gen_rpc_canary, Trace))
    end.

%%% ===================================================
%%% Fake peer: captures every byte the client sends
%%% ===================================================

%% Start a peer that speaks just enough of the protocol to trigger the
%% two conditions that used to activate the insecure auth fallback,
%% while capturing every packet the client sends:
%%
%% - close_on_challenge: receive the CR challenge, then close the
%%   connection.
%% - reject_challenge: receive the CR challenge, then answer it with a
%%   challenge-response computed from a wrong secret, so the client
%%   fails with `invalid_cookie'.
%%
%% Each accepted connection is reported to the test process as a
%% `{fake_peer_connection, Pid}' message and each received packet as a
%% `{fake_peer_packet, Pid, Packet}' message.
start_fake_peer(Driver, Mode) ->
    Parent = self(),
    Pid = spawn_link(fun() -> fake_peer_init(Driver, Mode, Parent) end),
    receive
        {fake_peer_up, Pid, Port} ->
            {Pid, Port}
    after 5000 ->
            error(fake_peer_start_timeout)
    end.

stop_fake_peer(Pid) ->
    unlink(Pid),
    MRef = monitor(process, Pid),
    exit(Pid, kill),
    receive
        {'DOWN', MRef, process, Pid, _} ->
            ok
    end,
    collect_fake_peer_events(Pid, 0, []).

collect_fake_peer_events(Pid, Connections, Packets) ->
    receive
        {fake_peer_connection, Pid} ->
            collect_fake_peer_events(Pid, Connections + 1, Packets);
        {fake_peer_packet, Pid, Packet} ->
            collect_fake_peer_events(Pid, Connections, Packets ++ [Packet])
    after 0 ->
            {Connections, Packets}
    end.

fake_peer_init(tcp, Mode, Parent) ->
    {ok, LSock} = gen_tcp:listen(0, fake_peer_listen_opts()),
    {ok, Port} = inet:port(LSock),
    Parent ! {fake_peer_up, self(), Port},
    fake_peer_accept_loop(tcp, LSock, Mode, Parent);
fake_peer_init(ssl, Mode, Parent) ->
    %% Present the real slave certificate, so the client's peer
    %% verification succeeds and authentication proceeds to the
    %% challenge-response stage:
    Prefix = code:priv_dir(?APP),
    CertFile = filename:join([Prefix, "ssl", atom_to_list(?SLAVE)]),
    CaFile = filename:join([Prefix, "ssl", "ca.cert.pem"]),
    Opts = [ {certfile, CertFile ++ ".cert.pem"}
           , {keyfile, CertFile ++ ".key.pem"}
           , {cacertfile, CaFile}
           , {verify, verify_none}
           | fake_peer_listen_opts()],
    {ok, LSock} = ssl:listen(0, Opts),
    {ok, {_Ip, Port}} = ssl:sockname(LSock),
    Parent ! {fake_peer_up, self(), Port},
    fake_peer_accept_loop(ssl, LSock, Mode, Parent).

fake_peer_listen_opts() ->
    [binary, {packet, 4}, {active, false}, {reuseaddr, true}, {ip, {127, 0, 0, 1}}].

fake_peer_accept_loop(Driver, LSock, Mode, Parent) ->
    case fake_peer_accept(Driver, LSock) of
        {ok, Socket} ->
            Parent ! {fake_peer_connection, self()},
            fake_peer_serve(Driver, Socket, Mode, Parent),
            fake_peer_accept_loop(Driver, LSock, Mode, Parent);
        {error, _} ->
            ok
    end.

fake_peer_accept(tcp, LSock) ->
    gen_tcp:accept(LSock);
fake_peer_accept(ssl, LSock) ->
    case ssl:transport_accept(LSock) of
        {ok, TSock} ->
            ssl:handshake(TSock, 5000);
        Error ->
            Error
    end.

fake_peer_serve(Driver, Socket, Mode, Parent) ->
    case fake_peer_recv(Driver, Socket) of
        {ok, Packet} ->
            Parent ! {fake_peer_packet, self(), Packet},
            case Mode of
                close_on_challenge ->
                    fake_peer_close(Driver, Socket);
                reject_challenge ->
                    %% Answer the challenge with a response computed
                    %% from a wrong secret (matching the record format
                    %% of gen_rpc_auth):
                    Reply = term_to_binary({gen_rpc_authenticate_cr,
                                            crypto:strong_rand_bytes(32),
                                            crypto:strong_rand_bytes(8)}),
                    _ = fake_peer_send(Driver, Socket, Reply),
                    fake_peer_serve(Driver, Socket, Mode, Parent)
            end;
        {error, _} ->
            fake_peer_close(Driver, Socket)
    end.

fake_peer_recv(tcp, Socket) ->
    gen_tcp:recv(Socket, 0, 5000);
fake_peer_recv(ssl, Socket) ->
    ssl:recv(Socket, 0, 5000).

fake_peer_send(tcp, Socket, Data) ->
    gen_tcp:send(Socket, Data);
fake_peer_send(ssl, Socket, Data) ->
    ssl:send(Socket, Data).

fake_peer_close(tcp, Socket) ->
    gen_tcp:close(Socket);
fake_peer_close(ssl, Socket) ->
    ssl:close(Socket).

old_path(Config) ->
    OldRelDir = proplists:get_value(old_rel_dir, Config),
    %% TODO: different releases could use different versions of the
    %% dependencies, so it's safer to just use all ebin paths from the
    %% old rel.
    Paths = lists:filter(fun(Path) -> not lists:suffix("gen_rpc/ebin", Path) end,
                         code:get_path()),
    [OldRelDir|Paths].

%% build old version app
%% ensure REBAR_PROFILE is 'default' because the 'test' profile
%% uses a deprecated module
%% have to use 'sed' command to delete the line '  , {fail_if_no_peer_cert, true}
%% because this option is no longer allowed in newer version OTP (26)
build_old_rel(Tag, Config) ->
    DataDir = filename:join(proplists:get_value(data_dir, Config), Tag),
    Ret = os:cmd("mkdir -p '" ++ DataDir ++ "' &&
                  cd '" ++ DataDir ++ "' &&
                  git clone https://github.com/emqx/gen_rpc.git || true &&
                  cd gen_rpc &&
                  git checkout '" ++ atom_to_list(Tag) ++ "' &&
                  sed -i 's/^\s*, {fail_if_no_peer_cert, true}/%&/' include/ssl.hrl &&
                  sed -i 's|{snabbkaffe,.*}|{snabbkaffe, {git, \"https://github.com/kafka4beam/snabbkaffe\", {tag, \"1.0.10\"}}}|' rebar.config &&
                  env REBAR_PROFILE=default rebar3 compile &&
                  echo 'DONE'"),
    case lists:suffix("DONE\n", Ret) of
        true ->
            ok;
        false ->
            ct:pal("~ts", [Ret]),
            error(compilation_failed)
    end,
    filename:join(DataDir, "gen_rpc/_build/default/lib/gen_rpc/ebin").

peer_speaks_cr(Config) ->
    %% Challenge-response authentication was introduced in 3.0.0.
    %% Older peers only speak the insecure cookie protocol and cannot
    %% authenticate with this version.
    atom_to_list(proplists:get_value(old_tag, Config)) >= "3".

match_unknown_call_error({badrpc, {unknown_error, _}}) ->
    true;
match_unknown_call_error(_) ->
    false.
