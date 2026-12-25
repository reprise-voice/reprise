### Wallboard display

#### About Wallboard display

What a television asks, to show a wallboard with nobody signed in to it. An administrator adds and removes the televisions: see [wallboard_screens.md](wallboard_screens.md).

1. The television asks for a code, with no credentials, and shows it.
2. It asks again every few seconds with the `key` it was given. The answer's `state` is `waiting` until an administrator has typed the code in.
3. Then `state` is `paired`, and the answer has a new `key` and everything the board shows. The television keeps that key and uses it from then on, also after a restart.

A `401` means the key is not one, or is not one any more: the code expired, or the screen was removed. The television should forget the key and start again. Any other error says nothing about the key, and the television should keep it and ask again later. A `403` with the `message` `account_disabled` means the account is disabled: the key is good again when the account is enabled.

The key is sent as `X-Wallboard-Key`. It is not an account token and does not belong in `X-Auth-Token`. This path and the websocket below are the only things that take it.

#### Ask for a code

> PUT /v2/wallboard_display

Needs no credentials. One address may ask for 20 codes a minute, and gets a `429` after that. So does everybody once a node has given out 600 in a minute. `expires_in` is in seconds.

Behind a reverse proxy, the address is the last one in `X-Forwarded-For` that is not a proxy in `crossbar.reverse_proxies` ([reverse_proxy.md](reverse_proxy.md)). The header is also believed from a private address that is not in the list. List every proxy that has a public address, and each one that has another proxy in front of it. Otherwise everybody behind it shares the 20. The same happens when a load balancer replaces the caller's address with its own.

```shell
curl -v -X PUT \
    -d '{"data":{}}' \
    http://{SERVER}:8000/v2/wallboard_display
```

```json
{
    "data": {
        "code": "BCDF-2345",
        "expires_in": 600,
        "key": "{WAITING_KEY}",
        "state": "waiting"
    },
    "request_id": "{REQUEST_ID}",
    "revision": "{REVISION}",
    "status": "success"
}
```


#### Fetch what the screen shows

> GET /v2/wallboard_display

```shell
curl -v -X GET \
    -H "X-Wallboard-Key: {KEY}" \
    http://{SERVER}:8000/v2/wallboard_display
```

While nobody has typed the code in:

```json
{
    "data": {
        "code": "BCDF-2345",
        "expires_in": 412,
        "state": "waiting"
    },
    "request_id": "{REQUEST_ID}",
    "revision": "{REVISION}",
    "status": "success"
}
```

After that:

```json
{
    "data": {
        "account": {
            "id": "{ACCOUNT_ID}",
            "name": "Example Ltd"
        },
        "agents": [
            {
                "activity": "idle",
                "availability": "available",
                "enabled": true,
                "first_name": "Jane",
                "id": "f2a1c66b6d2e1f6a4dcd6fa2b45c5a91",
                "last_name": "Doe",
                "timestamp": 63965429526
            }
        ],
        "key": "{KEY}",
        "queues": [
            {
                "id": "37139638ff5b68f155d8445178524df1",
                "name": "Support",
                "stats": {},
                "status": {}
            }
        ],
        "screen": {
            "id": "1c3e5a7b9d0f2a4c6e8b0d1f3a5c7e90",
            "name": "Support, by the door",
            "wallboard_id": "9d2c4e6f8a0b1c3d5e7f9a1b3c5d7e9f"
        },
        "state": "paired",
        "wallboard": {
            "id": "9d2c4e6f8a0b1c3d5e7f9a1b3c5d7e9f",
            "layout": "queues",
            "name": "Support floor",
            "queues": [
                "37139638ff5b68f155d8445178524df1"
            ]
        }
    },
    "request_id": "{REQUEST_ID}",
    "revision": "{REVISION}",
    "status": "success"
}
```

A queue's `status` and `stats` are what `GET /v2/accounts/{ACCOUNT_ID}/queues/{QUEUE_ID}/status` and `/stats` answer ([queues.md](queues.md)), the callers' names and numbers included. An agent on a call from a queue that is not on the screen has `null` for its `call_id`, `queue_id` and `connected`. `stats` is `null` when today's calls could not be read.

`agents` are the ones on the queues shown. They have no email address or username, and no name either when the wallboard's `show_agent_names` is `false`.

`wallboard` is `null` for a screen that shows one queue or every queue, and for one whose wallboard was removed. In the last case `screen` still has the `wallboard_id`, and there are no queues.


#### Live updates

The websocket takes the lasting `key` as its `auth_token`. It does not take the key of a screen that is still waiting.

```json
{
    "action": "subscribe",
    "auth_token": "{KEY}",
    "data": {
        "binding": "callcenter.*.*"
    }
}
```

A screen may subscribe to `callcenter.*` events of its own account, unsubscribe from them, and `ping`. Any other action, binding or account is refused. It is sent the events about the queues it shows, and those about the agents on them, whole: an event about a caller has their name and number ([websockets.md](websockets.md)).

What the screen shows is read again every half minute, so a changed board or a new agent is followed within that. The socket is closed with code `1008` when the screen has been removed or the account disabled. Fetch what the screen shows to learn which: that answers `401` or `403`.
