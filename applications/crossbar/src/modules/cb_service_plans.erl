%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, 2600Hz
%%% @doc The service plans a reseller offers its accounts.
%%%
%%% `cb_services' puts a plan on an account. This module makes and changes
%%% the plans themselves, which live in the reseller's account database.
%%%
%%% Only a superduper admin can use it, to read as well as to write. A plan
%%% decides what an account may do, so a reseller does not write its own.
%%% The account in the path has to be a reseller or the master account,
%%% because nobody could be put on a plan that lives anywhere else. One that
%%% used to be a reseller keeps its plans, and accounts may still be on them,
%%% so those can be read, changed and deleted, but not added to.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(cb_service_plans).

-export([init/0
        ,allowed_methods/0, allowed_methods/1, allowed_methods/2
        ,resource_exists/0, resource_exists/1, resource_exists/2
        ,validate/1, validate/2, validate/3
        ,put/1
        ,post/2
        ,patch/2
        ,delete/2
        ]).

-ifdef(TEST).
-export([is_allowed/1
        ,summarize/2
        ,assigned_accounts/2
        ,has_object_on_plan/3
        ]).
-endif.

-include("crossbar.hrl").

-define(CB_LIST, <<"services/plans">>).
-define(BY_PLAN, <<"services/by_plan">>).
-define(OBJECT_PLANS, <<"services/object_plans">>).
%% not `accounts', which Crossbar would take for a resource of its own
-define(ASSIGNMENTS, <<"assignments">>).
-define(SCHEMA, <<"service_plan">>).

%% kazoo_services_maintenance:migrate_service_plans/0 rewrites plans older
%% than this
-define(PLAN_VSN, <<"2">>).

%%%=============================================================================
%%% API
%%%=============================================================================

%%------------------------------------------------------------------------------
%% @doc
%% @end
%%------------------------------------------------------------------------------
-spec init() -> 'ok'.
init() ->
    cb_modules_util:bind(?MODULE
                        ,[{<<"*.allowed_methods.service_plans">>, 'allowed_methods'}
                         ,{<<"*.resource_exists.service_plans">>, 'resource_exists'}
                         ,{<<"*.validate.service_plans">>, 'validate'}
                         ,{<<"*.execute.put.service_plans">>, 'put'}
                         ,{<<"*.execute.post.service_plans">>, 'post'}
                         ,{<<"*.execute.patch.service_plans">>, 'patch'}
                         ,{<<"*.execute.delete.service_plans">>, 'delete'}
                         ]).

%%------------------------------------------------------------------------------
%% @doc
%% @end
%%------------------------------------------------------------------------------
-spec allowed_methods() -> http_methods().
allowed_methods() ->
    [?HTTP_GET, ?HTTP_PUT].

-spec allowed_methods(path_token()) -> http_methods().
allowed_methods(_PlanId) ->
    [?HTTP_GET, ?HTTP_POST, ?HTTP_PATCH, ?HTTP_DELETE].

-spec allowed_methods(path_token(), path_token()) -> http_methods().
allowed_methods(_PlanId, ?ASSIGNMENTS) ->
    [?HTTP_GET].

%%------------------------------------------------------------------------------
%% @doc
%% @end
%%------------------------------------------------------------------------------
-spec resource_exists() -> 'true'.
resource_exists() -> 'true'.

-spec resource_exists(path_token()) -> 'true'.
resource_exists(_PlanId) -> 'true'.

-spec resource_exists(path_token(), path_token()) -> boolean().
resource_exists(_PlanId, ?ASSIGNMENTS) -> 'true';
resource_exists(_PlanId, _) -> 'false'.

%%------------------------------------------------------------------------------
%% @doc
%% @end
%%------------------------------------------------------------------------------
-spec validate(cb_context:context()) -> cb_context:context().
validate(Context) ->
    if_allowed(Context, fun validate_plans/2, [cb_context:req_verb(Context)]).

-spec validate(cb_context:context(), path_token()) -> cb_context:context().
validate(Context, PlanId) ->
    if_allowed(Context, fun validate_plan/3, [PlanId, cb_context:req_verb(Context)]).

-spec validate(cb_context:context(), path_token(), path_token()) -> cb_context:context().
validate(Context, PlanId, ?ASSIGNMENTS) ->
    if_allowed(Context, fun load_assignments/2, [PlanId]).

