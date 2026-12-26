%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2026, Vonix LLC
%%% @doc
%%% This Source Code Form is subject to the terms of the Mozilla Public
%%% License, v. 2.0. If a copy of the MPL was not distributed with this
%%% file, You can obtain one at https://mozilla.org/MPL/2.0/.
%%%
%%% @end
%%%-----------------------------------------------------------------------------
-module(cb_port_requests_tests).

-include_lib("eunit/include/eunit.hrl").

-define(PARENT_ID, <<"0f3b1e3c0a5d4d0f8d1c2b3a49586776">>).
-define(ACCOUNT_ID, <<"c959c8f96db9891f99e6f655d1aeb503">>).
-define(CHILD_ID, <<"5d4f8d1c2b3a495867760f3b1e3c0a5d">>).
-define(STRANGER_ID, <<"77f6e5d4c3b2a1908f7e6d5c4b3a2910">>).
-define(PORT_ID, <<"9a8b7c6d5e4f30211f2e3d4c5b6a7988">>).

-define(NUMBER, <<"+14155550190">>).
-define(FREE_NUMBER, <<"+14155550191">>).
-define(TAKEN_NUMBER, <<"+14155550192">>).

-define(STAFF_NOTE, kz_json:from_list([{<<"author">>, <<"Staff">>}
                                      ,{<<"content">>, <<"a note for staff">>}
                                      ,{<<"is_private">>, 'true'}
                                      ,{<<"timestamp">>, 63000000100}
                                      ])).

port_requests_test_() ->
    {'setup'
    ,fun setup/0
    ,fun(_) -> meck:unload() end
    ,[{Name, ?_test(Test())} || {Name, Test} <- ownership() ++ state() ++ numbers() ++ comments() ++ private_comments() ++ attachments()]
    }.

%% The requests of all accounts are in one database.
ownership() ->
    Rename = rename(),
    [{"an account reads its own request"
     ,fun() -> ?assertEqual('success', status(<<"GET">>, ?ACCOUNT_ID, 'undefined')) end
     }
    ,{"and its parent reads it too, by its own path"
     ,fun() -> ?assertEqual('success', status(<<"GET">>, ?PARENT_ID, 'undefined')) end
     }
    ,{"another account does not, and is told what it is told of an id that does not exist"
     ,fun() ->
              Refused = request(<<"GET">>, ?STRANGER_ID, [?PORT_ID], 'undefined', <<"unconfirmed">>),
              Missing = request(<<"GET">>, ?STRANGER_ID, [<<"nothing">>], 'undefined', <<"unconfirmed">>),
              ?assertEqual({'error', 404}, {cb_context:resp_status(Refused), cb_context:resp_error_code(Refused)}),
              ?assertEqual({'error', 404}, {cb_context:resp_status(Missing), cb_context:resp_error_code(Missing)}),
              ?assertEqual(cb_context:resp_error_msg(Missing), cb_context:resp_error_msg(Refused))
      end
     }
    ,{"nor does an account under the one that made it"
     ,fun() -> ?assertEqual('error', status(<<"GET">>, ?CHILD_ID, 'undefined')) end
     }
    ,{"a superduper admin reads it by any path"
     ,fun() ->
              C = cb_context:store(context(<<"GET">>, ?STRANGER_ID, [?PORT_ID], 'undefined'), 'is_superduper_admin', 'true'),
              ?assertEqual('success', cb_context:resp_status(validate(C, [?PORT_ID], <<"unconfirmed">>)))
      end
     }
     | [{"another account cannot " ++ What
        ,fun() ->
                 Context = request(Verb, ?STRANGER_ID, Tokens, Data, <<"unconfirmed">>),
                 ?assertEqual('error', cb_context:resp_status(Context))
         end
        }
        || {What, Verb, Tokens, Data} <- [{"change it", <<"PATCH">>, [?PORT_ID], Rename}
                                         ,{"replace it", <<"POST">>, [?PORT_ID], kz_json:set_value(<<"numbers">>, numbers([?NUMBER]), Rename)}
                                         ,{"delete it", <<"DELETE">>, [?PORT_ID], 'undefined'}
                                         ,{"submit it", <<"PATCH">>, [?PORT_ID, <<"submitted">>], kz_json:new()}
                                         ,{"read its timeline", <<"GET">>, [?PORT_ID, <<"timeline">>], 'undefined'}
                                         ,{"list its attachments", <<"GET">>, [?PORT_ID, <<"attachments">>], 'undefined'}
                                         ,{"add an attachment", <<"PUT">>, [?PORT_ID, <<"attachments">>], 'undefined'}
                                         ]
       ]
    ].

