%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2012-2025, 2600Hz
%%% @doc
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(kz_auth_jwt).

-include("kazoo_auth.hrl").

-export([decode/1, decode/2
        ,encode/1
        ,encode_map/1
        ,parse/1
        ,token/1, token/2
        ,verify/1
        ,verify_signature/1
        ]).

-type jwt() :: map().

-define(ALG_RS256, <<"RS256">>).
-define(ALG_RS384, <<"RS384">>).
-define(ALG_RS512, <<"RS512">>).
-define(ALG_HS256, <<"HS256">>).

%% what verify_signature/1 can check: HS256 has no public key, so it is only
%% for tokens made here for somebody else
-define(ALGORITHMS, [?ALG_RS256
                    ,?ALG_RS384
                    ,?ALG_RS512
                    ]).

-define(DEFAULT_ALGORITHM, ?ALG_RS256).

-spec decode(kz_term:ne_binary()) ->
          {'ok', kz_term:proplist(), kz_term:proplist()} |
          {'error', any()}.
decode(JWTToken) ->
    decode(JWTToken, 'true').

-spec decode(kz_term:ne_binary() | map(), boolean()) ->
          {'ok', kz_term:proplist(), kz_term:proplist()} |
          {'error', 'invalid_jwt' | 'verify_failed'}.
decode(JWTToken, Verify) when is_binary(JWTToken) ->
    case parse(JWTToken) of
        {'ok', Token} -> decode(Token, Verify);
        Error -> Error
    end;
