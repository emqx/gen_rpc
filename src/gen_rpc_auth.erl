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
-include("gen_rpc_auth.hrl").
-include_lib("snabbkaffe/include/trace.hrl").

-define(log(Level, Msg, Data), ?LOG(Level, ?T_AUTH, Msg, Data)).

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

-type port_number() :: 0..65535.

%% The packets are built and parsed by `gen_rpc_auth_proto'.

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

%% The secret is a binary, or a flat list of bytes. It has at least
%% ?MIN_CLUSTER_SECRET_SIZE bytes.
-spec cluster_secret() -> {ok, secret() | undefined} | error.
cluster_secret() ->
    case application:get_env(?APP, cluster_secret, undefined) of
        Unset when Unset =:= undefined; Unset =:= ""; Unset =:= <<>> ->
            {ok, undefined};
        Secret when is_binary(Secret) ->
            check_secret_size(Secret);
        Secret ->
            case is_byte_list(Secret) of
                true -> check_secret_size(list_to_binary(Secret));
                false -> error
            end
    end.

check_secret_size(Secret) when byte_size(Secret) >= ?MIN_CLUSTER_SECRET_SIZE ->
    {ok, Secret};
check_secret_size(_Secret) ->
    error.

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