-spec validate_plans(cb_context:context(), http_method()) -> cb_context:context().
validate_plans(Context, ?HTTP_GET) ->
    load_summary(Context);
validate_plans(Context, ?HTTP_PUT) ->
    case is_vendor(cb_context:account_id(Context)) of
        'true' -> create(Context);
        'false' -> cb_context:add_system_error('forbidden', Context)
    end.

-spec validate_plan(cb_context:context(), path_token(), http_method()) -> cb_context:context().
validate_plan(Context, PlanId, ?HTTP_GET) ->
    load(PlanId, Context);
validate_plan(Context, PlanId, ?HTTP_POST) ->
    update(PlanId, Context);
validate_plan(Context, PlanId, ?HTTP_PATCH) ->
    crossbar_doc:patch_and_validate(PlanId, Context, fun update/2, ?TYPE_CHECK_OPTION(kzd_service_plan:type()));
validate_plan(Context, PlanId, ?HTTP_DELETE) ->
    maybe_delete(PlanId, load(PlanId, Context)).

%%------------------------------------------------------------------------------
%% @doc
%% @end
%%------------------------------------------------------------------------------
-spec put(cb_context:context()) -> cb_context:context().
put(Context) ->
    crossbar_doc:save(Context).

-spec post(cb_context:context(), path_token()) -> cb_context:context().
post(Context, _PlanId) ->
    crossbar_doc:save(Context).

-spec patch(cb_context:context(), path_token()) -> cb_context:context().
patch(Context, _PlanId) ->
    crossbar_doc:save(Context).

-spec delete(cb_context:context(), path_token()) -> cb_context:context().
delete(Context, _PlanId) ->
    crossbar_doc:delete(Context).

%%%=============================================================================
%%% Internal functions
%%%=============================================================================

%%------------------------------------------------------------------------------
%% @doc
%% @end
%%------------------------------------------------------------------------------
-spec if_allowed(cb_context:context(), fun(), list()) -> cb_context:context().
if_allowed(Context, Fun, Args) ->
    case is_allowed(Context) of
        'true' -> apply(Fun, [Context | Args]);
        'false' -> cb_context:add_system_error('forbidden', Context)
    end.

-spec is_allowed(cb_context:context()) -> boolean().
is_allowed(Context) ->
    AccountId = cb_context:account_id(Context),
    AccountId =/= 'undefined'
        andalso cb_context:is_superduper_admin(Context)
        andalso (is_vendor(AccountId)
                 orelse has_plans(AccountId)
                ).

-spec is_vendor(kz_term:ne_binary()) -> boolean().
is_vendor(AccountId) ->
    kapps_util:is_master_account(AccountId)
        orelse kz_services_reseller:is_reseller(AccountId).

%% An account that is no longer a reseller keeps its plans, and accounts
%% can still be on them, so they stay within reach. It gets no new ones.
-spec has_plans(kz_term:ne_binary()) -> boolean().
has_plans(AccountId) ->
    case kz_datamgr:get_results(kzs_util:format_account_db(AccountId), ?CB_LIST, [{'limit', 1}]) of
        {'ok', JObjs} -> JObjs =/= [];
        {'error', _Reason} ->
            lager:info("unable to look for service plans in ~s: ~p", [AccountId, _Reason]),
            'false'
    end.

%%------------------------------------------------------------------------------
%% @doc
%% @end
%%------------------------------------------------------------------------------
-spec load_summary(cb_context:context()) -> cb_context:context().
load_summary(Context) ->
    Options = [{'mapper', fun summarize/2}
              ,'include_docs'
              ],
    crossbar_view:load(Context, ?CB_LIST, Options).

-spec summarize(kz_json:object(), kz_json:objects()) -> kz_json:objects().
summarize(JObj, Acc) ->
    PlanJObj = kz_json:get_json_value(<<"doc">>, JObj, kz_json:new()),
    Summary = [{<<"id">>, kz_doc:id(PlanJObj)}
              ,{<<"name">>, kz_json:get_ne_binary_value(<<"name">>, PlanJObj)}
              ,{<<"description">>, kz_json:get_ne_binary_value(<<"description">>, PlanJObj)}
              ,{<<"category">>, kzd_service_plan:grouping_category(PlanJObj)}
              ,{<<"entitlements">>, kzd_service_plan:entitlements(PlanJObj, 'undefined')}
              ],
    [kz_json:from_list(props:filter_undefined(Summary)) | Acc].

