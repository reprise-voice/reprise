# Wallboards

## About Wallboards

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



## Fetch

> GET /v2/accounts/{ACCOUNT_ID}/wallboards

```shell
curl -v -X GET \
    -H "X-Auth-Token: {AUTH_TOKEN}" \
    http://{SERVER}:8000/v2/accounts/{ACCOUNT_ID}/wallboards
```

## Create

> PUT /v2/accounts/{ACCOUNT_ID}/wallboards

```shell
curl -v -X PUT \
    -H "X-Auth-Token: {AUTH_TOKEN}" \
    http://{SERVER}:8000/v2/accounts/{ACCOUNT_ID}/wallboards
```

## Fetch

> GET /v2/accounts/{ACCOUNT_ID}/wallboards/{WALLBOARD_ID}

```shell
curl -v -X GET \
    -H "X-Auth-Token: {AUTH_TOKEN}" \
    http://{SERVER}:8000/v2/accounts/{ACCOUNT_ID}/wallboards/{WALLBOARD_ID}
```

## Change

> POST /v2/accounts/{ACCOUNT_ID}/wallboards/{WALLBOARD_ID}

```shell
curl -v -X POST \
    -H "X-Auth-Token: {AUTH_TOKEN}" \
    http://{SERVER}:8000/v2/accounts/{ACCOUNT_ID}/wallboards/{WALLBOARD_ID}
```

## Patch

> PATCH /v2/accounts/{ACCOUNT_ID}/wallboards/{WALLBOARD_ID}

```shell
curl -v -X PATCH \
    -H "X-Auth-Token: {AUTH_TOKEN}" \
    http://{SERVER}:8000/v2/accounts/{ACCOUNT_ID}/wallboards/{WALLBOARD_ID}
```

## Remove

> DELETE /v2/accounts/{ACCOUNT_ID}/wallboards/{WALLBOARD_ID}

```shell
curl -v -X DELETE \
    -H "X-Auth-Token: {AUTH_TOKEN}" \
    http://{SERVER}:8000/v2/accounts/{ACCOUNT_ID}/wallboards/{WALLBOARD_ID}
```
