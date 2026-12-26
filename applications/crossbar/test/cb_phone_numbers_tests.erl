%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(cb_phone_numbers_tests).

-include_lib("eunit/include/eunit.hrl").

-define(ACCOUNT_ID, <<"c959c8f96db9891f99e6f655d1aeb503">>).

%% What a search asks the carriers for, as the prefix without and with the
%% country's dialcode, or the error code when it does not get that far.
find_numbers_test_() ->
    Tests = [{"an area code", {<<"415">>, <<"+1415">>}, 'undefined', <<"415">>}
            ,{"a toll-free prefix in E.164", {<<"800">>, <<"+1800">>}, 'undefined', <<"+1800">>}
            ,{"one with the country named", {<<"800">>, <<"+1800">>}, <<"US">>, <<"+1800">>}
             %% fewer than 3 digits are left of these, which the schema refuses
            ,{"a short prefix abroad", {<<"20">>, <<"+4420">>}, <<"GB">>, <<"+4420">>}
            ,{"a shorter one", {<<"1">>, <<"+331">>}, <<"FR">>, <<"+331">>}
            ,{"one that is all dialcode", {<<"+1809">>, <<"+1809">>}, <<"DO">>, <<"+1809">>}
            ,{"another area code of such a country", {<<"+1939">>, <<"+1939">>}, <<"PR">>, <<"+1939">>}
            ,{"a prefix abroad without its country", 400, 'undefined', <<"+4420">>}
            ,{"a prefix from the wrong country", 400, <<"GB">>, <<"+1800">>}
            ,{"part of an area code in E.164", 400, 'undefined', <<"+180">>}
            ,{"part of an area code", 400, 'undefined', <<"80">>}
            ],
    {'setup'
    ,fun() ->
             meck:new('knm_search', ['passthrough']),
             meck:new('kz_services_reseller', ['passthrough']),
             meck:expect('kz_services_reseller', 'get_id', fun(_) -> ?ACCOUNT_ID end)
     end
    ,fun(_) -> meck:unload() end
    ,[{Name, fun() -> ?assertEqual(Expected, search(Country, Prefix)) end}
      || {Name, Expected, Country, Prefix} <- Tests
     ]
    }.

search(Country, Prefix) ->
    Self = self(),
    Ref = make_ref(),
    meck:expect('knm_search', 'find', fun(Options) -> Self ! {Ref, Options}, [] end),
    Query = [{<<"country">>, Country}, {<<"prefix">>, Prefix}],
    Context = cb_phone_numbers:validate(
                cb_context:setters(cb_context:new()
                                  ,[{fun cb_context:set_req_verb/2, <<"GET">>}
                                   ,{fun cb_context:set_auth_account_id/2, ?ACCOUNT_ID}
                                   ,{fun cb_context:set_auth_token/2, <<"token">>}
                                   ,{fun cb_context:set_query_string/2
                                    ,kz_json:from_list(props:filter_undefined(Query))
                                    }
                                   ,{fun cb_context:store/3, 'ensure_valid_schema', 'true'}
                                   ]
                                  )),
    receive
        {Ref, Options} ->
            'success' = cb_context:resp_status(Context),
            {knm_search:prefix(Options), knm_search:normalized_prefix(Options)}
    after 0 ->
            {'error', {Code, _, _}} = cb_context:response(Context),
            Code
    end.