decode(#{header := Header, payload := Payload} = Token, 'true') ->
    case verify(Token) of
        'true' -> {'ok', maps:to_list(Header), maps:to_list(Payload)};
        'false' -> {'error', 'verify_failed'}
    end;
decode(#{header := Header, payload := Payload}, 'false') ->
    {'ok', maps:to_list(Header), maps:to_list(Payload)}.

-spec verify(kz_term:ne_binary() | map()) -> boolean().
verify(JWTToken) when is_binary(JWTToken) ->
    case parse(JWTToken) of
        {'ok', Token} -> verify(Token);
        _Error -> 'false'
    end;
verify(#{} = JWTToken) ->
    #{verify_result := Verified} = do_verify(JWTToken),
    Verified.

-spec do_verify(map()) -> map().
do_verify(#{} = JWTToken) ->
    Routines = [fun verify_header/1
               ,fun verify_signature/1
               ,fun verify_expiration/1
               ,fun verify_identity/1
               ],
    do_verify_fold(JWTToken#{verify_result => 'true'}, Routines).

-spec do_verify_fold(map(), list()) -> map().
do_verify_fold(#{verify_result := 'false'} = Token, _) -> Token;
do_verify_fold(#{} = Token, []) -> Token;
do_verify_fold(Token, [Fun | Funs]) ->
    do_verify_fold(Fun(Token), Funs).

-spec verify_header(map()) -> map().
verify_header(#{header := #{<<"typ">> := <<"JWT">>, <<"alg">> := Alg}}=Token) ->
    case lists:member(Alg, ?ALGORITHMS) of
        'true' -> Token;
        'false' ->
            lager:info("request contained invalid jwt algorithm: ~p", [Alg]),
            Token#{verify_result => 'false', verify_error => 'algorithm_not_supported'}
    end;
verify_header(#{header := #{<<"alg">> := Alg}}=Token) ->
    case lists:member(Alg, ?ALGORITHMS) of
        'true' -> Token;
        'false' ->
            lager:info("request contained invalid jwt algorithm: ~p", [Alg]),
            Token#{verify_result => 'false', verify_error => 'algorithm_not_supported'}
    end;
verify_header(#{header := #{<<"typ">> := _Typ}}=Token) ->
    lager:info("invalid jwt typ header ~p", [_Typ]),
    Token#{verify_result => 'false', verify_error => 'invalid_jwt'};
verify_header(#{}=Token) ->
    lager:info("jwt header names no algorithm"),
    Token#{verify_result => 'false', verify_error => 'invalid_jwt'}.

-spec verify_signature(map()) -> map().
verify_signature(#{header := #{<<"alg">> := Alg}
                  ,header64 := Header
                  ,payload64 := Payload
                  ,signature := Signature
                  ,jwt_public_key := Key
                  }=Token
                ) ->
    Verify = <<Header/binary, ".", Payload/binary>>,
    DigestType = alg_2_digest_type(Alg),
    case public_key:verify(Verify, DigestType, Signature, Key) of
        'true' -> Token;
        'false' ->
            lager:info("incorrect jwt signature"),
            Token#{verify_result => 'false', verify_error => 'invalid_jwt_signature'}
    end;
verify_signature(#{}=Token) ->
    case kz_auth_keys:from_token(Token) of
        {'ok', Key} -> verify_signature(Token#{jwt_public_key => Key});
        {'error', _Error} ->
            lager:info("unable to find jwt signature for verification: ~p", [_Error]),
            Token#{verify_result => 'false', verify_error => 'invalid_jwt_signature'}
    end;
verify_signature(Token) ->
    lager:info("unexpected/invalid jwt signature"),
    Token#{verify_result => 'false', verify_error => 'invalid_jwt'}.

-spec verify_expiration(map()) -> map().
verify_expiration(#{payload := #{<<"exp">> := Expiration}}=Token)
  when is_integer(Expiration) ->
    case Expiration - epoch() of
        Elapsed when Elapsed > 0 -> Token;
        _Elapsed ->
            lager:info("jwt exp ~p has elapsed ~ps ago", [Expiration, _Elapsed]),
            Token#{verify_result => 'false', verify_error => 'token_expired'}
    end;
verify_expiration(#{payload := #{<<"exp">> := _Expiration}}=Token) ->
    lager:info("jwt exp ~p is not a timestamp", [_Expiration]),
    Token#{verify_result => 'false', verify_error => 'invalid_expiration'};
%% a token with no exp never expired; kazoo always mints one with the claim
%% (crossbar_auth:token_auth_expiry/3), so only a deployment that has to
%% accept such tokens from elsewhere turns this on
verify_expiration(Token) ->
    case ?ALLOW_TOKENS_WITHOUT_EXPIRY of
        'true' -> Token;
        'false' ->
            lager:info("jwt has no exp claim"),
            Token#{verify_result => 'false', verify_error => 'no_expiration'}
    end.

-spec verify_identity(map()) -> map().
verify_identity(Token) ->
    lager:debug("verifying claimed identity"),
    #{identify_verified := Verified} = Token1 = kz_auth_identity:token(Token),
    case Verified of
        'true' -> Token1;
        'false' ->
            IdentityError = maps:get('identity_error', Token1, 'invalid_identity'),
            lager:info("claimed identity could not be verified: ~p", [IdentityError]),
            Token1#{verify_result => 'false', verify_error => IdentityError}
    end.

-spec alg_2_digest_type(binary()) -> atom().
alg_2_digest_type(<<"RS256">>) -> 'sha256';
alg_2_digest_type(<<"RS384">>) -> 'sha384';
alg_2_digest_type(<<"RS512">>) -> 'sha512';
alg_2_digest_type(<<"HS256">>) -> 'hs256';
alg_2_digest_type(_)           -> 'undefined'.

-spec epoch() -> integer().
epoch() -> erlang:system_time('seconds').

-spec encode(kz_term:proplist() | map()) ->
          {'ok', kz_term:ne_binary()} |
          {'error', any()}.
encode(Claims) when is_list(Claims) ->
    case props:get_value(<<"iss">>, Claims) of
        'undefined' -> {'error', 'no_issuer'};
        Issuer -> encode(#{claims => Claims
                          ,issuer => Issuer
                          })
    end;
encode(Map) when is_map(Map) ->
    case  encode_map(Map) of
        {'ok', #{jwt := #{token := Token}}} ->
            lager:debug("JWT encoded"),
            {'ok', Token};
        {'ok', _M} ->
            lager:debug("JWT encode incomplete : ~p", [_M]),
            {'error', <<"no jwt token encoded">>};
        {'error', #{error := Error} = _M} ->
            lager:debug("JWT encode error : ~p", [_M]),
            {'error', Error};
        {'error', _M} ->
            lager:debug("JWT encode unknown error : ~p", [_M]),
            {'error', <<"unknown error">>}
    end.

-spec encode_map(map()) -> {'ok', map()} | {'error', any()}.
encode_map(Map) when is_map(Map) ->
    Routines = [fun add_app/1
               ,fun add_kid/1
               ,fun add_key/1
               ,fun add_x5t/1
               ,fun add_alg/1
               ,fun add_digest/1
               ,fun add_header/1
               ,fun add_claims/1
               ,fun add_payload/1
               ,fun sign/1
               ],
    kz_auth_util:run(Map, Routines).

-spec add_app(map()) -> map().
add_app(#{auth_app := _}=Map) -> Map;
add_app(#{issuer := Issuer} = Map) ->
    case kz_auth_apps:get_auth_app(Issuer) of
        {'error', Error} -> {'error', Map#{error => Error}};
        #{}=App -> Map#{auth_app => App}
    end.

-spec add_kid(map()) -> map().
add_kid(#{kid := _}=Map) -> Map;
add_kid(#{auth_app := #{pvt_server_key := Key}} = Map) ->
    Map#{kid => Key};
add_kid(Map) ->
    {'error', Map#{error => <<"no key identifier">>}}.

-spec add_x5t(map()) -> map().
add_x5t(#{x5t := _}=Map) -> Map;
add_x5t(#{auth_app := #{pvt_server_fingerprint := X5T}} = Map) ->
    Map#{x5t => kz_base64url:encode(X5T)};
add_x5t(Map) -> Map.

-spec add_key(map()) -> map().
add_key(#{key := _}=Map) -> Map;
add_key(#{auth_app := #{pvt_server_key_override := KeyId}} = Map) ->
    case kz_auth_keys:private_key(KeyId) of
        {'ok', Key} -> Map#{key => Key};
        {'error', Error} -> {'error', Map#{error => Error}}
    end;
add_key(#{kid := KeyId} = Map) ->
    case kz_auth_keys:private_key(KeyId) of
        {'ok', Key} -> Map#{key => Key};
        {'error', Error} -> {'error', Map#{error => Error}}
    end.

-spec add_alg(map()) -> map().
add_alg(#{alg := _}=Map) -> Map;
add_alg(#{auth_app := #{jwt_algorithm := Alg}} = Map) ->
    Map#{alg => Alg};
add_alg(Map) ->
    Map#{alg => ?DEFAULT_ALGORITHM}.

-spec add_digest(map()) -> map().
add_digest(#{digest := _}=Map) -> Map;
add_digest(#{alg := Alg} = Map) ->
    Map#{digest => alg_2_digest_type(Alg)}.

-spec add_header(map()) -> map().
add_header(#{alg := Alg
            ,x5t := X5T
            } = Map) ->
    Head = [{<<"alg">>, Alg}
           ,{<<"typ">>, <<"JWT">>}
           ,{<<"x5t">>, X5T}
           ],
    Header = kz_base64url:encode(kz_json:encode(kz_json:from_list(Head))),
    Map#{jwt => #{header => #{keys => Head
                             ,encoded => Header
                             }
                 }};
add_header(#{alg := Alg
            ,kid := KeyId
            } = Map) ->
    Head = [{<<"alg">>, Alg}
           ,{<<"typ">>, <<"JWT">>}
           ,{<<"kid">>, KeyId}
           ],
    Header = kz_base64url:encode(kz_json:encode(kz_json:from_list(Head))),
    Map#{jwt => #{header => #{keys => Head
                             ,encoded => Header
                             }
                 }}.

-spec add_claims(map()) -> map().
add_claims(#{claims := ClaimsMap
            ,jwt := JWT
            } = Map)
  when is_map(ClaimsMap) ->
    ClaimsSet = [{kz_term:to_binary(K), V} || {K, V} <- maps:to_list(ClaimsMap)],
    Map#{jwt => JWT#{claims => ClaimsSet}};
add_claims(#{claims := Claims
            ,jwt := JWT
            } = Map) ->
    Map#{jwt => JWT#{claims => Claims}}.

-spec add_payload(map()) -> map().
add_payload(#{jwt := #{claims := ClaimsSet
                      ,header := #{encoded := Header}
                      } = JWT
             } = Map) ->
    Claims = kz_base64url:encode(kz_json:encode(kz_json:from_list(ClaimsSet))),
    Payload = <<Header/binary, ".", Claims/binary>>,
    Map#{jwt => JWT#{payload => Payload}}.

-spec sign(map()) -> map().
sign(#{digest := Digest
      ,key := Key
      ,jwt := #{payload := Payload} = JWT
      } = Map
    ) ->
    Signature = build_signature(Digest, Payload, Key),
    Map#{jwt => JWT#{signature => Signature
                    ,token => <<Payload/binary, ".", Signature/binary>>
                    }
        }.

-spec build_signature(atom(), binary() | {digest, binary()}, any()) -> binary().
build_signature('hs256', Payload, Key) ->
    kz_base64url:encode(crypto:mac('hmac', 'sha256', Key, Payload));
build_signature(Digest, Payload, Key) ->
    kz_base64url:encode(public_key:sign(Payload, Digest, Key)).

-spec set_provider(map()) -> map().
set_provider(#{payload := #{<<"iss">> := Issuer}}=Token) ->
    lager:info("token is issued by ~s", [Issuer]),
    Token#{auth_provider => kz_auth_providers:provider_by_issuer(Issuer)};
set_provider(Token) -> Token.

-spec parse(kz_term:ne_binary()) ->
          {'ok', jwt()} |
          {'error', 'invalid_jwt'}.
parse(<<JWTToken/binary>>) ->
    case binary:split(JWTToken, <<".">>, ['global']) of
        [Header, Payload, Signature] ->
            parse(JWTToken, Header, Payload, Signature);
        _Parts ->
            lager:info("unable to parse jwt: it has ~b parts instead of 3", [length(_Parts)]),
            {'error', 'invalid_jwt'}
    end.

%% The token comes from whoever sent the request, so any part of it can be
%% anything. The log says what is wrong with it, never what it holds.
-spec parse(kz_term:ne_binary(), binary(), binary(), binary()) ->
          {'ok', jwt()} |
          {'error', 'invalid_jwt'}.
parse(JWTToken, Header, Payload, Signature) ->
    try {decode_object(Header), decode_object(Payload), kz_base64url:decode(Signature)} of
        {#{}=HeaderMap, #{}=PayloadMap, SignatureBin} ->
            Map = #{header => HeaderMap
                   ,payload => PayloadMap
                   ,signature => SignatureBin
                   ,header64 => Header
                   ,payload64 => Payload
                   ,signature64 => Signature
                   ,original => JWTToken
                   },
            {'ok', set_provider(Map)};
        _Else ->
            lager:info("unable to parse jwt: the header or payload is not a JSON object"),
            {'error', 'invalid_jwt'}
    catch
        _E:_R ->
            lager:info("unable to parse jwt: a part is not base64url, or not JSON"),
            {'error', 'invalid_jwt'}
    end.

%% kz_json:decode/1 would log the text it cannot decode and answer with an
%% empty object
-spec decode_object(binary()) -> any().
decode_object(Part) ->
    kz_json:to_map(kz_json:unsafe_decode(kz_base64url:decode(Part))).

%% JWT = {Header}.{Payload}.{Signature}
-type parsed_token() :: #{header := map() %% parsed Header
                         ,payload := map() %% parsed Payload
                         ,signature := binary() %% base64-decoded Signature
                         ,header64 := binary() %% raw Header binary()
                         ,payload64 := binary() %% raw Payload binary()
                         ,signature64 := binary() %% raw Signature binary()
                         ,original := binary() %% JWT
                         ,options => map()

                         ,claims => kz_term:proplist() | #{iss => kz_term:ne_binary()}

                          %% set_provider/1
                         ,auth_provider => {'error', 'not_found'} | kz_auth_providers:auth_provider()

                          %% do_verify/1
                         ,verify_result => boolean()
                         ,verify_error => 'algorithm_not_supported' | 'invalid_jwt' | 'invalid_jwt_signature' |
                                          'token_expired' | 'no_expiration' | 'invalid_expiration' |
                                          atom() %% kz_auth_identity:token/1's identity_error

                          %% kz_auth_token_util additions
                         ,auth_app => kz_auth_apps:auth_app()
                         ,discovery => kz_json:object() %% discovery URL results
                         ,code => kz_term:ne_binary() %% OAuth2 identity-server-provided `code`
                         ,access_token => kz_term:ne_binary()
                         ,token_type => kz_term:ne_binary()
                         ,static_token => kz_json:object()
                         ,verified_token => kz_json:object() % response from OAuth Identity tokeninfo URL
                         ,verified => boolean() % did we verify ?
                         ,id_token => kz_term:ne_binary()

                          %% kz_auth_profile additions
                         ,profile => kz_json:object()
                         ,profile_error_code => {pos_integer(), 'invalid_profile' | 'profile_not_found' | 'invalid_profile' | 'profile_unavailable'}
                         ,user_map => map()
                         ,user_identity => kz_term:ne_binary()
                         ,user_email => kz_term:ne_binary()
                         ,display_name => kz_term:ne_binary()
                         ,user_doc => kzd_users:doc()
                         ,user_map => map() %% to_map of user_doc

                         }.

-spec token(kz_term:ne_binary() | parsed_token()) -> parsed_token().
token(JWTToken) ->
    token(JWTToken, []).

-spec token(kz_term:ne_binary() | parsed_token(), kz_term:proplist()) -> parsed_token().
token(<<JWTToken/binary>>, Options) ->
    case parse(JWTToken) of
        {'ok', Token} -> token(Token, Options);
        Error -> Error
    end;
token(#{} = Token, Options) ->
    do_verify(Token#{options => maps:from_list(Options)}).
