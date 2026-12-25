### Wallboard display

#### About Wallboard display

Where a television gets a token to show a wallboard with nobody signed in to it. An administrator adds and removes the televisions: see [wallboard_screens.md](wallboard_screens.md).

1. The television asks for a code and shows it.
2. It asks again every few seconds with the `key` it was given. The answer's `state` is `waiting` until an administrator has typed the code in.
3. Then `state` is `paired`, and the answer has the television's token. The television keeps the token and is done here.

Neither request needs credentials.

#### Ask for a code

> PUT /v2/wallboard_display

One address may ask for 20 codes a minute, and gets a `429` after that. So does everybody once a node has given out 600 in a minute. `expires_in` is in seconds.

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
        "key": "{KEY}",
        "state": "waiting"
    },
    "request_id": "{REQUEST_ID}",
    "revision": "{REVISION}",
    "status": "success"
}
```


#### Ask whether the code has been typed in

> POST /v2/wallboard_display

```shell
curl -v -X POST \
    -d '{"data":{"key":"{KEY}"}}' \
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
        "account_id": "{ACCOUNT_ID}",
        "auth_token": "{AUTH_TOKEN}",
        "screen_id": "1c3e5a7b9d0f2a4c6e8b0d1f3a5c7e90",
        "state": "paired"
    },
    "request_id": "{REQUEST_ID}",
    "revision": "{REVISION}",
    "status": "success"
}
```

The token can be asked for again until ten minutes after the code expired, in case an answer is lost. What it may read, and how it is renewed, is in [wallboard_screens.md](wallboard_screens.md).

A `401` means the key is not one, or is not one any more, and the television should ask for a new code. A `503` says nothing about the key: ask again later.
