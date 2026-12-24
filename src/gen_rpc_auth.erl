%%--------------------------------------------------------------------
%% Copyright (c) 2022-2025 EMQ Technologies Co., Ltd. All Rights Reserved.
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
-module(gen_rpc_auth).

-include("app.hrl").
-include("logger.hrl").
-include_lib("snabbkaffe/include/trace.hrl").

-define(log(Level, Msg, Data), ?LOG(Level, ?T_AUTH, Msg, Data)).

-ifdef(TEST).
-include_lib("proper/include/proper.hrl").
-include_lib("eunit/include/eunit.hrl").
-endif.

%% API:
-export([connect_with_auth/3, authenticate_client/3, get_cookie/0]).

-export_type([auth_error/0]).

%%================================================================================
%% Types
%%================================================================================

-type secret() :: binary().

-type challenge() :: binary().

-type packet() :: binary().

%% How this node authenticates. It depends on the local configuration only and
%% is not negotiated with the peer:
%%
%% - `legacy': the secret is the cookie, and a response covers the challenge.
%% - `bound': the secret is `cluster_secret', and a response also covers the
%%   role of the node that makes it and the names of both nodes. A peer that
%%   does not do the same is refused.
-type auth() :: {legacy | bound, secret()}.

%% The node that makes a response.
-type role() :: dialer | acceptor.

%% The names of the two nodes of a connection. The name of the dialer is
%% `undefined' when it is not known, which is possible in `legacy' mode only.
-type names() :: {Dialer :: binary() | undefined, Acceptor :: binary()}.

-type port_number() :: 0..65535.

%% The packets are built and parsed by `gen_rpc_auth_proto'.

-define(UNAUTHORIZED, {badrpc, invalid_cookie}).

-define(BADPACKET, {badrpc, invalid_message}).

-define(BADNODE, {badrpc, badnode}). %% Target node name doesn't match the expected node name

%% Upper bound on a single authentication frame. The transport is told not to
%% buffer more than this before a handshake read returns; the limit is lifted
%% once the peer is authenticated, so normal RPC payloads stay unbounded.
-define(MAX_AUTH_PACKET_SIZE, 1 bsl 20). %% 1 MiB

-define(MIN_CHALLENGE_SIZE, 8).
-define(MAX_CHALLENGE_SIZE, 128).

-define(IS_STAGE2_CHALLENGE(Challenge),
        (is_binary(Challenge) andalso byte_size(Challenge) =/= ?SERVER_CHALLENGE_SIZE)).

-type auth_error() :: {badtcp, _}          %% Network errors
                    | ?BADPACKET           %% Bad packet
                    | ?UNAUTHORIZED        %% Bad cookie
                    | ?BADNODE.            %% Tried to connect to a wrong node

%%================================================================================
%% API
%%================================================================================

-spec connect_with_auth(module(), node(), port_number()) ->
                {ok, _Socket}
              | {error, auth_error()}
              | {unreachable, _Reason}.
connect_with_auth(Driver, Node, Port) ->
    connect_with_auth(Driver, Node, Port, fun authenticate_server_cr/3).

-spec authenticate_client(module(), term(), tuple()) -> ok | {error, auth_error()}.
authenticate_client(Driver, Socket, Peer) ->
    ok = Driver:set_send_timeout(Socket, gen_rpc_helper:get_send_timeout(undefined)),
    with_auth_packet_size(Driver, Socket,
                          fun() -> do_authenticate_client(Driver, Socket, Peer) end).

do_authenticate_client(Driver, Socket, Peer) ->
    RecvTimeout = gen_rpc_helper:get_authentication_timeout(),
    case Driver:recv(Socket, 0, RecvTimeout) of
        {ok, Data} when byte_size(Data) =< ?MAX_AUTH_PACKET_SIZE ->
            authenticate_client_cr(Driver, Socket, Data);
        {ok, _Data} ->
            {error, ?BADPACKET};
        {error, Reason} ->
            ?tp(error, gen_rpc_client_auth_timeout, #{peer => Peer, error => Reason, domain => ?D_AUTH}),
            {error, {badtcp, Reason}}
    end.

%%================================================================================
%% Challenge-response
%%================================================================================

-spec authenticate_server_cr(module(), node(), port()) -> ok | {error, auth_error()}.
authenticate_server_cr(Driver, RemoteNode, Socket) ->
    Peer = Driver:get_peer(Socket),
    try
        %% Send challenge:
        Auth = auth(),
        {ClientChallenge, Packet} = stage1(Auth, RemoteNode),
        ?tp(debug, gen_rpc_authentication_stage, #{stage => 1, socket => Socket, peer => Peer, domain => ?D_AUTH}),
        send(Driver, Socket, Packet, challenge),
        %% Receive response to our challenge and a new challenge:
        RecvPacket = recv(Driver, Socket, challenge_response),
        Result = stage3(Auth, RemoteNode, ClientChallenge, RecvPacket),
        ?tp(debug, gen_rpc_authentication_stage, #{stage => 3, socket => Socket, peer => Peer, result => Result, domain => ?D_AUTH}),
        case Result of
            {ok, Packet2} ->
                %% Send the final response to the client:
                send(Driver, Socket, Packet2, response);
                {error, Error} ->
                ?tp(error, gen_rpc_authentication_bad_cookie, #{socket => Socket, error => Error, peer => Peer, domain => ?D_AUTH}),
                {error, Error}
        end
    catch
        {badtcp, Action, Meta, Reason} ->
            ?tp(error, gen_rpc_authentication_badtcp,
                #{ packet => Meta
                 , reason => Reason
                 , peer => Peer
                 , socket => Socket
                 , action => Action
                 , domain => ?D_AUTH
                 }),
            {error, {badtcp, Reason}}
    end.

-spec authenticate_client_cr(module(), port(), binary()) -> ok | {error, auth_error()}.
authenticate_client_cr(Driver, Socket, Data) ->
    Peer = Driver:get_peer(Socket),
    Auth = auth(),
    Result2 = stage2(Auth, Data),
    ?tp(debug, gen_rpc_authentication_stage, #{stage => 2, socket => Socket, peer => Peer, result => Result2, domain => ?D_AUTH}),
    try
        case Result2 of
            {ok, {Dialer, ServerChallenge, Packet}} ->
                send(Driver, Socket, Packet, challenge_response),
                RecvPacket = recv(Driver, Socket, response),
                Result = stage4(Auth, Dialer, ServerChallenge, RecvPacket),
                ?tp(debug, gen_rpc_authentication_stage, #{stage => 4, socket => Socket, peer => Peer, result => Result, domain => ?D_AUTH}),
                Result;
            {error, ?BADNODE} = Error ->
                send(Driver, Socket, gen_rpc_auth_proto:encode(badnode), challenge_error),
                Error;
            Error ->
                Error
        end
    catch
        {badtcp, Action, Meta, Reason} ->
            ?tp(error, gen_rpc_authentication_badtcp,
                #{ packet => Meta
                 , reason => Reason
                 , peer => Peer
                 , socket => Socket
                 , action => Action
                 , domain => ?D_AUTH
                 }),
            {error, {badtcp, Reason}}
    end.

%%================================================================================
%% Wrapper functions for network (throwing)
%%================================================================================

recv(Driver, Socket, Meta) ->
    RecvTimeout = gen_rpc_helper:get_call_receive_timeout(undefined),
    case Driver:recv(Socket, 0, RecvTimeout) of
        {ok, Packet} when byte_size(Packet) =< ?MAX_AUTH_PACKET_SIZE ->
            Packet;
        {ok, _Packet} ->
            throw({badtcp, recv, Meta, oversized});
        {error, Reason} ->
            throw({badtcp, recv, Meta, Reason})
    end.

send(Driver, Socket, Packet, Meta) ->
    case Driver:send(Socket, Packet) of
        ok ->
            ok;
        {error, Reason} ->
            throw({badtcp, send, Meta, Reason})
    end.

-spec connect_with_auth(module(), node(), port_number(), fun((module(), node(), _Socket) -> ok | {error, auth_error()})) ->
          {ok, _Socket} | {error, auth_error()} | {unreachable, _Reason}.
connect_with_auth(Driver, Node, Port, Fun) ->
    case Driver:connect(Node, Port) of
        {ok, Socket} ->
            ok = Driver:set_send_timeout(Socket, gen_rpc_helper:get_send_timeout(undefined)),
            case with_auth_packet_size(Driver, Socket, fun() -> Fun(Driver, Node, Socket) end) of
                ok ->
                    {ok, Socket};
                Err ->
                    Driver:close(Socket),
                    Err
            end;
        {error, {_Class, Reason}} ->
            {unreachable, Reason}
    end.

%% Run the handshake with the transport packet size capped, so the transport
%% does not buffer more than an authentication frame before a read returns.
%% The cap is lifted once the peer is authenticated, so normal RPC payloads
%% are not limited by it. The socket may already be gone when the option is
%% set; that is reported like any other transport error.
-spec with_auth_packet_size(module(), term(), fun(() -> ok | {error, auth_error()})) ->
          ok | {error, auth_error()}.
with_auth_packet_size(Driver, Socket, Handshake) ->
    case Driver:set_packet_size(Socket, ?MAX_AUTH_PACKET_SIZE) of
        ok ->
            case Handshake() of
                ok ->
                    reset_packet_size(Driver, Socket);
                Error ->
                    Error
            end;
        {error, Reason} ->
            {error, {badtcp, Reason}}
    end.

reset_packet_size(Driver, Socket) ->
    case Driver:set_packet_size(Socket, 0) of
        ok ->
            ok;
        {error, Reason} ->
            {error, {badtcp, Reason}}
    end.

%%================================================================================
%% Challenge-response stages (pure functions)
%%================================================================================

-spec stage1(auth(), node()) -> {challenge(), packet()}.
stage1(Auth, RemoteNode) ->
    make_c(Auth, RemoteNode).

%% Returns the name of the dialer too: `stage4/4' needs it.
-spec stage2(auth(), packet()) ->
          {ok, {Dialer :: binary() | undefined, challenge(), packet()}} | {error, auth_error()}.
