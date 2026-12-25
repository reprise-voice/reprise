%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2010-2026, 2600Hz
%%% (C) 2026, Vonix LLC
%%% @doc Handle e911 provisioning against the Telnyx API v2.
%%%
%%% The v2 shape differs from {@link knm_telnyx_e911} in these ways:
%%%
%%% <ul>
%%%   <li>addresses are created at `/addresses' (not `/e911_addresses') and
%%%       use `street_address'/`locality'/`administrative_area' rather than
%%%       `line_1'/`city'/`state';</li>
%%%   <li>a number is armed through
%%%       `POST /phone_numbers/{id}/actions/enable_emergency', addressed by
%%%       Telnyx's number id rather than the E.164 number;</li>
%%%   <li>`emergency_address_id' is required on that call even when disabling,
%%%       so the address must be released <em>after</em> the number is
%%%       disarmed, not before;</li>
%%%   <li>arming may only be accepted, not done: the number then moves through
%%%       `provisioning' to `active' or `provisioning-failed'.</li>
%%% </ul>
%%%
%%% The `e911' feature is set on a number only once Telnyx reports it `active'
%%% with the address sent. If it is still `provisioning' when we stop waiting,
%%% the number is saved without the feature and the address is kept under
%%% `pending_features' in its carrier data. The next save of the number asks
%%% Telnyx again and sets the feature if the address has become active.
%%% @end
%%%-----------------------------------------------------------------------------
-module(knm_telnyx2_e911).
-behaviour(knm_gen_provider).

-export([save/1]).
-export([delete/1]).

-include("knm.hrl").

%% Keys in the number's carrier data
-define(ADDRESS_ID, <<"address_id">>).
%% Addresses to delete once Telnyx no longer uses them
-define(REPLACED_ADDRESS_IDS, <<"replaced_address_ids">>).
%% The last address that was active, while `address_id' is one that is pending
-define(REGISTERED_ADDRESS_ID, <<"registered_address_id">>).
-define(PENDING_E911, [?PENDING_FEATURES, ?FEATURE_E911]).

-define(CARRIER, 'knm_telnyx2').
-define(MOD_CONFIG_CAT, <<(?KNM_CONFIG_CAT)/binary, ".telnyx2">>).

-define(IS_SANDBOX_PROVISIONING_TRUE
       ,kapps_config:get_is_true(?MOD_CONFIG_CAT, <<"sandbox_provisioning">>, 'false')
       ).

-define(DEFAULT_COUNTRY_CODE
       ,kapps_config:get_ne_binary(?MOD_CONFIG_CAT, <<"default_country_code">>, <<"US">>)
       ).

%% How long a save waits for Telnyx to finish arming a number
-ifdef(TEST).
-define(POLL_INTERVAL, 1).
-else.
-define(POLL_INTERVAL
       ,kapps_config:get_integer(?MOD_CONFIG_CAT, <<"emergency_poll_interval_ms">>, 2 * ?MILLISECONDS_IN_SECOND)
       ).
-endif.
-define(POLL_ATTEMPTS
       ,kapps_config:get_integer(?MOD_CONFIG_CAT, <<"emergency_poll_attempts">>, 5)
       ).

%% The address, as Kazoo and as Telnyx name its fields.
-define(ADDRESS_FIELDS, [{?E911_STREET1, <<"street_address">>}
                        ,{?E911_STREET2, <<"extended_address">>}
                        ,{?E911_CITY, <<"locality">>}
                        ,{?E911_STATE, <<"administrative_area">>}
                        ,{?E911_ZIP, <<"postal_code">>}
                        ,{?E911_COUNTRY, <<"country_code">>}
                        ]).

-type failure() :: knm_telnyx2_util:failure().

%% What came of asking Telnyx to arm a number:
%% `waiting' is not done, or we could not tell whether it is, and `refused'
%% changed nothing.
-type armed() :: 'active' | 'waiting' | 'failed' | {'refused', failure()}.

%%------------------------------------------------------------------------------
%% @doc This function is called each time a number is saved, and will
%% provision e911 or remove the number depending on the state
%% @end
%%------------------------------------------------------------------------------
-spec save(knm_phone_number:pn_record()) -> knm_phone_number:pn_record().
save(PN) ->
    State = knm_phone_number:state(PN),
    save(PN, State).

-spec save(knm_phone_number:pn_record(), kz_term:ne_binary()) -> knm_phone_number:pn_record().
save(PN, ?NUMBER_STATE_RESERVED) ->
    maybe_update_e911(PN);
