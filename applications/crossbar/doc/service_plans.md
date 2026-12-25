# Service Plans

## About Service Plans

A service plan is what a reseller offers its accounts: the features an account on the plan gets and, optionally, what the reseller charges for. This endpoint makes and changes plans. The [services](./services.md) endpoint puts a plan on an account and takes it off again.

Only a superduper admin can use this endpoint, to read as well as to write. A reseller gets a `403`, for its own account too. It can still put the plans in its account on the accounts under it.

Plans live in the reseller's account, so the account in the path has to be a reseller or the master account. Any other account gets a `403`, with one exception. An account that used to be a reseller keeps its plans, and accounts can still be on them, so its plans can be read, changed and deleted. It cannot be given a new one.

#### Schema

A plan a reseller offers its accounts: the features it turns on and, optionally, what it charges for



Key | Description | Type | Default | Required | Support Level
--- | ----------- | ---- | ------- | -------- | -------------
`applications` | The applications available to an account on the plan, by application ID | `object()` |   | `false` |  
`asr` | Speech recognition settings of an account on the plan | `object()` |   | `false` |  
`bookkeeper.id` | ID of the bookkeeper document | `string()` |   | `false` |  
`bookkeeper.type` | The kind of bookkeeper | `string()` |   | `false` |  
`bookkeeper.vendor_id` | ID of the account that has the bookkeeper document | `string()` |   | `false` |  
`bookkeeper` | Which bookkeeper invoices the plan | `object()` |   | `false` |  
`category` | Groups plans in a list | `string(0..128)` |   | `false` |  
`description` | What the plan is, for the person choosing one | `string(0..1024)` |   | `false` |  
`entitlements` | The capabilities an account on the plan is enrolled in, by capability ID. An account on a plan with this object has no other enrollments. A plan without it leaves an account's own enrollments alone | `object()` |   | `false` |  
`im` | Messaging settings and rates of an account on the plan | `object()` |   | `false` |  
`limits` | Trunk and call limits of an account on the plan, unless the account has its own | `object()` |   | `false` |  
`merge.priority` | Order among plans with the same strategy | `integer()` |   | `false` |  
`merge.strategy` | Name of the merge strategy | `string('simple' \| 'recursive' \| 'cumulative')` |   | `false` |  
`merge` | How the plan is combined with others on the same account | `object()` |   | `false` |  
`name` | A friendly name for the plan | `string(1..128)` |   | `true` |  
`plan` | What the plan charges for, by category and then by item. A plan without prices leaves it out | `object()` |   | `false` |  
`ratedeck.id` | ID of the ratedeck | `string()` |   | `false` |  
`ratedeck.name` | Name of the ratedeck | `string()` |   | `false` |  
`ratedeck` | The ratedeck that prices an account's calls | `object()` |   | `false` |  



## Features

`entitlements` lists the [capabilities](./capabilities.md) an account on the plan is enrolled in:

```json
{
    "name": "Business",
    "description": "Phones and AI voice agents",
    "entitlements": {
        "attendant": {
            "enabled": true
        }
    }
}
```

* An account on a plan with `entitlements` is enrolled in what its plans list and in nothing else. Its own [enrollments](./entitlements.md), and the ones its reseller made for it in an overlay, are kept but have no effect. So an account cannot enroll itself in something its plan leaves out.
* An empty `entitlements` object enrolls an account in nothing. A plan without the key says nothing about features, and an account with only such plans keeps its own enrollments.
* An account with several plans gets what any of them enables.
* The capability still has to be offered by the system, and every account above has to be enrolled in it. A sub-account does not get its parent's plan.

A plan does not have to charge for anything. Leave `plan` out and nothing is invoiced.

### Exceptions for one account

To give one account a feature its plan leaves out, or keep one from it, override it in the account's services. Only the account's reseller or a superduper admin can. The override stays when the account moves to another plan.

> PATCH /v2/accounts/{ACCOUNT_ID}/services/overrides

