%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2014-2026, 2600Hz
%%% (C) 2026, Vonix LLC
%%% @doc Shared HTTP plumbing for the Telnyx API v2 carrier modules.
%%%
%%% v2 differs from the `knm_telnyx' (v1) modules in three ways that matter
%%% here: it is rooted at `/v2' instead of `/origination', it authenticates
%%% with a bearer token instead of the `x-api-user'/`x-api-token' pair, and
%%% every response wraps its payload in a top-level `data' key.
%%% @end
%%%-----------------------------------------------------------------------------
-module(knm_telnyx2_util).

-export([did/1]).
-export([find_number/1
        ,number_id/1
        ]).
-export([req/2, req/3, req/4
        ,try_req/2, try_req/3, try_req/4
        ]).
-export([text/2]).
-export([query_string/1]).
-export([maybe_add_connection/1]).
-export([maybe_add_messaging_profile/1]).

-export_type([failure/0]).

-include("knm.hrl").

%% What went wrong, as an atom to branch on, and in words for the user. When
%% Telnyx would take a similar address, the fields it suggests instead.
-type failure() :: {atom(), kz_term:ne_binary()} |
                   {'suggestion', kz_json:object()}.

-define(MOD_CONFIG_CAT, <<(?KNM_CONFIG_CAT)/binary, ".telnyx2">>).

-define(CARRIER, 'knm_telnyx2').

-ifdef(TEST).
-export([http_options/0]).

-define(DEBUG_APPEND(_Format, _Args), 'ok').
-else.
%% The request headers carry the token, so they stay out of this.
-define(DEBUG, kapps_config:get_is_true(?MOD_CONFIG_CAT, <<"debug">>, 'false')).
-define(DEBUG_FILE, "/tmp/telnyx2.json").
-define(DEBUG_APPEND(Format, Args),
        _ = ?DEBUG
        andalso file:write_file(?DEBUG_FILE, io_lib:format(Format, Args), ['append'])
       ).
-endif.

-define(SHOULD_FILTER_RATES
       ,kapps_config:get_is_true(?MOD_CONFIG_CAT, <<"should_filter_rates">>, 'false')
       ).

-define(CONNECTION_ID
       ,kapps_config:get_ne_binary(?MOD_CONFIG_CAT, <<"connection_id">>)
       ).

-define(MESSAGING_PROFILE_ID
       ,kapps_config:get_ne_binary(?MOD_CONFIG_CAT, <<"messaging_profile_id">>)
       ).

-define(TOKEN, kapps_config:get_ne_binary(?MOD_CONFIG_CAT, <<"token">>)).

-define(DOMAIN, "api.telnyx.com").
-define(URL(Path), "https://" ?DOMAIN "/v2/" ++ filename:join(Path)).

%%------------------------------------------------------------------------------
%% @doc Turns +13129677542 into %2B13129677542.
%% @end
%%------------------------------------------------------------------------------
-spec did(knm_phone_number:pn_record()) -> nonempty_string().
did(PN) ->
    binary_to_list(
      kz_http_util:urlencode(
        knm_phone_number:number(PN)
       )
     ).

%%------------------------------------------------------------------------------
%% @doc Fetch Telnyx's record of a number.
%%
%% `filter[phone_number]' matches part of a number, and Telnyx documents that
%% anything but digits in it returns nothing. So send digits only, and take the
%% record that is this number rather than the first one that contains it.
%% @end
%%------------------------------------------------------------------------------
-spec find_number(knm_phone_number:pn_record()) ->
          {'ok', kz_json:object()} |
          {'error', 'not_found' | failure()}.
find_number(PN) ->
    Num = knm_phone_number:number(PN),
    Query = [{<<"filter">>, [{<<"phone_number">>, digits(Num)}]}],
    case try_req('get', ["phone_numbers"], Query, kz_json:new()) of
        {'error', _}=Error -> Error;
        {'ok', Rep} ->
            Records = kz_json:get_list_value(<<"data">>, Rep, []),
            case [Record || Record <- Records, is_record_of(Record, Num)] of
                [Record|_] -> {'ok', Record};
                [] ->
                    lager:debug("no telnyx phone number record for ~s", [Num]),
                    {'error', 'not_found'}
            end
    end.

