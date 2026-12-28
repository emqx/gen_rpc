%%--------------------------------------------------------------------
%% Copyright (c) 2026 EMQ Technologies Co., Ltd. All Rights Reserved.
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

%% Definitions shared by `gen_rpc_auth' and its unit tests.

-ifndef(GEN_RPC_AUTH_HRL).
-define(GEN_RPC_AUTH_HRL, true).

%% What a node knows about a handshake. It does not contain the secret. The
%% name of the dialer is `undefined' when the dialer did not send it, which is
%% possible in `legacy' mode only.
-record(handshake,
        { dialer             :: binary() | undefined
        , acceptor           :: binary()
        , dialer_challenge   :: binary()
        , acceptor_challenge :: binary() | undefined
        }).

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

%% Smallest size of `cluster_secret'.
-define(MIN_CLUSTER_SECRET_SIZE, 16).

-endif.
