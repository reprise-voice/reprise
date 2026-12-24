%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%% @end
%%%-----------------------------------------------------------------------------
%% The `ETag' of a test's Crossbar context, which Gleam has no accessor for:
%% loading a document sets it, and there is no datastore here to load from.
-module(resp_etag_ffi).
-export([with_etag/2, etag/1]).

with_etag({'kazoo_gleam_context', Map}, Tag) ->
    {'kazoo_gleam_context', Map#{<<"resp_etag">> => Tag}}.

%% `automatic' is Crossbar's word for a tag made from the response.
etag({'kazoo_gleam_context', Map}) ->
    case maps:find(<<"resp_etag">>, Map) of
        {'ok', Tag} when is_atom(Tag) -> {'ok', atom_to_binary(Tag, 'utf8')};
        {'ok', Tag} -> {'ok', Tag};
        'error' -> {'error', 'nil'}
    end.