```shell
curl -v -X PATCH \
    -H "X-Auth-Token: {AUTH_TOKEN}" \
    -d '{"data":{"entitlements":{"attendant":{"enabled":true}}}}' \
    http://{SERVER}:8000/v2/accounts/{ACCOUNT_ID}/services/overrides
```

An override has no effect on an account without a plan that has `entitlements`. A `POST` to the same path replaces every override, so to remove one, fetch them, take it out and `POST` the rest.

## List the plans of a reseller

> GET /v2/accounts/{RESELLER_ID}/service_plans

```shell
curl -v -X GET \
    -H "X-Auth-Token: {AUTH_TOKEN}" \
    http://{SERVER}:8000/v2/accounts/{RESELLER_ID}/service_plans
```

```json
{
    "data": [
        {
            "description": "Phones and AI voice agents",
            "entitlements": {
                "attendant": {
                    "enabled": true
                }
            },
            "id": "{PLAN_ID}",
            "name": "Business"
        }
    ],
    "status": "success"
}
```

## Create a plan

> PUT /v2/accounts/{RESELLER_ID}/service_plans

```shell
curl -v -X PUT \
    -H "X-Auth-Token: {AUTH_TOKEN}" \
    -d '{"data":{"name":"Business","entitlements":{"attendant":{"enabled":true}}}}' \
    http://{SERVER}:8000/v2/accounts/{RESELLER_ID}/service_plans
```

## Fetch a plan

> GET /v2/accounts/{RESELLER_ID}/service_plans/{PLAN_ID}

```shell
curl -v -X GET \
    -H "X-Auth-Token: {AUTH_TOKEN}" \
    http://{SERVER}:8000/v2/accounts/{RESELLER_ID}/service_plans/{PLAN_ID}
```

## Change a plan

A change reaches every account on the plan.

> POST /v2/accounts/{RESELLER_ID}/service_plans/{PLAN_ID}

```shell
curl -v -X POST \
    -H "X-Auth-Token: {AUTH_TOKEN}" \
    -d '{"data":{"name":"Business","entitlements":{}}}' \
    http://{SERVER}:8000/v2/accounts/{RESELLER_ID}/service_plans/{PLAN_ID}
```

## Patch a plan

> PATCH /v2/accounts/{RESELLER_ID}/service_plans/{PLAN_ID}

```shell
curl -v -X PATCH \
    -H "X-Auth-Token: {AUTH_TOKEN}" \
    -d '{"data":{"entitlements":{"attendant":{"enabled":false}}}}' \
    http://{SERVER}:8000/v2/accounts/{RESELLER_ID}/service_plans/{PLAN_ID}
```

## Delete a plan

A plan that is still on an account cannot be deleted. The answer is a `409` with the message `service_plan_in_use`, and `accounts` in the data says how many there are.

A user, a device or another document can also have the plan, in its own `service.plans`. The list of accounts on a plan does not show those, but they hold the plan back too. The data of the `409` then has `object_accounts`, the IDs of the accounts they are in. Every account is checked for this, so deleting a plan takes longer the more accounts there are.

> DELETE /v2/accounts/{RESELLER_ID}/service_plans/{PLAN_ID}

```shell
curl -v -X DELETE \
    -H "X-Auth-Token: {AUTH_TOKEN}" \
    http://{SERVER}:8000/v2/accounts/{RESELLER_ID}/service_plans/{PLAN_ID}
```

## List the accounts on a plan

Every account the plan is on, sorted by name. The list is not paged.

> GET /v2/accounts/{RESELLER_ID}/service_plans/{PLAN_ID}/assignments

```shell
curl -v -X GET \
    -H "X-Auth-Token: {AUTH_TOKEN}" \
    http://{SERVER}:8000/v2/accounts/{RESELLER_ID}/service_plans/{PLAN_ID}/assignments
```

```json
{
    "data": [
        {
            "id": "{ACCOUNT_ID}",
            "name": "Customer Inc"
        }
    ],
    "status": "su