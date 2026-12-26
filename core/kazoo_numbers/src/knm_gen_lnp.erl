%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc Local number portability lookups, for numbers that may be ported in.
%%%
%%% The module that answers is `lnp_provider' in `number_manager', which a
%%% reseller can set for itself. It is not a {@link knm_gen_provider}: those
%%% change a number that is on the system, and these numbers are not yet.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(knm_gen_lnp).

-export([lookup/2]).

-export_type([error/0
             ,response/0
             ]).

-include("knm.hrl").

%% What went wrong, as an atom to branch on, and in words.
-type error() :: 'no_provider' | {atom(), kz_term:ne_binary()}.

-type response() :: {'ok', kz_json:object()} | {'error', error()}.

%% Answers `{"numbers": {"+1...": {"losing_carrier": {}, "rate_center": {}, "carriers": []}}}'.
%% What the provider does not know about a number is left out: `carriers' says
%% who can take the number, and a number with only refusals there is held to be
%% not portable.
-callback lookup(kz_term:ne_binaries()) -> response().

%%------------------------------------------------------------------------------
%% @doc Ask the LNP provider of the account's reseller about these numbers.
%% @end
%%------------------------------------------------------------------------------
-spec lookup(kz_term:api_ne_binary(), kz_term:ne_binaries()) -> response().
lookup(AccountId, Numbers) ->
    case knm_providers:lnp_provider(AccountId) of
        'undefined' ->
            lager:debug("no lnp provider is set"),
            {'error', 'no_provider'};
        Provider -> lookup_with(Provider, Numbers)
    end.

-spec lookup_with(kz_term:ne_binary(), kz_term:ne_binaries()) -> response().
lookup_with(Provider, Numbers) ->
    case kz_module:ensure_loaded(Provider) of
        'false' ->
            lager:error("lnp provider ~s does not exist", [Provider]),
            {'error', 'no_provider'};
        Module ->
            lager:debug("looking up ~b number(s) with ~s", [length(Numbers), Module]),
            Module:lookup(lists:usort(Numbers))
    end.
