### Wallboard screens

#### About Wallboard screens

A wallboard screen is a television that shows a wallboard ([wallboards.md](wallboards.md)) with nobody signed in to it. It has a key of its own, which reads its board and nothing else.

The screen shows a short code, which it gets from [wallboard_display.md](wallboard_display.md). An account administrator adds the screen with that code, a name and what it is to show. A code can be used once, within ten minutes of being shown.

A screen shows a saved wallboard (`wallboard_id`), or one queue (`queue_id`), or, with neither, every queue of the account. Giving both is an error, and so is an ID the account does not have. A screen whose wallboard is removed later shows no queues until it is given another.

What a screen shows can be changed at any time. The television has the change the next time it asks, and its websocket within half a minute. Removing a screen withdraws its key: its next request gets a `401`, and an open websocket is closed within half a minute.

`last_seen` is when the television was last heard from, in Gregorian seconds. It is written at most every five minutes, and is missing for a screen that has never come back with its key.

Any user of the account may read its screens. Only an account administrator (`priv_level` `admin`) or a superduper administrator may add, change, patch or remove one. Anybody else gets a `403`, and nothing is changed. No answer has a screen's key.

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


#### Change a screen

> POST /v2/accounts/{ACCOUNT_ID}/wallboard_screens/{WALLBOARD_SCREEN_ID}

Administrators only; anybody else gets a `403`. No code is needed, and the television keeps its key.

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