%% What was submitted is what the port authority works from.
state() ->
    [{"a request is changed " ++ When ++ ": " ++ atom_to_list(Status)
     ,fun() ->
              Context = request(<<"PATCH">>, ?ACCOUNT_ID, [?PORT_ID], rename(), State),
              ?assertEqual(Status, cb_context:resp_status(Context))
      end
     }
     || {When, State, Status} <- [{"before it is submitted", <<"unconfirmed">>, 'success'}
                                 ,{"when it was rejected", <<"rejected">>, 'success'}
                                 ,{"once it is submitted", <<"submitted">>, 'error'}
                                 ,{"while it is pending", <<"pending">>, 'error'}
                                 ,{"when it is scheduled", <<"scheduled">>, 'error'}
                                 ,{"after it is completed", <<"completed">>, 'error'}
                                 ]
    ] ++
        [{"the port authority changes it in any state"
         ,fun() ->
                  Data = kz_json:from_list([{<<"winning_carrier">>, <<"Carrier">>}]),
                  C = cb_context:set_auth_account_id(context(<<"PATCH">>, ?ACCOUNT_ID, [?PORT_ID], Data), ?PARENT_ID),
                  ?assertEqual('success', cb_context:resp_status(validate(C, [?PORT_ID], <<"pending">>)))
          end
         }
        ,{"the account submits its request"
         ,fun() -> ?assertEqual(<<"submitted">>, moved_to(<<"submitted">>, <<"unconfirmed">>)) end
         }
        ,{"and does not move it on from there"
         ,fun() ->
                  [?assertEqual('error', moved_to(To, From))
                   || {To, From} <- [{<<"pending">>, <<"submitted">>}
                                    ,{<<"completed">>, <<"pending">>}
                                    ,{<<"canceled">>, <<"submitted">>}
                                    ]
                  ]
          end
         }
        ].

%% A completed request puts its numbers in the account.
numbers() ->
    Add = fun(Number) ->
                  Data = kz_json:from_list([{<<"numbers">>, numbers([Number])}]),
                  request(<<"PATCH">>, ?ACCOUNT_ID, [?PORT_ID], Data, <<"unconfirmed">>)
          end,
    [{"a number is added to a request"
     ,fun() ->
              Context = Add(?FREE_NUMBER),
              ?assertEqual('success', cb_context:resp_status(Context)),
              ?assertEqual([?NUMBER, ?FREE_NUMBER]
                          ,lists:sort(kz_json:get_keys(kzd_port_requests:numbers(cb_context:doc(Context))))
                          )
      end
     }
    ,{"one that is on the system already is not"
     ,fun() ->
              {'error', {400, _, Errors}} = cb_context:response(Add(?TAKEN_NUMBER)),
              ?assertEqual([?TAKEN_NUMBER], kz_json:get_keys(Errors))
      end
     }
    ].

comments() ->
    Comment = kz_json:from_list([{<<"author">>, <<"Dana">>}
                                ,{<<"content">>, <<"when will it be done?">>}
                                ,{<<"timestamp">>, 63000000200}
                                ]),
    Patch = fun(Comments) ->
                    Data = kz_json:from_list([{<<"comments">>, Comments}]),
                    request(<<"PATCH">>, ?ACCOUNT_ID, [?PORT_ID], Data, <<"pending">>)
            end,
    Contents = fun(Context) ->
                       ?assertEqual('success', cb_context:resp_status(Context)),
                       [kz_json:get_value(<<"content">>, C) || C <- kzd_port_requests:comments(cb_context:doc(Context))]
               end,
    [{"the account comments on a request it can no longer change"
     ,fun() -> ?assertEqual([<<"a note for staff">>, <<"when will it be done?">>], Contents(Patch([Comment]))) end
     }
    ,{"a list of comments without the saved ones does not remove them"
     ,fun() -> ?assertEqual([<<"a note for staff">>], Contents(Patch([]))) end
     }
    ,{"but other changes do not go along with a comment"
     ,fun() ->
              Data = kz_json:set_value(<<"comments">>, [Comment], rename()),
              Context = request(<<"PATCH">>, ?ACCOUNT_ID, [?PORT_ID], Data, <<"pending">>),
              ?assertEqual('error', cb_context:resp_status(Context))
      end
     }
    ].