save(PN, ?NUMBER_STATE_IN_SERVICE) ->
    maybe_update_e911(PN);
save(PN, ?NUMBER_STATE_PORT_IN) ->
    maybe_update_e911(PN);
save(PN, _State) ->
    delete(PN).

%%------------------------------------------------------------------------------
%% @doc This function is called each time a number is deleted, and will
%% provision e911 or remove the number depending on the state
%% @end
%%------------------------------------------------------------------------------
-spec delete(knm_phone_number:pn_record()) -> knm_phone_number:pn_record().
delete(PN) ->
    IsLive = is_live(PN),
    case {address_id(PN), replaced_address_ids(PN)} of
        {AddressId, _} when IsLive, AddressId =/= 'undefined' ->
            lager:debug("removing e911 information"),
            remove_e911(PN, AddressId);
        {_, [_|_]=AddressIds} when IsLive ->
            finish_removal(PN, AddressIds);
        _ -> knm_providers:deactivate_feature(PN, ?FEATURE_E911)
    end.

%%%=============================================================================
%%% Internal functions
%%%=============================================================================

%% @doc A dry run, or a sandbox, must not reach Telnyx.
-spec is_live(knm_phone_number:pn_record()) -> boolean().
is_live(PN) ->
    not (knm_phone_number:dry_run(PN)
         orelse ?IS_SANDBOX_PROVISIONING_TRUE
        ).

-spec maybe_update_e911(knm_phone_number:pn_record()) -> knm_phone_number:pn_record().
maybe_update_e911(PN) ->
    E911 = kz_json:get_ne_value(?FEATURE_E911, knm_phone_number:doc(PN)),
    case kz_term:is_empty(E911) of
        'true' -> delete(PN);
        'false' -> maybe_update_e911(PN, E911, is_live(PN))
    end.

-spec maybe_update_e911(knm_phone_number:pn_record(), kz_json:object(), boolean()) ->
          knm_phone_number:pn_record().
maybe_update_e911(PN, E911, 'false') ->
    lager:debug("dry run: not sending e911 information"),
    knm_providers:activate_feature(PN, {?FEATURE_E911, E911});
maybe_update_e911(PN, E911, 'true') ->
    Address = e911_address(PN, E911),
    case is_registered(PN, Address) of
        'true' ->
            %% only what Telnyx is not told may differ, like who to notify
            knm_providers:activate_feature(PN, {?FEATURE_E911, E911});
        'false' ->
            register_address(PN, E911, Address)
    end.

%% @doc The feature alone does not say Telnyx has the address: another provider
%% may have set it.
-spec is_registered(knm_phone_number:pn_record(), kz_json:object()) -> boolean().
is_registered(PN, Address) ->
    'undefined' =/= address_id(PN)
        andalso is_same_address(PN, knm_phone_number:feature(PN, ?FEATURE_E911), Address).

-spec is_pending(knm_phone_number:pn_record(), kz_json:object()) -> boolean().
is_pending(PN, Address) ->
    is_same_address(PN, kz_json:get_json_value(?PENDING_E911, knm_phone_number:carrier_data(PN)), Address).

-spec is_same_address(knm_phone_number:pn_record(), kz_term:api_object(), kz_json:object()) -> boolean().
is_same_address(_PN, 'undefined', _Address) -> 'false';
is_same_address(PN, E911, Address) ->
    kz_json:are_equal(e911_address(PN, E911), Address).

%%------------------------------------------------------------------------------
%% @doc Find the number before creating anything, so that a number Telnyx does
%% not carry leaves no address behind.
%%
%% Telnyx asks that no change be sent while an earlier one is in progress.
%% @end
%%------------------------------------------------------------------------------
-spec register_address(knm_phone_number:pn_record(), kz_json:object(), kz_json:object()) ->
          knm_phone_number:pn_record().
register_address(PN, E911, Address) ->
    case find_number(PN) of
        'undefined' -> not_carried(PN);
        Number -> register_address(PN, E911, Address, Number)
    end.

-spec register_address(knm_phone_number:pn_record(), kz_json:object(), kz_json:object(), kz_json:object()) ->
          knm_phone_number:pn_record().
register_address(PN, E911, Address, Number) ->
    IsPending = is_pending(PN, Address),
    case {progress(Number, address_id(PN)), emergency_status(Number)} of
        {'active', _} when IsPending -> registered(PN, E911);
        {_, <<"provisioning">>} when IsPending ->
            lager:info("telnyx is still provisioning e911 for ~s", [knm_phone_number:number(PN)]),
            PN;
        {_, <<"provisioning">>} -> busy(PN);
        {_, <<"deprovisioning">>} -> busy(PN);
        _ -> replace_address(PN, Number, E911, Address)
    end.

