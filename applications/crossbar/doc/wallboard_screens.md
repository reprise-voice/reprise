### Wallboard screens

#### About Wallboard screens

A wallboard screen is a television that shows a wallboard ([wallboards.md](wallboards.md)) with nobody signed in to it. It has a token of its own, which can read and not write.

The screen shows a short code, which it gets from [wallboard_display.md](wallboard_display.md). An account administrator adds the screen with that code, a name and what it is to show. A code can be used once, within ten minutes of being shown.

A screen shows a saved wallboard (`wallboard_id`), or one queue (`queue_id`), or, with neither, every queue of the account. Giving both is an error, and so is an ID the account does not have. A screen whose wallboard is removed later shows no queues until it is given another.

What a screen shows can be changed at any time. The television has the change the next time it reads its screen.

`last_seen` is when the television last read its screen, in Gregorian seconds. It is written at most every five minutes, and is missing for a screen that has never done so.

Any user of the account may read its screens. Only an account administrator (`priv_level` `admin`) or a superduper administrator may add, change, patch or remove one. Anybody else gets a `403`, and nothing is changed.

#### The screen's token

The token is an ordinary one, sent in `X-Auth-Token`. Its method is `cb_wallboard_auth`, and what it may do is the token restrictions of that method ([token_restrictions.md](token_restrictions.md)). They allow it, for its own account:

- `GET` on a wallboard and on a screen,
- `GET` on the list of queues, and on a queue's `status` and `stats`,
- `GET` on the list of agents,
- a websocket subscribed to `callcenter.*` events.

So a screen can read every queue of its account, whichever ones it shows, with the callers' names and numbers. It can change nothing.

The restrictions are `system_config/crossbar.token_restrictions`, key `cb_wallboard_auth`. The `callcenter` application writes them, and adds the method to `external_auth_methods` in `system_config/crossbar.auth`, each time it starts, so a change to the default is overwritten. No token is given out while either is missing. An account's own token restrictions replace these if they have an entry for the method or a catch-all `_`.

Kazoo holds no token of a superduper administrator's account to restrictions, so that account cannot have screens: adding one gets a `403` with the `message` `master_account`.

A token lasts 30 days. A screen that reads itself with its own token is given a new one, as `auth_token` in `data`, once less than half of that is left. A television that was off for longer needs a new code.

Removing a screen ends its token: the next request gets a `401`. A websocket that is already open stays until it closes.

#### Schema

Wallboard screens - a television that shows a wallboard with nobody signed in to it



Key | Description | Type | Default | Required | Support Level
--- | ----------- | ---- | ------- | -------- | -------------
`code` | The code the screen is showing. Needed to add a screen, and not kept | `string()` |   | `false` |  
`name` | A friendly name for the screen, such as where it hangs | `string(1..128)` |   | `true` |  
`queue_id` | ID of the one queue to show, in place of a saved wallboard. With neither, the screen shows every queue of the account | `string(1..)` |   | `false` |  
`wallboard_id` | ID of the wallboard to show | `string(1..)` |   | `false` |  



#### Fetch all screens

> GET /v2/accounts/{ACCOUNT_ID}/wallboard_screens

```shell
curl -v -X GET \
    -H "X-Auth-Token: {AUTH_TOKEN}" \
    http://{SERVER}:8000/v2/accounts/{ACCOUNT_ID}/wallboard_screens
```

```json
{
    "auth_token": "{AUTH_TOKEN}",
    "data": [
        {
            "id": "1c3e5a7b9d0f2a4c6e8b0d1f3a5c7e90",
            "last_seen": 63965429526,
            "name": "Support, by the door",
            "wallboard_id": "9d2c4e6f8a0b1c3d5e7f9a1b3c5d7e9f"
        }
    ],
    "page_size": 1,
    "request_id": "{REQUEST_ID}",
    "revision": "{REVISION}",
    "status": "success"
}
```


#### Add a screen

> PUT /v2/accounts/{ACCOUNT_ID}/wallboard_screens

