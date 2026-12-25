%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc What the token restrictions let a socket ask for.
%%%
%%% Crossbar holds a token to the rules in `crossbar.token_restrictions' for
%%% the method the token was made with. The same document can say what a
%%% websocket opened with that token may subscribe to, under `blackhole',
%%% which is the name of no Crossbar endpoint:
%%%
%%% ```
%%% "blackhole": [{"allowed_accounts": ["{AUTH_ACCOUNT_ID}"]
%%%               ,"rules": {"callcenter/#": ["GET"]}
%%%               }]
%%% '''
%%%
%%% A rule is a binding with `/' for its dots, and `GET' is to subscribe to
%%% it. A socket with such rules can do nothing else than subscribe to what
%%% they name, unsubscribe and ping. A token whose rules have no `blackhole'
%%% may do what it could before there were any.
%%%
%%% The rules are found as `crossbar_util:get_token_restrictions/3' finds
%%% them, and read again for every action, so a change to them needs no new
%%% socket. A subscription that is already there stays.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(blackhole_token_rules).

-export([allow/3]).

-ifdef(TEST).
-export([is_allowed/5]).
-endif.

-include("blackhole.hrl").

-define(RULES_CAT, <<"crossbar.token_restrictions">>).
-define(ACCOUNT_RULES_ID, <<"token_restrictions">>).
-define(ENDPOINT, <<"blackhole">>).
-define(CATCH_ALL, <<"_">>).

%%------------------------------------------------------------------------------
%% @doc The context as it is when the socket's token may do this, or with an
%% error.
%% @end
%%------------------------------------------------------------------------------
-spec allow(bh_context:context(), kz_term:ne_binary(), kz_json:object()) -> bh_context:context().
allow(Context, Action, Payload) ->
    case rules(bh_context:auth_doc(Context)) of
        'undefined' -> Context;
        Rules ->
            case is_allowed(Rules
                           ,bh_context:auth_account_id(Context)
                           ,Action
                           ,bh_events:account_id(Context, Payload)
                           ,bh_events:bindings(Payload)
                           )
            of
                'true' -> Context;
                'false' ->
                    lager:info("token restrictions deny ~s", [Action]),
                    bh_context:add_error(Context, <<"access denied by token restrictions">>)
            end
    end.

-spec is_allowed(kz_json:objects(), kz_term:api_ne_binary(), kz_term:ne_binary(), kz_term:api_ne_binary(), kz_term:ne_binaries()) ->
          boolean().
is_allowed(_Rules, _AuthAccountId, <<"ping">>, _AccountId, _Bindings) -> 'true';
is_allowed(_Rules, _AuthAccountId, <<"unsubscribe">>, _AccountId, _Bindings) -> 'true';
is_allowed(Rules, AuthAccountId, <<"subscribe">>, AccountId, Bindings) ->
    Allowed = account_rules(Rules, accounts(AuthAccountId, AccountId)),
    lists:all(fun(Binding) -> is_binding_allowed(Binding, Allowed) end, Bindings);
is_allowed(_Rules, _AuthAccountId, _Action, _AccountId, _Bindings) -> 'false'.

%%%=============================================================================
%%% Internal functions
%%%=============================================================================

