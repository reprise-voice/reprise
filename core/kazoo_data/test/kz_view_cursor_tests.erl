%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, 2600Hz
%%% @doc
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(kz_view_cursor_tests).

-include_lib("eunit/include/eunit.hrl").

encode(Term) ->
    base64url:encode(zlib:compress(erlang:term_to_binary(Term))).

encode_raw(Binary) ->
    base64url:encode(zlib:compress(Binary)).

decode_bookmark_test_() ->
    Bookmark = #{'next_startkey' => [<<"box">>, 63900000000]
                ,'next_startkey_docid' => <<"doc">>
                },
    %% SMALL_ATOM_UTF8_EXT for an atom this node has never seen
    NewAtom = <<131, 119, 24, "kz_view_cursor_never_xyz">>,
    [?_assertEqual(lists:sort(maps:to_list(Bookmark))
                  ,lists:sort(kz_view_cursor:decode_bookmark(kz_view_cursor:encode_bookmark(Bookmark)))
                  )
    ,?_assertEqual(<<"key">>, kz_view_cursor:decode_bookmark(encode(<<"key">>)))
    ,?_assertEqual([], kz_view_cursor:decode_bookmark(encode({'not', 'a', 'bookmark'})))
    ,?_assertError('badarg', kz_view_cursor:decode_bookmark(encode_raw(NewAtom)))
    ].