-spec digits(kz_term:ne_binary()) -> binary().
digits(Num) ->
    << <<C>> || <<C>> <= Num, C >= $0, C =< $9>>.

-spec is_record_of(kz_json:object(), kz_term:ne_binary()) -> boolean().
is_record_of(Record, Num) ->
    Num =:= text(<<"phone_number">>, Record)
        andalso 'undefined' =/= text(<<"id">>, Record).

%%------------------------------------------------------------------------------
%% @doc Resolve a number to the opaque id Telnyx uses to address it.
%%
%% Unlike v1, the v2 per-number endpoints (`/phone_numbers/{id}/voice',
%% `/phone_numbers/{id}/actions/enable_emergency', …) will not accept an E.164
%% number in place of the id, so every write against a number costs an extra
%% lookup through the collection endpoint.
%% @end
%%------------------------------------------------------------------------------
-spec number_id(knm_phone_number:pn_record()) -> kz_term:ne_binary().
number_id(PN) ->
    case find_number(PN) of
        {'ok', Record} -> text(<<"id">>, Record);
        {'error', 'not_found'} -> knm_errors:by_carrier(?CARRIER, <<"number_not_found">>, PN);
        {'error', {_Code, Reason}} -> knm_errors:by_carrier(?CARRIER, Reason, PN)
    end.

%%------------------------------------------------------------------------------
%% @doc
%% @end
%%------------------------------------------------------------------------------
-spec req(atom(), [nonempty_string()]) -> kz_json:object().
req(Method, Path) ->
    req(Method, Path, [], kz_json:new()).

-spec req(atom(), [nonempty_string()], kz_json:object()) -> kz_json:object().
req(Method, Path, JObj) ->
    req(Method, Path, [], JObj).

%% @doc Same as {@link try_req/4}, but throws the failure as the carrier's.
-spec req(atom(), [nonempty_string()], kz_term:proplist(), kz_json:object()) -> kz_json:object().
req(Method, Path, Query, JObj) ->
    case try_req(Method, Path, Query, JObj) of
        {'ok', Rep} -> Rep;
        {'error', {_Code, Reason}} -> knm_errors:by_carrier(?CARRIER, Reason, 'undefined')
    end.

-spec try_req(atom(), [nonempty_string()]) -> {'ok', kz_json:object()} | {'error', failure()}.
try_req(Method, Path) ->
    try_req(Method, Path, [], kz_json:new()).

-spec try_req(atom(), [nonempty_string()], kz_json:object()) ->
          {'ok', kz_json:object()} | {'error', failure()}.
try_req(Method, Path, JObj) ->
    try_req(Method, Path, [], JObj).

-spec try_req(atom(), [nonempty_string()], kz_term:proplist(), kz_json:object()) ->
          {'ok', kz_json:object()} | {'error', failure()}.
try_req(Method, Path, Query, JObj) ->
    rep(http(Method, Path, Query, JObj)).

-ifdef(TEST).

%% A test can answer for Telnyx itself by putting a fun in the process
%% dictionary; otherwise the fixtures below do.
-spec http(atom(), [nonempty_string()], kz_term:proplist(), kz_json:object()) -> kz_http:ret().
http(Method, Path, Query, JObj) ->
    case get('telnyx2_http') of
        'undefined' -> fixture(Method, Path, Query, JObj);
        Fun -> Fun(Method, Path, Query, JObj)
    end.

-spec fixture(atom(), [nonempty_string()], kz_term:proplist(), kz_json:object()) -> kz_http:ret().
fixture('get', ["available_phone_numbers"], Query, _) ->
    Filter = props:get_value(<<"filter">>, Query),
    %% every search must bound its result set and say what it is looking for
    'true' = is_integer(props:get_value(<<"limit">>, Filter)),
    case {props:get_value(<<"phone_number_type">>, Filter)
         ,props:get_value(<<"country_code">>, Filter)
         }
    of
        {<<"toll_free">>, _} -> rep_fixture("telnyx2_tollfree_search.json");
        {<<"local">>, _} -> rep_fixture("telnyx2_npa_search.json");
        {'undefined', <<"GB">>} -> rep_fixture("telnyx2_international_search.json")
    end;
fixture('get', ["phone_numbers"], Query, _) ->
    Filter = props:get_value(<<"filter">>, Query),
    <<"14355550107">> = props:get_value(<<"phone_number">>, Filter),
    rep_fixture("telnyx2_list_phone_numbers.json");
fixture('get', ["number_orders", "12ade33a-21c0-473b-b055-b3c836e1c292"], [], _) ->
    rep_fixture("telnyx2_check_order.json");
fixture('post', ["number_orders"], [], Body) ->
    [PhoneNumber] = kz_json:get_list_value(<<"phone_numbers">>, Body),
    ?TEST_TELNYX2_NUM = kz_json:get_ne_binary_value(<<"phone_number">>, PhoneNumber),
    rep_fixture("telnyx2_order.json");
fixture('patch', ["phone_numbers", "1293384261075731499", "voice"], [], Body) ->
    case kz_json:get_ne_binary_value([<<"cnam_listing">>, <<"cnam_listing_details">>], Body) of
        'undefined' ->
            %% inbound-only toggles must not disturb the outbound listing
            'undefined' = kz_json:get_value(<<"cnam_listing">>, Body),
            'true' = is_boolean(kz_json:get_value(<<"caller_id_name_enabled">>, Body));
        Details ->
            %% "Must be alphanumeric characters or spaces with a maximum
            %% length of 15. Requires cnam_listing_enabled to also be set."
            'true' = byte_size(Details) =< 15,
            'true' = Details =:= << <<C>> || <<C>> <= Details, is_cnam_char(C)>>,
            'true' = kz_json:is_true([<<"cnam_listing">>, <<"cnam_listing_enabled">>], Body)
    end,
    %% echo the settings back the way Telnyx does, so the round trip is tested
    {'ok', 200, [], kz_json:encode(kz_json:from_list([{<<"data">>, Body}]))}.

rep_fixture(Fixture) ->
    {'ok', 200, [], list_to_binary(knm_util:fixture(Fixture))}.

is_cnam_char(C) when $0 =< C, C =< $9 -> 'true';
is_cnam_char(C) when $A =< C, C =< $Z -> 'true';
is_cnam_char(C) when $a =< C, C =< $z -> 'true';
is_cnam_char(C) -> $\s =:= C.

-else.

-spec http(atom(), [nonempty_string()], kz_term:proplist(), kz_json:object()) -> kz_http:ret().
http('get'=_Method, Path, Query, EmptyJObj) ->
    Url = url(Path, Query),
    Headers = http_headers(EmptyJObj),
    ?DEBUG_APPEND("Request:~n~s ~s~n", [_Method, Url]),
    kz_http:get(Url, Headers, http_options());
http('delete'=_Method, Path, Query, EmptyJObj) ->
    Url = url(Path, Query),
    Headers = http_headers(EmptyJObj),
    ?DEBUG_APPEND("Request:~n~s ~s~n", [_Method, Url]),
    kz_http:delete(Url, Headers, <<>>, http_options());
http(Method, Path, Query, JObj)
  when Method =:= 'post';
       Method =:= 'put';
       Method =:= 'patch' ->
    Url = url(Path, Query),
    Headers = http_headers(JObj),
    Body = kz_json:encode(JObj),
    ?DEBUG_APPEND("Request:~n~s ~s~n~s~n", [Method, Url, Body]),
    kz_http:req(Method, Url, Headers, Body, http_options()).

-spec url([nonempty_string()], kz_term:proplist()) -> nonempty_string().
url(Path, []) -> ?URL(Path);
url(Path, Query) ->
    ?URL(Path) ++ "?" ++ binary_to_list(query_string(Query)).

http_headers(BodyJObj) ->
    [{"Accept", "application/json"}
    ,{"Authorization", "Bearer " ++ binary_to_list(?TOKEN)}
    ,{"User-Agent", ?KNM_USER_AGENT}
    | [{"Content-Type", "application/json"} || not kz_json:is_empty(BodyJObj)]
    ].

-endif.

-spec http_options() -> kz_term:proplist().
http_options() ->
    [{'ssl', kz_ssl:https_opts()}
    ,{'timeout', 180 * ?MILLISECONDS_IN_SECOND}
    ,{'connect_timeout', 180 * ?MILLISECONDS_IN_SECOND}
    ].

%%% Internals

%% @doc A string out of a Telnyx reply. Telnyx sends `null' for what is not set,
%% which `kz_json:get_ne_binary_value/2' would return as the string "null".
-spec text(kz_json:get_key(), kz_json:object()) -> kz_term:api_ne_binary().
text(Key, JObj) ->
    case kz_json:get_value(Key, JObj) of
        ?NE_BINARY=Text -> Text;
        _ -> 'undefined'
    end.

%%------------------------------------------------------------------------------
%% @doc Render Telnyx's bracketed filter syntax.
%%
%% Nested proplists become `filter%5Bphone_number%5D%5Bstarts_with%5D=…', and
%% `undefined' values drop out, so callers can pass optional filters through
%% unconditionally.
%% @end
%%------------------------------------------------------------------------------
-spec query_string(kz_term:proplist()) -> binary().
query_string(Query) ->
    kz_http_util:props_to_querystring(Query, #{'return' => 'binary'}).

-spec rep(kz_http:ret()) -> {'ok', kz_json:object()} | {'error', failure()}.
rep({'ok', Code, _Headers, <<"{",_/binary>>=Response})
  when Code =:= 200;
       Code =:= 201;
       Code =:= 202 ->
    ?DEBUG_APPEND("Response:~n~p~n~p~n~s~n", [Code, _Headers, Response]),
    {'ok', maybe_filter_rates(kz_json:decode(Response))};
rep({'ok', 204, _Headers, _NoContent}) ->
    ?DEBUG_APPEND("Response:~n204~n~p~n", [_Headers]),
    {'ok', kz_json:new()};
rep({'ok', Code, _Headers, Response}) ->
    ?DEBUG_APPEND("Response:~n~p~n~p~n~s~n", [Code, _Headers, Response]),
    Reason = http_code(Code),
    lager:warning("request error: ~p (~s)", [Code, Reason]),
    lager:debug("response: ~s", [Response]),
    {'error', failure(Reason, errors(Response))};
rep({'error', R}=_E) ->
    lager:warning("request error: ~p", [_E]),
    {'error', {'no_response', kz_term:safe_cast(R, <<"no_response">>, fun kz_term:to_binary/1)}}.

-spec http_code(pos_integer()) -> atom().
http_code(400) -> 'bad_request';
http_code(401) -> 'unauthenticated';
http_code(403) -> 'unauthorized';
http_code(404) -> 'not_found';
http_code(409) -> 'conflict';
http_code(422) -> 'unprocessable_entity';
http_code(429) -> 'too_many_requests';
http_code(Code) when Code >= 500 -> 'server_error';
http_code(_Code) -> 'empty_response'.

%%------------------------------------------------------------------------------
%% @doc Say why Telnyx refused a request, in its own words when it gave any.
%%
%% v2 reports problems as a list of `{code, title, detail, source}' objects,
%% where `source.pointer' names the field at fault.
%% @end
%%------------------------------------------------------------------------------
-spec explain(atom(), kz_json:objects()) -> kz_term:ne_binary().
explain(Reason, Errors) ->
    case [Text || Error <- Errors, Text <- [explain_error(Error)], Text =/= <<>>] of
        [] -> kz_term:to_binary(Reason);
        Texts -> kz_binary:join(Texts, <<"; ">>)
    end.

-spec explain_error(kz_json:object()) -> binary().
explain_error(Error) ->
    Keys = case is_suggestion(Error) of
               'true' -> [<<"detail">>];
               'false' -> [<<"detail">>, <<"description">>, <<"title">>]
           end,
    Text = hd([T || Key <- Keys, T <- [text(Key, Error)], T =/= 'undefined'] ++ [<<>>]),
    case field(Error) of
        <<Field/binary>> when Text =/= <<>> -> <<Text/binary, " (", Field/binary, ")">>;
        _ -> Text
    end.

-spec errors(binary()) -> kz_json:objects().
errors(<<"{",_/binary>>=Response) ->
    kz_json:get_list_value(<<"errors">>, kz_json:decode(Response), []);
errors(_Response) -> [].

%% @doc The field at fault, when there is one.
-spec field(kz_json:object()) -> kz_term:api_ne_binary().
field(Error) ->
    case text([<<"source">>, <<"pointer">>], Error) of
        <<"/", Field/binary>> when Field =/= <<>> -> Field;
        _ -> 'undefined'
    end.

%%------------------------------------------------------------------------------
%% @doc Telnyx only takes an address spelled its way ("Cir", not "Circle"). For
%% one it recognizes all the same it answers with an error per field, titled
%% "Suggestion", whose detail is the value it would take. The detail is empty
%% where it has none.
%%
%% The code is no help: other refusals of an address carry the same one.
%% @end
%%------------------------------------------------------------------------------
-spec failure(atom(), kz_json:objects()) -> failure().
failure(Reason, Errors) ->
    Suggested = [{Field, Value}
                 || Error <- Errors,
                    Field <- [field(Error)],
                    Value <- [text(<<"detail">>, Error)],
                    Field =/= 'undefined',
                    Value =/= 'undefined'
                ],
    case Suggested =/= []
        andalso lists:all(fun is_suggestion/1, Errors)
    of
        'true' -> {'suggestion', kz_json:from_list(Suggested)};
        'false' -> {Reason, explain(Reason, Errors)}
    end.

-spec is_suggestion(kz_json:object()) -> boolean().
is_suggestion(Error) ->
    <<"Suggestion">> =:= text(<<"title">>, Error).

%%------------------------------------------------------------------------------
%% @doc Drop search results that are not priced the way the system expects.
%%
%% v2 reports pricing per result under `cost_information', and as strings
%% rather than the floats v1 put at the top level. Other lists, such as the
%% numbers on the Telnyx account, have no pricing and are left alone.
%% @end
%%------------------------------------------------------------------------------
-spec maybe_filter_rates(kz_json:object()) -> kz_json:object().
maybe_filter_rates(JObj) -> maybe_filter_rates(JObj, ?SHOULD_FILTER_RATES).

-spec maybe_filter_rates(kz_json:object(), boolean()) -> kz_json:object().
maybe_filter_rates(JObj, 'false') -> JObj;
maybe_filter_rates(JObj, 'true') ->
    UpfrontCost = kapps_config:get_float(?MOD_CONFIG_CAT, <<"upfront_cost">>, 1.0),
    MonthlyCost = kapps_config:get_float(?MOD_CONFIG_CAT, <<"monthly_cost">>, 1.0),
    case kz_json:get_list_value(<<"data">>, JObj) of
        'undefined' -> JObj;
        Data ->
            Results = [Result
                       || Result <- Data,
                          'undefined' =:= kz_json:get_value(<<"cost_information">>, Result)
                              orelse (cost(Result, <<"upfront_cost">>) == UpfrontCost
                                      andalso cost(Result, <<"monthly_cost">>) == MonthlyCost
                                     )
                      ],
            lager:debug("kept ~p of ~p results after rate filtering", [length(Results), length(Data)]),
            kz_json:set_value(<<"data">>, Results, JObj)
    end.

-spec cost(kz_json:object(), kz_term:ne_binary()) -> float() | 'undefined'.
cost(Result, Key) ->
    case kz_json:get_ne_binary_value([<<"cost_information">>, Key], Result) of
        'undefined' -> 'undefined';
        Cost -> kz_term:to_float(Cost)
    end.

%%------------------------------------------------------------------------------
%% @doc
%% @end
%%------------------------------------------------------------------------------
-spec maybe_add_connection(kz_json:object()) -> kz_json:object().
maybe_add_connection(JObj) ->
    case ?CONNECTION_ID of
        'undefined' -> JObj;
        ConnectionId -> kz_json:set_value(<<"connection_id">>, ConnectionId, JObj)
    end.

-spec maybe_add_messaging_profile(kz_json:object()) -> kz_json:object().
maybe_add_messaging_profile(JObj) ->
    case ?MESSAGING_PROFILE_ID of
        'undefined' -> JObj;
        ProfileId -> kz_json:set_value(<<"messaging_profile_id">>, ProfileId, JObj)
    end.

%%% End of Module