%% `bh_authz_subscribe' has refused an account that is neither the token's
%% nor below it.
-spec accounts(kz_term:api_ne_binary(), kz_term:api_ne_binary()) -> kz_term:api_ne_binaries().
accounts(AccountId, AccountId) -> [?CATCH_ALL, AccountId, <<"{AUTH_ACCOUNT_ID}">>];
accounts(_AuthAccountId, AccountId) -> [?CATCH_ALL, AccountId, <<"{DESCENDANT_ACCOUNT_ID}">>].

%% The first entry for the account is the one that counts.
-spec account_rules(kz_json:objects(), kz_term:api_ne_binaries()) -> kz_json:object().
account_rules([], _Accounts) -> kz_json:new();
account_rules([Entry | Entries], Accounts) ->
    Allowed = kz_json:get_list_value(<<"allowed_accounts">>, Entry, [?CATCH_ALL]),
    case lists:any(fun(Account) -> lists:member(Account, Accounts) end, Allowed) of
        'true' -> kz_json:get_json_value(<<"rules">>, Entry, kz_json:new());
        'false' -> account_rules(Entries, Accounts)
    end.

%% And so is the first rule that matches.
-spec is_binding_allowed(any(), kz_json:object()) -> boolean().
is_binding_allowed(<<Binding/binary>>, Rules) ->
    Parts = binary:split(Binding, <<".">>, ['global']),
    Matches = [Verbs
               || {Rule, Verbs} <- kz_json:to_proplist(Rules),
                  kazoo_bindings:matches(binary:split(Rule, <<"/">>, ['global', 'trim']), Parts)
              ],
    case Matches of
        [Verbs | _] when is_list(Verbs) ->
            lists:member(<<"GET">>, Verbs)
                orelse lists:member(?CATCH_ALL, Verbs);
        _ -> 'false'
    end;
is_binding_allowed(_Binding, _Rules) -> 'false'.

-spec rules(kz_term:api_object()) -> kz_term:api_objects().
rules('undefined') -> 'undefined';
rules(AuthDoc) ->
    AccountId = kz_json:get_ne_binary_value(<<"account_id">>, AuthDoc),
    case kzd_accounts:is_superduper_admin(AccountId) of
        'true' -> 'undefined';
        'false' ->
            Method = kz_json:get_ne_binary_value(<<"method">>, AuthDoc, ?CATCH_ALL),
            Level = priv_level(AccountId, kz_json:get_ne_binary_value(<<"owner_id">>, AuthDoc)),
            endpoint_rules(restrictions(AccountId, Method), Level)
    end.

-spec endpoint_rules(kz_term:api_object(), kz_term:ne_binary()) -> kz_term:api_objects().
endpoint_rules('undefined', _Level) -> 'undefined';
endpoint_rules(Restrictions, Level) ->
    LevelRules = kz_json:get_first_defined([Level, ?CATCH_ALL], Restrictions, kz_json:new()),
    kz_json:get_list_value(?ENDPOINT, LevelRules).

%% Read with no default, which `kapps_config' would save: the catch-all rules
%% of the whole cluster are not for a websocket to write.
-spec restrictions(kz_term:api_ne_binary(), kz_term:ne_binary()) -> kz_term:api_object().
restrictions(AccountId, Method) ->
    case account_restrictions(AccountId, Method) of
        'undefined' ->
            case kapps_config:get_json(?RULES_CAT, Method) of
                'undefined' -> kapps_config:get_json(?RULES_CAT, ?CATCH_ALL);
                Restrictions -> Restrictions
            end;
        Restrictions -> Restrictions
    end.

-spec account_restrictions(kz_term:api_ne_binary(), kz_term:ne_binary()) -> kz_term:api_object().
account_restrictions('undefined', _Method) -> 'undefined';
account_restrictions(AccountId, Method) ->
    case kz_datamgr:open_cache_doc(kzs_util:format_account_db(AccountId), ?ACCOUNT_RULES_ID) of
        {'ok', Doc} ->
            kz_json:get_first_defined([[<<"restrictions">>, Method]
                                      ,[<<"restrictions">>, ?CATCH_ALL]
                                      ]
                                     ,Doc
                                     );
        {'error', _} -> 'undefined'
    end.

-spec priv_level(kz_term:api_ne_binary(), kz_term:api_ne_binary()) -> kz_term:ne_binary().
priv_level(AccountId, <<OwnerId/binary>>) ->
    case kz_datamgr:open_cache_doc(kzs_util:format_account_db(AccountId), OwnerId) of
        {'ok', Doc} -> kzd_users:priv_level(Doc);
        {'error', _} -> default_priv_level()
    end;
priv_level(_AccountId, 'undefined') -> default_priv_level().

-spec default_priv_level() -> kz_term:ne_binary().
default_priv_level() ->
    kapps_config:get_ne_binary(?RULES_CAT, <<"default_priv_level">>, <<"admin">>).