%% What staff write to each other is not in any reply to the account.
private_comments() ->
    Reply = fun(AuthId, State) ->
                    C = cb_context:set_auth_account_id(context(<<"PATCH">>, ?ACCOUNT_ID, [?PORT_ID], rename()), AuthId),
                    Context = cb_port_requests:patch(validate(C, [?PORT_ID], State), ?PORT_ID),
                    ?assertEqual('success', cb_context:resp_status(Context)),
                    ?assertEqual(<<"Renamed">>, kz_json:get_value(<<"name">>, cb_context:resp_data(Context))),
                    {kzd_port_requests:comments(cb_context:resp_data(Context)), kzd_port_requests:comments(cb_context:doc(Context))}
            end,
    [{"the account that changes a request does not get the private comments, and they are kept"
     ,fun() ->
              {Shown, Saved} = Reply(?ACCOUNT_ID, <<"rejected">>),
              ?assertEqual([], Shown),
              ?assertEqual([<<"a note for staff">>], [kz_json:get_value(<<"content">>, C) || C <- Saved])
      end
     }
    ,{"the port authority does"
     ,fun() -> ?assertMatch({[_], [_]}, Reply(?PARENT_ID, <<"pending">>)) end
     }
    ].

%% The port authority works from the documents that were submitted.
attachments() ->
    Named = [?PORT_ID, <<"attachments">>, <<"form.pdf">>],
    Replace = fun(AuthId, State) -> attach(<<"POST">>, AuthId, Named, <<"form.pdf">>, State) end,
    Add = fun(AuthId, Name, State) -> attach(<<"PUT">>, AuthId, [?PORT_ID, <<"attachments">>], Name, State) end,
    [{"the account replaces a document " ++ When ++ ": " ++ atom_to_list(Status)
     ,fun() ->
              ?assertEqual(Status, Replace(?ACCOUNT_ID, State)),
              ?assertEqual(Status, Add(?ACCOUNT_ID, <<"form.pdf">>, State)),
              ?assertEqual(Status, Add(?ACCOUNT_ID, <<"form">>, State))
      end
     }
     || {When, State, Status} <- [{"before it is submitted", <<"unconfirmed">>, 'success'}
                                 ,{"when it was rejected", <<"rejected">>, 'success'}
                                 ,{"once it is submitted", <<"submitted">>, 'error'}
                                 ,{"while it is pending", <<"pending">>, 'error'}
                                 ,{"after it is completed", <<"completed">>, 'error'}
                                 ]
    ] ++
        [{"the account adds another document in any state"
         ,fun() -> ?assertEqual('success', Add(?ACCOUNT_ID, <<"extra">>, <<"pending">>)) end
         }
        ,{"the port authority replaces one in any state"
         ,fun() ->
                  ?assertEqual('success', Replace(?PARENT_ID, <<"pending">>)),
                  ?assertEqual('success', Add(?PARENT_ID, <<"form.pdf">>, <<"pending">>))
          end
         }
        ].

%%%=============================================================================
%%% A request, as Crossbar validates it
%%%=============================================================================
setup() ->
    meck:new(['kz_datamgr', 'kzd_port_requests', 'kzd_users', 'kzd_accounts', 'kz_services_reseller'
             ,'knm_port_request', 'knm_numbers', 'kapps_config', 'crossbar_services'
             ]
            ,['passthrough']
            ),
    meck:expect('kapps_config', 'get_is_true', fun(_, _, Default) -> Default end),
    meck:expect('kapps_config', 'is_true', fun(_, _, Default) -> Default end),
    meck:expect('kapps_config', 'get_binary', fun(_, _) -> 'undefined' end),
    meck:expect('kapps_config', 'get_ne_binary', fun(_, _, Default) -> Default end),
    meck:expect('kapps_config', 'get_ne_binary', fun(_, _, Default, _) -> Default end),
    meck:expect('kzd_port_requests', 'find_port_authority', fun(_) -> ?PARENT_ID end),
    meck:expect('kz_services_reseller', 'get_id', fun(_) -> <<"master">> end),
    meck:expect('kzd_accounts', 'is_in_account_hierarchy', fun(_, _, _) -> 'true' end),
    meck:expect('kzd_accounts', 'fetch_name', fun(_) -> <<"Account">> end),
    meck:expect('crossbar_services', 'maybe_dry_run', fun(Context, _) -> {'allowed', Context} end),
    meck:expect('kzd_users', 'fetch', fun(_, _) -> {'error', 'not_found'} end),
    meck:expect('knm_port_request', 'get_portin_number', fun(_, _) -> {'ok', []} end),
    meck:expect('knm_numbers', 'lookup_account'
               ,fun(?TAKEN_NUMBER) -> {'ok', ?STRANGER_ID, []};
                   (_) -> {'error', 'not_found'}
                end
               ).

