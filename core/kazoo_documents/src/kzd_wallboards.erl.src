%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2010-2026, 2600Hz
%%% @doc Accessors for `wallboards' document.
%%% @end
%%%-----------------------------------------------------------------------------
-module(kzd_wallboards).

-export([new/0]).
-export([layout/1, layout/2, set_layout/2]).
-export([limits/1, limits/2, set_limits/2]).
-export([limits_longest_wait/1, limits_longest_wait/2, set_limits_longest_wait/2]).
-export([limits_longest_wait_bad/1, limits_longest_wait_bad/2, set_limits_longest_wait_bad/2]).
-export([limits_longest_wait_warn/1, limits_longest_wait_warn/2, set_limits_longest_wait_warn/2]).
-export([limits_waiting/1, limits_waiting/2, set_limits_waiting/2]).
-export([limits_waiting_bad/1, limits_waiting_bad/2, set_limits_waiting_bad/2]).
-export([limits_waiting_warn/1, limits_waiting_warn/2, set_limits_waiting_warn/2]).
-export([metrics/1, metrics/2, set_metrics/2]).
-export([name/1, name/2, set_name/2]).
-export([queues/1, queues/2, set_queues/2]).
-export([show_agent_names/1, show_agent_names/2, set_show_agent_names/2]).


-include("kz_documents.hrl").

-type doc() :: kz_json:object().
-export_type([doc/0]).

-define(SCHEMA, <<"wallboards">>).

-spec new() -> doc().
new() ->
    kz_json_schema:default_object(?SCHEMA).

-spec layout(doc()) -> binary().
layout(Doc) ->
    layout(Doc, <<"queues">>).

-spec layout(doc(), Default) -> binary() | Default.
layout(Doc, Default) ->
    kz_json:get_binary_value([<<"layout">>], Doc, Default).

-spec set_layout(doc(), binary()) -> doc().
set_layout(Doc, Layout) ->
    kz_json:set_value([<<"layout">>], Layout, Doc).

-spec limits(doc()) -> kz_term:api_object().
limits(Doc) ->
    limits(Doc, 'undefined').

-spec limits(doc(), Default) -> kz_json:object() | Default.
limits(Doc, Default) ->
    kz_json:get_json_value([<<"limits">>], Doc, Default).

-spec set_limits(doc(), kz_json:object()) -> doc().
set_limits(Doc, Limits) ->
    kz_json:set_value([<<"limits">>], Limits, Doc).

-spec limits_longest_wait(doc()) -> kz_term:api_object().
limits_longest_wait(Doc) ->
    limits_longest_wait(Doc, 'undefined').

-spec limits_longest_wait(doc(), Default) -> kz_json:object() | Default.
limits_longest_wait(Doc, Default) ->
    kz_json:get_json_value([<<"limits">>, <<"longest_wait">>], Doc, Default).

-spec set_limits_longest_wait(doc(), kz_json:object()) -> doc().
set_limits_longest_wait(Doc, LimitsLongestWait) ->
    kz_json:set_value([<<"limits">>, <<"longest_wait">>], LimitsLongestWait, Doc).

-spec limits_longest_wait_bad(doc()) -> kz_term:api_integer().
limits_longest_wait_bad(Doc) ->
    limits_longest_wait_bad(Doc, 'undefined').

-spec limits_longest_wait_bad(doc(), Default) -> integer() | Default.
limits_longest_wait_bad(Doc, Default) ->
    kz_json:get_integer_value([<<"limits">>, <<"longest_wait">>, <<"bad">>], Doc, Default).

-spec set_limits_longest_wait_bad(doc(), integer()) -> doc().
set_limits_longest_wait_bad(Doc, LimitsLongestWaitBad) ->
    kz_json:set_value([<<"limits">>, <<"longest_wait">>, <<"bad">>], LimitsLongestWaitBad, Doc).

-spec limits_longest_wait_warn(doc()) -> kz_term:api_integer().
limits_longest_wait_warn(Doc) ->
    limits_longest_wait_warn(Doc, 'undefined').

-spec limits_longest_wait_warn(doc(), Default) -> integer() | Default.
limits_longest_wait_warn(Doc, Default) ->
    kz_json:get_integer_value([<<"limits">>, <<"longest_wait">>, <<"warn">>], Doc, Default).

-spec set_limits_longest_wait_warn(doc(), integer()) -> doc().
set_limits_longest_wait_warn(Doc, LimitsLongestWaitWarn) ->
    kz_json:set_value([<<"limits">>, <<"longest_wait">>, <<"warn">>], LimitsLongestWaitWarn, Doc).

-spec limits_waiting(doc()) -> kz_term:api_object().
limits_waiting(Doc) ->
    limits_waiting(Doc, 'undefined').

-spec limits_waiting(doc(), Default) -> kz_json:object() | Default.
limits_waiting(Doc, Default) ->
    kz_json:get_json_value([<<"limits">>, <<"waiting">>], Doc, Default).

-spec set_limits_waiting(doc(), kz_json:object()) -> doc().
set_limits_waiting(Doc, LimitsWaiting) ->
    kz_json:set_value([<<"limits">>, <<"waiting">>], LimitsWaiting, Doc).

-spec limits_waiting_bad(doc()) -> kz_term:api_integer().
limits_waiting_bad(Doc) ->
    limits_waiting_bad(Doc, 'undefined').

-spec limits_waiting_bad(doc(), Default) -> integer() | Default.
limits_waiting_bad(Doc, Default) ->
    kz_json:get_integer_value([<<"limits">>, <<"waiting">>, <<"bad">>], Doc, Default).

-spec set_limits_waiting_bad(doc(), integer()) -> doc().
set_limits_waiting_bad(Doc, LimitsWaitingBad) ->
    kz_json:set_value([<<"limits">>, <<"waiting">>, <<"bad">>], LimitsWaitingBad, Doc).

-spec limits_waiting_warn(doc()) -> kz_term:api_integer().
limits_waiting_warn(Doc) ->
    limits_waiting_warn(Doc, 'undefined').

-spec limits_waiting_warn(doc(), Default) -> integer() | Default.
limits_waiting_warn(Doc, Default) ->
    kz_json:get_integer_value([<<"limits">>, <<"waiting">>, <<"warn">>], Doc, Default).

-spec set_limits_waiting_warn(doc(), integer()) -> doc().
set_limits_waiting_warn(Doc, LimitsWaitingWarn) ->
    kz_json:set_value([<<"limits">>, <<"waiting">>, <<"warn">>], LimitsWaitingWarn, Doc).

-spec metrics(doc()) -> kz_term:ne_binaries().
metrics(Doc) ->
    metrics(Doc, [<<"waiting">>, <<"longest_wait">>, <<"free">>, <<"on_call">>, <<"on_break">>]).

-spec metrics(doc(), Default) -> kz_term:ne_binaries() | Default.
metrics(Doc, Default) ->
    kz_json:get_list_value([<<"metrics">>], Doc, Default).

-spec set_metrics(doc(), kz_term:ne_binaries()) -> doc().
set_metrics(Doc, Metrics) ->
    kz_json:set_value([<<"metrics">>], Metrics, Doc).

-spec name(doc()) -> kz_term:api_ne_binary().
name(Doc) ->
    name(Doc, 'undefined').

-spec name(doc(), Default) -> kz_term:ne_binary() | Default.
name(Doc, Default) ->
    kz_json:get_ne_binary_value([<<"name">>], Doc, Default).

-spec set_name(doc(), kz_term:ne_binary()) -> doc().
set_name(Doc, Name) ->
    kz_json:set_value([<<"name">>], Name, Doc).

-spec queues(doc()) -> kz_term:ne_binaries().
queues(Doc) ->
    queues(Doc, []).

-spec queues(doc(), Default) -> kz_term:ne_binaries() | Default.
queues(Doc, Default) ->
    kz_json:get_list_value([<<"queues">>], Doc, Default).

-spec set_queues(doc(), kz_term:ne_binaries()) -> doc().
set_queues(Doc, Queues) ->
    kz_json:set_value([<<"queues">>], Queues, Doc).

-spec show_agent_names(doc()) -> boolean().
show_agent_names(Doc) ->
    show_agent_names(Doc, 'true').

-spec show_agent_names(doc(), Default) -> boolean() | Default.
show_agent_names(Doc, Default) ->
    kz_json:get_boolean_value([<<"show_agent_names">>], Doc, Default).

-spec set_show_agent_names(doc(), boolean()) -> doc().
set_show_agent_names(Doc, ShowAgentNames) ->
    kz_json:set_value([<<"show_agent_names">>], ShowAgentNames, Doc).