-spec find_number(knm_phone_number:pn_record()) -> kz_term:api_object().
find_number(PN) ->
    case knm_telnyx2_util:find_number(PN) of
        {'ok', Number} -> Number;
        {'error', 'not_found'} -> 'undefined';
        {'error', Failure} -> failed(PN, Failure)
    end.

%% @doc The E911 provider is set per reseller, so it is also handed the numbers
%% of other carriers. Telnyx can only register the ones it carries, and a user
%% saving an address on another one has to be told that it did not work.
%%
%% A number that is still porting in reaches Telnyx later, so that one is saved
%% without the feature.
-spec not_carried(knm_phone_number:pn_record()) -> knm_phone_number:pn_record().
not_carried(PN) ->
    Num = knm_phone_number:number(PN),
    case knm_phone_number:state(PN) of
        ?NUMBER_STATE_PORT_IN ->
            lager:info("~s is not at telnyx yet, its e911 address is not registered", [Num]),
            knm_providers:deactivate_feature(PN, ?FEATURE_E911);
        _State ->
            lager:error("cannot register e911 for ~s: it is not on the telnyx account", [Num]),
            Message = <<"Telnyx does not carry ", Num/binary, ", so its E911 address cannot be registered there">>,
            knm_errors:invalid_e911(PN, Message)
    end.

-spec busy(knm_phone_number:pn_record()) -> no_return().
busy(PN) ->
    lager:error("telnyx is still processing an e911 change to ~s", [knm_phone_number:number(PN)]),
    Message = <<"Telnyx is still processing an earlier change to this number's E911 address."
                " Try again in a few minutes">>,
    knm_errors:invalid_e911(PN, Message).

-spec replace_address(knm_phone_number:pn_record(), kz_json:object(), kz_json:object(), kz_json:object()) ->
          knm_phone_number:pn_record().
replace_address(PN, Number, E911, Address) ->
    case create_address(Address) of
        {'ok', AddressId} -> replace_address(PN, Number, E911, AddressId, arm(id(Number), AddressId));
        {'error', Failure} -> not_replaced(PN, Number, Failure)
    end.

-spec replace_address(knm_phone_number:pn_record(), kz_json:object(), kz_json:object(), kz_term:ne_binary(), armed()) ->
          knm_phone_number:pn_record().
replace_address(PN, _Number, E911, AddressId, 'active') ->
    registered(set_address_id(PN, AddressId), E911);
replace_address(PN, _Number, E911, AddressId, 'waiting') ->
    lager:warning("telnyx has not activated the e911 address of ~s yet"
                 ,[knm_phone_number:number(PN)]
                 ),
    pending(set_address_id(PN, AddressId), E911);
replace_address(PN, Number, _E911, AddressId, 'failed') ->
    Outcome = restore_address(PN, id(Number)),
    delete_addresses([AddressId]),
    failed(PN, {'provisioning_failed'
               ,<<"Telnyx could not register the E911 address. ", Outcome/binary>>
               });
replace_address(PN, Number, _E911, AddressId, {'refused', Failure}) ->
    delete_addresses([AddressId]),
    not_replaced(PN, Number, Failure).

%% @doc Telnyx changed nothing, so the number holds what it held before. That is
%% no working address if an earlier change failed after the save that made it.
-spec not_replaced(knm_phone_number:pn_record(), kz_json:object(), failure()) -> no_return().
not_replaced(PN, Number, Failure) ->
    case emergency_status(Number) of
        <<"provisioning-failed">> ->
            Outcome = restore_address(PN, id(Number)),
            refused(PN, Failure, <<". ", Outcome/binary>>);
        _Status -> refused(PN, Failure, <<>>)
    end.

-spec create_address(kz_json:object()) -> {'ok', kz_term:ne_binary()} | {'error', failure()}.
create_address(Address) ->
    case knm_telnyx2_util:try_req('post', ["addresses"], Address) of
        {'error', _}=Error -> Error;
        {'ok', Rep} ->
            case id(data(Rep)) of
                'undefined' ->
                    {'error', {'empty_response', <<"Telnyx did not return an address">>}};
                AddressId ->
                    lager:debug("created address ~s", [AddressId]),
                    {'ok', AddressId}
            end
    end.