stage2(Auth, Packet) ->
    case gen_rpc_auth_proto:decode(Packet) of
        {ok, {challenge, Challenge, Target, Dialer}} when ?IS_STAGE2_CHALLENGE(Challenge) ->
            case check_names(Auth, Target, Dialer) of
                ok ->
                    {NewChallenge, Reply} = make_cr(Auth, {Dialer, local_name()}, Challenge),
                    {ok, {Dialer, NewChallenge, Reply}};
                Err ->
                    Err
            end;
        _Badpacket ->
            {error, ?BADPACKET}
    end.

-spec stage3(auth(), node(), challenge(), packet()) -> {ok, packet()} | {error, auth_error()}.
stage3(Auth, RemoteNode, MyChallenge, Packet) ->
    Names = {local_name(), node_name(RemoteNode)},
    case check_cr(Auth, Names, MyChallenge, Packet) of
        {ok, NewChallenge} ->
            {ok, make_r(Auth, Names, NewChallenge)};
        Err ->
            Err
    end.

-spec stage4(auth(), binary() | undefined, challenge(), packet()) -> ok | {error, auth_error()}.
stage4(Auth, Dialer, MyChallenge, Packet) ->
    check_r(Auth, {Dialer, local_name()}, MyChallenge, Packet).

%%================================================================================
%% Internal pure functions
%%================================================================================

-spec make_c(auth(), node()) -> {challenge(), packet()}.
make_c({Mode, _Secret}, RemoteNode) ->
    Challenge = rand_bytes(),
    Dialer = case Mode of
                 legacy -> undefined;
                 bound -> local_name()
             end,
    Packet = gen_rpc_auth_proto:encode({challenge, Challenge, node_name(RemoteNode), Dialer}),
    {Challenge, Packet}.

%% Check the node names that the dialer sent with its challenge.
-spec check_names(auth(), binary() | undefined, binary() | undefined) ->
          ok | {error, auth_error()}.