Administrators only; anybody else gets a `403`. The code may be typed in either case, with or without its hyphen. One that no screen is showing, that has expired or that has been used is a `400` with `not_found` on `code`. An account may try 20 codes a minute, and gets a `429` after that.

```shell
curl -v -X PUT \
    -H "X-Auth-Token: {AUTH_TOKEN}" \
    -d '{"data":{"code":"BCDF-2345","name":"Support, by the door","wallboard_id":"9d2c4e6f8a0b1c3d5e7f9a1b3c5d7e9f"}}' \
    http://{SERVER}:8000/v2/accounts/{ACCOUNT_ID}/wallboard_screens
```

```json
{
    "auth_token": "{AUTH_TOKEN}",
    "data": {
        "id": "1c3e5a7b9d0f2a4c6e8b0d1f3a5c7e90",
        "name": "Support, by the door",
        "wallboard_id": "9d2c4e6f8a0b1c3d5e7f9a1b3c5d7e9f"
    },
    "request_id": "{REQUEST_ID}",
    "revision": "{REVISION}",
    "status": "success"
}
```


#### Fetch a screen

> GET /v2/accounts/{ACCOUNT_ID}/wallboard_screens/{WALLBOARD_SCREEN_ID}

```shell
curl -v -X GET \
    -H "X-Auth-Token: {AUTH_TOKEN}" \
    http://{SERVER}:8000/v2/accounts/{ACCOUNT_ID}/wallboard_screens/{WALLBOARD_SCREEN_ID}
```

The television itself is also answered the account's name, and a new token when it is due one:

```json
{
    "auth_token": "{AUTH_TOKEN}",
    "data": {
        "account_name": "Example Ltd",
        "auth_token": "{NEW_AUTH_TOKEN}",
        "id": "1c3e5a7b9d0f2a4c6e8b0d1f3a5c7e90",
        "last_seen": 63965429526,
        "name": "Support, by the door",
        "wallboard_id": "9d2c4e6f8a0b1c3d5e7f9a1b3c5d7e9f"
    },
    "request_id": "{REQUEST_ID}",
    "revision": "{REVISION}",
    "status": "success"
}
```

It gets a `403` with the `message` `account_disabled` while the account is disabled. Its token is good again when the account is.


#### Change a screen

> POST /v2/accounts/{ACCOUNT_ID}/wallboard_screens/{WALLBOARD_SCREEN_ID}

Administrators only; anybody else gets a `403`. No code is needed, and the television keeps its token.

```shell
curl -v -X POST \
    -H "X-Auth-Token: {AUTH_TOKEN}" \
    -d '{"data":{"name":"Support, by the door","queue_id":"37139638ff5b68f155d8445178524df1"}}' \
    http://{SERVER}:8000/v2/accounts/{ACCOUNT_ID}/wallboard_screens/{WALLBOARD_SCREEN_ID}
```


#### Patch a screen

> PATCH /v2/accounts/{ACCOUNT_ID}/wallboard_screens/{WALLBOARD_SCREEN_ID}

Administrators only; anybody else gets a `403`. To go from a wallboard to a queue, set `wallboard_id` to `null` in the same request.

```shell
curl -v -X PATCH \
    -H "X-Auth-Token: {AUTH_TOKEN}" \
    -d '{"data":{"wallboard_id":null,"queue_id":"37139638ff5b68f155d8445178524df1"}}' \
    http://{SERVER}:8000/v2/accounts/{ACCOUNT_ID}/wallboard_screens/{WALLBOARD_SCREEN_ID}
```


#### Remove a screen

> DELETE /v2/accounts/{ACCOUNT_ID}/wallboard_screens/{WALLBOARD_SCREEN_ID}

Administrators only; anybody else gets a `403`.

```shell
curl -v -X DELETE \
    -H "X-Auth-Token: {AUTH_TOKEN}" \
    http://{SERVER}:8000/v2/accounts/{ACCOUNT_ID}/wallboard_screens/{WALLBOARD_SCREEN_ID}
```
