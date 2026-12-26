# User Authentication

## About User Authentication

Using your user name and password, along with an account identifier, will instruct Crossbar to create an authentication token to be used on subsequent requests requiring authentication.

#### Schema

Provides an auth-token via user credentials



Key | Description | Type | Default | Required | Support Level
--- | ----------- | ---- | ------- | -------- | -------------
`account_id` | The account ID of the user | `string(32)` |   | `false` |  
`account_name` | The account name of the user | `string(1..128)` |   | `false` |  
`account_realm` | The account realm of the user | `string(4..253)` |   | `false` |  
`credentials` | A hash of the user credentials | `string(1..64)` |   | `true` |  
`method` | The hash method | `string('md5' \| 'sha')` | `md5` | `false` |  
`phone_number` | A phone number assigned to the users account | `string(1..64)` |   | `false` |  



## Create

> PUT /v2/user_auth

```shell
curl -v -X PUT \
    -H "Content-Type: application/json" \
    -d '{"data":{"credentials":"{CREDENTIALS_HASH}", "account_name":"{ACCOUNT_NAME}", "method":"[md5|sha]"}}' \
    http://{SERVER}:8000/v2/user_auth
```

Where `{CREDENTIALS_HASH}` is MD5 or SHA1 hash of `{username}:{password}`.

#### Creating MD5 User/Pass credentials hash

```shell
$ echo -n 'john@example.com:m32c6NfqYEt' | md5sum
82a2dc91686ec828a67152d45a5c5ef7  -
```

#### Creating SHA1 User/Pass credentials hash

```shell
$ echo -n 'john@example.com:m32c6NfqYEt' | sha1sum
055cf886cb9b5c5867083463867c527ace0f8ecc  -
```

**Responses**

```json
{
    "auth_token": "{AUTH_TOKEN}",
    "data": {
        "account_id": "{ACCOUNT_ID}",
        "apps": [],
        "is_reseller": true,
        "language": "en-US",
        "owner_id": "{OWNER_ID}",
        "reseller_id": "{RESELLER_ID}"
    },
    "request_id": "{REQUEST_ID}",
    "revision": "{REVISION}",
    "status": "success"
}
```

## Fetch Token Auth Information

> GET /v2/user_auth/{AUTH_TOKEN}

```shell
curl -v -X GET \
    -H "X-Auth-Token: {AUTH_TOKEN}" \
    http://{SERVER}:8000/v2/user_auth/{AUTH_TOKEN}
```

```json
{
    "data": {
        "account_id": "{ACCOUNT_ID}",
        "owner_id": "{USER_ID}",
        "method": "cb_user_auth",
        "id": "{AUTH_TOKEN}",
        "reseller_id": "{RESELLER_ID}",
        "is_reseller": false,
        "account_name": "{ACCOUNT_NAME}",
        "language": "en-us",
        "apps": [{
            "id": "8bda62bf7ccf8f8acc219d5d2c515376",
            "name": "accounts",
            "api_url": "http://192.168.0.2:8000/v2/",
            "label": "Accounts Manager"
        }, {
            "id": "99d5f033f0a4176640f9bf1c4e81abed",
            "name": "numbers",
            "api_url": "http://192.168.0.2:8000/v2/",
            "label": "Number Manager"
        }, {
            "id": "0306d5162bad2c7a951b6842483f73cd",
            "name": "voip",
            "api_url": "http://192.168.0.2:8000/v2/",
            "label": "Smart PBX"
        }]
    },
    "auth_token": "{AUTH_TOKEN}",
    "status": "success"
}
```

## Password Recovery

Sometimes it is necessary to recover a password.
Similar to user authentication, you can supply the account realm, the account name, or a phone number associated with the account to send a password reset to the user's email.
This email will contain a link that one then click to verify identity & proceed with recovery.

A user that another application signs in gets no email, and the response is the same as for an unknown username. These are the users whose `ui_metadata.origin` is the name in a method listed in `system_config/crossbar.auth` `external_auth_methods`: `example` for `cb_example_auth`. A reset would give them a token that the restrictions for that method do not apply to.

A user who may not sign in gets no email either, with the same response: the user or the account is disabled, the account has expired, or the request does not come through a proxy in `allowed_proxy_ips`. The same is checked when the link is used, and the response is then the same as for an unknown `reset_id`.

A link works once, for as long as `reset_id_expiry_s` in `system_config/crossbar` says, an hour by default.

The email's link leads to the `ui_url` of the request, and nobody has to log in to ask for one. So `ui_url` has to be the address of a UI that the system knows, or lie under it:

- `https://` and the `domain` in the [whitelabel settings](ref/whitelabel.md) of the user's account, or of any account above it. This needs no other setting. If the domain belongs to an unrelated account, no email is sent, with the response for an unknown username.
- One of the URLs in `password_reset_ui_urls` in `system_config/crossbar`, for the users of every account. The list is empty by default.

Any other `ui_url` gets a 400. A UI that has no whitelabel domain, or is served over `http` or on a port that is not in the domain, has to be on the list. Enter its address as a user's browser shows it:

```shell
curl -v -X PATCH \
    -H "X-Auth-Token: {AUTH_TOKEN}" \
    -H "Content-Type: application/json" \
    -d '{"data":{"default":{"password_reset_ui_urls":["https://ui.example.com"]}}}' \
    http://{SERVER}:8000/v2/system_configs/crossbar
```

#### Schema

Send a reset-your-password email via user credentials