check_names({bound, _Secret}, _Target, undefined) ->
    %% The dialer does not use `cluster_secret':
    {error, ?UNAUTHORIZED};
check_names({legacy, _Secret}, undefined, _Dialer) ->
    %% Old style of challenge packet that doesn't
    %% include the node name. We just hope the client
    %% knows where it's going:
    ?tp(gen_rpc_auth_cr_v1_fallback, #{}),
    ok;
check_names(_Auth, Target, _Dialer) ->
    case Target =:= local_name() of
        true ->
            ok;
        false ->
            {error, ?BADNODE}
    end.

-spec make_cr(auth(), names(), challenge()) -> {challenge(), packet()}.
make_cr(Auth, Names, Challenge) ->
    NewChallenge = crypto:strong_rand_bytes(?SERVER_CHALLENGE_SIZE),
    Response = response(Auth, acceptor, Names, Challenge),
    {NewChallenge, gen_rpc_auth_proto:encode({challenge_response, Response, NewChallenge})}.

-spec check_cr(auth(), names(), challenge(), packet()) -> {ok, challenge()} | {error, auth_error()}.
check_cr(Auth, Names, MyChallenge, Packet) ->
    case gen_rpc_auth_proto:decode(Packet) of
        {ok, {challenge_response, Response, NewChallenge}} ->
            case check_response(Auth, acceptor, Names, MyChallenge, Response) of
                true ->
                    {ok, NewChallenge};
                false ->
                    {error, ?UNAUTHORIZED}
            end;
        {ok, badnode} ->
            {error, ?BADNODE};
        _Badpacket ->
            {error, ?BADPACKET}
    end.

-spec make_r(auth(), names(), challenge()) -> packet().
make_r(Auth, Names, Challenge) ->
    gen_rpc_auth_proto:encode({response, response(Auth, dialer, Names, Challenge)}).

-spec check_r(auth(), names(), challenge(), packet()) -> ok | {error, auth_error()}.
check_r(Auth, Names, Challenge, Packet) ->
    case gen_rpc_auth_proto:decode(Packet) of
        {ok, {response, Response}} ->
            case check_response(Auth, dialer, Names, Challenge, Response) of
                true ->
                    ok;
                false ->
                    {error, ?UNAUTHORIZED}
            end;
        _Badpacket ->
            {error, ?BADPACKET}
    end.

%% The response that the node in the given role makes to a challenge.
-spec response(auth(), role(), names(), challenge()) -> binary().
response({legacy, Secret}, _Role, _Names, Challenge) ->
    crypto:hash(sha256, [Secret, Challenge]);
response({bound, Secret}, Role, {Dialer, Acceptor}, Challenge) ->
    crypto:mac(hmac, sha256, Secret, encode_bound(Role, Dialer, Acceptor, Challenge)).

%% What a `bound' response covers. Every field has its size in front of it, so
%% two different inputs never give the same bytes. The first field is the
%% version of this encoding.
-spec encode_bound(role(), binary(), binary(), challenge()) -> iodata().
encode_bound(Role, Dialer, Acceptor, Challenge) ->
    [[<<(byte_size(Field)):32>>, Field]
     || Field <- [<<"gen_rpc_bound_v1">>, atom_to_binary(Role, utf8), Dialer, Acceptor, Challenge]].

-spec check_response(auth(), role(), names(), challenge(), binary()) -> boolean().
check_response(Auth, Role, Names, Challenge, Response) ->
    Expected = response(Auth, Role, Names, Challenge),
    compare_binaries(Response, Expected).

-spec local_name() -> binary().
local_name() ->
    node_name(node()).

-spec node_name(node()) -> binary().
node_name(Node) ->
    atom_to_binary(Node, utf8).

-spec rand_bytes() -> binary().
rand_bytes() ->
    crypto:strong_rand_bytes(challenge_size()).

%% Dialer challenge size, normalised to a power of two in
%% [?MIN_CHALLENGE_SIZE, ?MAX_CHALLENGE_SIZE]. A power of two never equals
%% the reserved responder size, so the two sides can never pick the same
%% size however `challenge_size' is configured.
challenge_size() ->
    clamp_pow2(application:get_env(gen_rpc, challenge_size, ?MIN_CHALLENGE_SIZE)).

clamp_pow2(N) when is_integer(N), N =< ?MIN_CHALLENGE_SIZE ->
    ?MIN_CHALLENGE_SIZE;
clamp_pow2(N) when is_integer(N), N >= ?MAX_CHALLENGE_SIZE ->
    ?MAX_CHALLENGE_SIZE;
clamp_pow2(N) when is_integer(N) ->
    next_pow2(N, ?MIN_CHALLENGE_SIZE);
clamp_pow2(_) ->
    ?MIN_CHALLENGE_SIZE.

next_pow2(N, Acc) when Acc >= N -> Acc;
next_pow2(N, Acc) -> next_pow2(N, Acc bsl 1).

-spec compare_binaries(binary(), binary()) -> boolean().
compare_binaries(A, B) ->
    do_compare_binaries(A, B, 0, 0).

-spec do_compare_binaries(binary(), binary(), non_neg_integer(), byte()) -> boolean().
do_compare_binaries(A, B, I, Acc) when I < byte_size(A), I < byte_size(B) ->
    do_compare_binaries(A, B, I + 1, Acc bor (binary:at(A, I) bxor binary:at(B, I)));
do_compare_binaries(A, B, I, Acc) when I =:= byte_size(A), I =:= byte_size(B) ->
    Acc =:= 0;
do_compare_binaries(_, _, _, _) ->
    false.

%% A value of `cluster_secret' that cannot be used is an error. Using the
%% cookie instead would hide the mistake.
-spec auth() -> auth().
auth() ->
    case cluster_secret() of
        <<>> ->
            {legacy, get_cookie()};
        Secret ->
            {bound, Secret}
    end.

