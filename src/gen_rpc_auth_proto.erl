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

%% @doc The packets of the authentication handshake.
%%
%% A connection is authenticated with three packets:
%%
%% ```
%%   dialer                                   acceptor
%%     | ---- {challenge, C1, To, From} --------> |
%%     | <--- {challenge_response, R1, C2} ------ |    or `badnode'
%%     | ---- {response, R2} -------------------> |
%% '''
%%
%% `C1' and `C2' are challenges, `R1' and `R2' are the responses to them, `To'
%% is the name of the node that the dialer wants to reach, and `From' is the
%% name of the dialer. All of them are binaries. A dialer of an old release
%% sends no node name. A dialer sends `From' only when `cluster_secret' is set.
%%
%% On the wire, each packet is a tuple in the Erlang external term format,
%% because the first releases built the packets with `term_to_binary/1':
%%
%% ```
%%   challenge            {gen_rpc_authenticate_c, C1}, then ToSize:16, To,
%%                        then FromSize:16, From
%%   challenge_response   {gen_rpc_authenticate_cr, R1, C2}
%%   response             {gen_rpc_authenticate_r, R2}
%%   badnode              {error, {badrpc, badnode}}
%% '''
%%
%% This module builds and parses these bytes itself. It does not call
%% `term_to_binary/1' or `binary_to_term/2', which handle every kind of term:
%% a packet is made of atoms, binaries and small tuples only, and `decode/1'
%% refuses anything else. The bytes on the wire are the same as before, so
%% nodes of other releases can still authenticate.
%%
%% `decode/1' ignores the bytes after a packet. A later release can add data
%% there, as was done with the node names after the challenge.
-module(gen_rpc_auth_proto).

-export([encode/1, decode/1]).

-export_type([packet/0]).

-type packet() ::
        %% `To' is `undefined' when the dialer sent no node name.
        {challenge, Challenge :: binary(), To :: binary() | undefined}
      | {challenge, Challenge :: binary(), To :: binary(), From :: binary()}
      | {challenge_response, Response :: binary(), Challenge :: binary()}
      | {response, Response :: binary()}
      | badnode.

%% External term format.
-define(VERSION, 131).
-define(SMALL_TUPLE_EXT, 104).
-define(BINARY_EXT, 109).
-define(SMALL_ATOM_UTF8_EXT, 119).
-define(ATOM_UTF8_EXT, 118).
%% Atom encodings of older Erlang/OTP releases. They are decoded, never sent.
-define(SMALL_ATOM_EXT, 115).
-define(ATOM_EXT, 100).

%% Size in bits of the length field of a node name.
-define(NODE_SIZE_BITS, 16).

