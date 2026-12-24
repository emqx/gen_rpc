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
-export([connect_with_auth/3, authenticate_client/3, get_cookie/0, check_config/0]).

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
%% - `legacy': the secret is the cookie, and a response covers the challenge of
%%   the peer.
%% - `bound': the secret is `cluster_secret', and a response covers the role of
%%   the node that makes it, the names of both nodes and the challenges of
%%   both nodes. A peer that does not do the same is refused.
-type auth() :: {legacy | bound, secret()}.

%% The node that makes a response.
-type role() :: dialer | acceptor.

%% What a node knows about a handshake. It does not contain the secret. The
%% name of the dialer is `undefined' when the dialer did not send it, which is
%% possible in `legacy' mode only.
-record(handshake,
        { dialer             :: binary() | undefined
        , acceptor           :: binary()
        , dialer_challenge   :: challenge()
        , acceptor_challenge :: challenge() | undefined
        }).

-type port_number() :: 0..65535.

%% The packets are built and parsed by `gen_rpc_auth_proto'.

-define(UNAUTHORIZED, {badrpc, invalid_cookie}).

-define(BADPACKET, {badrpc, invalid_message}).

-define(BADNODE, {badrpc, badnode}). %% Target node name doesn't match the expected node name

-define(BADSECRET, {badrpc, invalid_cluster_secret}). %% The local value of cluster_secret can't be used

%% Upper bound on a single authentication frame. The transport is told not to
%% buffer more than this before a handshake read returns; the limit is lifted
%% once the peer is authenticated, so normal RPC payloads stay unbounded.
-define(MAX_AUTH_PACKET_SIZE, 1 bsl 20). %% 1 MiB

-define(MIN_CHALLENGE_SIZE, 8).
-define(MAX_CHALLENGE_SIZE, 128).

%% Size of the challenge of the dialer in `bound' mode. `challenge_size' has no
%% effect in this mode.
-define(BOUND_CHALLENGE_SIZE, 32).

-define(IS_STAGE2_CHALLENGE(Challenge),
        (is_binary(Challenge) andalso byte_size(Challenge) =/= ?SERVER_CHALLENGE_SIZE)).

-type auth_error() :: {badtcp, _}          %% Network errors
                    | ?BADPACKET           %% Bad packet
                    | ?UNAUTHORIZED        %% Bad cookie
                    | ?BADNODE             %% Tried to connect to a wrong node
                    | ?BADSECRET.          %% Bad local configuration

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

%% Check the configuration of this module when the application starts.
-spec check_config() -> ok | {error, invalid_cluster_secret}.
check_config() ->
    case cluster_secret() of
        {ok, _} -> ok;
        error -> {error, invalid_cluster_secret}
    end.

%%================================================================================
%% Challenge-response
%%================================================================================

-spec authenticate_server_cr(module(), node(), port()) -> ok | {error, auth_error()}.
authenticate_server_cr(Driver, RemoteNode, Socket) ->
    case auth() of
        {ok, Auth} ->
            authenticate_server_cr(Driver, RemoteNode, Socket, Auth);
        Error ->
            Error
    end.