-spec cluster_secret() -> binary().
cluster_secret() ->
    try
        case application:get_env(?APP, cluster_secret, undefined) of
            undefined -> <<>>;
            Secret -> iolist_to_binary(Secret)
        end
    catch
        error:badarg ->
            %% The error does not include the value, so it is never logged:
            error({invalid_config, cluster_secret})
    end.

get_cookie() ->
    case application:get_env(gen_rpc, secret_cookie) of
        {ok, Cookie} ->
            Cookie;
        undefined ->
            atom_to_binary(erlang:get_cookie(), utf8)
    end.

%%================================================================================
%% Unit tests
%%================================================================================

-ifdef(TEST).

-spec make_c_v1() -> {challenge(), packet()}.
make_c_v1() ->
    Challenge = rand_bytes(),
    {Challenge, gen_rpc_auth_proto:encode({challenge, Challenge, undefined, undefined})}.

-spec stage1_v1() -> {challenge(), packet()}.
stage1_v1() ->
    make_c_v1().

%% Build a v1 (no node name) initiator packet carrying an arbitrary
%% challenge term, as a peer would send it to the acceptor's stage2.
mk_c_packet(Challenge) ->
    erlang:term_to_binary({gen_rpc_authenticate_c, Challenge}).

rand_bytes_test() ->
    ?assert(is_binary(rand_bytes())).

clamp_pow2_test() ->
    ?assertEqual(8, clamp_pow2(1)),
    ?assertEqual(8, clamp_pow2(8)),
    ?assertEqual(16, clamp_pow2(9)),
    ?assertEqual(64, clamp_pow2(?SERVER_CHALLENGE_SIZE)),
    ?assertEqual(64, clamp_pow2(64)),
    ?assertEqual(128, clamp_pow2(65)),
    ?assertEqual(128, clamp_pow2(1000)),
    ?assertEqual(8, clamp_pow2(not_an_integer)).

%% A peer challenge of the reserved responder size must be rejected, so the
%% acceptor cannot be made to sign a challenge it issued itself (reflection).
stage2_rejects_reserved_size_test() ->
    Auth = {legacy, <<"cookie">>},
    Reserved = crypto:strong_rand_bytes(?SERVER_CHALLENGE_SIZE),
    ?assertEqual({error, ?BADPACKET}, stage2(Auth, mk_c_packet(Reserved))),
    %% A normal-size challenge is still accepted:
    Ok = crypto:strong_rand_bytes(?MIN_CHALLENGE_SIZE),
    ?assertMatch({ok, {_, _, _}}, stage2(Auth, mk_c_packet(Ok))).

%% A non-binary (iolist) challenge must be rejected even though crypto:hash/2
%% would accept it as iodata: a byte_size guard alone is bypassable.
stage2_rejects_non_binary_test() ->
    Auth = {legacy, <<"cookie">>},
    ?assertEqual({error, ?BADPACKET}, stage2(Auth, mk_c_packet([<<"ab">>, <<"cd">>]))).

%% Drive authenticate_client/3 over a mocked driver with a valid handshake
%% term in both encodings. The plain request must reach the next stage (the
%% acceptor replies with a challenge-response); the compressed request must be
%% refused, with no reply sent. A compressed packet is never decompressed.
authenticate_client_recv_path_test_() ->
    {foreach, fun mock_driver_setup/0, fun mock_driver_cleanup/1,
     [ {"plain handshake reaches the challenge-response stage",
        fun() ->
                Packet = mk_c_packet(crypto:strong_rand_bytes(?MIN_CHALLENGE_SIZE)),
                scripted_recv([{ok, Packet}, {error, closed}]),
                %% The stage4 recv fails with closed, but only after the
                %% acceptor has replied to the peer's challenge:
                ?assertMatch({error, {badtcp, closed}},
                             authenticate_client(mock_driver, socket, peer)),
                ?assertMatch([{challenge_response, _, _}], sent_packets())
        end},
       {"compressed handshake is refused",
        fun() ->
                %% A valid handshake term whose binary form starts with the
                %% compressed-term tag and stays under the encoded-size limit,
                %% yet decodes to more than 1 MiB:
                Big = binary:copy(<<0>>, 1 bsl 20),
                Packet = erlang:term_to_binary({gen_rpc_authenticate_c, Big},
                                               [compressed]),
                ?assertMatch(<<131, 80, _/binary>>, Packet),
                ?assert(byte_size(Packet) =< ?MAX_AUTH_PACKET_SIZE),
                scripted_recv([{ok, Packet}, {error, closed}]),
                ?assertEqual({error, ?BADPACKET},
                             authenticate_client(mock_driver, socket, peer)),
                ?assertEqual(0, meck:num_calls(mock_driver, send, '_'))
        end} ]}.

-define(TEST_COOKIE, <<"test_cookie">>).
-define(TEST_SECRET, <<"test_cluster_secret">>).
-define(TEST_ENV, [cluster_secret, secret_cookie, send_timeout, authentication_timeout, call_receive_timeout]).

mock_driver_setup() ->
    application:set_env(?APP, secret_cookie, ?TEST_COOKIE),
    application:set_env(?APP, send_timeout, 5000),
    application:set_env(?APP, authentication_timeout, 5000),
    application:set_env(?APP, call_receive_timeout, 5000),
    meck:new(mock_driver, [non_strict]),
    meck:expect(mock_driver, set_send_timeout, fun(_, _) -> ok end),
    meck:expect(mock_driver, set_packet_size, fun(_, _) -> ok end),
    meck:expect(mock_driver, get_peer, fun(_) -> {{127, 0, 0, 1}, 5000} end),
    meck:expect(mock_driver, send, fun(_, _) -> ok end).

mock_driver_cleanup(_) ->
    meck:unload(mock_driver),
    lists:foreach(fun(K) -> application:unset_env(?APP, K) end, ?TEST_ENV).

scripted_recv(Seq) ->
    meck:expect(mock_driver, recv, 3, meck:seq(Seq)).

sent_packets() ->
    [begin
         {ok, Packet} = gen_rpc_auth_proto:decode(Sent),
         Packet
     end
     || {_Pid, {mock_driver, send, [_Socket, Sent]}, _Ret} <- meck:history(mock_driver)].

