%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2012-2025, 2600Hz
%%% @doc
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(kz_auth_keys).

-export([get_public_key_from_cert/1]).
-export([get_public_key_from_private_key/1]).
-export([gen_private_key/0, gen_private_key/1]).
-export([get_public_key/2]).
-export([get_private_key_from_file/1, get_private_key_from_file/2]).
-export([from_pem/1, to_pem/1, to_pem/2]).
-export([lookup/1, store/2, clear/0, clear/1]).
-export([from_token/1]).

-export([private_key/1, public_key/1]).

-export([new_private_key/1, new_private_key/2, new_private_key/3]).

-export([reset_kazoo_private_key/0, reset_private_key/1]).

-export([search/1, search/2]).

-export([jwt_alg_for_key/1]).

-ifdef(TEST).
-export([key_source/1]).
-endif.

-include("kazoo_auth.hrl").
-include_lib("public_key/include/OTP-PUB-KEY.hrl").

%% How long the discovery document and the key set of a provider are used before
%% they are fetched again, in seconds. The cache only looks for expired entries
%% every 10 seconds, so it can be that much longer. A provider has to publish a
%% new key this long before it signs with it.
-define(KEY_SET_EXPIRES, ?SECONDS_IN_MINUTE).
%% and how long a provider that did not answer is left alone
-define(KEY_SET_FAILURE_EXPIRES, 10).

-type key() :: public_key:private_key() | public_key:public_key().
-type to_pem_option() :: 'none' | 'export'.
-type keyid() :: kz_term:ne_binary().

%% A key id says nothing about who uses it, so a public key is kept with the
%% name of the provider it came from.
-type cache_key() :: {'private', keyid()} |
                     {'public', kz_term:ne_binary(), keyid()}.
-type search_result_row() :: {keyid(), key() | kz_json:object()}.
-type search_result() :: {'ok', [search_result_row()]} | {'error', any()}.
-type search_result_data_fun() :: fun((kz_json:object()) -> search_result_row()).

-type jwt_alg() :: rs256 | es256 | es384 | es512 | unknown.

-export_type([key/0
             ,to_pem_option/0
             ,keyid/0
             ,search_result_row/0
             ,search_result/0
             ,search_result_data_fun/0
             ,jwt_alg/0
             ]).

%%==============================================================================
%% API functions
%%==============================================================================

%%------------------------------------------------------------------------------
%% @doc
%% @end
%%------------------------------------------------------------------------------
-spec get_public_key_from_cert(file:filename_all()) -> public_key:public_key().
get_public_key_from_cert(PathToCert) ->
    {'ok', PemBin} = file:read_file(PathToCert),
    PemEntries = public_key:pem_decode(PemBin),
    {'value', CertEntry} = lists:keysearch('Certificate', 1, PemEntries),
    {_, DerCert, _} = CertEntry,
    Decoded = public_key:pkix_decode_cert(DerCert, 'otp'),
    PublicKey = Decoded#'OTPCertificate'.tbsCertificate#'OTPTBSCertificate'.subjectPublicKeyInfo#'OTPSubjectPublicKeyInfo'.subjectPublicKey,
    PublicKey.

-spec get_public_key_from_private_key(public_key:private_key()) -> public_key:public_key().
get_public_key_from_private_key(#'RSAPrivateKey'{modulus=Mod, publicExponent=Exp}) ->
    #'RSAPublicKey'{modulus=Mod, publicExponent = Exp};
get_public_key_from_private_key(#'ECPrivateKey'{publicKey=PubKeyDer, parameters=Params}) ->
    #'SubjectPublicKeyInfo'{
       algorithm = #'AlgorithmIdentifier'{
                      algorithm = {1,2,840,10045,2,1},  % id-ecPublicKey
                      parameters = Params                % namedCurve
                     },
       subjectPublicKey = PubKeyDer
      }.

-spec get_public_key(any(), any()) -> public_key:public_key().
get_public_key(Mod, Exp) ->
    #'RSAPublicKey'{modulus=Mod, publicExponent = Exp}.

-spec get_private_key_from_file(file:filename_all()) -> {ok, public_key:private_key()} | {error, term()}.
get_private_key_from_file(Path) ->
    get_private_key_from_file(Path, undefined).