%% @doc After a failed change the number may hold neither address. Put the last
%% one that worked back, and say what 911 calls will carry now.
-spec restore_address(knm_phone_number:pn_record(), kz_term:ne_binary()) -> kz_term:ne_binary().
restore_address(PN, Id) ->
    case registered_address_id(PN) of
        'undefined' -> <<"911 calls from this number may carry no location">>;
        AddressId ->
            case arm(Id, AddressId) of
                'active' -> <<"The previous address is still in use">>;
                _Armed ->
                    lager:critical("telnyx may hold no e911 address for ~s: ~p"
                                  ,[knm_phone_number:number(PN), _Armed]
                                  ),
                    <<"The previous address could not be confirmed either:"
                      " 911 calls from this number may carry no location">>
            end
    end.

%%------------------------------------------------------------------------------
%% @doc Arm the number for emergency service against `AddressId'.
%%
%% A request that got no proper answer may have gone through all the same. The
%% number can show its old address for a while then, so that says nothing. If we
%% still cannot tell when we stop waiting, the change counts as pending: both
%% addresses stay on record and the next save of the number finds out.
%% @end
%%------------------------------------------------------------------------------
-spec arm(kz_term:ne_binary(), kz_term:ne_binary()) -> armed().
arm(Id, AddressId) ->
    case set_emergency(Id, 'true', AddressId) of
        {'ok', Number} -> wait_for_address(Id, AddressId, Number, ?POLL_ATTEMPTS);
        {'error', {Code, _}=Failure} when Code =:= 'server_error';
                                          Code =:= 'no_response' ->
            lager:error("no clear reply to arming ~s with address ~s: ~p", [Id, AddressId, Failure]),
            wait_for_address(Id, AddressId, kz_json:new(), ?POLL_ATTEMPTS);
        {'error', Failure} -> {'refused', Failure}
    end.

-spec wait_for_address(kz_term:ne_binary(), kz_term:ne_binary(), kz_json:object(), non_neg_integer()) ->
          'active' | 'waiting' | 'failed'.
wait_for_address(Id, AddressId, Number, Attempts) ->
    case progress(Number, AddressId) of
        'waiting' when Attempts > 0 ->
            timer:sleep(?POLL_INTERVAL),
            case read_number(Id) of
                {'ok', Newer} -> wait_for_address(Id, AddressId, Newer, Attempts - 1);
                {'error', _} -> wait_for_address(Id, AddressId, Number, Attempts - 1)
            end;
        Progress -> Progress
    end.

%% @doc A change is done when the number is enabled, `active', and holds the
%% address asked for. Until then Telnyx may still be reporting the old one.
-spec progress(kz_json:object(), kz_term:api_ne_binary()) -> 'active' | 'waiting' | 'failed'.
progress(Number, AddressId) ->
    case {emergency_status(Number), emergency_address_id(Number)} of
        {<<"active">>, AddressId} when AddressId =/= 'undefined' ->
            case is_emergency_enabled(Number) of
                'true' -> 'active';
                'false' -> 'waiting'
            end;
        {<<"provisioning-failed">>, AddressId} -> 'failed';
        _ -> 'waiting'
    end.

