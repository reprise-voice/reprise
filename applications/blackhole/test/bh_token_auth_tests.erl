%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(bh_token_auth_tests).

-include_lib("eunit/include/eunit.hrl").

%% Clients log in again when they read this text. The reply is logged, so it
%% does not repeat the token.
refused_token_test() ->
    Context = bh_context:set_auth_token(bh_context:new(), <<"0123456789abcdef">>),
    Refused = bh_token_auth:authenticate(Context, kz_json:new()),
    ?assertEqual([<<"failed to authenticate token">>], bh_context:errors(Refused)).