authenticate_server_cr(Driver, RemoteNode, Socket, Auth) ->
    Peer = Driver:get_peer(Socket),
    try
        %% Send challenge:
        {Handshake, Packet} = stage1(Auth, RemoteNode),
        ?tp(debug, gen_rpc_authentication_stage, #{stage => 1, socket => Socket, peer => Peer, domain => ?D_AUTH}),
        send(Driver, Socket, Packet, challenge),
        %% Receive response to our challenge and a new challenge:
        RecvPacket = recv(Driver, Socket, challenge_response),
        Result = stage3(Auth, Handshake, RecvPacket),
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
    case auth() of
        {ok, Auth} ->
            authenticate_client_cr(Driver, Socket, Data, Auth);
        Error ->
            Error
    end.

authenticate_client_cr(Driver, Socket, Data, Auth) ->
    Peer = Driver:get_peer(Socket),
    Result2 = stage2(Auth, Data),
    ?tp(debug, gen_rpc_authentication_stage, #{stage => 2, socket => Socket, peer => Peer, result => stage2_trace_result(Result2), domain => ?D_AUTH}),
    try
        case Result2 of
            {ok, {Handshake, Packet}} ->
                send(Driver, Socket, Packet, challenge_response),
                RecvPacket = recv(Driver, Socket, response),
                Result = stage4(Auth, Handshake, RecvPacket),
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

%% The handshake contains data of any size from a peer that is not authenticated
%% yet, so it is not part of the event.
stage2_trace_result({ok, {_Handshake, _Packet}}) ->
    ok;
stage2_trace_result(Error) ->
    Error.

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

-spec stage1(auth(), node()) -> {#handshake{}, packet()}.
stage1(Auth, RemoteNode) ->
    make_c(Auth, RemoteNode).

-spec stage2(auth(), packet()) -> {ok, {#handshake{}, packet()}} | {error, auth_error()}.
stage2(Auth, Packet) ->
    case check_c(Auth, Packet) of
        {ok, Handshake} ->
            {ok, make_cr(Auth, Handshake)};
        Err ->
            Err
    end.

-spec stage3(auth(), #handshake{}, packet()) -> {ok, packet()} | {error, auth_error()}.
stage3(Auth, Handshake0, Packet) ->
    case check_cr(Auth, Handshake0, Packet) of
        {ok, Handshake} ->
            {ok, make_r(Auth, Handshake)};
        Err ->
            Err
    end.

-spec stage4(auth(), #handshake{}, packet()) -> ok | {error, auth_error()}.
stage4(Auth, Handshake, Packet) ->
    check_r(Auth, Handshake, Packet).

%%================================================================================
%% Internal pure functions
%%================================================================================

-spec make_c(auth(), node()) -> {#handshake{}, packet()}.
make_c({legacy, _Secret}, RemoteNode) ->
    Challenge = rand_bytes(),
    Target = node_name(RemoteNode),
    {new_handshake(local_name(), Target, Challenge),
     gen_rpc_auth_proto:encode({challenge, Challenge, Target})};
make_c({bound, _Secret}, RemoteNode) ->
    Challenge = crypto:strong_rand_bytes(?BOUND_CHALLENGE_SIZE),
    Target = node_name(RemoteNode),
    Dialer = local_name(),
    {new_handshake(Dialer, Target, Challenge),
     gen_rpc_auth_proto:encode({challenge, Challenge, Target, Dialer})}.

-spec check_c(auth(), packet()) -> {ok, #handshake{}} | {error, auth_error()}.
check_c({Mode, _Secret}, Packet) ->
    case gen_rpc_auth_proto:decode(Packet) of
        {ok, {challenge, Challenge, Target}} ->
            check_c(Mode, Challenge, Target, undefined);
        {ok, {challenge, Challenge, Target, Dialer}} ->
            check_c(Mode, Challenge, Target, Dialer);
        _Badpacket ->
            {error, ?BADPACKET}
    end.

check_c(bound, _Challenge, _Target, undefined) ->
    %% The dialer does not use `cluster_secret':
    {error, ?UNAUTHORIZED};
check_c(bound, Challenge, Target, Dialer) when byte_size(Challenge) =:= ?BOUND_CHALLENGE_SIZE ->
    check_target(Target, new_handshake(Dialer, Target, Challenge));
check_c(legacy, Challenge, undefined, Dialer) when ?IS_STAGE2_CHALLENGE(Challenge) ->
    %% Old style of challenge packet that doesn't
    %% include the node name. We just hope the client
    %% knows where it's going:
    ?tp(gen_rpc_auth_cr_v1_fallback, #{}),
    {ok, new_handshake(Dialer, local_name(), Challenge)};
check_c(legacy, Challenge, Target, Dialer) when ?IS_STAGE2_CHALLENGE(Challenge) ->
    check_target(Target, new_handshake(Dialer, Target, Challenge));
check_c(_Mode, _Challenge, _Target, _Dialer) ->
    {error, ?BADPACKET}.

check_target(Target, Handshake) ->
    case Target =:= local_name() of
        true ->
            {ok, Handshake};
        false ->
            {error, ?BADNODE}
    end.

-spec new_handshake(binary() | undefined, binary(), challenge()) -> #handshake{}.
new_handshake(Dialer, Acceptor, DialerChallenge) ->
    #handshake{ dialer = Dialer
              , acceptor = Acceptor
              , dialer_challenge = DialerChallenge
              , acceptor_challenge = undefined
              }.

-spec make_cr(auth(), #handshake{}) -> {#handshake{}, packet()}.
make_cr(Auth, Handshake0) ->
    NewChallenge = crypto:strong_rand_bytes(?SERVER_CHALLENGE_SIZE),
    Handshake = Handshake0#handshake{acceptor_challenge = NewChallenge},
    Response = response(Auth, acceptor, Handshake),
    {Handshake, gen_rpc_auth_proto:encode({challenge_response, Response, NewChallenge})}.

-spec check_cr(auth(), #handshake{}, packet()) -> {ok, #handshake{}} | {error, auth_error()}.
check_cr({Mode, _Secret} = Auth, Handshake0, Packet) ->
    case gen_rpc_auth_proto:decode(Packet) of
        {ok, {challenge_response, _Response, NewChallenge}}
          when Mode =:= bound, byte_size(NewChallenge) =/= ?SERVER_CHALLENGE_SIZE ->
            {error, ?BADPACKET};
        {ok, {challenge_response, Response, NewChallenge}} ->
            Handshake = Handshake0#handshake{acceptor_challenge = NewChallenge},
            case check_response(Auth, acceptor, Handshake, Response) of
                true ->
                    {ok, Handshake};
                false ->
                    {error, ?UNAUTHORIZED}
            end;
        {ok, badnode} ->
            {error, ?BADNODE};
        _Badpacket ->
            {error, ?BADPACKET}
    end.

-spec make_r(auth(), #handshake{}) -> packet().
make_r(Auth, Handshake) ->
    gen_rpc_auth_proto:encode({response, response(Auth, dialer, Handshake)}).

-spec check_r(auth(), #handshake{}, packet()) -> ok | {error, auth_error()}.
check_r(Auth, Handshake, Packet) ->
    case gen_rpc_auth_proto:decode(Packet) of
        {ok, {response, Response}} ->
            case check_response(Auth, dialer, Handshake, Response) of
                true ->
                    ok;
                false ->
                    {error, ?UNAUTHORIZED}
            end;
        _Badpacket ->
            {error, ?BADPACKET}
    end.

%% The response that the node in the given role makes.
-spec response(auth(), role(), #handshake{}) -> binary().
response({legacy, Secret}, acceptor, #handshake{dialer_challenge = Challenge}) ->
    legacy_response(Secret, Challenge);
response({legacy, Secret}, dialer, #handshake{acceptor_challenge = Challenge}) ->
    legacy_response(Secret, Challenge);
response({bound, Secret}, Role, Handshake) ->
    crypto:mac(hmac, sha256, Secret, encode_bound(Role, Handshake)).

-spec legacy_response(secret(), challenge()) -> binary().
legacy_response(Secret, Challenge) ->
    crypto:hash(sha256, [Secret, Challenge]).

%% What a `bound' response covers. Every field has its size in front of it, so
%% two different inputs never give the same bytes. The first field is the
%% version of this encoding.
-spec encode_bound(role(), #handshake{}) -> iodata().
encode_bound(Role, #handshake{ dialer = Dialer
                             , acceptor = Acceptor
                             , dialer_challenge = DialerChallenge
                             , acceptor_challenge = AcceptorChallenge
                             }) ->
    Fields = [ <<"gen_rpc_bound_v1">>
             , atom_to_binary(Role, utf8)
             , Dialer
             , Acceptor
             , DialerChallenge
             , AcceptorChallenge
             ],
    [[<<(byte_size(Field)):32>>, Field] || Field <- Fields].

-spec check_response(auth(), role(), #handshake{}, binary()) -> boolean().
check_response(Auth, Role, Handshake, Response) ->
    compare_binaries(Response, response(Auth, Role, Handshake)).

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

%% An invalid `cluster_secret' is an error. Using the cookie instead would hide
%% the mistake. The value itself is never logged.
-spec auth() -> {ok, auth()} | {error, auth_error()}.
auth() ->
    case cluster_secret() of
        {ok, undefined} ->
            {ok, {legacy, get_cookie()}};
        {ok, Secret} ->
            {ok, {bound, Secret}};
        error ->
            ?tp(error, gen_rpc_invalid_cluster_secret, #{domain => ?D_AUTH}),
            {error, ?BADSECRET}
    end.

%% The secret is a binary, or a flat list of bytes.
-spec cluster_secret() -> {ok, secret() | undefined} | error.
cluster_secret() ->
    case application:get_env(?APP, cluster_secret, undefined) of
        Unset when Unset =:= undefined; Unset =:= ""; Unset =:= <<>> ->
            {ok, undefined};
        Secret when is_binary(Secret) ->
            {ok, Secret};
        Secret ->
            case is_byte_list(Secret) of
                true -> {ok, list_to_binary(Secret)};
                false -> error
            end
    end.

is_byte_list([Byte | Rest]) when is_integer(Byte), Byte >= 0, Byte =< 255 ->
    is_byte_list(Rest);
is_byte_list(Rest) ->
    Rest =:= [].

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

-spec stage1_v1() -> {#handshake{}, packet()}.
stage1_v1() ->
    Challenge = rand_bytes(),
    {new_handshake(undefined, local_name(), Challenge),
     gen_rpc_auth_proto:encode({challenge, Challenge, undefined})}.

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
    ?assertMatch({ok, {_, _}}, stage2(Auth, mk_c_packet(Ok))).

%% The debug event of stage 2 does not contain the data of the peer.
stage2_trace_result_test() ->
    Challenge = crypto:strong_rand_bytes(1000),
    Result = stage2({legacy, <<"cookie">>}, mk_c_packet(Challenge)),
    ?assertMatch({ok, {#handshake{dialer_challenge = Challenge}, _}}, Result),
    ?assertEqual(ok, stage2_trace_result(Result)),
    ?assertEqual({error, ?BADNODE}, stage2_trace_result({error, ?BADNODE})).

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

check_legacy_response(Secret, Challenge, Response) ->
    Handshake = #handshake{ acceptor = local_name()
                          , dialer_challenge = <<>>
                          , acceptor_challenge = Challenge
                          },
    check_response({legacy, Secret}, dialer, Handshake, Response).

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
                {Client, P1} = stage1({legacy, Secret}, node()),
                {ok, {Server, P2}} = stage2({legacy, Secret}, P1),
                {ok, P3} = stage3({legacy, Secret}, Client, P2),
                ok =:= stage4({legacy, Secret}, Server, P3)
            end).

auth_flow_ok_test() ->
    ?assert(proper:quickcheck(auth_flow_ok_prop(), 100)).

%% Check normal flow of authentication (same shared secret), but without node name in the first packet
auth_flow_ok_v1_prop() ->
    ?FORALL(Secret, binary(),
            begin
                {Client, P1} = stage1_v1(),
                {ok, {Server, P2}} = stage2({legacy, Secret}, P1),
                {ok, P3} = stage3({legacy, Secret}, Client, P2),
                ok =:= stage4({legacy, Secret}, Server, P3)
            end).

auth_flow_ok_v1_test() ->
    ?assert(proper:quickcheck(auth_flow_ok_v1_prop(), 100)).

%% Check exceptional flow when the client tries to connect to a wrong server:
auth_flow_wrong_server_fail_test() ->
    Auth = {legacy, <<"cookie">>},
    {_Client, P1} = stage1(Auth, 'badnode@localhost'),
    ?assertMatch({error, ?BADNODE}, stage2(Auth, P1)).

%% Check exceptional flow when the server's secret is incorrect:
auth_flow_server_fail_prop() ->
    ?FORALL({Secret1, Secret2}, {binary(), binary()},
            ?IMPLIES(Secret1 =/= Secret2,
                     begin
                         {Client, P1} = stage1({legacy, Secret1}, node()),
                         {ok, {_Server, P2}} = stage2({legacy, Secret1}, P1),
                         ?assertMatch({error, _}, stage3({legacy, Secret2}, Client, P2)),
                         true
                     end)).

auth_flow_server_fail_test() ->
    ?assert(proper:quickcheck(auth_flow_server_fail_prop(), 100)).

%% Check exceptional flow when the server's secret is incorrect (v1):
auth_flow_server_fail_v1_prop() ->
    ?FORALL({Secret1, Secret2}, {binary(), binary()},
            ?IMPLIES(Secret1 =/= Secret2,
                     begin
                         {Client, P1} = stage1_v1(),
                         {ok, {_Server, P2}} = stage2({legacy, Secret1}, P1),
                         ?assertMatch({error, _}, stage3({legacy, Secret2}, Client, P2)),
                         true
                     end)).

auth_flow_server_fail_v1_test() ->
    ?assert(proper:quickcheck(auth_flow_server_fail_v1_prop(), 100)).

%% Check exceptional flow when the client's secret is incorrect:
auth_flow_client_fail_prop() ->
    ?FORALL({Secret1, Secret2}, {binary(), binary()},
            ?IMPLIES(Secret1 =/= Secret2,
                     begin
                         {Client, P1} = stage1({legacy, Secret1}, node()),
                         {ok, {Server, P2}} = stage2({legacy, Secret1}, P1),
                         {ok, P3} = stage3({legacy, Secret1}, Client, P2),
                         ?assertMatch({error, _}, stage4({legacy, Secret2}, Server, P3)),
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
                      {ok, gen_rpc_auth_proto:encode(
                             {response, legacy_response(?TEST_COOKIE, ServerChallenge)})}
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
                ?assertEqual({ok, {legacy, ?TEST_COOKIE}}, auth()),
                lists:foreach(
                  fun(Value) ->
                          Set(Value),
                          ?assertEqual(ok, check_config()),
                          ?assertEqual({ok, {legacy, ?TEST_COOKIE}}, auth())
                  end,
                  ["", <<>>, undefined])
        end},
       {"a string and a binary are the same secret",
        fun() ->
                lists:foreach(
                  fun(Value) ->
                          Set(Value),
                          ?assertEqual(ok, check_config()),
                          ?assertEqual({ok, {bound, <<"secret", 255>>}}, auth())
                  end,
                  ["secret" ++ [255], <<"secret", 255>>])
        end},
       {"any other value is an error, the cookie is not used",
        fun() ->
                lists:foreach(
                  fun(Value) ->
                          Set(Value),
                          ?assertEqual({error, invalid_cluster_secret}, check_config()),
                          ?assertEqual({error, ?BADSECRET}, auth())
                  end,
                  [ secret, 42, {secret, "x"}, #{}, <<1:1>>, fun() -> "secret" end
                  , [256], [-1], ["sec", "ret"], [""], [<<>>], [<<"secret">>], [$a | $b]
                  ])
        end} ]}.

-define(BOUND, {bound, ?TEST_SECRET}).

%% A handshake after both challenges are known.
test_handshake() ->
    #handshake{ dialer = <<"a@host">>
              , acceptor = <<"bb@host">>
              , dialer_challenge = <<"c1">>
              , acceptor_challenge = <<"cc2">>
              }.

%% The legacy response is the same as in the earlier releases: it covers only
%% the challenge of the peer.
legacy_response_test() ->
    Auth = {legacy, <<"cookie">>},
    lists:foreach(
      fun(Dialer) ->
              Handshake = (test_handshake())#handshake{dialer = Dialer},
              ?assertEqual(crypto:hash(sha256, <<"cookie", "c1">>),
                           response(Auth, acceptor, Handshake)),
              ?assertEqual(crypto:hash(sha256, <<"cookie", "cc2">>),
                           response(Auth, dialer, Handshake))
      end,
      [undefined, <<"a@host">>]).

%% A dialer without `cluster_secret' sends the same packet as earlier releases.
legacy_challenge_packet_test() ->
    {#handshake{dialer_challenge = Challenge}, Packet} = stage1({legacy, <<"cookie">>}, 'b@host'),
    Term = term_to_binary({gen_rpc_authenticate_c, Challenge}, [{minor_version, 2}]),
    ?assertEqual(<<Term/binary, 6:16, "b@host">>, Packet).

%% A dialer with `cluster_secret' sends the target name, then its own name.
bound_challenge_packet_test() ->
    {#handshake{dialer_challenge = Challenge}, Packet} = stage1(?BOUND, 'b@host'),
    ?assertEqual(?BOUND_CHALLENGE_SIZE, byte_size(Challenge)),
    ?assertNotEqual(<<"b@host">>, local_name()),
    ?assertEqual({ok, {challenge, Challenge, <<"b@host">>, local_name()}},
                 gen_rpc_auth_proto:decode(Packet)).

%% Known responses, computed with another implementation of HMAC-SHA256 and of
%% the encoding.
bound_response_known_value_test() ->
    Handshake = #handshake{ dialer = <<"a@host">>
                          , acceptor = <<"bb@host">>
                          , dialer_challenge = list_to_binary(lists:seq(0, 31))
                          , acceptor_challenge = list_to_binary(lists:seq(100, 162))
                          },
    ?assertEqual(<<16#cdb4552eba53ad2d32d8e7d61a5951f20f8fc051a6b7eac299747d7643413fb5:256>>,
                 response(?BOUND, dialer, Handshake)),
    ?assertEqual(<<16#8a7ac0ece0425e70f663b9aa166023489ec8132d249239168e5e95400b547abe:256>>,
                 response(?BOUND, acceptor, Handshake)).

%% The exact bytes of a bound response. Nodes of different releases must agree
%% on them, so a change here is a change of the protocol.
bound_response_format_test() ->
    Input = fun(Role) ->
                    <<16:32, "gen_rpc_bound_v1", (byte_size(Role)):32, Role/binary,
                      6:32, "a@host", 7:32, "bb@host", 2:32, "c1", 3:32, "cc2">>
            end,
    ?assertEqual(crypto:mac(hmac, sha256, ?TEST_SECRET, Input(<<"dialer">>)),
                 response(?BOUND, dialer, test_handshake())),
    ?assertEqual(crypto:mac(hmac, sha256, ?TEST_SECRET, Input(<<"acceptor">>)),
                 response(?BOUND, acceptor, test_handshake())).

%% A bound response depends on the role and on every field of the handshake.
bound_response_prop() ->
    ?FORALL({A, B, C1, C2, Role, Other},
            {binary(), binary(), binary(), binary(), oneof([dialer, acceptor]), non_empty(binary())},
            begin
                H = #handshake{ dialer = A
                              , acceptor = B
                              , dialer_challenge = C1
                              , acceptor_challenge = C2
                              },
                OtherRole = case Role of dialer -> acceptor; acceptor -> dialer end,
                Response = response(?BOUND, Role, H),
                Changed =
                    [ response(?BOUND, OtherRole, H)
                    , response(?BOUND, Role, H#handshake{dialer = <<A/binary, Other/binary>>})
                    , response(?BOUND, Role, H#handshake{acceptor = <<B/binary, Other/binary>>})
                    , response(?BOUND, Role, H#handshake{dialer_challenge = <<C1/binary, Other/binary>>})
                    , response(?BOUND, Role, H#handshake{acceptor_challenge = <<C2/binary, Other/binary>>})
                    , response({legacy, ?TEST_SECRET}, Role, H)
                    ],
                check_response(?BOUND, Role, H, Response)
                    andalso not lists:member(Response, Changed)
            end).

bound_response_test() ->
    ?assert(proper:quickcheck(bound_response_prop(), 200)).

%% The same bytes divided differently between the fields give another response.
bound_response_field_boundary_test() ->
    Responses = [response(?BOUND, dialer, #handshake{ dialer = A
                                                    , acceptor = B
                                                    , dialer_challenge = C1
                                                    , acceptor_challenge = C2
                                                    })
                 || {A, B, C1, C2} <- [ {<<"ab">>, <<"c">>, <<"d">>, <<"e">>}
                                      , {<<"a">>, <<"bc">>, <<"d">>, <<"e">>}
                                      , {<<"a">>, <<"b">>, <<"cd">>, <<"e">>}
                                      , {<<"a">>, <<"b">>, <<"c">>, <<"de">>}
                                      , {<<"b">>, <<"a">>, <<"c">>, <<"de">>}
                                      ]],
    ?assertEqual(length(Responses), length(lists:usort(Responses))).

bound_flow_ok_prop() ->
    ?FORALL(Secret, non_empty(binary()),
            begin
                Auth = {bound, Secret},
                {Client, P1} = stage1(Auth, node()),
                {ok, {Server, P2}} = stage2(Auth, P1),
                {ok, P3} = stage3(Auth, Client, P2),
                ok =:= stage4(Auth, Server, P3)
            end).

bound_flow_ok_test() ->
    ?assert(proper:quickcheck(bound_flow_ok_prop(), 100)).

bound_flow_wrong_secret_test() ->
    Other = {bound, <<"other">>},
    {Client, P1} = stage1(?BOUND, node()),
    {ok, {Server, P2}} = stage2(?BOUND, P1),
    ?assertEqual({error, ?UNAUTHORIZED}, stage3(Other, Client, P2)),
    {ok, P3} = stage3(?BOUND, Client, P2),
    ?assertEqual({error, ?UNAUTHORIZED}, stage4(Other, Server, P3)).

bound_flow_wrong_server_test() ->
    {_Client, P1} = stage1(?BOUND, 'badnode@localhost'),
    ?assertEqual({error, ?BADNODE}, stage2(?BOUND, P1)).

%% Only one size of the challenge of the dialer is accepted.
bound_stage2_challenge_size_test() ->
    Packet = fun(Size) ->
                     Challenge = crypto:strong_rand_bytes(Size),
                     gen_rpc_auth_proto:encode(
                       {challenge, Challenge, local_name(), <<"a@host">>})
             end,
    ?assertMatch({ok, {#handshake{dialer = <<"a@host">>}, _}},
                 stage2(?BOUND, Packet(?BOUND_CHALLENGE_SIZE))),
    [?assertEqual({error, ?BADPACKET}, stage2(?BOUND, Packet(Size)))
     || Size <- [0, ?MIN_CHALLENGE_SIZE, ?BOUND_CHALLENGE_SIZE - 1, ?BOUND_CHALLENGE_SIZE + 1,
                 ?SERVER_CHALLENGE_SIZE, ?MAX_CHALLENGE_SIZE]],
    ok.

%% Only one size of the challenge of the acceptor is accepted.
bound_stage3_challenge_size_test() ->
    {Client, _} = stage1(?BOUND, 'b@host'),
    Reply = fun(Size) ->
                    Challenge = crypto:strong_rand_bytes(Size),
                    Response = response(?BOUND, acceptor,
                                        Client#handshake{acceptor_challenge = Challenge}),
                    gen_rpc_auth_proto:encode({challenge_response, Response, Challenge})
            end,
    ?assertMatch({ok, _}, stage3(?BOUND, Client, Reply(?SERVER_CHALLENGE_SIZE))),
    [?assertEqual({error, ?BADPACKET}, stage3(?BOUND, Client, Reply(Size)))
     || Size <- [0, ?SERVER_CHALLENGE_SIZE - 1, ?SERVER_CHALLENGE_SIZE + 1]],
    ok.

%% `challenge_size' has an effect in legacy mode only.
challenge_size_test_() ->
    {foreach, fun() -> ok end, fun(_) -> application:unset_env(?APP, challenge_size) end,
     [fun() ->
              application:set_env(?APP, challenge_size, Configured),
              lists:foreach(
                fun({Auth, Expected}) ->
                        {#handshake{dialer_challenge = C1} = Client, P1} = stage1(Auth, node()),
                        ?assertEqual(Expected, byte_size(C1)),
                        {ok, {Server, P2}} = stage2(Auth, P1),
                        {ok, P3} = stage3(Auth, Client, P2),
                        ?assertEqual(ok, stage4(Auth, Server, P3))
                end,
                [{{legacy, <<"cookie">>}, Legacy}, {?BOUND, ?BOUND_CHALLENGE_SIZE}])
      end || {Configured, Legacy} <- [{8, 8}, {20, 32}, {?SERVER_CHALLENGE_SIZE, 64}, {128, 128}]]}.

%% The response of an acceptor is not valid as the response of a dialer, and
%% the other way around, also when the names and the challenges are the same.
bound_response_of_other_role_test() ->
    {Client, P1} = stage1(?BOUND, node()),
    {ok, {Server, P2}} = stage2(?BOUND, P1),
    {ok, {challenge_response, AcceptorResponse, C2}} = gen_rpc_auth_proto:decode(P2),
    ?assertEqual({error, ?UNAUTHORIZED},
                 stage4(?BOUND, Server, gen_rpc_auth_proto:encode({response, AcceptorResponse}))),
    DialerResponse = response(?BOUND, dialer, Server),
    ?assertEqual({error, ?UNAUTHORIZED},
                 stage3(?BOUND, Client,
                        gen_rpc_auth_proto:encode({challenge_response, DialerResponse, C2}))),
    ?assertEqual(ok,
                 stage4(?BOUND, Server, gen_rpc_auth_proto:encode({response, DialerResponse}))).

%% A dialer does not respond to a challenge that the acceptor did not cover
%% with its own response.
bound_other_acceptor_challenge_test() ->
    {Client, P1} = stage1(?BOUND, node()),
    {ok, {_Server, P2}} = stage2(?BOUND, P1),
    {ok, {challenge_response, Response, _}} = gen_rpc_auth_proto:decode(P2),
    Other = crypto:strong_rand_bytes(?SERVER_CHALLENGE_SIZE),
    ?assertEqual({error, ?UNAUTHORIZED},
                 stage3(?BOUND, Client,
                        gen_rpc_auth_proto:encode({challenge_response, Response, Other}))).

%% The packets of one handshake are not valid in another handshake between the
%% same nodes.
bound_packets_of_other_handshake_test() ->
    {Client1, P1} = stage1(?BOUND, node()),
    {ok, {Server1, P2}} = stage2(?BOUND, P1),
    {ok, P3} = stage3(?BOUND, Client1, P2),
    ?assertEqual(ok, stage4(?BOUND, Server1, P3)),
    {Client2, _} = stage1(?BOUND, node()),
    ?assertEqual({error, ?UNAUTHORIZED}, stage3(?BOUND, Client2, P2)),
    {ok, {Server2, _}} = stage2(?BOUND, P1),
    ?assertEqual({error, ?UNAUTHORIZED}, stage4(?BOUND, Server2, P3)).

%% A response made for a connection with one node is not valid for a
%% connection with another node.
bound_response_for_other_node_test() ->
    %% This node is the acceptor:
    P1 = gen_rpc_auth_proto:encode(
           {challenge, crypto:strong_rand_bytes(?BOUND_CHALLENGE_SIZE), local_name(), <<"a@host">>}),
    {ok, {Server, _}} = stage2(?BOUND, P1),
    [?assertEqual({error, ?UNAUTHORIZED}, stage4(?BOUND, Server, make_r(?BOUND, Other)))
     || Other <- [ Server#handshake{acceptor = <<"x@host">>}
                 , Server#handshake{dialer = <<"x@host">>}
                 ]],
    ?assertEqual(ok, stage4(?BOUND, Server, make_r(?BOUND, Server))),
    %% This node is the dialer:
    {Client, _} = stage1(?BOUND, 'b@host'),
    Reply = fun(Handshake) -> {_, P2} = make_cr(?BOUND, Handshake), P2 end,
    [?assertEqual({error, ?UNAUTHORIZED}, stage3(?BOUND, Client, Reply(Other)))
     || Other <- [ Client#handshake{acceptor = <<"x@host">>}
                 , Client#handshake{dialer = <<"x@host">>}
                 ]],
    ?assertMatch({ok, _}, stage3(?BOUND, Client, Reply(Client))).

%% A node with `cluster_secret' and a node without it refuse each other, even
%% when the cookie has the same value as `cluster_secret'.
bound_and_legacy_test() ->
    Legacy = {legacy, ?TEST_SECRET},
    %% Bound acceptor. Both forms of the legacy challenge are refused:
    {LegacyClient, P1} = stage1(Legacy, node()),
    ?assertEqual({error, ?UNAUTHORIZED}, stage2(?BOUND, P1)),
    {_, P1V1} = stage1_v1(),
    ?assertEqual({error, ?UNAUTHORIZED}, stage2(?BOUND, P1V1)),
    %% Bound acceptor, legacy response to its challenge:
    {Client, P1Bound} = stage1(?BOUND, node()),
    {ok, {Server, _}} = stage2(?BOUND, P1Bound),
    ?assertEqual({error, ?UNAUTHORIZED}, stage4(?BOUND, Server, make_r(Legacy, Server))),
    %% Bound dialer, legacy acceptor:
    {ok, {_, P2Legacy}} = stage2(Legacy, P1Bound),
    ?assertEqual({error, ?UNAUTHORIZED}, stage3(?BOUND, Client, P2Legacy)),
    %% Legacy dialer, bound response:
    {_, P2Bound} = make_cr(?BOUND, LegacyClient),
    ?assertEqual({error, ?UNAUTHORIZED}, stage3(Legacy, LegacyClient, P2Bound)).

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
                ?assertEqual({ok, ok}, run_handshake(fun() -> ok end)),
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
        end},
       {"nothing is sent when cluster_secret is invalid",
        fun() ->
                {_, Packet} = stage1(?BOUND, node()),
                scripted_recv([{ok, Packet}, {error, closed}]),
                application:set_env(?APP, cluster_secret, 42),
                ?assertEqual({error, ?BADSECRET},
                             authenticate_client(mock_driver, socket, peer)),
                ?assertEqual({error, ?BADSECRET},
                             authenticate_server_cr(mock_driver, node(), socket)),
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