%%------------------------------------------------------------------------------
%% @doc Disarm the number, then release the address it was pointing at.
%%
%% Order matters: Telnyx requires `emergency_address_id' on the disable call,
%% and an address must not be deleted while a number or a change in progress
%% uses it.
%% @end
%%------------------------------------------------------------------------------
-spec remove_e911(knm_phone_number:pn_record(), kz_term:ne_binary()) -> knm_phone_number:pn_record().
remove_e911(PN, AddressId) ->
    case find_number(PN) of
        'undefined' ->
            lager:info("~s is no longer at telnyx, nothing to disarm", [knm_phone_number:number(PN)]),
            removed(PN, 'disarmed');
        Number ->
            removed(PN, disarm(PN, Number, AddressId))
    end.

-spec disarm(knm_phone_number:pn_record(), kz_json:object(), kz_term:ne_binary()) -> 'disarmed' | 'waiting'.
disarm(PN, Number, AddressId) ->
    case emergency_status(Number) of
        <<"provisioning">> -> busy(PN);
        <<"disabled">> -> 'disarmed';
        <<"deprovisioning">>=Status -> disarming(PN, id(Number), Status);
        _Status ->
            %% somebody may have pointed the number elsewhere since
            HeldId = case emergency_address_id(Number) of
                         'undefined' -> AddressId;
                         OtherId -> OtherId
                     end,
            case set_emergency(id(Number), 'false', HeldId) of
                {'ok', Disarmed} -> disarming(PN, id(Number), emergency_status(Disarmed));
                {'error', Failure} -> refused(PN, Failure)
            end
    end.

-spec disarming(knm_phone_number:pn_record(), kz_term:ne_binary(), kz_term:api_ne_binary()) ->
          'disarmed' | 'waiting'.
disarming(_PN, _Id, <<"disabled">>) -> 'disarmed';
disarming(PN, Id, _Status) ->
    delete_addresses_once_disarmed(Id, address_ids(PN)),
    'waiting'.

%% @doc The save does not wait for Telnyx to finish disarming, and the process
%% that does may give up. So the addresses stay on record until a later save
%% finds the number disarmed.
-spec removed(knm_phone_number:pn_record(), 'disarmed' | 'waiting') -> knm_phone_number:pn_record().
removed(PN, 'disarmed') ->
    delete_addresses(address_ids(PN)),
    knm_providers:deactivate_feature(forget_addresses(PN), ?FEATURE_E911);
removed(PN, 'waiting') ->
    CarrierData = kz_json:set_value(?REPLACED_ADDRESS_IDS, address_ids(PN), knm_phone_number:carrier_data(PN)),
    Kept = kz_json:delete_keys([?ADDRESS_ID, ?REGISTERED_ADDRESS_ID, ?PENDING_E911], CarrierData),
    knm_providers:deactivate_feature(set_carrier_data(PN, Kept), ?FEATURE_E911).

%% @doc An earlier save removed the address, but Telnyx was not done with it.
%% Whoever saves the number now asked for something else, so none of this may
%% fail their save.
-spec finish_removal(knm_phone_number:pn_record(), kz_term:ne_binaries()) -> knm_phone_number:pn_record().
finish_removal(PN, AddressIds) ->
    Num = knm_phone_number:number(PN),
    case knm_telnyx2_util:find_number(PN) of
        {'error', 'not_found'} -> removed(PN, 'disarmed');
        {'ok', Number} -> removed(PN, finish_disarming(PN, Number, AddressIds));
        {'error', Failure} ->
            lager:warning("cannot tell whether ~s is disarmed, keeping addresses ~p: ~p"
                         ,[Num, AddressIds, Failure]
                         ),
            removed(PN, 'waiting')
    end.

-spec finish_disarming(knm_phone_number:pn_record(), kz_json:object(), kz_term:ne_binaries()) ->
          'disarmed' | 'waiting'.
finish_disarming(PN, Number, AddressIds) ->
    HeldId = emergency_address_id(Number),
    case {emergency_status(Number), lists:member(HeldId, AddressIds)} of
        {<<"disabled">>, _} -> 'disarmed';
        {<<"provisioning">>, _} -> 'waiting';
        {<<"deprovisioning">>, _} -> 'waiting';
        {<<"active">>, 'false'} when HeldId =/= 'undefined' ->
            %% somebody pointed the number elsewhere, which is not ours to undo
            'disarmed';
        {_Status, 'false'} -> 'waiting';
        {_Status, 'true'} ->
            case set_emergency(id(Number), 'false', HeldId) of
                {'ok', Disarmed} -> disarming(PN, id(Number), emergency_status(Disarmed));
                {'error', Failure} ->
                    lager:error("~s is still armed with a removed address: ~p"
                               ,[knm_phone_number:number(PN), Failure]
                               ),
                    'waiting'
            end
    end.

%%%=============================================================================
%%% Telnyx requests
%%%=============================================================================

-spec set_emergency(kz_term:ne_binary(), boolean(), kz_term:ne_binary()) ->
          {'ok', kz_json:object()} |
          {'error', failure()}.
set_emergency(Id, IsEnabling, AddressId) ->
    Path = ["phone_numbers", kz_term:to_list(Id), "actions", "enable_emergency"],
    Body = kz_json:from_list([{<<"emergency_enabled">>, IsEnabling}
                             ,{<<"emergency_address_id">>, AddressId}
                             ]),
    case knm_telnyx2_util:try_req('post', Path, Body) of
        {'ok', Rep} -> {'ok', data(Rep)};
        {'error', _}=Error -> Error
    end.

-spec read_number(kz_term:ne_binary()) -> {'ok', kz_json:object()} | {'error', failure()}.
read_number(Id) ->
    case knm_telnyx2_util:try_req('get', ["phone_numbers", kz_term:to_list(Id)]) of
        {'ok', Rep} -> {'ok', data(Rep)};
        {'error', _}=Error -> Error
    end.

-spec data(kz_json:object()) -> kz_json:object().
data(Rep) ->
    kz_json:get_json_value(<<"data">>, Rep, kz_json:new()).

-spec id(kz_json:object()) -> kz_term:api_ne_binary().
id(Data) ->
    knm_telnyx2_util:text(<<"id">>, Data).

%% @doc `enable_emergency' answers with these settings under `emergency', the
%% number itself has them at the top level.
-spec emergency_setting(kz_term:ne_binary(), kz_json:object()) -> kz_term:api_ne_binary().
emergency_setting(Key, Number) ->
    case knm_telnyx2_util:text([<<"emergency">>, Key], Number) of
        'undefined' -> knm_telnyx2_util:text(Key, Number);
        Setting -> Setting
    end.

