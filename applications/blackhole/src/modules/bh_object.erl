%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2012-2024, 2600Hz
%%% @doc
%%% @author Peter Defebvre
%%% @author Roman Galeev
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(bh_object).

-export([init/0
        ,validate/2
        ,bindings/2
        ]).

-ifdef(TEST).
-export([account_modbs/2]).
-endif.

-include("blackhole.hrl").
-include_lib("kazoo_amqp/include/kapi_conf.hrl").
-include_lib("kazoo_documents/include/doc_types.hrl").

-define(ALLOWED_DOC_TYPES
       ,kapps_config:get_ne_binaries(?CONFIG_CAT, <<"allowed_doc_types">>, ?DOC_TYPES)
       ).
-define(ALL_DOC_MODB_TYPES
       ,kapps_config:get_ne_binaries(?CONFIG_CAT, <<"extra_doc_modb_types">>, []) ++ ?DOC_MODB_TYPES
       ).

-define(OBJECT(Action, Type)
       ,<<"object.", Action/binary, ".", Type/binary>>
       ).

%% A doc in a MODB is published on its own month's database, so a
%% subscription is bound to the two months before this one, which a console
%% still lists, and to next month so it lasts over a rollover.
-define(MODB_MONTHS_BACK, 2).

-spec init() -> any().
init() ->
    init_bindings(),
    _ = blackhole_bindings:bind(<<"blackhole.events.validate.object">>, ?MODULE, 'validate'),
    blackhole_bindings:bind(<<"blackhole.events.bindings.object">>, ?MODULE, 'bindings').

init_bindings() ->
    DefaultBindings = [?OBJECT(Action, Type)
                       || Action <- ?DOC_ACTIONS,
                          Type <- ?ALLOWED_DOC_TYPES
                      ],
    case kapps_config:set_default(?CONFIG_CAT, [<<"bindings">>, <<"object">>], DefaultBindings) of
        {'ok', _} -> lager:debug("initialized object bindings");
        {'error', _E} -> lager:info("failed to initialize object bindings: ~p", [_E])
    end.

%% example binding: object.fax.doc_update

-spec validate(bh_context:context(), map()) -> bh_context:context().
validate(Context, #{keys := [<<"*">>, <<"*">>]}) ->
    Context;
validate(Context, #{keys := [Action, <<"*">>]}) ->
    case lists:member(Action, ?DOC_ACTIONS) of
        'true' -> Context;
        'false' -> bh_context:add_error(Context, <<"event ", Action/binary, ".* not supported">>)
    end;
validate(Context, #{keys := [<<"*">>, Type]}) ->
    case lists:member(Type, ?ALLOWED_DOC_TYPES) of
        'true' -> Context;
        'false' -> bh_context:add_error(Context, <<"event *.", Type/binary, " not supported">>)
    end;
validate(Context, #{keys := [Action, Type]
                   }) ->
    case lists:member(Action, ?DOC_ACTIONS)
        andalso lists:member(Type, ?ALLOWED_DOC_TYPES)
    of
        'true' -> Context;
        'false' -> bh_context:add_error(Context, <<"event ", Action/binary, ".", Type/binary, " not supported">>)
    end;
validate(Context, #{keys := Keys}) ->
    bh_context:add_error(Context, <<"invalid format for object subscription : ", (kz_binary:join(Keys))/binary>>).

-spec bindings(bh_context:context(), map()) -> map().
bindings(_Context, #{account_id := AccountId
                    ,keys := [Action, Type]
                    }=Map) ->
    AccountDb = kzs_util:format_account_db(AccountId),
    AccountMODBs = account_modbs(AccountId, erlang:date()),
    Requested = ?OBJECT(Action, Type),
    Map#{requested => Requested
        ,subscribed => subscribed(Type, Action, AccountDb, AccountMODBs)
        ,listeners => listeners(Type, Action, AccountDb, AccountMODBs)
        }.

%%------------------------------------------------------------------------------
%% @doc The account's MODBs from `?MODB_MONTHS_BACK' months before the
%% given date to the month after it.
%% @end
%%------------------------------------------------------------------------------
-spec account_modbs(kz_term:ne_binary(), calendar:date()) -> kz_term:ne_binaries().
account_modbs(AccountId, {Year, Month, _Day}) ->
    kazoo_modb:get_year_month_sequence(AccountId
                                      ,add_months(Year, Month, -?MODB_MONTHS_BACK)
                                      ,add_months(Year, Month, 1)
                                      ).

-spec add_months(kz_time:year(), kz_time:month(), integer()) -> {kz_time:year(), kz_time:month()}.
add_months(Year, Month, N) ->
    Months = Year * 12 + Month - 1 + N,
    {Months div 12, Months rem 12 + 1}.

subscribed(<<"*">>, Action, AccountDb, AccountMODBs) ->
    [<<Action/binary, ".", AccountDb/binary, ".*.*">>
     | [<<Action/binary, ".", AccountMODB/binary, ".*.*">> || AccountMODB <- AccountMODBs]
    ];
subscribed(Type, Action, AccountDb, AccountMODBs) ->
    case lists:member(Type, ?ALL_DOC_MODB_TYPES) of
        'true'  -> [<<Action/binary, ".", AccountMODB/binary, ".", Type/binary, ".*">> || AccountMODB <- AccountMODBs];
        'false' -> [<<Action/binary, ".", AccountDb/binary, ".", Type/binary, ".*">>]
    end.

listeners(<<"*">>, Action, AccountDb, AccountMODBs) ->
    [{'amqp', 'conf', bind_options(Action, <<"*">>, AccountDb)}
     | [{'amqp', 'conf', bind_options(Action, <<"*">>, AccountMODB)} || AccountMODB <- AccountMODBs]
    ];
listeners(Type, Action, AccountDb, AccountMODBs) ->
    case lists:member(Type, ?ALL_DOC_MODB_TYPES) of
        'true'  -> [{'amqp', 'conf', bind_options(Action, Type, AccountMODB)} || AccountMODB <- AccountMODBs];
        'false' -> [{'amqp', 'conf', bind_options(Action, Type, AccountDb)}]
    end.

-spec bind_options(kz_term:ne_binary(), kz_term:ne_binary(), kz_term:ne_binary()) -> kz_term:proplist().
bind_options(Action, Type, Db) ->
    [{'action', Action}
    ,{'db', Db}
    ,{'doc_type', Type}
    ,'federate'
    ].