compare_binaries_test() ->
    A1 = crypto:hash(sha256, <<"a">>),
    A2 = crypto:hash(sha256, <<"ab">>),
    ?assert(compare_binaries(A1, A1)),
    ?assert(compare_binaries(A2, A2)),
    ?assertNot(compare_binaries(A1, A2)),
    ?assertNot(compare_binaries(A2, A1)),
    ?assertNot(compare_binaries(<<"abcdef">>, A1)),
    ?assertNot(compare_binaries(A1, <<"abcdef">>)),
    ?assertNot(compare_binaries(<<>>, A1)),
    ?assertNot(compare_binaries(A1, <<>>)),
    ?assertNot(compare_binaries(binary:part(A1, 0, 4), A1)),
    ?assertNot(compare_binaries(A1, binary:part(A1, 0, 4))),
    ?assertNot(compare_binaries(<<A1/binary, 0>>, A1)),
    ?assertNot(compare_binaries(A1, <<A1/binary, 0>>)).

legacy_response(Secret, Challenge) ->
    response({legacy, Secret}, dialer, {undefined, local_name()}, Challenge).

check_legacy_response(Secret, Challenge, Response) ->
    check_response({legacy, Secret}, dialer, {undefined, local_name()}, Challenge, Response).

%% Check response created with a valid secret
check_response_ok_prop() ->
    ?FORALL({Secret, Challenge}, {binary(), binary()},
            begin
                Response = legacy_response(Secret, Challenge),
                check_legacy_response(Secret, Challenge, Response)
            end).

check_response_ok_test() ->
    ?assert(proper:quickcheck(check_response_ok_prop(), 100)).

%% Check response created with invalid secret
check_response_fail_prop() ->
    ?FORALL({Secret1, Secret2, Challenge}, {binary(), binary(), binary()},
            ?IMPLIES(Secret1 =/= Secret2,
                     begin
                         Response = legacy_response(Secret2, Challenge),
                         not check_legacy_response(Secret1, Challenge, Response)
                     end)).

check_response_fail_test() ->
    ?assert(proper:quickcheck(check_response_fail_prop(), 100)).

%% Check normal flow of authentication (same shared secret)
auth_flow_ok_prop() ->
    ?FORALL(Secret, binary(),
            begin
                {ClientChallenge, P1} = stage1({legacy, Secret}, node()),
                {ok, {Dialer, ServerChallenge, P2}} = stage2({legacy, Secret}, P1),
                {ok, P3} = stage3({legacy, Secret}, node(), ClientChallenge, P2),
                ok =:= stage4({legacy, Secret}, Dialer, ServerChallenge, P3)
            end).

auth_flow_ok_test() ->
    ?assert(proper:quickcheck(auth_flow_ok_prop(), 100)).

%% Check normal flow of authentication (same shared secret), but without node name in the first packet
auth_flow_ok_v1_prop() ->
    ?FORALL(Secret, binary(),
            begin
                {ClientChallenge, P1} = stage1_v1(),
                {ok, {Dialer, ServerChallenge, P2}} = stage2({legacy, Secret}, P1),
                {ok, P3} = stage3({legacy, Secret}, node(), ClientChallenge, P2),
                ok =:= stage4({legacy, Secret}, Dialer, ServerChallenge, P3)
            end).

auth_flow_ok_v1_test() ->
    ?assert(proper:quickcheck(auth_flow_ok_v1_prop(), 100)).

%% Check exceptional flow when the client tries to connect to a wrong server:
auth_flow_wrong_server_fail_test() ->
    Auth = {legacy, <<"cookie">>},
    {_ClientChallenge, P1} = stage1(Auth, 'badnode@localhost'),
    ?assertMatch({error, ?BADNODE}, stage2(Auth, P1)).

%% Check exceptional flow when the server's secret is incorrect:
auth_flow_server_fail_prop() ->
    ?FORALL({Secret1, Secret2}, {binary(), binary()},
            ?IMPLIES(Secret1 =/= Secret2,
                     begin
                         {ClientChallenge, P1} = stage1({legacy, Secret1}, node()),
                         {ok, {_Dialer, _ServerChallenge, P2}} = stage2({legacy, Secret1}, P1),
                         ?assertMatch({error, _}, stage3({legacy, Secret2}, node(), ClientChallenge, P2)),
                         true
                     end)).

auth_flow_server_fail_test() ->
    ?assert(proper:quickcheck(auth_flow_server_fail_prop(), 100)).

%% Check exceptional flow when the server's secret is incorrect (v1):
auth_flow_server_fail_v1_prop() ->
    ?FORALL({Secret1, Secret2}, {binary(), binary()},
            ?IMPLIES(Secret1 =/= Secret2,
                     begin
                         {ClientChallenge, P1} = stage1_v1(),
                         {ok, {_Dialer, _ServerChallenge, P2}} = stage2({legacy, Secret1}, P1),
                         ?assertMatch({error, _}, stage3({legacy, Secret2}, node(), ClientChallenge, P2)),
                         true
                     end)).

auth_flow_server_fail_v1_test() ->
    ?assert(proper:quickcheck(auth_flow_server_fail_v1_prop(), 100)).

%% Check exceptional flow when the client's secret is incorrect:
auth_flow_client_fail_prop() ->
    ?FORALL({Secret1, Secret2}, {binary(), binary()},
            ?IMPLIES(Secret1 =/= Secret2,
                     begin
                         {ClientChallenge, P1} = stage1({legacy, Secret1}, node()),
                         {ok, {Dialer, ServerChallenge, P2}} = stage2({legacy, Secret1}, P1),
                         {ok, P3} = stage3({legacy, Secret1}, node(), ClientChallenge, P2),
                         ?assertMatch({error, _}, stage4({legacy, Secret2}, Dialer, ServerChallenge, P3)),
                         true
                     end)).

auth_flow_client_fail_test() ->
    ?assert(proper:quickcheck(auth_flow_client_fail_prop(), 100)).