status(Verb, AccountId, Data) ->
    cb_context:resp_status(request(Verb, AccountId, [?PORT_ID], Data, <<"unconfirmed">>)).

moved_to(To, From) ->
    Context = request(<<"PATCH">>, ?ACCOUNT_ID, [?PORT_ID, To], kz_json:new(), From),
    case cb_context:resp_status(Context) of
        'success' -> kzd_port_requests:pvt_port_state(cb_context:doc(Context));
        Status -> Status
    end.

attach(Verb, AuthId, Tokens, Filename, State) ->
    File = kz_json:from_list([{<<"headers">>, kz_json:from_list([{<<"content_type">>, <<"application/pdf">>}])}
                             ,{<<"contents">>, <<"%PDF">>}
                             ]),
    C = cb_context:setters(context(Verb, ?ACCOUNT_ID, Tokens, 'undefined')
                          ,[{fun cb_context:set_auth_account_id/2, AuthId}
                           ,{fun cb_context:set_req_files/2, [{Filename, File}]}
                           ]
                          ),
    cb_context:resp_status(validate(C, Tokens, State)).

request(Verb, AccountId, Tokens, Data, State) ->
    validate(context(Verb, AccountId, Tokens, Data), Tokens, State).

validate(Context, Tokens, State) ->
    meck:expect('kz_datamgr', 'open_cache_doc'
               ,fun(<<"port_requests">>, ?PORT_ID, _) -> {'ok', port_request(State)};
                   (<<"system_schemas">>, Id, _) -> kz_json_schema:fload(Id);
                   (_, _, _) -> {'error', 'not_found'}
                end
               ),
    meck:expect('kz_datamgr', 'fetch_attachment', fun(_, _, _, _) -> {'ok', <<"%PDF">>} end),
    meck:expect('kz_datamgr', 'save_doc', fun(_, Doc, _) -> {'ok', Doc} end),
    meck:expect('kz_datamgr', 'open_doc', fun(_, _) -> {'error', 'not_found'} end),
    apply('cb_port_requests', 'validate', [Context | Tokens]).

context(Verb, AccountId, Tokens, Data) ->
    cb_context:setters(cb_context:new()
                      ,[{fun cb_context:set_account_id/2, AccountId}
                       ,{fun cb_context:set_auth_account_id/2, AccountId}
                       ,{fun cb_context:set_auth_doc/2, kz_json:from_list([{<<"owner_id">>, <<"user1">>}])}
                       ,{fun cb_context:store/3, 'is_superduper_admin', 'false'}
                       ,{fun cb_context:set_req_verb/2, Verb}
                       ,{fun cb_context:set_req_nouns/2, [{<<"port_requests">>, Tokens}, {<<"accounts">>, [AccountId]}]}
                       ,{fun cb_context:set_req_data/2, case Data of 'undefined' -> kz_json:new(); _ -> Data end}
                       ,{fun cb_context:set_resp_status/2, 'success'}
                       ]
                      ).

rename() -> kz_json:from_list([{<<"name">>, <<"Renamed">>}]).

numbers(Numbers) -> kz_json:from_list([{Number, kz_json:new()} || Number <- Numbers]).

port_request(State) ->
    kz_json:from_list([{<<"_id">>, ?PORT_ID}
                      ,{<<"_rev">>, <<"1-abc">>}
                      ,{<<"pvt_type">>, <<"port_request">>}
                      ,{<<"pvt_account_id">>, ?ACCOUNT_ID}
                      ,{<<"pvt_tree">>, [?PARENT_ID]}
                      ,{<<"pvt_port_state">>, State}
                      ,{<<"name">>, <<"Main office">>}
                      ,{<<"numbers">>, numbers([?NUMBER])}
                      ,{<<"comments">>, [?STAFF_NOTE]}
                      ,{<<"_attachments">>, kz_json:from_list([{<<"form.pdf">>, kz_json:from_list([{<<"content_type">>, <<"application/pdf">>}, {<<"length">>, 4}])}])}
                      ]).