%%------------------------------------------------------------------------------
%% @doc
%% @end
%%------------------------------------------------------------------------------
-spec load(path_token(), cb_context:context()) -> cb_context:context().
load(PlanId, Context) ->
    crossbar_doc:load(PlanId, Context, ?TYPE_CHECK_OPTION(kzd_service_plan:type())).

-spec create(cb_context:context()) -> cb_context:context().
create(Context) ->
    cb_context:validate_request_data(?SCHEMA, Context, fun on_new_plan/1).

-spec on_new_plan(cb_context:context()) -> cb_context:context().
on_new_plan(Context) ->
    Setters = [{fun kz_doc:set_type/2, kzd_service_plan:type()}
              ,{fun kz_doc:set_vsn/2, ?PLAN_VSN}
              ],
    cb_context:set_doc(Context, kz_doc:setters(cb_context:doc(Context), Setters)).

-spec update(path_token(), cb_context:context()) -> cb_context:context().
update(PlanId, Context) ->
    OnSuccess = fun(C) -> crossbar_doc:load_merge(PlanId, C, ?TYPE_CHECK_OPTION(kzd_service_plan:type())) end,
    cb_context:validate_request_data(?SCHEMA, Context, OnSuccess).

%%------------------------------------------------------------------------------
%% @doc A plan that accounts still have cannot be deleted. They would lose
%% what it gives them, and their services document would name a plan that
%% does not exist.
%% @end
%%------------------------------------------------------------------------------
-spec maybe_delete(path_token(), cb_context:context()) -> cb_context:context().
maybe_delete(PlanId, Context) ->
    case cb_context:resp_status(Context) of
        'success' -> maybe_delete_unassigned(PlanId, refuse_if_assigned(Context, fetch_assigned(Context, PlanId)));
        _Status -> Context
    end.

-spec maybe_delete_unassigned(path_token(), cb_context:context()) -> cb_context:context().
maybe_delete_unassigned(PlanId, Context) ->
    case cb_context:resp_status(Context) of
        'success' -> refuse_if_on_objects(Context, fetch_object_accounts(Context, PlanId));
        _Status -> Context
    end.

-spec refuse_if_assigned(cb_context:context(), {'ok', kz_term:ne_binaries()} | kz_datamgr:data_error()) ->
          cb_context:context().
refuse_if_assigned(Context, {'ok', []}) -> Context;
refuse_if_assigned(Context, {'ok', AccountIds}) ->
    Error = kz_json:from_list([{<<"message">>, <<"accounts are still on this service plan">>}
                              ,{<<"accounts">>, length(AccountIds)}
                              ]),
    cb_context:add_system_error(409, <<"service_plan_in_use">>, Error, Context);
refuse_if_assigned(Context, {'error', Reason}) ->
    crossbar_doc:handle_datamgr_errors(Reason, ?BY_PLAN, Context).

