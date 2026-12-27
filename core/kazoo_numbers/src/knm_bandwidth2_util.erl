%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc Requests to the Bandwidth API, signed in with an access token.
%%%
%%% Bandwidth stopped taking user names and passwords on December 2, 2026. The
%%% ID and secret of an API credential get a token that is good for an hour, and
%%% that goes along with each request.
%%%
%%% `v1' takes and answers XML, and `v2' JSON.
%%%
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(knm_bandwidth2_util).

-export([req/3, req/5
        ,json/2, json/3
        ,xml/2, xml/3
        ,upload/4
        ,account_path/1
        ]).
-export([site_id/0
        ,sip_peer/0
        ]).

-ifdef(TEST).
-export([http_options/0]).
-endif.

-export_type([failure/0]).

-include("knm.hrl").

%% What went wrong, as an atom to branch on, and in words for the user.
-type failure() :: {atom(), kz_term:ne_binary()}.
-type version() :: 'v1' | 'v2'.
-type path() :: iodata().

-define(CONFIG_CAT, <<(?KNM_CONFIG_CAT)/binary, ".bandwidth2">>).

-define(ACCOUNT_ID, kapps_config:get_binary(?CONFIG_CAT, <<"account_id">>, <<>>)).
-define(CLIENT_ID, kapps_config:get_binary(?CONFIG_CAT, <<"client_id">>, <<>>)).
-define(CLIENT_SECRET, kapps_config:get_binary(?CONFIG_CAT, <<"client_secret">>, <<>>)).

-define(BASE_URL, "https://api.bandwidth.com/api/").
-define(TOKEN_URL, ?BASE_URL "v1/oauth2/token").

%% A token is replaced this long before it runs out.
-define(TOKEN_MARGIN_S, 60).

%%------------------------------------------------------------------------------
%% @doc The sub-account and the location that numbers are ordered to. Bandwidth
%% called them site and SIP peer before, and still does in `v1'.
%% @end
%%------------------------------------------------------------------------------
-spec site_id() -> binary().
site_id() -> kapps_config:get_binary(?CONFIG_CAT, <<"site_id">>, <<>>).

-spec sip_peer() -> binary().
sip_peer() -> kapps_config:get_binary(?CONFIG_CAT, <<"sip_peer">>, <<>>).

%% A path below our account.
-spec account_path(path()) -> path().
account_path(Path) -> ["accounts/", ?ACCOUNT_ID, "/", Path].

%%------------------------------------------------------------------------------
%% @doc Send a request as us. A token can be revoked before it runs out, so one
%% that is refused is replaced once.
%% @end
%%------------------------------------------------------------------------------
-spec req(version(), atom(), path()) -> kz_http:ret().
req(Version, Method, Path) ->
    req(Version, Method, Path, content_type(Version), <<>>).

-spec req(version(), atom(), path(), nonempty_string(), binary()) -> kz_http:ret().
req(Version, Method, Path, ContentType, Body) ->
    case req_with_token(Version, Method, Path, ContentType, Body) of
        {'ok', 401, _, _} ->
            lager:info("bandwidth refused the access token, getting another"),
            _ = kz_cache:erase_local(?CACHE_NAME, token_key()),
            req_with_token(Version, Method, Path, ContentType, Body);
        Reply -> Reply
    end.

-spec req_with_token(version(), atom(), path(), nonempty_string(), binary()) -> kz_http:ret().
req_with_token(Version, Method, Path, ContentType, Body) ->
    case token() of
        {'ok', Token} ->
            Url = ?BASE_URL ++ atom_to_list(Version) ++ "/" ++ binary_to_list(iolist_to_binary(Path)),
            Headers = [{"Accept", content_type(Version)}
                      ,{"Authorization", "Bearer " ++ binary_to_list(Token)}
                      ,{"User-Agent", ?KNM_USER_AGENT}
                      | [{"Content-Type", ContentType} || Body =/= <<>>]
                      ],
            kz_http:req(Method, Url, Headers, Body, http_options());
        Refused -> Refused
    end.

-spec content_type(version()) -> nonempty_string().
content_type('v1') -> "application/xml";
content_type('v2') -> "application/json".

-spec http_options() -> kz_term:proplist().
http_options() ->
    [{'ssl', kz_ssl:https_opts()}
    ,{'timeout', 180 * ?MILLISECONDS_IN_SECOND}
    ,{'connect_timeout', 180 * ?MILLISECONDS_IN_SECOND}
    ].

%%------------------------------------------------------------------------------
%% @doc
%% @end
%%------------------------------------------------------------------------------
-spec token() -> {'ok', kz_term:ne_binary()} | kz_http:ret().
token() ->
    case kz_cache:peek_local(?CACHE_NAME, token_key()) of
        {'ok', Token} -> {'ok', Token};
        {'error', 'not_found'} -> new_token()
    end.

token_key() -> {?MODULE, 'token', ?CLIENT_ID}.

-spec new_token() -> {'ok', kz_term:ne_binary()} | kz_http:ret().
new_token() ->
    Headers = [{"Accept", "application/json"}
              ,{"Content-Type", "application/x-www-form-urlencoded"}
              ,{"User-Agent", ?KNM_USER_AGENT}
              ],
    Options = [{'basic_auth', {?CLIENT_ID, ?CLIENT_SECRET}} | http_options()],
    case kz_http:post(?TOKEN_URL, Headers, <<"grant_type=client_credentials">>, Options) of
        {'ok', 200, _, Reply} -> store_token(kz_json:decode(Reply));
        {'ok', Code, RespHeaders, _Reply} ->
            lager:error("bandwidth gave no access token (~b), check client_id and client_secret", [Code]),
            {'ok', refused_code(Code), RespHeaders, <<>>};
        {'error', _}=Error -> Error
    end.

%% That the ID or the secret is wrong can be a 400 there.
-spec refused_code(pos_integer()) -> pos_integer().
refused_code(400) -> 401;
refused_code(Code) -> Code.

-spec store_token(kz_json:object()) -> {'ok', kz_term:ne_binary()} | {'error', atom()}.
store_token(Reply) ->
    ExpiresS = kz_json:get_integer_value(<<"expires_in">>, Reply, 0) - ?TOKEN_MARGIN_S,
    case kz_json:get_ne_binary_value(<<"access_token">>, Reply) of
        'undefined' -> {'error', 'no_access_token'};
        Token when ExpiresS > 0 ->
            kz_cache:store_local(?CACHE_NAME, token_key(), Token, [{'expires', ExpiresS}]),
            {'ok', Token};
        Token -> {'ok', Token}
    end.

%%%=============================================================================
%%% Replies
%%%=============================================================================

-spec json(atom(), path()) -> {'ok', kz_json:object()} | {'error', failure()}.
json(Method, Path) ->
    json_reply(req('v2', Method, account_path(Path))).

-spec json(atom(), path(), kz_json:object()) -> {'ok', kz_json:object()} | {'error', failure()}.
json(Method, Path, JObj) ->
    json_reply(req('v2', Method, account_path(Path), content_type('v2'), kz_json:encode(JObj))).

%% The bytes of a file are the body.
-spec upload(atom(), path(), nonempty_string(), binary()) -> {'ok', kz_json:object()} | {'error', failure()}.
upload(Method, Path, ContentType, Contents) ->
    json_reply(req('v2', Method, account_path(Path), ContentType, Contents)).

-spec json_reply(kz_http:ret()) -> {'ok', kz_json:object()} | {'error', failure()}.
json_reply({'ok', Code, _, Reply}) when Code >= 200, Code < 300 ->
    {'ok', decode(Reply)};
json_reply(Reply) ->
    failed(Reply, fun json_errors/1).

decode(<<"{", _/binary>>=Reply) -> kz_json:decode(Reply);
decode(_Reply) -> kz_json:new().

%% They come as a list of `errors', or as the one.
-spec json_errors(binary()) -> kz_term:ne_binaries().
json_errors(Reply) ->
    JObj = decode(Reply),
    Errors = case kz_json:get_value(<<"errors">>, JObj) of
                 [_|_]=List -> List;
                 _ -> [JObj]
             end,
    [Text || Error <- Errors, <<_, _/binary>>=Text <- [kz_json:get_value(<<"description">>, Error)]].

