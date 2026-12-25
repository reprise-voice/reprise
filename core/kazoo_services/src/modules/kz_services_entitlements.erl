%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, 2600Hz
%%% @doc The enrollments an account's service plans give it.
%%%
%%% A service plan can list capabilities under `entitlements':
%%%
%%% ```
%%%    {"name": "Business",
%%%     "entitlements": {"{CAPABILITY_ID}": {"enabled": true}}
%%%    }
%%% '''
%%%
%%% An account with such a plan is enrolled in what its plans list and in
%%% nothing else, whatever its own `entitlements' document or its
%%% reseller's overlay of it says. A plan with an empty `entitlements' object gives an account nothing. A plan
%%% without the key says nothing about entitlements, and an account with
%%% only such plans keeps its own enrollments.
%%%
%%% Exceptions for one account go in the overrides of its services
%%% document, which only its reseller can write. They are kept when the
%%% account moves to another plan.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(kz_services_entitlements).

-export([fetch/1]).

-ifdef(TEST).
-export([from_plans/1]).
-endif.

-include("services.hrl").

%% a service plan document and the account's overrides of it
-type overridden_plan() :: {kzd_service_plan:doc(), kz_json:object()}.

%%------------------------------------------------------------------------------
%% @doc The enrollments the account's plans give it, or `undefined' when
%% none of its plans says anything about entitlements.
%%
%% A plan that no longer exists is skipped. Any other failure to read one
%% crashes: treating it as a plan without the key would hand the account
%% its own enrollments back.
%% @end
%%------------------------------------------------------------------------------
-spec fetch(kz_services:services() | kz_term:ne_binary()) -> kz_term:api_object().
fetch(<<AccountId/binary>>) ->
    fetch(kz_services:fetch(AccountId));
fetch(Services) ->
    ServicesJObj = kz_services:services_jobj(Services),
    from_plans([{PlanJObj, overrides(ServicesJObj, PlanId)}
                || PlanId <- kzd_services:plan_ids(ServicesJObj),
                   PlanJObj <- open_plan(Services, ServicesJObj, PlanId)
               ]).

-spec open_plan(kz_services:services(), kz_json:object(), kz_term:ne_binary()) -> [kzd_service_plan:doc()].
open_plan(Services, ServicesJObj, PlanId) ->
    VendorId = case kzd_services:plan_vendor_id(ServicesJObj, PlanId) of
                   'undefined' -> kz_services:bookkeeper_vendor_id(Services);
                   PlanVendorId -> PlanVendorId
               end,
    case kz_datamgr:open_cache_doc(kzs_util:format_account_db(VendorId), PlanId) of
        {'ok', PlanJObj} ->
            [PlanJObj || not kz_doc:is_soft_deleted(PlanJObj)];
        {'error', 'not_found'} ->
            lager:info("service plan ~s/~s does not exist", [VendorId, PlanId]),
            []
    end.

%% the same order the service plans are overridden in: those for every
%% plan first, then those for this one
-spec overrides(kz_json:object(), kz_term:ne_binary()) -> kz_json:object().
overrides(ServicesJObj, PlanId) ->
    kz_json:merge_recursive(kzd_services:overrides(ServicesJObj)
                           ,kzd_services:plan_overrides(ServicesJObj, PlanId)
                           ).

%%------------------------------------------------------------------------------
%% @doc A capability is enabled when any of the plans enables it.
%% @end
%%------------------------------------------------------------------------------
-spec from_plans([overridden_plan()]) -> kz_term:api_object().
from_plans(Plans) ->
    lists:foldl(fun add_plan/2, 'undefined', Plans).

-spec add_plan(overridden_plan(), kz_term:api_object()) -> kz_term:api_object().
add_plan({PlanJObj, Overrides}, Enrollments) ->
    case kzd_service_plan:entitlements(PlanJObj, 'undefined') of
        'undefined' -> Enrollments;
        _Entitlements ->
            Overridden = kz_json:merge_recursive(PlanJObj, Overrides),
            kz_json:foldl(fun add_enrollment/3
                         ,enrollments_so_far(Enrollments)
                         ,kzd_service_plan:entitlements(Overridden)
                         )
    end.

-spec enrollments_so_far(kz_term:api_object()) -> kz_json:object().
enrollments_so_far('undefined') -> kz_json:new();
enrollments_so_far(Enrollments) -> Enrollments.

-spec add_enrollment(kz_json:key(), kz_json:json_term(), kz_json:object()) -> kz_json:object().
add_enrollment(CapabilityId, Entitlement, Enrollments) ->
    Path = [CapabilityId, <<"enabled">>],
    Enabled = kz_json:is_true(Path, Enrollments)
        orelse kz_json:is_true(<<"enabled">>, Entitlement),
    kz_json:set_value(Path, Enabled, Enrollments).