%%------------------------------------------------------------------------------
%% @doc A user, a device or any other document can have plans of its own
%% under `service.plans', which charge the account beside its own plans.
%% @end
%%------------------------------------------------------------------------------
-spec refuse_if_on_objects(cb_context:context(), {'ok', kz_term:ne_binaries()} | kz_datamgr:data_error()) ->
          cb_context:context().
refuse_if_on_objects(Context, {'ok', []}) -> Context;
refuse_if_on_objects(Context, {'ok', AccountIds}) ->
    Error = kz_json:from_list([{<<"message">>, <<"users, devices or other documents are still on this service plan">>}
                              ,{<<"object_accounts">>, AccountIds}
                              ]),
    cb_context:add_system_error(409, <<"service_plan_in_use">>, Error, Context);
refuse_if_on_objects(Context, {'error', Reason}) ->
    crossbar_doc:handle_datamgr_errors(Reason, ?OBJECT_PLANS, Context).

%% No view covers every account, so each account's database is asked. Only
%% a delete does this, and only once no account is on the plan.
-spec fetch_object_accounts(cb_context:context(), path_token()) ->
          {'ok', kz_term:ne_binaries()} | kz_datamgr:data_error().
fetch_object_accounts(Context, PlanId) ->
    fetch_object_accounts(kapps_util:get_all_accounts('raw'), PlanId, cb_context:account_id(Context), []).

-spec fetch_object_accounts(kz_term:ne_binaries(), path_token(), kz_term:ne_binary(), kz_term:ne_binaries()) ->
          {'ok', kz_term:ne_binaries()} | kz_datamgr:data_error().
fetch_object_accounts([], _PlanId, _VendorId, Found) -> {'ok', lists:reverse(Found)};
fetch_object_accounts([AccountId | AccountIds], PlanId, VendorId, Found) ->
    case kz_datamgr:get_results(kzs_util:format_account_db(AccountId), ?OBJECT_PLANS, []) of
        {'ok', JObjs} ->
            case has_object_on_plan(JObjs, PlanId, VendorId) of
                'true' -> fetch_object_accounts(AccountIds, PlanId, VendorId, [AccountId | Found]);
                'false' -> fetch_object_accounts(AccountIds, PlanId, VendorId, Found)
            end;
        %% the account was deleted meanwhile, or has no such view, and
        %% then it is not charged for such a plan either
        {'error', 'not_found'} -> fetch_object_accounts(AccountIds, PlanId, VendorId, Found);
        {'error', _}=Error -> Error
    end.

%% as in assigned_accounts/2, a plan that names no vendor is counted
-spec has_object_on_plan(kz_json:objects(), path_token(), kz_term:ne_binary()) -> boolean().
has_object_on_plan(JObjs, PlanId, VendorId) ->
    lists:any(fun(JObj) ->
                      case kz_json:get_json_value([<<"value">>, PlanId], JObj) of
                          'undefined' -> 'false';
                          Plan -> kz_json:get_ne_binary_value(<<"vendor_id">>, Plan, VendorId) =:= VendorId
                      end
              end
             ,JObjs
             ).

%%------------------------------------------------------------------------------
%% @doc Every account the plan is on, by name. It is not paged.
%% @end
%%------------------------------------------------------------------------------
-spec load_assignments(cb_context:context(), path_token()) -> cb_context:context().
load_assignments(Context, PlanId) ->
    Context1 = load(PlanId, Context),
    case cb_context:resp_status(Context1) of
        'success' -> list_accounts(Context1, fetch_assigned(Context1, PlanId));
        _Status -> Context1
    end.

-spec list_accounts(cb_context:context(), {'ok', kz_term:ne_binaries()} | kz_datamgr:data_error()) ->
          cb_context:context().
list_accounts(Context, {'ok', AccountIds}) ->
    Named = lists:sort([{kz_term:to_lower_binary(Name), Name, AccountId}
                        || AccountId <- AccountIds,
                           Name <- [account_name(AccountId)]
                       ]),
    crossbar_doc:handle_json_success([kz_json:from_list([{<<"id">>, AccountId}
                                                        ,{<<"name">>, Name}
                                                        ])
                                      || {_, Name, AccountId} <- Named
                                     ]
                                    ,Context
                                    );
list_accounts(Context, {'error', Reason}) ->
    crossbar_doc:handle_datamgr_errors(Reason, ?BY_PLAN, Context).

-spec account_name(kz_term:ne_binary()) -> kz_term:ne_binary().
account_name(AccountId) ->
    case kzd_accounts:fetch_name(AccountId) of
        'undefined' -> AccountId;
        Name -> Name
    end.

%%------------------------------------------------------------------------------
%% @doc
%% @end
%%------------------------------------------------------------------------------
-spec fetch_assigned(cb_context:context(), path_token()) ->
          {'ok', kz_term:ne_binaries()} | kz_datamgr:data_error().
fetch_assigned(Context, PlanId) ->
    ViewOptions = [{'key', PlanId}
                  ,{'reduce', 'false'}
                  ],
    case kz_datamgr:get_results(?KZ_SERVICES_DB, ?BY_PLAN, ViewOptions) of
        {'ok', JObjs} -> {'ok', assigned_accounts(JObjs, cb_context:account_id(Context))};
        {'error', _}=Error -> Error
    end.

%% The view is keyed by plan id alone, and two resellers may each have a
%% plan with the same hand-made id. An assignment that names no vendor is
%% counted: better to name an account too many than to delete its plan.
-spec assigned_accounts(kz_json:objects(), kz_term:ne_binary()) -> kz_term:ne_binaries().
assigned_accounts(JObjs, VendorId) ->
    [kz_doc:id(JObj)
     || JObj <- JObjs,
        kz_json:get_ne_binary_value([<<"value">>, <<"vendor_id">>], JObj, VendorId) =:= VendorId
    ].
