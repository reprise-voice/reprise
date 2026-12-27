%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc What a carrier that numbers are ported to has to be able to do.
%%%
%%% The modules are listed as `port_providers' in `number_manager', which a
%%% reseller can set for itself. A module only talks to its carrier:
%%% {@link knm_port_orders} keeps the orders on the port request and moves the
%%% request along with them. All that is particular to a carrier stays in the
%%% module, such as how the numbers have to be divided over orders, what it calls
%%% its states, or that a change replaces what it leaves out.
%%%
%%% An order is a JSON object with
%%% <ul>
%%% <li>`id': what the carrier calls it</li>
%%% <li>`reference': what to say to the support of the carrier</li>
%%% <li>`status': one of the states in `knm_port_order.hrl'</li>
%%% <li>`numbers': the numbers it ports. When a list of orders does not have
%%% them, look up each order.</li>
%%% <li>`requested_date', `scheduled_date': in Gregorian seconds</li>
%%% <li>`problems': why it was refused, as `{code, message, action}'</li>
%%% <li>`missing': in words, what it still needs before it can be submitted. That
%%% can also be a check of its own that is still running.</li>
%%% <li>`is_local': `true' for a draft that is only kept here</li>
%%% <li>`provider_data': whatever the module wants to find on the order the next
%%% time. It is kept when a reply does not have it.</li>
%%% </ul>
%%%
%%% An order that the carrier will not go on with until somebody does something
%%% is an `exception', whatever the carrier calls it: refused, or short of a
%%% document. A state that the module does not know is `submitted', so that the
%%% order is neither changed nor taken for done.
%%%
%%% A carrier without drafts gets its orders when they are submitted. Then
%%% `create_orders' only divides the numbers over drafts with `is_local', and
%%% `place_order' makes the order out of one.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(knm_gen_port_provider).

-export_type([order/0
             ,orders/0
             ,error/0
             ,documents/0
             ]).

-include("knm.hrl").

-type order() :: kz_json:object().
-type orders() :: kz_json:objects().

%% What went wrong, as an atom to branch on, and in words. The request is not at
%% fault, and what was tried is tried again, with `no_response', `server_error',
%% `too_many_requests' and `unauthenticated'. `not_found' is for an order that the
%% carrier does not have. Any other says that the carrier refused.
-type error() :: {atom(), kz_term:ne_binary()}.

%% The signed letter of authorization and the latest bill, by name and contents.
-type documents() :: #{'loa' | 'bill' => {kz_term:ne_binary(), binary()}}.

%% The name of the carrier, for those who submit ports to it.
-callback name() -> kz_term:ne_binary().

%% The carrier module of the numbers it ported in.
-callback carrier_module() -> kz_term:ne_binary().

%% Every order the carrier has for the ID of a port request, which goes on an
%% order as our own reference. It may split an order after it was submitted, so
%% there can be some that were not made from here. This also finds an order whose
%% submission got no answer, so that it is not made twice.
-callback find_orders(kz_term:ne_binary()) -> {'ok', orders()} | {'error', error()}.

%% `{error, {not_found, _}}' when the carrier does not have it.
-callback fetch_order(kz_term:ne_binary()) -> {'ok', order()} | {'error', error()}.

%% Make drafts for the numbers, which are those of the port request that go to
%% this carrier and are on no order yet. A carrier may need more than one. Nothing is ordered by this.
-callback create_orders(kz_json:object(), kz_term:ne_binaries()) -> {'ok', orders()} | {'error', error()}.

%% Tell the carrier what the port request says, for each of these orders, and
%% answer them in the same order. The date is the one asked for: the first the
%% carrier can do from there is taken, see {@link knm_port_carriers:first_date/2}.
%%
%% Orders that were refused are only given when somebody submits them again. With
%% some carriers the correction does that already, and the answer says so.
%%
%% When only a part was done, the error comes with all of these orders as they are
%% now, so that `provider_data' of what was done is kept.
-callback update_orders(kz_json:object(), documents(), kz_time:api_seconds(), orders()) ->
    {'ok', orders()} | {'error', error()} | {'error', error(), orders()}.

%% Have the carrier go ahead with an order it has.
-callback submit_order(order()) -> {'ok', order()} | {'error', error()}.

%% Make an order of a draft that is only kept here, with our reference on it. The
%% answer has the ID that the carrier gave it.
-callback place_order(kz_json:object(), documents(), kz_time:api_seconds(), order()) ->
    {'ok', order()} | {'error', error()}.

%% The carrier may take its time to cancel: the order is `canceling' until then.
-callback cancel_order(order()) -> {'ok', order()} | {'error', error()}.

%% Only for drafts that the carrier has. One that is gone already is `ok'.
-callback delete_order(order()) -> 'ok' | {'error', error()}.

%% When the numbers can move, as `{start, end}' in Gregorian seconds. Without
%% this, or without an answer, any day can be asked for.
-callback available_dates(order()) -> {'ok', kz_json:objects()} | {'error', error()}.

%% What was said about the order, as `{author, content, timestamp}'.
-callback comments(order()) -> {'ok', kz_json:objects()} | {'error', error()}.
-callback add_comment(order(), kz_term:ne_binary()) -> 'ok' | {'error', error()}.

-optional_callbacks([place_order/4
                    ,available_dates/1
                    ,comments/1
                    ,add_comment/2
                    ]).