%% The acceptor must cap the transport packet size before its first handshake
%% read, and lift the cap only after the peer is authenticated, via the driver.
auth_packet_size_test_() ->
    {foreach, fun mock_driver_setup/0, fun mock_driver_cleanup/1,
     [ {"cap is applied before the first read and kept on failure",
        fun() ->
                scripted_recv([{error, closed}]),
                ?assertMatch({error, {badtcp, closed}},
                             authenticate_client(mock_driver, socket, peer)),
                ?assertEqual(1, meck:num_calls(mock_driver, set_packet_size,
                                               [socket, ?MAX_AUTH_PACKET_SIZE])),
                %% Not reset while unauthenticated:
                ?assertEqual(0, meck:num_calls(mock_driver, set_packet_size, [socket, 0])),
                Seq = driver_call_seq(),
                ?assert(first_index(set_packet_size, Seq) < first_index(recv, Seq))
        end},
       {"cap is lifted after a successful handshake",
        fun() ->
                scripted_handshake(),
                ?assertEqual(ok, authenticate_client(mock_driver, socket, peer)),
                ?assertEqual(1, meck:num_calls(mock_driver, set_packet_size,
                                               [socket, ?MAX_AUTH_PACKET_SIZE])),
                ?assertEqual(1, meck:num_calls(mock_driver, set_packet_size, [socket, 0])),
                Seq = driver_call_seq(),
                ?assert(first_index(set_packet_size, Seq) < first_index(recv, Seq)),
                ?assert(last_index(set_packet_size, Seq) > first_index(recv, Seq))
        end},
       {"failing to apply the cap is a transport error, nothing is read",
        fun() ->
                meck:expect(mock_driver, set_packet_size, fun(_, _) -> {error, einval} end),
                scripted_handshake(),
                ?assertEqual({error, {badtcp, einval}},
                             authenticate_client(mock_driver, socket, peer)),
                ?assertEqual(0, meck:num_calls(mock_driver, recv, '_'))
        end},
       {"failing to lift the cap is a transport error",
        fun() ->
                meck:expect(mock_driver, set_packet_size,
                            fun(_, 0) -> {error, einval};
                               (_, _) -> ok
                            end),
                scripted_handshake(),
                ?assertEqual({error, {badtcp, einval}},
                             authenticate_client(mock_driver, socket, peer))
        end} ]}.

%% Script the peer's side of a successful handshake: the first read returns its
%% challenge, the second its response to the acceptor's challenge, derived
%% from the challenge-response the acceptor has just sent.
scripted_handshake() ->
    {_, Challenge} = stage1_v1(),
    meck:expect(
      mock_driver, recv,
      fun(_, _, _) ->
              case meck:num_calls(mock_driver, recv, '_') of
                  0 ->
                      {ok, Challenge};
                  _ ->
                      [{challenge_response, _, ServerChallenge}] = sent_packets(),
                      {ok, make_r({legacy, ?TEST_COOKIE}, {undefined, local_name()}, ServerChallenge)}
              end
      end).

driver_call_seq() ->
    [{F, A} || {_Pid, {mock_driver, F, A}, _Ret} <- meck:history(mock_driver)].

first_index(Fun, Seq) ->
    index_of(Fun, Seq, 1).

index_of(_Fun, [], _I) ->
    not_found;
index_of(Fun, [{Fun, _} | _], I) ->
    I;
index_of(Fun, [_ | T], I) ->
    index_of(Fun, T, I + 1).

last_index(Fun, Seq) ->
    last_index(Fun, Seq, 1, not_found).

last_index(_Fun, [], _I, Acc) ->
    Acc;
last_index(Fun, [{Fun, _} | T], I, _Acc) ->
    last_index(Fun, T, I + 1, I);
last_index(Fun, [_ | T], I, Acc) ->
    last_index(Fun, T, I + 1, Acc).

%%--------------------------------------------------------------------------------
%% `cluster_secret'
%%--------------------------------------------------------------------------------

auth_test_() ->
    Set = fun(Value) -> application:set_env(?APP, cluster_secret, Value) end,
    {foreach,
     fun() -> application:set_env(?APP, secret_cookie, ?TEST_COOKIE) end,
     fun(_) ->
             application:unset_env(?APP, cluster_secret),
             application:unset_env(?APP, secret_cookie)
     end,
     [ {"the cookie is used when cluster_secret is not set or empty",
        fun() ->
                application:unset_env(?APP, cluster_secret),
                ?assertEqual({legacy, ?TEST_COOKIE}, auth()),
                lists:foreach(
                  fun(Value) ->
                          Set(Value),
                          ?assertEqual({legacy, ?TEST_COOKIE}, auth())
                  end,
                  ["", <<>>, undefined])
        end},
       {"a string and a binary are the same secret",
        fun() ->
                Set("secret"),
                ?assertEqual({bound, <<"secret">>}, auth()),
                Set(<<"secret">>),
                ?assertEqual({bound, <<"secret">>}, auth())
        end},
       {"a value that cannot be used is an error, the cookie is not used",
        fun() ->
                lists:foreach(
                  fun(Value) ->
                          Set(Value),
                          ?assertError({invalid_config, cluster_secret}, auth())
                  end,
                  [secret, 42, {secret, "x"}, [16#4e2d]])
        end} ]}.

%% The legacy response is the same as in the earlier releases: it does not
%% depend on the role or the names.
legacy_response_test() ->
    Expected = crypto:hash(sha256, <<"cookie", "challenge">>),
    [?assertEqual(Expected, response({legacy, <<"cookie">>}, Role, Names, <<"challenge">>))
     || Role <- [dialer, acceptor],
        Names <- [{undefined, <<"b@host">>}, {<<"a@host">>, <<"b@host">>}]],
    ok.

%% A dialer without `cluster_secret' sends the same packet as earlier releases.
legacy_challenge_packet_test() ->
    {Challenge, Packet} = stage1({legacy, <<"cookie">>}, 'b@host'),
    Term = term_to_binary({gen_rpc_authenticate_c, Challenge}, [{minor_version, 2}]),
    ?assertEqual(<<Term/binary, 6:16, "b@host">>, Packet).

