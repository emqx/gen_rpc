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

-module(gen_rpc_auth_proto_tests).

-include_lib("proper/include/proper.hrl").
-include_lib("eunit/include/eunit.hrl").

%% The tags of the external term format that the packets use. They are defined
%% here again, so the tests do not depend on the values in the module.
-define(VERSION, 131).
-define(SMALL_TUPLE_EXT, 104).
-define(BINARY_EXT, 109).
-define(SMALL_ATOM_UTF8_EXT, 119).
-define(ATOM_UTF8_EXT, 118).
-define(SMALL_ATOM_EXT, 115).
-define(ATOM_EXT, 100).

%% Deepest tuple nesting in a packet: `{error, {badrpc, badnode}}'.
-define(MAX_TUPLE_DEPTH, 2).

%% A packet is the same bytes that term_to_binary/1 gives for the tuple of
%% the first releases, so a node of another release can decode it.
encode_prop() ->
    ?FORALL({A, B, To, From}, {binary(), binary(), node_name(), node_name()},
            begin
                ToSize = byte_size(To),
                FromSize = byte_size(From),
                C = reference_encode({gen_rpc_authenticate_c, A}),
                ?assertEqual(C, gen_rpc_auth_proto:encode({challenge, A, undefined})),
                ?assertEqual(<<C/binary, ToSize:16, To/binary>>,
                             gen_rpc_auth_proto:encode({challenge, A, To})),
                ?assertEqual(<<C/binary, ToSize:16, To/binary, FromSize:16, From/binary>>,
                             gen_rpc_auth_proto:encode({challenge, A, To, From})),
                ?assertEqual(reference_encode({gen_rpc_authenticate_cr, A, B}),
                             gen_rpc_auth_proto:encode({challenge_response, A, B})),
                ?assertEqual(reference_encode({gen_rpc_authenticate_r, A}),
                             gen_rpc_auth_proto:encode({response, A})),
                true
            end).

encode_test() ->
    ?assert(proper:quickcheck(encode_prop(), 500)),
    ?assertEqual(reference_encode({error, {badrpc, badnode}}), gen_rpc_auth_proto:encode(badnode)).

%% What term_to_binary/2 gives for a term, with atoms in UTF-8. This is the
%% default from Erlang/OTP 26.
reference_encode(Term) ->
    term_to_binary(Term, [{minor_version, 2}]).

%% Every packet is decoded to what was encoded.
roundtrip_prop() ->
    ?FORALL(Packet, packet(),
            {ok, Packet} =:= gen_rpc_auth_proto:decode(gen_rpc_auth_proto:encode(Packet))).

roundtrip_test() ->
    ?assert(proper:quickcheck(roundtrip_prop(), 500)).

%% Bytes after the node names are ignored.
decode_ignores_bytes_after_node_names_test() ->
    Decoded = {challenge, <<"challenge">>, <<"to@host">>, <<"from@host">>},
    ?assertEqual({ok, Decoded}, gen_rpc_auth_proto:decode(<<(gen_rpc_auth_proto:encode(Decoded))/binary, "more">>)).

%% A packet of a release that sends only the target name, or no name at all,
%% has no dialer name.
decode_without_dialer_name_test() ->
    C = term_to_binary({gen_rpc_authenticate_c, <<"challenge">>}),
    ?assertEqual({ok, {challenge, <<"challenge">>, undefined}}, gen_rpc_auth_proto:decode(C)),
    ?assertEqual({ok, {challenge, <<"challenge">>, <<"to@host">>}},
                 gen_rpc_auth_proto:decode(<<C/binary, 7:16, "to@host">>)).

%% Bytes after the target name that are not a complete dialer name are
%% ignored, as before the dialer name was added.
decode_ignores_incomplete_dialer_name_test() ->
    Decoded = {challenge, <<"challenge">>, <<"to@host">>},
    Packet = gen_rpc_auth_proto:encode(Decoded),
    lists:foreach(
      fun(Rest) ->
              ?assertEqual({ok, Decoded}, gen_rpc_auth_proto:decode(<<Packet/binary, Rest/binary>>))
      end,
      [<<0>>, <<"more">>, <<10:16, "from@host">>]).

%% A target name that is shorter than its length field says is refused.
decode_refuses_short_node_name_test() ->
    Packet = gen_rpc_auth_proto:encode({challenge, <<"challenge">>, undefined}),
    ?assertEqual(error, gen_rpc_auth_proto:decode(<<Packet/binary, 0>>)),
    ?assertEqual(error, gen_rpc_auth_proto:decode(<<Packet/binary, 10:16, "node@host">>)).

%% Erlang/OTP releases differ in how they encode an atom. All four atom
%% encodings are accepted, so peers on other releases can still authenticate.
decode_atom_encodings_test() ->
    Name = <<"gen_rpc_authenticate_r">>,
    Size = byte_size(Name),
    Response = <<"response">>,
    Atoms = [ <<?SMALL_ATOM_UTF8_EXT, Size, Name/binary>>
            , <<?ATOM_UTF8_EXT, Size:16, Name/binary>>
            , <<?SMALL_ATOM_EXT, Size, Name/binary>>
            , <<?ATOM_EXT, Size:16, Name/binary>>
            ],
    lists:foreach(
      fun(Atom) ->
              Packet = <<?VERSION, ?SMALL_TUPLE_EXT, 2, Atom/binary,
                         ?BINARY_EXT, (byte_size(Response)):32, Response/binary>>,
              ?assertEqual({ok, {response, Response}}, gen_rpc_auth_proto:decode(Packet))
      end,
      Atoms).

%% A tuple of the right shape with a field that is not a binary is refused.
decode_refuses_other_fields_test() ->
    Terms = [ {gen_rpc_authenticate_c, error}
            , {gen_rpc_authenticate_c, {<<"a">>, <<"b">>}}
            , {gen_rpc_authenticate_cr, <<"response">>, error}
            , {gen_rpc_authenticate_cr, error, <<"challenge">>}
            , {gen_rpc_authenticate_r, error}
            , {gen_rpc_authenticate_r, <<"a">>, <<"b">>}
            , {error, {badrpc, error}}
            , {error, badnode}
            , gen_rpc_authenticate_r
            ],
    lists:foreach(
      fun(Term) ->
              Packet = term_to_binary(Term),
              ?assertEqual({ok, Term, <<>>}, gen_rpc_auth_proto:decode_term(Packet)),
              ?assertEqual(error, gen_rpc_auth_proto:decode(Packet))
      end,
      Terms).

%% Only atoms, binaries and small tuples of those are decoded. Any other
%% term is refused, although binary_to_term/2 accepts it.
decode_refuses_other_terms_test() ->
    Terms = [ 1, -1, 1 bsl 64, 1.0, [], [a], "abc", <<1:1>>, #{}, #{a => b}
            , self(), make_ref(), fun erlang:node/0
            , {gen_rpc_authenticate_c, [<<"ab">>, <<"cd">>]}
            , {gen_rpc_authenticate_r, "abc"}
            , {}            %% fewer elements than any packet
            , {a, b, c, d}  %% more elements than any packet
            , {a, {b, {c}}} %% deeper than any packet
            ],
    lists:foreach(
      fun(Term) ->
              Packet = term_to_binary(Term),
              ?assertEqual(Term, binary_to_term(Packet, [safe])),
              ?assertEqual(error, gen_rpc_auth_proto:decode_term(Packet)),
              ?assertEqual(error, gen_rpc_auth_proto:decode(Packet))
      end,
      Terms).

%% A packet is accepted in its plain encoding only. The same term with a
%% large tuple header, or compressed, is refused, although binary_to_term/2
%% accepts both.
decode_refuses_other_encodings_test() ->
    Challenge = binary:copy(<<1>>, 128),
    Term = {gen_rpc_authenticate_c, Challenge},
    Plain = term_to_binary(Term),
    {<<?VERSION, ?SMALL_TUPLE_EXT, 2>>, Elements} = split_binary(Plain, 3),
    LargeTuple = <<?VERSION, 105, 2:32, Elements/binary>>,
    Compressed = term_to_binary(Term, [compressed]),
    ?assertMatch(<<?VERSION, 80, _/binary>>, Compressed),
    ?assertEqual({ok, {challenge, Challenge, undefined}}, gen_rpc_auth_proto:decode(Plain)),
    lists:foreach(
      fun(Packet) ->
              ?assertEqual(Term, binary_to_term(Packet, [safe])),
              ?assertEqual(error, gen_rpc_auth_proto:decode(Packet))
      end,
      [LargeTuple, Compressed]).

%% Truncated and malformed packets are refused without an exception.
decode_malformed_test() ->
    Packet = gen_rpc_auth_proto:encode({challenge_response, <<"response">>, <<"challenge">>}),
    lists:foreach(
      fun(Size) ->
              ?assertEqual(error, gen_rpc_auth_proto:decode(binary:part(Packet, 0, Size)))
      end,
      lists:seq(0, byte_size(Packet) - 1)),
    {<<?VERSION>>, Body} = split_binary(Packet, 1),
    ?assertEqual(error, gen_rpc_auth_proto:decode(Body)),
    ?assertEqual(error, gen_rpc_auth_proto:decode(<<130, Body/binary>>)).

%% An atom that does not exist is refused, and it is not created.
decode_unknown_atom_test() ->
    Unique = integer_to_binary(erlang:unique_integer([positive])),
    Name = <<"gen_rpc_auth_proto_no_such_atom_", Unique/binary>>,
    lists:foreach(
      fun(Packet) ->
              ?assertEqual(error, gen_rpc_auth_proto:decode(Packet)),
              ?assertError(badarg, binary_to_existing_atom(Name, utf8))
      end,
      [ <<?VERSION, ?SMALL_ATOM_UTF8_EXT, (byte_size(Name)), Name/binary>>
      , <<?VERSION, ?ATOM_EXT, (byte_size(Name)):16, Name/binary>>
      ]).

%% decode/1 and decode_term/1 never raise. When decode_term/1 accepts a
%% packet, it returns what binary_to_term/2 returns for it.
decode_term_prop() ->
    ?FORALL(Packet, oneof([term_packet(), mutated_term_packet(), binary()]),
            begin
                _ = gen_rpc_auth_proto:decode(Packet),
                case gen_rpc_auth_proto:decode_term(Packet) of
                    error ->
                        true;
                    Decoded ->
                        Decoded =:= reference_decode(Packet)
                end
            end).

decode_term_test() ->
    ?assert(proper:quickcheck(decode_term_prop(), 2000)).

%% What binary_to_term/2 makes of a packet, in the shape of decode_term/1.
reference_decode(Packet) ->
    {Term, Used} = binary_to_term(Packet, [safe, used]),
    {_, Rest} = split_binary(Packet, Used),
    {ok, Term, Rest}.

packet() ->
    oneof([ {challenge, binary(), oneof([undefined, node_name()])}
          , {challenge, binary(), node_name(), node_name()}
          , {challenge_response, binary(), binary()}
          , {response, binary()}
          , badnode
          ]).

node_name() ->
    ?LET(Name, binary(), <<"node@", Name/binary>>).

term_packet() ->
    ?LET({Term, Rest}, {packet_term(?MAX_TUPLE_DEPTH), binary()},
         <<(term_to_binary(Term))/binary, Rest/binary>>).

packet_term(0) ->
    oneof([packet_atom(), binary()]);
packet_term(Depth) ->
    Element = packet_term(Depth - 1),
    oneof([ packet_atom()
          , binary()
          , {}
          , {Element}
          , {Element, Element}
          , {Element, Element, Element}
          ]).

packet_atom() ->
    oneof([ gen_rpc_authenticate_c, gen_rpc_authenticate_cr, gen_rpc_authenticate_r
          , error, badrpc, badnode, node()
          ]).

%% A packet with one byte replaced.
mutated_term_packet() ->
    ?LET({Packet, Pos, Byte}, {term_packet(), non_neg_integer(), byte()},
         begin
             HeadSize = Pos rem byte_size(Packet),
             Head = binary:part(Packet, 0, HeadSize),
             Tail = binary:part(Packet, HeadSize + 1, byte_size(Packet) - HeadSize - 1),
             <<Head/binary, Byte, Tail/binary>>
         end).