Key | Description | Type | Default | Required | Support Level
--- | ----------- | ---- | ------- | -------- | -------------
`account_name` | The account name of the user | `string(1..64)` |   | `false` |
`account_realm` | The account realm of the user | `string(1..64)` |   | `false` |
`phone_number` | A phone number assigned to the user's account | `string(1..64)` |   | `false` |
`ui_url` | The UI's root URL | `string(14..2000)` |   | `true` |
`username` | The user's username | `string(1..254)` |   | `true` |


#### API request

> PUT /v2/user_auth/recovery

```shell
curl -v -X PUT \
    -H "content-type: application/json" \
    -d '{"data":{"username":"API_USERNAME", "account_realm":"ACCOUNT_REALM", "ui_url": "{UI_URL}"}}' \
    http://{SERVER}:8000/v2/user_auth/recovery
```

```json
{
    "auth_token": "{AUTH_TOKEN}",
    "data": {},
    "request_id": "{REQUEST_ID}",
    "revision": "{REVISION}",
    "status": "success"
}
```

## Execute link from email account recovery

Send the `{RESET_ID}` collected in the recovery-email.

Where `multi_factor` is enabled for `cb_user_auth`, the answer is a 401 with a `multi_factor_request`, as for a login. Send the request again with the user's `multi_factor_response` next to the `reset_id`. The link is not used up until there is a token.

> POST /v2/user_auth/recovery

```shell
curl -v -X POST \
    -H "X-Auth-Token: {AUTH_TOKEN}" \
    -d '{"data": {"reset_id": "{RESET_ID}"}}'
    http://{SERVER}:8000/v2/user_auth/recovery
```

**Responses**

#### Success

```json
{
    "auth_token": "{AUTH_TOKEN}",
    "data": {},
    "request_id": "{REQUEST_ID}",
    "revision": "{REVISION}",
    "status": "success"
}
```

#### Unknown `{RESET_ID}`

```json
{
    "auth_token": "{AUTH_TOKEN}",
    "data": {
        "user": {
            "not_found": {
                "cause": "{RESET_ID}",
                "message": "The provided reset_id did not resolve to any user"
            }
        }
    },
    "error": "500",
    "message": "invalid request",
    "request_id": "{REQUEST_ID}",
    "status": "error"
}
```

## Impersonate a User

You can impersonate as another user in your sub account if you're already is logged in as an admin in your master account. This features a useful way to login as your customer to debug/test issues with the user system's point of view.

The new token names the account and the user who logged in as `original_account_id` and `original_owner_id`. Impersonating another user with that token keeps them as they are, so they always name the one who logged in.

> PUT /v2/accounts/{ACCOUNT_ID}/users/{USER_ID}/user_auth

```shell
curl -v -X PUT \
    -H "Content-Type: application/json" \
    -d '{ "action": "impersonate_user", "data": {} }' \
    http://{SERVER}:8000/v2/accounts/{ACCOUNT_ID}/users/{USER_ID}/user_auth
```

### Impersonate user while using proxy based auth

If using api token based authentication it is not possible to do proxy based auth. To combat scenario where child account access needs proxy based auth, the request can include the following data to create auth token which utilizes proxy based auth and uses account's allowed proxy list.

> PUT /v2/accounts/{ACCOUNT_ID}/users/{USER_ID}/user_auth

```shell
curl -v -X PUT \
    -H "Content-Type: application/json" \
    -d '{ "action": "impersonate_user", "should_check_originating_proxy":"true", "data": {} }' \
    http://{SERVER}:8000/v2/accounts/{ACCOUNT_ID}/users/{USER_ID}/user_auth
```


**Responses**

A standard Crossbar authentication token.

```json
{
    "auth_token": "{AUTH_TOKEN}",
    "data": {
        "account_id": "{ACCOUNT_ID}",
        "apps": [],
        "is_reseller": true,
        "language": "en-US",
        "owner_id": "{OWNER_ID}",
        "reseller_id": "{RESELLER_ID}"
    },
    "request_id": "{REQUEST_ID}",
    "revision": "{REVISION}",
    "status": "success"
}
```

## User authentication combined with proxy server based authorization

In certain cases it may be necessary to only have user requests coming from certain proxy servers, for this we can use `allowed_proxy_ips` in either user or account doc. 

e.g. we have proxy server with ip of 10.2.11.11 and we only want to allow requests coming from that proxy server to be authorized

For this we can patch either account or user doc with `"allowed_proxy_ips": ["10.2.11.11"]`

> PATCH /v2/accounts/{ACCOUNT_ID}/users/{USER_ID}

```shell
curl -v -X PATCH \
    -H "X-Auth-Token: {AUTH_TOKEN}" \
    -H "Content-Type: application/json" \
    -d '{"data":{"allowed_proxy_ips": ["10.2.11.11"]}}' \
    http://{SERVER}:8000/v2/accounts/{ACCOUNT_ID}/users/{USER_ID}
```

After patching we can validate the feature to be working by sending api request from trusted proxy ip and it should resolve.

Sending request from untrusted proxy ip e.g. 10.2.11.12 will results in 403 forbidden.

Getting any request from untrusted proxy after token being generated from trusted proxy server will also results in 403.

In case of user impersonation we transfer the claims to new token so still keeping proxy based authentication intact.

### Potential Issues

There could be a potential issue if a malicious person gets hold of credentials and proxy list they can spoof proxy and use `X-Forwarded-For` header to send correct credentials with proxy list. This can be resolved by using auth mechanism for proxies where proxy-id is sent with request coming from authorized proxies.

Potetial issue was discovered where checking only Account Token can lead to user bypassing impersonation proxy restrictions, change was made to make sure both Account Id and User Id tokens are considered. The code for impersonation does not go into logic for user based authorized ip checking.