-spec get_private_key_from_file(file:filename_all(), kz_term:api_ne_binary()) -> {ok, public_key:private_key()} | {error, term()}.
get_private_key_from_file(Path, Pw) ->
    {'ok', PemBin} = file:read_file(Path),
    first_private_key(public_key:pem_decode(PemBin), kz_term:to_list(Pw)).

%% Iterate PEM entries and return first decodable private key
first_private_key([], _Pw) ->
    {error, no_private_key_found};
first_private_key([E | Es], Pw) ->
    case try_decode_priv(E, Pw) of
        {ok, Key} -> {ok, Key};
        _Other    -> first_private_key(Es, Pw)
    end.

try_decode_priv(Entry, Pw) ->
    case catch(public_key:pem_entry_decode(Entry, Pw)) of
        #'RSAPrivateKey'{} = Rsa -> {ok, Rsa};
        #'ECPrivateKey'{}  = Ec  -> {ok, Ec};
        #'PrivateKeyInfo'{} = P8 -> pkcs8_to_native(P8);
        Other                    -> {skip, Other}
    end.

pkcs8_to_native(#'PrivateKeyInfo'{privateKeyAlgorithm = #'PublicKeyAlgorithm'{algorithm = ?rsaEncryption}, privateKey = PrivDer}) ->
    {ok, public_key:der_decode('RSAPrivateKey', PrivDer)};
pkcs8_to_native(#'PrivateKeyInfo'{privateKeyAlgorithm = #'PublicKeyAlgorithm'{algorithm = ?'id-ecPublicKey'}, privateKey = PrivDer}) ->
    {ok, public_key:der_decode('ECPrivateKey',  PrivDer)};
pkcs8_to_native(#'PrivateKeyInfo'{privateKeyAlgorithm = #'PublicKeyAlgorithm'{algorithm = AlgOID}}) ->
    {error, {unsupported_pkcs8_alg, AlgOID}};
pkcs8_to_native(Else) ->
    {error, {unexpected_pkcs8_term, Else}}.

-spec from_pem(binary()) -> any().
from_pem(PemContents) ->
    [PemEntry] = public_key:pem_decode(PemContents),
    public_key:pem_entry_decode(PemEntry).

-spec to_pem(public_key:public_key() | public_key:private_key()) -> any().
to_pem(RSA) ->
    to_pem(RSA, 'none').

-spec to_pem(public_key:public_key() | public_key:private_key(), to_pem_option()) -> any().
to_pem(RSA, 'none') ->
    public_key:pem_encode([public_key:pem_entry_encode(element(1, RSA), RSA)]);
to_pem(RSA, 'export') ->
    public_key:pem_encode([public_key:pem_entry_encode(export_asn_type(element(1, RSA)), RSA)]).

-spec export_asn_type(public_key:asn1_type()) -> public_key:asn1_type().
export_asn_type('RSAPublicKey') -> 'SubjectPublicKeyInfo';
export_asn_type('RSAPrivateKey') -> 'PrivateKeyInfo';
export_asn_type(ASN) -> ASN.

-spec lookup(cache_key()) -> {'ok', key()} | {'error', 'not_found'}.
lookup(KeyId) ->
    kz_cache:fetch_local(?PK_CACHE, KeyId).

-spec store(cache_key(), key()) -> 'ok'.
store(KeyId, Key) ->
    lager:info("storing key ~p PEM in cache", [KeyId]),
    kz_cache:store_local(?PK_CACHE, KeyId, Key, cache_options(KeyId)).

-spec clear() -> 'ok'.
clear() ->
    kz_cache:flush_local(?PK_CACHE).

-spec clear(cache_key()) -> 'ok'.
clear(KeyId) ->
    kz_cache:erase_local(?PK_CACHE, KeyId).

%% a key of kazoo goes with its document, one of a provider with the provider's
-spec cache_options(cache_key()) -> list().
cache_options({'private', KeyId}) ->
    [{'origin', {'db', ?KZ_AUTH_DB, KeyId}}];
cache_options({'public', <<"kazoo">>, KeyId}) ->
    [{'origin', {'db', ?KZ_AUTH_DB, KeyId}}];
cache_options({'public', Provider, _KeyId}) ->
    [{'origin', {'db', ?KZ_AUTH_DB, Provider}}].

-spec from_token(map()) -> {'ok', key()} | {'error', 'not_found'}.
from_token(#{}=Token) ->
    Routines = [fun maybe_get_key/1
               ,fun maybe_cached/1
               ,fun maybe_discovery/1
               ,fun maybe_discovery_url/1
               ,fun fetch_from_url/1
               ,fun fetch_key/1
               ,fun extract_key/1
               ],
    case from_token_fold(Token, Routines) of
        #{key := Key, cached := 'true'} -> {'ok', Key};
        #{key_id := KeyId, key := Key, cached := 'false', auth_provider := #{name := Provider}} ->
            store({'public', Provider, KeyId}, Key),
            {'ok', Key};
        _Other ->
            lager:debug("public key not found for ~s", [key_source(Token)]),
            {'error', 'not_found'}
    end.

%%==============================================================================
%% Internal functions
%%==============================================================================

%%------------------------------------------------------------------------------
%% @doc
%% @end
%%------------------------------------------------------------------------------
-spec from_token_fold(map(), list()) -> map().
from_token_fold(Token, []) -> Token;
from_token_fold(#{key := _Key}=Token, _) -> Token;
from_token_fold(Token, [Fun | Routines]) ->
    try Fun(Token) of
        NewToken -> from_token_fold(NewToken, Routines)
    catch
        ?STACKTRACE(_E, _R, ST)
        lager:debug("error running public key routine ~p : ~p , ~p", [Fun, _E, _R]),
        kz_log:log_stacktrace(ST),
        from_token_fold(Token, Routines)
        end.

-spec maybe_get_key(map()) -> map().
maybe_get_key(#{key_id := _KeyId}=Token) -> Token;
maybe_get_key(#{auth_provider := #{public_key_jwt_field := Field
                                  ,public_key_jwt_location := Loc
                                  }
               }=Token) ->
    case key_id(Loc, Field, Token) of
        'undefined' -> Token;
        KeyId -> Token#{key_id => KeyId}
    end;
maybe_get_key(#{auth_provider := #{name := <<"kazoo">>}
               ,header := #{<<"kid">> := KeyId}
               } = Token) ->
    Token#{key_id => KeyId};
maybe_get_key(#{header := #{<<"kid">> := KeyId}} = Token) ->
    Token#{key_id => KeyId};
maybe_get_key(#{}=Token) -> Token.

-spec key_id(kz_term:ne_binary(), kz_term:ne_binary(), map()) -> kz_term:api_binary().
key_id(<<"payload">>, Field, #{payload := Payload}) ->
    maps:get(Field, Payload, 'undefined');
key_id(<<"header">>, Field, Token) ->
    #{header := #{Field := KeyId}} = Token,
    KeyId;
key_id(_, _, _) -> 'undefined'.

-spec maybe_cached(map()) -> map().
maybe_cached(#{key_id := KeyId
              ,auth_provider := #{name := Provider}
              }=Token) ->
    case lookup({'public', Provider, KeyId}) of
        {'ok', Key} ->
            lager:debug("public key '~s' of ~s fetched from cache", [KeyId, Provider]),
            Token#{key => Key, cached => 'true'};
        _ -> Token#{cached => 'false'}
    end;
maybe_cached(#{}=Token) -> Token#{cached => 'false'}.

%% A discovery document is fetched only for a registered provider that names
%% one. The issuer claim is the token's own word: following it to
%% <iss>/.well-known/openid-configuration would let anyone with a discovery
%% document supply the key their token is checked against.
%%
%% The key id of a kazoo token is the sender's word too, so it may only name a
%% key that is already there. Keys are made when a token is minted.
-spec maybe_discovery(map()) -> map().
maybe_discovery(#{key_id := _KeyId
                 ,auth_provider := #{discovery := DiscoveryUrl}
                 }=Token) ->
    lager:debug("getting discovery document from ~s", [DiscoveryUrl]),
    case get_cached_json(DiscoveryUrl) of
        {'ok', JObj} ->
            lager:debug_unsafe("obtained discovery document : ~s", [kz_json:encode(JObj)]),
            Token#{discovery => JObj};
        _ -> Token
    end;
maybe_discovery(#{key_id := KeyId
                 ,auth_provider := #{name := <<"kazoo">>}
                 }=Token) ->
    case existing_private_key(KeyId) of
        {'ok', Key} -> Token#{key => get_public_key_from_private_key(Key)};
        {'error', _Reason} ->
            lager:info("no kazoo key ~p to verify with: ~p", [KeyId, _Reason]),
            Token
    end;
maybe_discovery(#{}=Token) ->
    Token.

-spec maybe_discovery_url(map()) -> map().
maybe_discovery_url(#{discovery := JObj
                     ,auth_provider := #{public_key_discovery_field := Field}
                     }=Token) ->
    lager:debug("verifying that ~s is in discovery document", [Field]),
    case kz_json:get_value(Field, JObj) of
        'undefined' -> Token;
        KeysUrl ->
            lager:debug("keys url ~s found in discovery document", [KeysUrl]),
            Token#{discovery_url => KeysUrl}
    end;
maybe_discovery_url(#{discovery := JObj
                     }=Token) ->
    Field = <<"jwks_uri">>,
    lager:debug("verifying that ~s is in discovery document", [Field]),
    case kz_json:get_value(Field, JObj) of
        'undefined' -> Token;
        KeysUrl ->
            lager:debug("keys url ~s found in discovery document", [KeysUrl]),
            Token#{discovery_url => KeysUrl}
    end;
maybe_discovery_url(#{}=Token) -> Token.

-spec fetch_from_url(map()) -> map().
fetch_from_url(#{discovery_url := Url}=Token) ->
    lager:debug("getting keys from ~s", [Url]),
    case get_cached_json(Url) of
        {'ok', JObj} -> Token#{key_doc => JObj};
        _ -> Token
    end;
fetch_from_url(#{key_id := KeyId
                ,auth_provider := #{public_key_base_url := Url}
                }= Token) ->
    lager:debug("fetching public key from ~s~s", [Url, KeyId]),
    URL = <<Url/binary, KeyId/binary>>,
    case kz_auth_util:get_json_from_url(URL) of
        {'ok', JObj} -> Token#{key_doc => JObj};
        _Err ->
            lager:debug("error ~p obtaining public key", [_Err]),
            Token
    end;
fetch_from_url(#{}=Token) -> Token.

%% Anyone can send a token with a registered issuer and a key id that does not
%% exist, so what the provider answers is kept for a while, also when that is an
%% error, and only one process at a time asks for it.
%%
%% Only for the URLs in the configuration of a provider and in its discovery
%% document: one with a key id in it would let the sender fill the cache. The
%% entry is read with peek_local because fetch_local makes it live longer each
%% time, and then tokens that keep coming would keep an old key set in use.
-spec get_cached_json(kz_term:ne_binary()) -> {'ok', kz_json:object()} | {'error', any()}.
get_cached_json(Url) ->
    case kz_cache:peek_local(?PK_CACHE, {'url', Url}) of
        {'ok', Result} -> Result;
        _NotStored -> get_json_once(Url)
    end.

-spec get_json_once(kz_term:ne_binary()) -> {'ok', kz_json:object()} | {'error', any()}.
get_json_once(Url) ->
    CacheKey = {'url', Url},
    case kz_cache:mitigate_stampede_local(?PK_CACHE, CacheKey, [{'expires', ?KEY_SET_FAILURE_EXPIRES}]) of
        'ok' ->
            Result = kz_auth_util:get_json_from_url(Url),
            kz_cache:store_local(?PK_CACHE, CacheKey, Result, [{'expires', json_expires(Result)}]),
            Result;
        'error' ->
            case kz_cache:wait_for_stampede_local(?PK_CACHE, CacheKey) of
                {'ok', Result} -> Result;
                {'error', _Reason}=Error -> Error
            end
    end.

-spec json_expires({'ok', kz_json:object()} | {'error', any()}) -> pos_integer().
json_expires({'ok', _JObj}) -> ?KEY_SET_EXPIRES;
json_expires({'error', _Reason}) -> ?KEY_SET_FAILURE_EXPIRES.

-spec fetch_key(map()) -> map().
fetch_key(#{key_doc := KeyDoc
           ,auth_provider := #{public_key_field := Field
                              ,public_key_method := <<"field">>
                              }
           }= Token) ->
    lager:debug("getting public key from '~s' field in downloaded json : ~p", [Field, KeyDoc]),
    case kz_json:get_value(Field, KeyDoc) of
        'undefined' ->
            lager:debug("public key not found from '~s' field in downloaded json : ~p", [Field, KeyDoc]),
            Token;
        Pem -> Token#{key_value => Pem}
    end;
fetch_key(#{key_id := KeyId
           ,key_doc := KeyDoc
           ,auth_provider := #{public_key_lookup_field := Field
                              ,public_key_method := <<"lookup">>
                              }
           }= Token) ->
    lager:debug("looking up public key sets in '~s' field in downloaded json : ~p", [Field, KeyDoc]),
    case kz_json:find_value(Field, KeyId, kz_json:get_value(<<"keys">>, KeyDoc)) of
        'undefined' ->
            lager:debug("public key not found from '~s' field in downloaded json : ~p", [Field, KeyDoc]),
            Token;
        JObj -> Token#{key_value => kz_json:to_map(JObj)}
    end;
fetch_key(#{key_id := KeyId
           ,key_doc := KeyDoc
           }= Token) ->
    Field = <<"kid">>,
    lager:debug("looking up public key sets in '~s' field in downloaded json : ~p", [Field, KeyDoc]),
    case kz_json:find_value(Field, KeyId, kz_json:get_value(<<"keys">>, KeyDoc)) of
        'undefined' ->
            lager:debug("public key not found from '~s' field in downloaded json : ~p", [Field, KeyDoc]),
            Token;
        JObj -> Token#{key_value => kz_json:to_map(JObj)}
    end;