%% The exact bytes of a bound response. Nodes of different releases must agree
%% on them, so a change here is a change of the protocol.
bound_response_format_test() ->
    Input = <<16:32, "gen_rpc_bound_v1", 6:32, "dialer",
              6:32, "a@host", 7:32, "bb@host", 9:32, "challenge">>,
    ?assertEqual(crypto:mac(hmac, sha256, ?TEST_SECRET, Input),
                 response({bound, ?TEST_SECRET}, dialer,
                          {<<"a@host">>, <<"bb@host">>}, <<"challenge">>)).

%% A bound response depends on the role, on both names and on the challenge.
bound_response_prop() ->
    ?FORALL({Dialer, Acceptor, Challenge, Other}, {binary(), binary(), binary(), non_empty(binary())},
            begin
                Auth = {bound, ?TEST_SECRET},
                R = response(Auth, dialer, {Dialer, Acceptor}, Challenge),
                Changed = [ response(Auth, acceptor, {Dialer, Acceptor}, Challenge)
                          , response(Auth, dialer, {<<Dialer/binary, Other/binary>>, Acceptor}, Challenge)
                          , response(Auth, dialer, {Dialer, <<Acceptor/binary, Other/binary>>}, Challenge)
                          , response(Auth, dialer, {Dialer, Acceptor}, <<Challenge/binary, Other/binary>>)
                          , response({legacy, ?TEST_SECRET}, dialer, {Dialer, Acceptor}, Challenge)
                          ],
                check_response(Auth, dialer, {Dialer, Acceptor}, Challenge, R)
                    andalso not lists:member(R, Changed)
            end).

bound_response_test() ->
    ?assert(proper:quickcheck(bound_response_prop(), 200)).

%% The same bytes divided differently between the names give another response.
bound_response_field_boundary_test() ->
    Auth = {bound, ?TEST_SECRET},
    ?assertNotEqual(response(Auth, dialer, {<<"ab">>, <<"c">>}, <<"d">>),
                    response(Auth, dialer, {<<"a">>, <<"bc">>}, <<"d">>)),
    ?assertNotEqual(response(Auth, dialer, {<<"a">>, <<"bc">>}, <<"d">>),
                    response(Auth, dialer, {<<"a">>, <<"b">>}, <<"cd">>)),
    ?assertNotEqual(response(Auth, dialer, {<<"a">>, <<"b">>}, <<"c">>),
                    response(Auth, dialer, {<<"b">>, <<"a">>}, <<"c">>)).

bound_flow_ok_prop() ->
    ?FORALL(Secret, non_empty(binary()),
            begin
                Auth = {bound, Secret},
                {ClientChallenge, P1} = stage1(Auth, node()),
                {ok, {Dialer, ServerChallenge, P2}} = stage2(Auth, P1),
                {ok, P3} = stage3(Auth, node(), ClientChallenge, P2),
                Dialer =:= local_name() andalso
                    ok =:= stage4(Auth, Dialer, ServerChallenge, P3)
            end).

bound_flow_ok_test() ->
    ?assert(proper:quickcheck(bound_flow_ok_prop(), 100)).

bound_flow_wrong_secret_test() ->
    Auth = {bound, <<"secret1">>},
    Other = {bound, <<"secret2">>},
    {ClientChallenge, P1} = stage1(Auth, node()),
    {ok, {Dialer, ServerChallenge, P2}} = stage2(Auth, P1),
    ?assertEqual({error, ?UNAUTHORIZED}, stage3(Other, node(), ClientChallenge, P2)),
    {ok, P3} = stage3(Auth, node(), ClientChallenge, P2),
    ?assertEqual({error, ?UNAUTHORIZED}, stage4(Other, Dialer, ServerChallenge, P3)).

bound_flow_wrong_server_test() ->
    Auth = {bound, ?TEST_SECRET},
    {_ClientChallenge, P1} = stage1(Auth, 'badnode@localhost'),
    ?assertEqual({error, ?BADNODE}, stage2(Auth, P1)).

%% The reserved challenge size is refused in this mode too.
bound_stage2_rejects_reserved_size_test() ->
    Packet = fun(Size) ->
                     Challenge = crypto:strong_rand_bytes(Size),
                     gen_rpc_auth_proto:encode(
                       {challenge, Challenge, local_name(), <<"a@host">>})
             end,
    Auth = {bound, ?TEST_SECRET},
    ?assertEqual({error, ?BADPACKET}, stage2(Auth, Packet(?SERVER_CHALLENGE_SIZE))),
    ?assertMatch({ok, {<<"a@host">>, _, _}}, stage2(Auth, Packet(?MIN_CHALLENGE_SIZE))).

%% The response of an acceptor is not valid as the response of a dialer, and
%% the other way around, also when the names and the challenge are the same.
bound_response_of_other_role_test() ->
    Auth = {bound, ?TEST_SECRET},
    Names = {local_name(), local_name()},
    Challenge = rand_bytes(),
    AcceptorResponse = response(Auth, acceptor, Names, Challenge),
    DialerResponse = response(Auth, dialer, Names, Challenge),
    ?assertEqual({error, ?UNAUTHORIZED},
                 stage4(Auth, local_name(), Challenge,
                        gen_rpc_auth_proto:encode({response, AcceptorResponse}))),
    ?assertEqual({error, ?UNAUTHORIZED},
                 stage3(Auth, node(), Challenge,
                        gen_rpc_auth_proto:encode({challenge_response, DialerResponse, rand_bytes()}))),
    ?assertEqual(ok, stage4(Auth, local_name(), Challenge,
                            gen_rpc_auth_proto:encode({response, DialerResponse}))).