-spec xml(atom(), path()) -> {'ok', kz_types:xml_el() | 'undefined'} | {'error', failure()}.
xml(Method, Path) ->
    xml_reply(req('v1', Method, account_path(Path))).

-spec xml(atom(), path(), binary()) -> {'ok', kz_types:xml_el() | 'undefined'} | {'error', failure()}.
xml(Method, Path, Body) ->
    xml_reply(req('v1', Method, account_path(Path), content_type('v1'), Body)).

-spec xml_reply(kz_http:ret()) -> {'ok', kz_types:xml_el() | 'undefined'} | {'error', failure()}.
xml_reply({'ok', Code, _, Reply}) when Code >= 200, Code < 300 ->
    {'ok', scan(Reply)};
xml_reply(Reply) ->
    failed(Reply, fun xml_errors/1).

%% Not every reply has something in it.
-spec scan(binary()) -> kz_types:xml_el() | 'undefined'.
scan(Reply) ->
    try xmerl_scan:string(binary_to_list(Reply), [{'quiet', 'true'}]) of
        {Xml, _} -> Xml
    catch
        'exit':_ -> 'undefined'
    end.

-spec xml_errors(binary()) -> kz_term:ne_binaries().
xml_errors(Reply) ->
    case scan(Reply) of
        'undefined' -> [];
        Xml -> [Text
                || El <- xmerl_xpath:string("//Description", Xml),
                   Text <- [kz_xml:get_value("text()", El)],
                   Text =/= 'undefined'
               ]
    end.

-spec failed(kz_http:ret(), fun((binary()) -> kz_term:ne_binaries())) -> {'error', failure()}.
failed({'ok', Code, _, Reply}, Errors) ->
    Reason = reason(Code),
    lager:warning("bandwidth request error: ~b (~s)", [Code, Reason]),
    case Errors(Reply) of
        [] when Reason =:= 'unauthenticated' ->
            {'error', {Reason, <<"Bandwidth does not accept the client ID and secret.">>}};
        [] -> {'error', {Reason, kz_term:to_binary(Reason)}};
        Texts -> {'error', {Reason, kz_binary:join(lists:usort(Texts), <<"; ">>)}}
    end;
failed({'error', _Reason}, _Errors) ->
    lager:warning("bandwidth request error: ~p", [_Reason]),
    {'error', {'no_response', <<"Bandwidth could not be reached.">>}}.

-spec reason(pos_integer()) -> atom().
reason(400) -> 'bad_request';
reason(401) -> 'unauthenticated';
reason(403) -> 'unauthorized';
reason(404) -> 'not_found';
reason(409) -> 'conflict';
reason(429) -> 'too_many_requests';
reason(Code) when Code >= 500 -> 'server_error';
reason(_Code) -> 'refused'.
