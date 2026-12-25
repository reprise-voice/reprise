# Wallboard Screens

## About Wallboard Screens

#### Schema

Wallboard screens - a television that shows a wallboard with nobody signed in to it



Key | Description | Type | Default | Required | Support Level
--- | ----------- | ---- | ------- | -------- | -------------
`code` | The code the screen is showing. Needed to add a screen, and not kept | `string()` |   | `false` |  
`name` | A friendly name for the screen, such as where it hangs | `string(1..128)` |   | `true` |  
`queue_id` | ID of the one queue to show, in place of a saved wallboard. With neither, the screen shows every queue of the account | `string(1..)` |   | `false` |  
`wallboard_id` | ID of the wallboard to show | `string(1..)` |   | `false` |  



## Fetch

> GET /v2/accounts/{ACCOUNT_ID}/wallboard_screens

```shell
curl -v -X GET \
    -H "X-Auth-Token: {AUTH_TOKEN}" \
    http://{SERVER}:8000/v2/accounts/{ACCOUNT_ID}/wallboard_screens
```

## Create

> PUT /v2/accounts/{ACCOUNT_ID}/wallboard_screens

```shell
curl -v -X PUT \
    -H "X-Auth-Token: {AUTH_TOKEN}" \
    http://{SERVER}:8000/v2/accounts/{ACCOUNT_ID}/wallboard_screens
```

## Fetch

> GET /v2/accounts/{ACCOUNT_ID}/wallboard_screens/{WALLBOARD_SCREEN_ID}

```shell
curl -v -X GET \
    -H "X-Auth-Token: {AUTH_TOKEN}" \
    http://{SERVER}:8000/v2/accounts/{ACCOUNT_ID}/wallboard_screens/{WALLBOARD_SCREEN_ID}
```

## Change

> POST /v2/accounts/{ACCOUNT_ID}/wallboard_screens/{WALLBOARD_SCREEN_ID}

```shell
curl -v -X POST \
    -H "X-Auth-Token: {AUTH_TOKEN}" \
    http://{SERVER}:8000/v2/accounts/{ACCOUNT_ID}/wallboard_screens/{WALLBOARD_SCREEN_ID}
```

## Patch

> PATCH /v2/accounts/{ACCOUNT_ID}/wallboard_screens/{WALLBOARD_SCREEN_ID}

```shell
curl -v -X PATCH \
    -H "X-Auth-Token: {AUTH_TOKEN}" \
    http://{SERVER}:8000/v2/accounts/{ACCOUNT_ID}/wallboard_screens/{WALLBOARD_SCREEN_ID}
```

## Remove

> DELETE /v2/accounts/{ACCOUNT_ID}/wallboard_screens/{WALLBOARD_SCREEN_ID}

```shell
curl -v -X DELETE \
    -H "X-Auth-Token: {AUTH_TOKEN}" \
    http://{SERVER}:8000/v2/accounts/{ACCOUNT_ID}/wallboard_screens/{WALLBOARD_SCREEN_ID}
```