%% A response made for a connection with one node is not valid for a
%% connection with another node.
bound_response_for_other_node_test() ->
    Auth = {bound, ?TEST_SECRET},
    Dialer = <<"a@host">>,
    %% This node is the acceptor, the dialer responded to another acceptor:
    P1 = gen_rpc_auth_proto:encode({challenge, rand_bytes(), local_name(), Dialer}),
    {ok, {Dialer, ServerChallenge, _}} = stage2(Auth, P1),
    ?assertEqual({error, ?UNAUTHORIZED},
                 stage4(Auth, Dialer, ServerChallenge,
                        make_r(Auth, {Dialer, <<"x@host">>}, ServerChallenge))),
    ?assertEqual({error, ?UNAUTHORIZED},
                 stage4(Auth, Dialer, ServerChallenge,
                        make_r(Auth, {<<"x@host">>, local_name()}, ServerChallenge))),
    ?assertEqual(ok,
                 stage4(Auth, Dialer, ServerChallenge,
                        make_r(Auth, {Dialer, local_name()}, ServerChallenge))),
    %% This node is the dialer, the response is from another acceptor, or for
    %% another dialer:
    {ClientChallenge, _} = stage1(Auth, 'b@host'),
    {_, FromOther} = make_cr(Auth, {local_name(), <<"x@host">>}, ClientChallenge),
    ?assertEqual({error, ?UNAUTHORIZED}, stage3(Auth, 'b@host', ClientChallenge, FromOther)),
    {_, ForOther} = make_cr(Auth, {<<"x@host">>, <<"b@host">>}, ClientChallenge),
    ?assertEqual({error, ?UNAUTHORIZED}, stage3(Auth, 'b@host', ClientChallenge, ForOther)),
    {_, Good} = make_cr(Auth, {local_name(), <<"b@host">>}, ClientChallenge),
    ?assertMatch({ok, _}, stage3(Auth, 'b@host', ClientChallenge, Good)).

%% A node with `cluster_secret' and a node without it refuse each other, even
%% when the cookie has the same value as `cluster_secret'.
bound_and_legacy_test() ->
    Bound = {bound, ?TEST_SECRET},
    Legacy = {legacy, ?TEST_SECRET},
    %% Bound acceptor. Both forms of the legacy challenge are refused:
    {_, P1} = stage1(Legacy, node()),
    ?assertEqual({error, ?UNAUTHORIZED}, stage2(Bound, P1)),
    {_, P1V1} = stage1_v1(),
    ?assertEqual({error, ?UNAUTHORIZED}, stage2(Bound, P1V1)),
    %% Bound acceptor, legacy response to its challenge:
    {ClientChallenge, P1Bound} = stage1(Bound, node()),
    {ok, {Dialer, ServerChallenge, P2Bound}} = stage2(Bound, P1Bound),
    LegacyR = make_r(Legacy, {Dialer, local_name()}, ServerChallenge),
    ?assertEqual({error, ?UNAUTHORIZED}, stage4(Bound, Dialer, ServerChallenge, LegacyR)),
    %% Bound dialer, legacy acceptor:
    {ok, {_, _, P2Legacy}} = stage2(Legacy, P1Bound),
    ?assertEqual({error, ?UNAUTHORIZED}, stage3(Bound, node(), ClientChallenge, P2Legacy)),
    %% Legacy dialer, bound response:
    ?assertEqual({error, ?UNAUTHORIZED}, stage3(Legacy, node(), ClientChallenge, P2Bound)).

%% Drive both sides of the handshake over a mocked driver.
bound_authenticate_test_() ->
    {foreach,
     fun() ->
             ok = mock_driver_setup(),
             application:set_env(?APP, cluster_secret, ?TEST_SECRET)
     end,
     fun mock_driver_cleanup/1,
     [ {"dialer and acceptor authenticate each other",
        fun() ->
                {Dialer, Acceptor} = run_handshake(fun() -> ok end),
                ?assertEqual({ok, ok}, {Dialer, Acceptor}),
                ?assertMatch([ {challenge, _, _, _}
                             , {challenge_response, _, _}
                             , {response, _}
                             ], sent_packets())
        end},
       {"a dialer with cluster_secret refuses an acceptor without it",
        fun() ->
                %% The acceptor reads its configuration after the dialer:
                Unset = fun() -> application:unset_env(?APP, cluster_secret) end,
                {Dialer, _Acceptor} = run_handshake(Unset),
                ?assertEqual({error, ?UNAUTHORIZED}, Dialer),
                %% The dialer sends no response and does not try again:
                ?assertMatch([ {challenge, _, _, _}
                             , {challenge_response, _, _}
                             ], sent_packets())
        end},
       {"an acceptor with cluster_secret does not reply to a dialer without it",
        fun() ->
                {_, Packet} = stage1({legacy, ?TEST_SECRET}, node()),
                scripted_recv([{ok, Packet}, {error, closed}]),
                ?assertEqual({error, ?UNAUTHORIZED},
                             authenticate_client(mock_driver, socket, peer)),
                ?assertEqual([], sent_packets())
        end} ]}.

%% Run the acceptor in this process and the dialer in another one, with the
%% mocked driver passing the packets between them. `BeforeAcceptor' is called
%% when the dialer has sent its challenge, before the acceptor starts.
run_handshake(BeforeAcceptor) ->
    Acceptor = self(),
    meck:expect(mock_driver, send,
                fun(Peer, Packet) -> Peer ! {packet, self(), Packet}, ok end),
    meck:expect(mock_driver, recv,
                fun(Peer, _, Timeout) ->
                        receive
                            {packet, Peer, Packet} -> {ok, Packet};
                            {closed, Peer} -> {error, closed}
                        after Timeout -> {error, timeout}
                        end
                end),
    {Dialer, MRef} =
        spawn_monitor(
          fun() ->
                  Result = authenticate_server_cr(mock_driver, node(), Acceptor),
                  Acceptor ! {closed, self()},
                  exit({result, Result})
          end),
    Challenge = receive {packet, Dialer, _} = Msg -> Msg after 5000 -> error(timeout) end,
    BeforeAcceptor(),
    self() ! Challenge,
    AcceptorResult = authenticate_client(mock_driver, Dialer, peer),
    receive
        {'DOWN', MRef, process, Dialer, {result, DialerResult}} ->
            {DialerResult, AcceptorResult}
    after 5000 ->
            error(timeout)
    end.

-endif.