-spec emergency_status(kz_json:object()) -> kz_term:api_ne_binary().
emergency_status(Number) ->
    emergency_setting(<<"emergency_status">>, Number).

-spec emergency_address_id(kz_json:object()) -> kz_term:api_ne_binary().
emergency_address_id(Number) ->
    emergency_setting(<<"emergency_address_id">>, Number).

-spec is_emergency_enabled(kz_json:object()) -> boolean().
is_emergency_enabled(Number) ->
    Key = <<"emergency_enabled">>,
    kz_json:is_true([<<"emergency">>, Key], Number, kz_json:is_true(Key, Number)).

%%------------------------------------------------------------------------------
%% @doc Best-effort cleanup of addresses that are no longer assigned.
%% @end
%%------------------------------------------------------------------------------
-spec delete_addresses(kz_term:ne_binaries()) -> 'ok'.
delete_addresses([]) -> 'ok';
delete_addresses(AddressIds) ->
    in_background(fun() -> lists:foreach(fun delete_address/1, AddressIds) end).

-spec delete_addresses_once_disarmed(kz_term:ne_binary(), kz_term:ne_binaries()) -> 'ok'.
delete_addresses_once_disarmed(Id, AddressIds) ->
    in_background(fun() ->
                          case is_disarmed(Id, ?POLL_ATTEMPTS) of
                              'true' -> lists:foreach(fun delete_address/1, AddressIds);
                              'false' ->
                                  lager:warning("number ~s is not disarmed yet, leaving addresses ~p to its next save"
                                               ,[Id, AddressIds]
                                               )
                          end
                  end).

-spec is_disarmed(kz_term:ne_binary(), non_neg_integer()) -> boolean().
is_disarmed(Id, Attempts) ->
    case read_number(Id) of
        {'error', {'not_found', _}} -> 'true';
        {'ok', Number} -> <<"disabled">> =:= emergency_status(Number);
        {'error', _} -> 'false'
    end
        orelse (Attempts > 0
                andalso begin
                            timer:sleep(?POLL_INTERVAL),
                            is_disarmed(Id, Attempts - 1)
                        end
               ).

-spec delete_address(kz_term:ne_binary()) -> 'ok'.
delete_address(AddressId) ->
    case knm_telnyx2_util:try_req('delete', ["addresses", kz_term:to_list(AddressId)]) of
        {'ok', _} -> lager:debug("deleted address ~s", [AddressId]);
        {'error', {'not_found', _}} -> lager:debug("address ~s was deleted before", [AddressId]);
        {'error', {_, Reason}} -> lager:warning("address ~s is left at telnyx: ~s", [AddressId, Reason])
    end.

-ifdef(TEST).
-spec in_background(fun(() -> 'ok')) -> 'ok'.
in_background(Fun) -> Fun().
-else.
-spec in_background(fun(() -> 'ok')) -> 'ok'.
in_background(Fun) ->
    _ = kz_process:spawn(Fun),
    'ok'.
-endif.

%%%=============================================================================
%%% The number
%%%=============================================================================

%% @doc Telnyx holds the address: activate the feature, and only now release the
%% addresses it replaced.
-spec registered(knm_phone_number:pn_record(), kz_json:object()) -> knm_phone_number:pn_record().
registered(PN, E911) ->
    lager:info("telnyx registered the e911 address of ~s", [knm_phone_number:number(PN)]),
    delete_addresses(replaced_address_ids(PN)),
    CarrierData = kz_json:delete_keys([?REPLACED_ADDRESS_IDS, ?REGISTERED_ADDRESS_ID, ?PENDING_E911]
                                     ,knm_phone_number:carrier_data(PN)
                                     ),
    knm_providers:activate_feature(set_carrier_data(PN, CarrierData), {?FEATURE_E911, E911}).