%% Limits of what `decode/1' accepts.
%% Deepest tuple nesting: `{error, {badrpc, badnode}}'.
-define(MAX_TUPLE_DEPTH, 2).
%% Largest tuple: `{gen_rpc_authenticate_cr, Response, Challenge}'.
-define(MAX_TUPLE_ARITY, 3).

%%================================================================================
%% API
%%================================================================================

-spec encode(packet()) -> binary().
encode({challenge, Challenge, To}) ->
    Term = encode_term({gen_rpc_authenticate_c, Challenge}),
    <<Term/binary, (encode_node(To))/binary>>;
encode({challenge, Challenge, To, From}) when is_binary(To), is_binary(From) ->
    <<(encode({challenge, Challenge, To}))/binary, (encode_node(From))/binary>>;
encode({challenge_response, Response, Challenge}) ->
    encode_term({gen_rpc_authenticate_cr, Response, Challenge});
encode({response, Response}) ->
    encode_term({gen_rpc_authenticate_r, Response});
encode(badnode) ->
    encode_term({error, {badrpc, badnode}}).

-spec decode(binary()) -> {ok, packet()} | error.
decode(Packet) ->
    case decode_term(Packet) of
        {ok, {gen_rpc_authenticate_c, Challenge}, Rest} when is_binary(Challenge) ->
            decode_nodes(Challenge, Rest);
        {ok, {gen_rpc_authenticate_cr, Response, Challenge}, _Rest}
          when is_binary(Response), is_binary(Challenge) ->
            {ok, {challenge_response, Response, Challenge}};
        {ok, {gen_rpc_authenticate_r, Response}, _Rest} when is_binary(Response) ->
            {ok, {response, Response}};
        {ok, {error, {badrpc, badnode}}, _Rest} ->
            {ok, badnode};
        _ ->
            error
    end.

%%================================================================================
%% Node names
%%================================================================================

%% The node names follow the challenge term. Each is a length and the name.
encode_node(undefined) ->
    <<>>;
encode_node(Node) when byte_size(Node) < (1 bsl ?NODE_SIZE_BITS) ->
    <<(byte_size(Node)):?NODE_SIZE_BITS, Node/binary>>.

%% Releases without `From' ignore all bytes after `To'. Bytes that are not a
%% complete name are therefore not an error: the packet just has no `From'.
%%
%% A packet without `From' is the same tuple as in the releases before `From'
%% was added. This module and `gen_rpc_auth' can then be upgraded one after the
%% other on a running node.
decode_nodes(Challenge, <<>>) ->
    {ok, {challenge, Challenge, undefined}};
decode_nodes(Challenge, <<ToSize:?NODE_SIZE_BITS, To:ToSize/binary,
                          FromSize:?NODE_SIZE_BITS, From:FromSize/binary, _/binary>>) ->
    {ok, {challenge, Challenge, To, From}};
decode_nodes(Challenge, <<ToSize:?NODE_SIZE_BITS, To:ToSize/binary, _/binary>>) ->
    {ok, {challenge, Challenge, To}};
decode_nodes(_Challenge, _Rest) ->
    error.

%%================================================================================
%% External term format: atoms, binaries and small tuples
%%================================================================================

-spec encode_term(tuple()) -> binary().
encode_term(Term) ->
    iolist_to_binary([?VERSION, encode_element(Term)]).

encode_element(Tuple)
  when is_tuple(Tuple), tuple_size(Tuple) > 0, tuple_size(Tuple) =< ?MAX_TUPLE_ARITY ->
    [?SMALL_TUPLE_EXT, tuple_size(Tuple) | [encode_element(E) || E <- tuple_to_list(Tuple)]];
encode_element(Bin) when is_binary(Bin) ->
    [<<?BINARY_EXT, (byte_size(Bin)):32>>, Bin];
encode_element(Atom) when is_atom(Atom) ->
    Name = atom_to_binary(Atom, utf8),
    [?SMALL_ATOM_UTF8_EXT, byte_size(Name), Name].

%% Decode the term at the start of a packet. Returns the term and the bytes
%% after it. An atom is never created: a name that is not an existing atom is
%% refused.
-spec decode_term(binary()) -> {ok, term(), Rest :: binary()} | error.
decode_term(Packet) ->
    case byte_at(Packet, 0) of
        ?VERSION ->
            case decode_element(Packet, 1, ?MAX_TUPLE_DEPTH) of
                {ok, Term, End} ->
                    {ok, Term, binary:part(Packet, End, byte_size(Packet) - End)};
                error ->
                    error
            end;
        _ ->
            error
    end.

%% Decode the term that starts at byte `Pos' of the packet. Returns the term
%% and the position of the first byte after it. `RemainingDepth' is how many
%% more levels of tuples may follow.
decode_element(Packet, Pos, RemainingDepth) ->
    case byte_at(Packet, Pos) of
        %% No packet has an empty tuple.
        ?SMALL_TUPLE_EXT when RemainingDepth > 0 ->
            case byte_at(Packet, Pos + 1) of
                Arity when is_integer(Arity), Arity > 0, Arity =< ?MAX_TUPLE_ARITY ->
                    decode_elements(Arity, Packet, Pos + 2, RemainingDepth - 1, []);
                _ ->
                    error
            end;
        ?BINARY_EXT ->
            decode_sized(Packet, Pos + 1, 4, binary);
        ?SMALL_ATOM_UTF8_EXT ->
            decode_sized(Packet, Pos + 1, 1, utf8);
        ?ATOM_UTF8_EXT ->
            decode_sized(Packet, Pos + 1, 2, utf8);
        ?SMALL_ATOM_EXT ->
            decode_sized(Packet, Pos + 1, 1, latin1);
        ?ATOM_EXT ->
            decode_sized(Packet, Pos + 1, 2, latin1);
        _ ->
            error
    end.

decode_elements(N, _Packet, Pos, _RemainingDepth, Acc) when N =< 0 ->
    {ok, list_to_tuple(lists:reverse(Acc)), Pos};
decode_elements(N, Packet, Pos, RemainingDepth, Acc) ->
    case decode_element(Packet, Pos, RemainingDepth) of
        {ok, Term, End} ->
            decode_elements(N - 1, Packet, End, RemainingDepth, [Term | Acc]);
        error ->
            error
    end.

%% Decode a size field of `SizeBytes' bytes at `Pos' and the data of that
%% size after it: a binary, or the name of an atom in the given encoding.
decode_sized(Packet, Pos, SizeBytes, Type) ->
    DataPos = Pos + SizeBytes,
    case DataPos =< byte_size(Packet) of
        true ->
            Size = binary:decode_unsigned(binary:part(Packet, Pos, SizeBytes)),
            End = DataPos + Size,
            case End =< byte_size(Packet) of
                true ->
                    decode_data(binary:part(Packet, DataPos, Size), Type, End);
                false ->
                    error
            end;
        false ->
            error
    end.

decode_data(Bin, binary, End) ->
    {ok, Bin, End};
decode_data(Name, Encoding, End) ->
    try
        {ok, binary_to_existing_atom(Name, Encoding), End}
    catch
        error:badarg ->
            error
    end.

byte_at(Packet, Pos) when Pos < byte_size(Packet) ->
    binary:at(Packet, Pos);
byte_at(_Packet, _Pos) ->
    eof.
