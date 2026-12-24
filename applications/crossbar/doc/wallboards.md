### Wallboards

#### About Wallboards

A wallboard is the settings of a screen that shows live call queues to a room: which queues, which numbers, and the limits at which a number changes colour. It holds no numbers itself. The client that draws the board reads those from the queues' `status` and `stats` ([queues.md](queues.md)), the agents ([agents.md](agents.md)) and the `callcenter.*` websocket events ([websockets.md](websockets.md)).

There are two layouts. `queues`, the default, is a row for each queue; its `queues` lists the ones to show, and an empty list is every queue of the account, ones added later included. `agents` is one queue, with what each of its agents is doing, and its `queues` has to hold exactly one ID.

A number is plain until it reaches `warn`, amber from there, and red from `bad`. Either may be left out, and that change never happens; when both are given, `warn` has to be the lower. A number left out of `limits` has whatever limits the client uses by default, so a board that should have none says so with an empty object: `{"limits":{"waiting":{}}}`.

The IDs in `queues` are not checked against the account, and removing a queue does not change the boards that show it. A client should pass over an ID it finds no queue for.

Any user of the account may read its wallboards. Only an account administrator (`priv_level` `admin`) or a superduper administrator may create, change, patch or remove one. Anybody else gets a `403`, and nothing is changed.

#### Schema

Wallboards - the settings of a screen that shows live call queues to a room



Key | Description | Type | Default | Required | Support Level
--- | ----------- | ---- | ------- | -------- | -------------
`layout` | How the board is laid out: queues is a row for each queue, agents is one queue with what each of its agents is doing | `string('queues' \| 'agents')` | `queues` | `false` |  
`limits.longest_wait.bad` | Seconds waited at which the number turns red; left out, it never does | `integer(1..)` |   | `false` |  
`limits.longest_wait.warn` | Seconds waited at which the number turns amber; left out, it never does | `integer(1..)` |   | `false` |  
`limits.longest_wait` | Limits on the longest wait | `object()` |   | `false` |  
`limits.waiting.bad` | Callers waiting at which the number turns red; left out, it never does | `integer(1..)` |   | `false` |  
`limits.waiting.warn` | Callers waiting at which the number turns amber; left out, it never does | `integer(1..)` |   | `false` |  
`limits.waiting` | Limits on the callers waiting | `object()` |   | `false` |  
`limits` | When a number changes colour. A number left out has the limits of the client drawing the board, and one given as an empty object has none | `object()` |   | `false` |  
`metrics.[]` |   | `string('waiting' \| 'longest_wait' \| 'free' \| 'on_call' \| 'on_break' \| 'answered' \| 'abandoned' \| 'average_wait' \| 'service_level')` |   | `false` |  
`metrics` | The numbers to show, in order: callers waiting, the longest wait among them, and the agents who are free, on a call and on a break; then, for today, the calls answered and abandoned, the average wait and the service level | `array(string('waiting' \| 'longest_wait' \| 'free' \| 'on_call' \| 'on_break' \| 'answered' \| 'abandoned' \| 'average_wait' \| 'service_level'))` | `["waiting", "longest_wait", "free", "on_call", "on_break"]` | `false` |  
`name` | A friendly name for the wallboard | `string(1..128)` |   | `true` |  
`queues.[]` |   | `string(1..)` |   | `false` |  
`queues` | IDs of the queues to show. Empty shows every queue of the account, ones added later included; the agents layout takes exactly one | `array(string(1..))` | `[]` | `false` |  
`show_agent_names` | Show the agents by name; false shows them without | `boolean()` | `true` | `false` |  



#### Fetch all wallboards

> GET /v2/accounts/{ACCOUNT_ID}/wallboards

```shell
curl -v -X GET \
    -H "X-Auth-Token: {AUTH_TOKEN}" \
    http://{SERVER}:8000/v2/accounts/{ACCOUNT_ID}/wallboards
```

```json
{
    "auth_token": "{AUTH_TOKEN}",
    "data": [
        {
            "id": "9d2c4e6f8a0b1c3d5e7f9a1b3c5d7e9f",
            "layout": "agents",
            "name": "Support floor"
        }
    ],
    "page_size": 1,
    "request_id": "{REQUEST_ID}",
    "revision": "{REVISION}",
    "status": "success"
}
```


#### Create a wallboard

> PUT /v2/accounts/{ACCOUNT_ID}/wallboards

Administrators only; anybody else gets a `403`.

```shell
curl -v -X PUT \
    -H "X-Auth-Token: {AUTH_TOKEN}" \
    -d '{"data":{"name":"Support floor","layout":"agents","queues":["37139638ff5b68f155d8445178524df1"],"limits":{"waiting":{"warn":3,"bad":6}}}}' \
    http://{SERVER}:8000/v2/accounts/{ACCOUNT_ID}/wallboards
```

```json
{
    "auth_token": "{AUTH_TOKEN}",
    "data": {
        "id": "9d2c4e6f8a0b1c3d5e7f9a1b3c5d7e9f",
        "layout": "agents",
        "limits": {
            "waiting": {
                "bad": 6,
                "warn": 3
            }
        },
        "metrics": [
            "waiting",
            "longest_wait",
            "free",
            "on_call",
            "on_break"
        ],
        "name": "Support floor",
        "queues": [
            "37139638ff5b68f155d8445178524df1"
        ],
        "show_agent_names": true
    },
    "request_id": "{REQUEST_ID}",
    "revision": "{REVISION}",
    "status": "success"
}
```


#### Fetch a wallboard

> GET /v2/accounts/{ACCOUNT_ID}/wallboards/{WALLBOARD_ID}

```shell
curl -v -X GET \
    -H "X-Auth-Token: {AUTH_TOKEN}" \
    http://{SERVER}:8000/v2/accounts/{ACCOUNT_ID}/wallboards/{WALLBOARD_ID}
```


#### Change a wallboard

> POST /v2/accounts/{ACCOUNT_ID}/wallboards/{WALLBOARD_ID}

Administrators only; anybody else gets a `403`.

```shell
curl -v -X POST \
    -H "X-Auth-Token: {AUTH_TOKEN}" \
    -d '{"data":{"name":"Every queue","layout":"queues","metrics":["waiting","longest_wait"]}}' \
    http://{SERVER}:8000/v2/accounts/{ACCOUNT_ID}/wallboards/{WALLBOARD_ID}
```


#### Patch a wallboard

> PATCH /v2/accounts/{ACCOUNT_ID}/wallboards/{WALLBOARD_ID}

Administrators only; anybody else gets a `403`.

```shell
curl -v -X PATCH \
    -H "X-Auth-Token: {AUTH_TOKEN}" \
    -d '{"data":{"show_agent_names":false}}' \
    http://{SERVER}:8000/v2/accounts/{ACCOUNT_ID}/wallboards/{WALLBOARD_ID}
```


#### Remove a wallboard

> DELETE /v2/accounts/{ACCOUNT_ID}/wallboards/{WALLBOARD_ID}

Administrators only; anybody else gets a `403`.

```shell
curl -v -X DELETE \
    -H "X-Auth-Token: {AUTH_TOKEN}" \
    http://{SERVER}:8000/v2/accounts/{ACCOUNT_ID}/wallboards/{WALLBOARD_ID}
```