-spec pending(knm_phone_number:pn_record(), kz_json:object()) -> knm_phone_number:pn_record().
pending(PN, E911) ->
    CarrierData = kz_json:set_value(?PENDING_E911, E911, knm_phone_number:carrier_data(PN)),
    knm_providers:deactivate_feature(set_carrier_data(PN, CarrierData), ?FEATURE_E911).

-spec address_id(knm_phone_number:pn_record()) -> kz_term:api_ne_binary().
address_id(PN) ->
    kz_json:get_ne_binary_value(?ADDRESS_ID, knm_phone_number:carrier_data(PN)).

%% @doc The last address that was active on the number, which it does not
%% necessarily hold now: a pending change takes the feature off.
-spec registered_address_id(knm_phone_number:pn_record()) -> kz_term:api_ne_binary().
registered_address_id(PN) ->
    case knm_phone_number:feature(PN, ?FEATURE_E911) of
        'undefined' ->
            kz_json:get_ne_binary_value(?REGISTERED_ADDRESS_ID, knm_phone_number:carrier_data(PN));
        _E911 -> address_id(PN)
    end.

-spec replaced_address_ids(knm_phone_number:pn_record()) -> kz_term:ne_binaries().
replaced_address_ids(PN) ->
    kz_json:get_list_value(?REPLACED_ADDRESS_IDS, knm_phone_number:carrier_data(PN), []).

%% @doc Every address this number has at Telnyx.
-spec address_ids(knm_phone_number:pn_record()) -> kz_term:ne_binaries().
address_ids(PN) ->
    [Id || Id <- [address_id(PN) | replaced_address_ids(PN)], Id =/= 'undefined'].

%% @doc Record the address the number points at, and the ones it replaces.
-spec set_address_id(knm_phone_number:pn_record(), kz_term:ne_binary()) -> knm_phone_number:pn_record().
set_address_id(PN, AddressId) ->
    CarrierData = kz_json:set_values([{?ADDRESS_ID, AddressId}
                                     ,{?REPLACED_ADDRESS_IDS, address_ids(PN)}
                                      | [{?REGISTERED_ADDRESS_ID, Id} || Id <- [registered_address_id(PN)], Id =/= 'undefined']
                                     ]
                                    ,knm_phone_number:carrier_data(PN)
                                    ),
    set_carrier_data(PN, CarrierData).

-spec forget_addresses(knm_phone_number:pn_record()) -> knm_phone_number:pn_record().
forget_addresses(PN) ->
    CarrierData = kz_json:delete_keys([?ADDRESS_ID, ?REPLACED_ADDRESS_IDS, ?REGISTERED_ADDRESS_ID, ?PENDING_E911]
                                     ,knm_phone_number:carrier_data(PN)
                                     ),
    set_carrier_data(PN, CarrierData).