fetch_key(#{}=Token) -> Token.

%% The issuer and the key id of a token, to log in place of the token. They are
%% whatever its sender put there, and the header and the payload can be any
%% JSON, not only objects.
-spec key_source(map()) -> iolist().
key_source(Token) ->
    io_lib:format("issuer ~p key id ~p"
                 ,[token_field('payload', <<"iss">>, Token)
                  ,token_field('header', <<"kid">>, Token)
                  ]).

-spec token_field(atom(), kz_term:ne_binary(), map()) -> any().
token_field(Part, Field, Token) ->
    case Token of
        #{Part := #{Field := Value}} -> Value;
        _ -> 'undefined'
    end.

-spec extract_key(map()) -> map().
extract_key(#{key_value := #{<<"n">> := N0, <<"e">> := E0}} = Token) ->
    N1 = kz_base64url:decode(N0),
    E1 = kz_base64url:decode(E0),
    N = binary:decode_unsigned(N1),
    E = binary:decode_unsigned(E1),
    Token#{key => get_public_key(N, E)};
extract_key(#{key_value := Pem} = Token) ->
    lager:debug("decoding public key from obtained pem : ~p", [Pem]),
    Token#{key => from_pem(Pem)};
extract_key(#{}=Token) ->
    lager:debug("public key not obtained for ~s", [key_source(Token)]),
    Token.

-spec public_key(kz_term:ne_binary()) -> public_key:public_key().
public_key(KeyId) ->
    {'ok', Key} = private_key(KeyId),
    get_public_key_from_private_key(Key).

%%------------------------------------------------------------------------------
%% @doc The private key with this id, which is generated and saved if there is
%% none. Never call it with a key id from a request: see
%% `existing_private_key/1'.
%% @end
%%------------------------------------------------------------------------------
-spec private_key(kz_term:ne_binary()) ->
          {'ok', public_key:private_key()} |
          {'error', any()}.
private_key(KeyId) ->
    case find_private_key(KeyId) of
        {'error', 'not_found'} ->
            lager:info("failed to find key ~s in db", [KeyId]),
            new_private_key(KeyId);
        {'error', {'no_attachment', JObj}} ->
            lager:debug("failed to find PEM attachment on ~s(~s), generating it", [KeyId, kz_doc:revision(JObj)]),
            {'ok', Key} = gen_private_key(),
            save_private_key(JObj, Key);
        Found -> Found
    end.

%%------------------------------------------------------------------------------
%% @doc The private key with this id, if there is one. Nothing is generated or
%% saved. The id can be anything, so it is only looked up if it can be that of a
%% document (CouchDB answers for `_all_docs' and the like too), and a document
%% that is not a key is as good as none.
%% @end
%%------------------------------------------------------------------------------
-spec existing_private_key(any()) ->
          {'ok', public_key:private_key()} |
          {'error', any()}.
existing_private_key(<<"_", _/binary>>) -> {'error', 'not_found'};
existing_private_key(<<_, _/binary>>=KeyId) ->
    case lookup({'private', KeyId}) of
        {'error', 'not_found'} -> load_existing_private_key(KeyId);
        Found -> Found
    end;
existing_private_key(_KeyId) -> {'error', 'not_found'}.

-spec load_existing_private_key(kz_term:ne_binary()) ->
          {'ok', public_key:private_key()} |
          {'error', any()}.
load_existing_private_key(KeyId) ->
    case kz_datamgr:open_cache_doc(?KZ_AUTH_DB, KeyId) of
        {'ok', JObj} -> load_existing_private_key(JObj, kz_doc:type(JObj));
        {'error', _Reason}=Error -> Error
    end.

-spec load_existing_private_key(kz_json:object(), kz_term:api_ne_binary()) ->
          {'ok', public_key:private_key()} |
          {'error', any()}.
load_existing_private_key(JObj, <<"system_key">>) ->
    case load_private_key_attachment(JObj) of
        {'error', {'no_attachment', _JObj}} -> {'error', 'not_found'};
        Loaded -> Loaded
    end;
load_existing_private_key(_JObj, _Type) -> {'error', 'not_found'}.

-spec find_private_key(kz_term:ne_binary()) ->
          {'ok', public_key:private_key()} |
          {'error', 'not_found' | {'no_attachment', kz_json:object()} | any()}.
find_private_key(KeyId) ->
    case lookup({'private', KeyId}) of
        {'error', 'not_found'} -> load_private_key(KeyId);
        Found -> Found
    end.

-spec load_private_key(kz_term:ne_binary()) ->
          {'ok', public_key:private_key()} |
          {'error', 'not_found' | {'no_attachment', kz_json:object()} | any()}.
load_private_key(KeyId) ->
    case kz_datamgr:open_cache_doc(?KZ_AUTH_DB, KeyId) of
        {'ok', JObj} ->
            lager:info("found key doc ~s(~s)", [KeyId, kz_doc:revision(JObj)]),
            load_private_key_attachment(JObj);
        {'error', _Reason}=Error -> Error
    end.

-spec load_private_key_attachment(kz_json:object()) ->
          {'ok', public_key:private_key()} |
          {'error', {'no_attachment', kz_json:object()} | any()}.
load_private_key_attachment(JObj) ->
    KeyId = kz_doc:id(JObj),
    case kz_datamgr:fetch_attachment(?KZ_AUTH_DB, KeyId, ?SYSTEM_KEY_ATTACHMENT_NAME) of
        {'ok', PemContents} ->
            Key = from_pem(PemContents),
            store({'private', KeyId}, Key),
            {'ok', Key};
        {'error', 'not_found'} -> {'error', {'no_attachment', JObj}};
        {'error', _Reason}=Error -> Error
    end.

-spec new_private_key(kz_term:ne_binary()) ->
          {'ok', public_key:private_key()} |
          {'error', any()}.
new_private_key(KeyId) ->
    {'ok', Key} = gen_private_key(),
    new_private_key(KeyId, Key).

-spec new_private_key(kz_term:ne_binary(), public_key:private_key()) ->
          {'ok', public_key:private_key()} |
          {'error', any()}.
new_private_key(KeyId, Key) ->
    new_private_key(KeyId, Key, []).

-spec new_private_key(kz_term:ne_binary(), public_key:private_key(), kz_term:proplist()) ->
          {'ok', public_key:private_key()} |
          {'error', any()}.
new_private_key(KeyId, Key, Metadata) ->
    Doc = [{<<"pvt_type">>, <<"system_key">>}
          ,{<<"_id">>, KeyId}
          | Metadata
          ],
    JObj = kz_doc:update_pvt_parameters(kz_json:from_list(Doc), ?KZ_AUTH_DB),

    case kz_datamgr:save_doc(?KZ_AUTH_DB, JObj) of
        {'ok', Saved} ->
            lager:info("created new key ~s(~s)", [KeyId, kz_doc:revision(Saved)]),
            save_private_key(Saved, Key);
        {'error', 'conflict'} ->
            lager:info("conflict adding key ~s(~s)", [KeyId, kz_doc:revision(JObj)]),
            private_key(KeyId);
        {'error', _Err}=Err ->
            lager:info("error ~p saving new system key ~s", [_Err, KeyId]),
            Err
    end.

-spec save_private_key(kz_json:object(), public_key:private_key()) ->
          {'ok', public_key:private_key()}.
save_private_key(JObj, Key) ->
    KeyId = kz_doc:id(JObj),
    Options = [{'doc_type', <<"system_key">>}
              ,{'rev', kz_doc:revision(JObj)}
              ,{'content_type', ?SYSTEM_KEY_ATTACHMENT_CTYPE}
              ],
    case kz_datamgr:put_attachment(?KZ_AUTH_DB, KeyId, ?SYSTEM_KEY_ATTACHMENT_NAME, to_pem(Key), Options) of
        {'ok', _JObj} ->
            store({'private', KeyId}, Key),
            {'ok', Key};
        {'error', 'conflict'} ->
            lager:info("conflict saving ~s(~s)", [KeyId, kz_doc:revision(JObj)]),
            private_key(KeyId);
        {'error', _Err}=Err ->
            lager:info("error ~p saving generated system key ~s", [_Err, KeyId]),
            Err
    end.

-spec gen_private_key() -> {'ok', public_key:private_key()}.
gen_private_key() ->
    gen_private_key(?RSA_KEY_SIZE).

-spec gen_private_key(integer()) -> {'ok', public_key:private_key()}.
gen_private_key(Size) ->
    Key = public_key:generate_key({'rsa', Size, ?RSA_PUBEXP_SIZE}),
    {'ok', Key}.

%% @equiv reset_private_key(kz_auth_apps:get_auth_app(<<"kazoo">>))
-spec reset_kazoo_private_key() -> {'ok', kz_term:ne_binary()} | kz_datamgr:data_error().
reset_kazoo_private_key() ->
    lager:warning("trying to reset kazoo private key"),
    reset_private_key(kz_auth_apps:get_auth_app(<<"kazoo">>)).

%%------------------------------------------------------------------------------
%% @doc Resets Kazoo private key. First get `KeyId' from config.
%% Checks if the document exists, if not create it. Generate a new private key
%% and put it in cache.
%% @end
%%------------------------------------------------------------------------------
-spec reset_private_key(map() | kz_term:ne_binary()) -> {'ok', kz_json:object()} | kz_datamgr:data_error().
reset_private_key(#{pvt_server_key := KeyId}) ->
    reset_private_key(KeyId);
reset_private_key(#{}) ->
    {'error', 'invalid_identity_provider'};
reset_private_key(<<KeyId/binary>>) ->
    lager:warning("deleting private key ~s", [KeyId]),
    case kz_datamgr:del_doc(?KZ_AUTH_DB, KeyId) of
        {'ok', _}=OK -> OK;
        {'error', _Reason}=Error ->
            lager:error("failed to delete private key ~s: ~p", [KeyId, _Reason]),
            Error
    end.

-define(QUERY_VIEW, <<"maintenance/listing_by_type">>).

-spec data_output(kz_json:object()) -> search_result_row().
data_output(JObj) ->
    KeyId = kz_doc:id(JObj),
    {'ok', Key} = private_key(KeyId),
    {KeyId, Key}.

-spec search(kz_term:ne_binary()) -> search_result().
search(Query) ->
    search(Query, fun data_output/1).

-spec search(kz_term:ne_binary(), search_result_data_fun()) -> search_result().
search(Query, DataOutFun) ->
    Q = #{query => Query
         ,collector => #{'fun' => fun kz_datamgr:get_result_docs/3
                        ,params => [?KZ_AUTH_DB, ?QUERY_VIEW, [<<"system_key">>]]
                        }
         ,output => #{'fun' => DataOutFun}
         },
    kz_json_query:query(Q).

%% Map private key -> JWT alg
-spec jwt_alg_for_key(public_key:private_key()) -> jwt_alg().
jwt_alg_for_key(#'RSAPrivateKey'{}) -> rs256;  %% common & interoperable choice
jwt_alg_for_key(#'ECPrivateKey'{parameters = Params}) ->
    case ec_curve_oid_from_params(Params) of
        ?secp256r1 -> es256;  %% prime256v1 / secp256r1
        ?secp384r1 -> es384;
        ?secp521r1 -> es512;  %% secp521r1
        _Other     ->
            lager:warning("unhandled ec_curve => ~p", [_Other]),
            unknown
    end;
jwt_alg_for_key(_) -> unknown.

%% Extract curve OID from ECPrivateKey parameters
ec_curve_oid_from_params('NULL') -> undefined;
ec_curve_oid_from_params({'namedCurve', {'OID', OID}}) -> OID;
ec_curve_oid_from_params({'namedCurve', OID}) when is_tuple(OID) -> OID;
ec_curve_oid_from_params({'OID', OID}) -> OID;  %% OTP sometimes normalizes
ec_curve_oid_from_params(Other) -> Other.
