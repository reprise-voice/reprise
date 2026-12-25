%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc Registering the call center's own CouchDB views, and the ruleset of
%%% its wallboard screens.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% Two calls in one: read every design document in `priv/couchdb/views' into
%%% `system_data', and bind so that the next `kapps_maintenance refresh' or
%%% `migrate' reads them again. That is `bind_and_register_views/3', which
%%% needs a module and a function it can apply by name -- hence
%%% `register_views/0' being exported here rather than being a closure.
%%%
%%% Like every FFI module in the release's Gleam applications this is
%%% compiled by the Gleam compiler, so: no parse transform, no Kazoo header,
%%% and every call guarded with `code:ensure_loaded/1' so the test suite runs
%%% with no release around it.
%%% @end
%%%-----------------------------------------------------------------------------
-module(callcenter_api_ffi).

-export([register_views/0
        ,register_views_now/0
        ,within_limit/2
        ,install_token_rules/0, token_rules_installed/0
        ]).

-define(APP, 'callcenter').
-define(AUTH_METHOD, <<"cb_wallboard_auth">>).
-define(AUTH_CAT, <<"crossbar.auth">>).
-define(METHODS_KEY, <<"external_auth_methods">>).
-define(RULES_CAT, <<"crossbar.token_restrictions">>).

%%------------------------------------------------------------------------------
%% @doc Register the views now, and again on every refresh.
%% @end
%%------------------------------------------------------------------------------
-spec register_views() -> 'nil'.
register_views() ->
    _ = case loaded('kapps_maintenance') of
            'false' -> 'ok';
            'true' ->
                try kapps_maintenance:bind_and_register_views(?APP, ?MODULE, 'register_views_now')
                catch
                    _E:_R -> 'ok'
                end
        end,
    'nil'.

%% @doc What `bind_and_register_views/3' calls, now and on every refresh.
-spec register_views_now() -> 'ok'.
register_views_now() ->
    case loaded('kz_datamgr') of
        'false' -> 'ok';
        'true' ->
            try kz_datamgr:register_views_from_folder(?APP)
            catch
                _E:_R -> 'ok'
            end
    end.

%%------------------------------------------------------------------------------
%% @doc Make the ruleset this release ships the cluster's default for the
%% tokens of wallboard screens, and name their method in
%% `external_auth_methods'. Both are needed: Crossbar holds a token with a
%% method it does not know to the catch-all rules, which are usually none.
%%
%% The rules are decoded with `kz_json' and not through a map: the first one
%% that matches is the one that counts, so their order is part of them.
%% @end
%%------------------------------------------------------------------------------
-spec install_token_rules() -> 'nil'.
install_token_rules() ->
    _ = case loaded('kapps_config') of
            'false' -> 'ok';
            'true' ->
                try
                    File = filename:join(code:priv_dir(?APP), "token_restrictions.cb_wallboard_auth.json"),
                    {'ok', Json} = file:read_file(File),
                    _ = kapps_config:set_default(?RULES_CAT, ?AUTH_METHOD, kz_json:decode(Json)),
                    Methods = auth_methods(),
                    lists:member(?AUTH_METHOD, Methods)
                        orelse kapps_config:set_default(?AUTH_CAT, ?METHODS_KEY, [?AUTH_METHOD | Methods])
                catch
                    _E:_R -> 'ok'
                end
        end,
    'nil'.

%%------------------------------------------------------------------------------
%% @doc Whether both are there. Yes where there is no Kazoo.
%% @end
%%------------------------------------------------------------------------------
-spec token_rules_installed() -> boolean().
token_rules_installed() ->
    case loaded('kapps_config') of
        'false' -> 'true';
        'true' ->
            try
                lists:member(?AUTH_METHOD, auth_methods())
                    andalso kapps_config:get_json(?RULES_CAT, ?AUTH_METHOD) =/= 'undefined'
            catch
                _E:_R -> 'false'
            end
    end.

%% One method set as a plain string reads back as one binary.
-spec auth_methods() -> [binary()].
auth_methods() ->
    case kapps_config:get_ne_binaries(?AUTH_CAT, ?METHODS_KEY, []) of
        <<Method/binary>> -> [Method];
        Methods when is_list(Methods) -> Methods;
        _ -> []
    end.

%%------------------------------------------------------------------------------
%% @doc Whether `Bucket' has been asked for no more than `PerMinute' times a
%% minute on this node, counting this time.
%% @end
%%------------------------------------------------------------------------------
-spec within_limit(binary(), pos_integer()) -> boolean().
within_limit(Bucket, PerMinute) ->
    case loaded('kz_buckets') of
        'false' -> 'true';
        'true' ->
            _ = kz_buckets:start_bucket(<<"callcenter">>, Bucket, PerMinute, PerMinute, 'minute'),
            kz_buckets:consume_tokens(<<"callcenter">>, Bucket, 1)
    end.

-spec loaded(atom()) -> boolean().
loaded(Module) ->
    case code:ensure_loaded(Module) of
        {'module', Module} -> 'true';
        {'error', _Reason} -> 'false'
    end.