%% @doc Not `knm_phone_number:update_carrier_data/2': that merges the existing
%% data over the new, so it can neither replace an address id nor drop one.
-spec set_carrier_data(knm_phone_number:pn_record(), kz_json:object()) -> knm_phone_number:pn_record().
set_carrier_data(PN, CarrierData) ->
    Pending = kz_json:get_json_value(?PENDING_FEATURES, CarrierData, kz_json:new()),
    knm_phone_number:set_carrier_data(PN, case kz_json:is_empty(Pending) of
                                              'true' -> kz_json:delete_key(?PENDING_FEATURES, CarrierData);
                                              'false' -> CarrierData
                                          end).

%%%=============================================================================
%%% Errors
%%%=============================================================================

-spec refused(knm_phone_number:pn_record(), failure()) -> no_return().
refused(PN, Failure) -> refused(PN, Failure, <<>>).

%% @doc Telnyx turned the request down: tell the user why if they can do
%% something about it, and what became of the number.
-spec refused(knm_phone_number:pn_record(), failure(), binary()) -> no_return().
refused(PN, {'suggestion', Suggested}, Outcome) ->
    Address = kz_json:get_json_value(?FEATURE_E911, knm_phone_number:doc(PN), kz_json:new()),
    lager:info("telnyx suggests another spelling of the e911 address of ~s", [knm_phone_number:number(PN)]),
    Message = <<"Telnyx does not take this address as it is written, but knows a similar one", Outcome/binary>>,
    knm_errors:multiple_choice(PN
                              ,kz_json:from_list([{<<"cause">>, Address}
                                                 ,{<<"details">>, [suggested_address(Address, Suggested)]}
                                                 ,{<<"message">>, Message}
                                                 ])
                              );
refused(PN, {Code, Reason}, Outcome) when Code =:= 'bad_request';
                                 Code =:= 'unprocessable_entity' ->
    lager:error("telnyx refused the e911 change to ~s: ~s", [knm_phone_number:number(PN), Reason]),
    knm_errors:invalid_e911(PN, <<"Telnyx refused the change to this number's E911 address: "
                                 ,Reason/binary, Outcome/binary
                                >>);
refused(PN, {Code, Reason}, Outcome) ->
    failed(PN, {Code, <<Reason/binary, Outcome/binary>>}).

%%------------------------------------------------------------------------------
%% @doc The address Telnyx suggests, in the fields of Kazoo's e911 document.
%%
%% Telnyx leaves a field empty when it has nothing to say about it. Dropping a
%% suite unasked could send help to the wrong door, so the user's own value
%% stays. It only goes when nothing else differs: then it is what Telnyx objects
%% to.
%%
%% The rest of the document, like who to notify, is not Telnyx's to judge. It is
%% kept, as a request with the suggested address replaces the whole document.
%% @end
%%------------------------------------------------------------------------------
-spec suggested_address(kz_json:object(), kz_json:object()) -> kz_json:object().
suggested_address(Address, Suggested) ->
    WithCountry = kz_json:insert_value(?E911_COUNTRY, ?DEFAULT_COUNTRY_CODE, Address),
    Given = [{Key, trimmed(Key, WithCountry)} || {Key, _Field} <- ?ADDRESS_FIELDS],
    Merged = [{Key, kz_json:get_ne_binary_value(Field, Suggested, props:get_value(Key, Given))}
              || {Key, Field} <- ?ADDRESS_FIELDS
             ],
    Fields = case [Key || {Key, Value} <- Merged, not is_same_text(Value, props:get_value(Key, Given))] of
                 [] -> props:delete(?E911_STREET2, Merged);
                 _Differ -> Merged
             end,
    Others = kz_json:delete_keys([Key || {Key, _Field} <- ?ADDRESS_FIELDS], Address),
    kz_json:set_values(props:filter_empty(Fields), Others).

-spec is_same_text(binary(), binary()) -> boolean().
is_same_text(One, Other) ->
    kz_term:to_upper_binary(One) =:= kz_term:to_upper_binary(Other).

-spec failed(knm_phone_number:pn_record(), failure()) -> no_return().
failed(PN, {_Code, Reason}) ->
    lager:error("e911 change to ~s failed: ~s", [knm_phone_number:number(PN), Reason]),
    knm_errors:by_carrier(?CARRIER, Reason, PN).

%%------------------------------------------------------------------------------
%% @doc Map Kazoo's e911 document onto Telnyx's v2 address fields.
%%
%% Kazoo already names most of these the way v2 does (`street_address',
%% `extended_address', `locality', `postal_code'); only `region' and `country'
%% are renamed. Telnyx documents no limit on the characters, and checks the
%% address for emergency use when it is created, so send it as it was entered.
%% @end
%%------------------------------------------------------------------------------
-spec e911_address(knm_phone_number:pn_record(), kz_json:object()) -> kz_json:object().
e911_address(PN, JObj) ->
    E911Name = kz_json:get_ne_binary_value(?E911_NAME, JObj),
    CallerName = knm_providers:e911_caller_name(PN, E911Name),
    Country = kz_json:get_ne_binary_value(?E911_COUNTRY, JObj, ?DEFAULT_COUNTRY_CODE),
    kz_json:from_list(
      props:filter_empty(
        [{<<"customer_reference">>, knm_phone_number:number(PN)}
        ,{<<"business_name">>, CallerName}
        ,{<<"street_address">>, trimmed(?E911_STREET1, JObj)}
        ,{<<"extended_address">>, trimmed(?E911_STREET2, JObj)}
        ,{<<"locality">>, trimmed(?E911_CITY, JObj)}
        ,{<<"administrative_area">>, kz_term:to_upper_binary(trimmed(?E911_STATE, JObj))}
        ,{<<"postal_code">>, trimmed(?E911_ZIP, JObj)}
        ,{<<"country_code">>, kz_term:to_upper_binary(Country)}
        ])).

-spec trimmed(kz_term:ne_binary(), kz_json:object()) -> binary().
trimmed(Key, JObj) ->
    kz_binary:strip(kz_json:get_binary_value(Key, JObj, <<>>)).

%%% End of Module
