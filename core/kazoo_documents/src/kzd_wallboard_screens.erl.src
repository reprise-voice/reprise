%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2010-2026, 2600Hz
%%% @doc Accessors for `wallboard_screens' document.
%%% @end
%%%-----------------------------------------------------------------------------
-module(kzd_wallboard_screens).

-export([new/0]).
-export([code/1, code/2, set_code/2]).
-export([name/1, name/2, set_name/2]).
-export([queue_id/1, queue_id/2, set_queue_id/2]).
-export([wallboard_id/1, wallboard_id/2, set_wallboard_id/2]).


-include("kz_documents.hrl").

-type doc() :: kz_json:object().
-export_type([doc/0]).

-define(SCHEMA, <<"wallboard_screens">>).

-spec new() -> doc().
new() ->
    kz_json_schema:default_object(?SCHEMA).

-spec code(doc()) -> kz_term:api_binary().
code(Doc) ->
    code(Doc, 'undefined').

-spec code(doc(), Default) -> binary() | Default.
code(Doc, Default) ->
    kz_json:get_binary_value([<<"code">>], Doc, Default).

-spec set_code(doc(), binary()) -> doc().
set_code(Doc, Code) ->
    kz_json:set_value([<<"code">>], Code, Doc).

-spec name(doc()) -> kz_term:api_ne_binary().
name(Doc) ->
    name(Doc, 'undefined').

-spec name(doc(), Default) -> kz_term:ne_binary() | Default.
name(Doc, Default) ->
    kz_json:get_ne_binary_value([<<"name">>], Doc, Default).

-spec set_name(doc(), kz_term:ne_binary()) -> doc().
set_name(Doc, Name) ->
    kz_json:set_value([<<"name">>], Name, Doc).

-spec queue_id(doc()) -> kz_term:api_ne_binary().
queue_id(Doc) ->
    queue_id(Doc, 'undefined').

-spec queue_id(doc(), Default) -> kz_term:ne_binary() | Default.
queue_id(Doc, Default) ->
    kz_json:get_ne_binary_value([<<"queue_id">>], Doc, Default).

-spec set_queue_id(doc(), kz_term:ne_binary()) -> doc().
set_queue_id(Doc, QueueId) ->
    kz_json:set_value([<<"queue_id">>], QueueId, Doc).

-spec wallboard_id(doc()) -> kz_term:api_ne_binary().
wallboard_id(Doc) ->
    wallboard_id(Doc, 'undefined').

-spec wallboard_id(doc(), Default) -> kz_term:ne_binary() | Default.
wallboard_id(Doc, Default) ->
    kz_json:get_ne_binary_value([<<"wallboard_id">>], Doc, Default).

-spec set_wallboard_id(doc(), kz_term:ne_binary()) -> doc().
set_wallboard_id(Doc, WallboardId) ->
    kz_json:set_value([<<"wallboard_id">>], WallboardId, Doc).
