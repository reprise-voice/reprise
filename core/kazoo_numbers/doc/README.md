# Overview

The Kazoo number manager aims for the following:

1. Provide a consistent interface to number management
1. Abstract concepts of carriers, providers, converters, etc, to allow a more easily pluggable system
1. Simplify how numbers move from various states and between accounts


## Interface

### Numbers

The main entry point for number management is the `knm_number` module and its underlying `#knm_number{}` record.
From here, numbers can be fetched, created, moved, assigned, and more.

A number document should look something like this:

```json
{
   "_id": "+15556668743",
   "_rev": "6-8bed97b8a5bf5e89528a6d1b04bc0427",
   "pvt_db_name": "numbers%2F%2B1555",
   "pvt_state": "in_service",
   "pvt_ported_in": false,
   "pvt_module_name": "knm_bandwidth2",
   "pvt_modified": 63661152901,
   "pvt_created": 63658650265,
   "pvt_type": "number",
   "prepend": {
       "name": "My prepended name",
       "enabled": true
   },
   "cnam": {
       "inbound_lookup": true,
       "display_name": "My display name"
   },
   "pvt_assigned_to": "account0000000000000000000000002",
   "pvt_features": {
       "prepend": {
           "name": "My prepended name",
           "enabled": true
       },
       "inbound_cnam": {
           "inbound_lookup": true
       },
       "outbound_cnam": {
           "display_name": "My display name"
       }
   }
}
```

Numbers are stored in prefixed databases: `+15556668743` is stored in `numbers/+1555` with this id.
When a number is assigned to an account, this document is copied from the numbers database into the account's database.
When ownership changes to another account or when the number goes `available`, this account document is deleted.

Note: the number document in the numbers DB is the source of truth, above the one in account DBs.

Note: while a number document should exist in at most one account database, it is possible that a bug left some number documents in the wrong account databases.
Use the Sync button from the owning account, to delete these number documents from the wrong account database.

Run `sup kazoo_numbers_maintenance migrate {ACCOUNT_ID}` or a full migration to make sure these documents are all in sync on `{ACCOUNT_ID}` or throughout your system.
Do note though that this operation can take a long time, depending on the amount of accounts and numbers in your system.

#### Options

The `knm_number` API functions often take a second argument of options.
These are encapsulated in the `knm_options` module, including a handy `-type` for better type checking.


#### Bulk operations

When you want to perform operations on a list of numbers, `knm_ops` provides a nice way to do that, versus iterating over the list yourself.


### Phone Numbers

The `knm_phone_number` module (and `#knm_phone_number{}` record) represent the number document stored in the database and control logic for changing fields of the number document, as well as accessors for various fields.
The module/record are not meant to be used outside of the KNM library; instead it is wrapped in the `#knm_number{}` record and accessed via other modules.


### Carriers

The `knm_carriers` module provides the interface to the enabled carrier modules, allowing upper-level applications a single interface to interact with carriers.
The primary API concerns searching for, acquiring, and disconnecting numbers from the underlying carrier modules, as well as standardizing the results (including errors) across all carrier modules.

The `knm_gen_carrier` module is the Erlang behaviour which all carrier modules must implement.


### Providers

The `knm_providers` module provides the interface to feature provider modules.
Just as the `knm_carriers` module abstracts the carrier, `knm_providers` abstracts the provider modules, allowing providers to be added or removed without needing knowledge of which provider modules are in play.

The `knm_gen_provider` module is the Erlang behaviour which all provider modules must implement.


#### White-listing feature providers

Number features (such as `E911`, `CNAM`, `failover`) can be whitelisted and blacklisted.

One can set the lists in this hierarchical order (if set, one takes precedence over the next, number document first):

1. On the number document (`undefined` by default)
1. On the number's reseller account document (`undefined` by default)
1. In `system_config/number_manager`:
    * if `system_config/number_manager/providers` is set it will be used as the default list of allowed features
    * otherwise, the defaults of `"features"."allow"` are used
    * Note: local numbers are the only exception (see note below)

Each of these documents can both have a list of features allowed for use and forbidden from use:

1. On number document: they are the root fields `"pvt_features_allowed"` and `"pvt_features_denied"`
1. On reseller account document: the fields `"features"."allow"` and `"features"."deny"` under the `number_manager` category
1. In `system_config/number_manager`: the fields `"features"."allow"` and `"features"."deny"`

By default, here is what the `system_config/number_manager` document looks like:

```json
       ...
       "features": {
           "allow": [
               "carrier_name",
               "failover",
               "force_outbound",
               "prepend",
               "ringback"
           ]
       },
       ...
```

To make sure your system has these defaults, run [`sup kazoo_numbers_maintenance reset_allowed_features_to_defaults_on_system_config`](./maintenance.md#reset_allowed_features_to_defaults_on_system_config).

On migration, `sup kazoo_numbers_maintenance ensure_adminonly_features_are_reachable` is run. This ensures that admins have access to admin-only features and also keeps the possible manual settings of system_config.

There are more maintenance commands to manage number features for the different documents listed above.

##### On local numbers

Numbers that have `knm_local` (or `knm_mdn`) as a carrier are forbidden to have these `external` features:

* `CNAM` i.e. features named `"cnam"`, `"inbound_cnam"`, `"outbound_cnam"`
* `E911` i.e. the feature named `"e911"`
* `port`: the `"port"` feature only concerns numbers that were ported into the system

Note: if you want to set one or more of these features on numbers local to the system, you can either:

* change their carrier from `knm_local` to `knm_inventory` using the `"rename_carrier"` feature (cleanest)
* set the `system_config/number_manager/local_feature_override` boolean flag to `true` (fastest)


##### On admin-only features

Some features can only be edited or used by admins of the system:

* `"carrier_name"`: allows an admin to change numbers' carrier module name


#### Change feature provider modules

Features such as `E911` and `CNAM` can be provisioned by different providers (Telnyx', Vitelity's, ...).
These provider modules can be configured on the reseller document.

Here are their defaults and possible values:

* `"cnam_provider"`: `"knm_cnam_notifier"` (other possible values: `"knm_telnyx_cnam"`, `"knm_telnyx2_cnam"`, `"knm_vitelity_cnam"`)
* `"lnp_provider"`: not set (possible values: `"knm_telnyx2_lnp"`, `"knm_bandwidth2_lnp"`). It answers portability lookups, see below.
* `"port_providers"`: none (possible values: `"knm_telnyx2_port"`, `"knm_bandwidth2_port"`). They port numbers in through the APIs of carriers, see below.
* `"e911_provider"`: `"knm_intrado_e911"`, which is not part of this codebase (other possible values: `"knm_dash_e911"`, `"knm_telnyx_e911"`, `"knm_telnyx2_e911"`, `"knm_vitelity_e911"`)

!!! warning
    `"e911_provider"` has to be set to a module that exists on the system before E911 works. While it names one that does not, which includes the default, an address is saved on the number but registered with nobody: the save succeeds, the number does not get the `"e911"` feature, and an error is logged for each save.

`sup knm_providers set_e911_provider {MODULE}` sets the provider for the system, and `sup knm_providers set_account_e911_provider {MODULE} {ACCOUNT_ID}` for the reseller of an account. Both refuse a module that does not exist. A reseller's own value takes precedence over the system's.

So in order for a reseller's sub-accounts to be able to use Telnyx's E911 feature, one must:

1. Be allowed to edit the `"e911"` feature
1. Set `"e911_provider"` to `"knm_telnyx_e911"`

Then, these accounts' numbers which have an `"e911"` public field will be querying Telnyx' E911 services.

Changing the provider does not register the addresses that numbers already have. Each number has to be saved again for that.


##### E911 through the Telnyx API v2

`"knm_telnyx2_e911"` uses the `"token"` in `system_config/number_manager.telnyx2`. It registers an address with Telnyx, assigns it to the number, and sets the `"e911"` feature once Telnyx reports it active for the number.

* The provider is set per reseller, not per carrier. It looks the number up at Telnyx whatever its carrier module is, and saving an address on a number Telnyx does not carry fails with a `400`. A number in the `port_in` state is saved without the feature instead, and is registered when it is next saved after Telnyx has it.
* When Telnyx refuses an address, the save fails with a `400` that carries Telnyx's reason, in `message` and in `address.invalid.message`. Nothing is saved.
* Telnyx only takes an address in its own spelling: "40 Harbor Cir" and not "40 Harbor Circle". When it recognizes the address all the same, the save fails with a `400` named `multiple_choice`, with Telnyx's spelling in `multiple_choice.e911.details`. Nothing is saved until a request carries that address. A suite Telnyx says nothing about is kept in it.
* Telnyx may take a while to activate an address. The save checks `"emergency_poll_attempts"` times (5), `"emergency_poll_interval_ms"` apart (2000). If the address is not active by then, the number is saved without the `"e911"` feature. Saving it again later sets the feature if the address has become active, without registering it twice.
* If Telnyx fails the activation after the save, nothing is notified. The next save of the number tries again, and if that fails too, puts the last address that worked back.
* If Telnyx's reply to a change gets lost, the save looks at the number for as long as it waits for an activation. If it still cannot tell, the number is saved without the `"e911"` feature, both addresses are kept, and the next save finds out which one Telnyx has or sends the change again.
* Removing an address does not wait for Telnyx. If Telnyx is not done yet, the id of the address stays in the number's carrier data, under `"replaced_address_ids"`, and a later save of the number deletes the address.
* An address without a `"country"` is taken to be in `"default_country_code"` (`"US"`).
* In service plans the feature counts as `number_services.e911`, like that of any other provider.


#### LNP lookups

Before a number is ported in, `POST /v2/accounts/{ACCOUNT_ID}/port_requests/lnp_lookup` says whether it can be, and which carrier has it. `"lnp_provider"` in `system_config/number_manager` names the module that finds out. A reseller's own value takes precedence over the system's.

* `sup knm_providers set_lnp_provider {MODULE}` sets it for the system, and `sup knm_providers set_account_lnp_provider {MODULE} {ACCOUNT_ID}` for the reseller of an account. Both refuse a module that does not exist or cannot do lookups.
* There is no default. Without a provider a lookup fails with a `503` named `no_lnp_provider`.
* `"knm_telnyx2_lnp"` asks Telnyx, with the `"token"` in `system_config/number_manager.telnyx2`.
* `"knm_bandwidth2_lnp"` asks Bandwidth, with the `"client_id"`, `"client_secret"` and `"account_id"` in `system_config/number_manager.bandwidth2`.

One provider answers for all numbers, whichever carrier ports them in the end. Choose that of the carrier that gets most of the ports.

A provider is a module with the `knm_gen_lnp` behaviour.


##### LNP lookups through the Telnyx API v2

* `carriers` has one entry, `"telnyx2"`: whether Telnyx can take the number, and in `reason` why not. It says nothing about other carriers. Crossbar leaves out the name and the reason for all but super duper admins.
* When Telnyx refuses to check a list of numbers, it is sent again in halves, so that one number at fault does not lose the answer for the others.
* `losing_carrier` comes from Telnyx's number lookup, which Telnyx bills per number. How many an account can look up is limited, see [rate limiting](../../../applications/crossbar/doc/rate_limiting.md#number-portability-lookups).
* Which carrier has a number that was ported is licensed NPAC data. Telnyx gives it only to accounts it has approved as Permitted NPAC Users; ask Telnyx support for that. Other accounts get the carrier that the number's block was first given to, and the type of line it had there. `losing_carrier.is_confirmed` is `false` then.
* `rate_center` is left out, because Telnyx does not have it.
* A lookup takes 15 seconds at most. What Telnyx has not answered by then, or answers with an error, is left out of the reply. The lookup fails with a `502` when Telnyx answered nothing at all.


##### LNP lookups through the Bandwidth API v2

* `carriers` has one entry, `"bandwidth2"`: whether Bandwidth can take the number, and in `reason` why not. It is the check that `knm_bandwidth2_port` drafts its orders with.
* `losing_carrier` has the name and the SPID, and `rate_center` the name, state, LATA and tier. Bandwidth gives neither for a toll-free number, nor for one that it cannot take. It does not say whether the carrier is wireless.
* When Bandwidth refuses a check as a bad request, for example because it has too many numbers, it is sent again in halves.
* A lookup takes 15 seconds at most. What Bandwidth has not answered by then, or answers with an error, is left out of the reply. The lookup fails with a `502` when Bandwidth answered nothing at all.


#### Port orders

`"port_providers"` in `system_config/number_manager` lists the modules that carry out port requests, each through the API of one carrier. A reseller's own list takes precedence over the system's.

* `sup knm_providers set_port_providers {MODULE},{MODULE}` sets them for the system, and `sup knm_providers set_account_port_providers {MODULE},{MODULE} {ACCOUNT_ID}` for the reseller of an account. Both refuse a module that does not exist or cannot order ports.
* There is no default. Without a provider, port requests are carried out by hand.
* `"knm_telnyx2_port"` orders them from Telnyx, with the `"token"` in `system_config/number_manager.telnyx2`.
* `"knm_bandwidth2_port"` orders them from Bandwidth, with the credential and the site in `system_config/number_manager.bandwidth2`, see [Bandwidth2](./knm_bandwidth2.md).

A request goes to the first provider, unless it names the carrier of another in `winning_carrier`. When it names a carrier that has no provider, its numbers are ordered by hand.

An admin can have any number of a request go to another provider, or be ordered by hand, so one request can be split between carriers. Each carrier gets as many orders as it needs for its numbers. A number that is on a submitted order stays there until that order is canceled, which can be done for one order while the request and its other orders go on. When a submission got no answer, the number stays too, until the carrier says whether it has the order: it is never ordered twice. Canceling such an order asks the carrier first, and fails while the carrier does not say.

`knm_port_orders` does the rest, the same for every carrier:

1. When a request is `submitted`, its orders are drafted at the carriers and kept in line with the request. Nothing is ordered yet.
2. An admin reviews the request, assigns its numbers and has the orders submitted, all at once, through [`/port_requests/{PORT_REQUEST_ID}/carrier`](../../../applications/crossbar/doc/port_requests.md#port-through-the-apis-of-the-carriers). The request becomes `pending`.
3. When the carriers have confirmed the date of every order, the request becomes `scheduled`, with the first of these dates as `scheduled_date`.
4. When an order is ported, its numbers are put in service. The request becomes `completed` with the last of them. A number gets the carrier module of the provider that ported it, `knm_telnyx2` for Telnyx and `knm_bandwidth2` for Bandwidth, and nothing is bought. A number that was ordered by hand is put in service by its first call, or when somebody completes the request, which stays open until then.
5. When an admin cancels the whole port, the request becomes `canceled` once no order is under way. Numbers that had moved by then are in service, and those that had not are left on the request.

The `port_request` crawler of the `tasks` application asks the carriers how the orders are: every five minutes, and every minute from a day before the date of an order until it is ported. A call to a number that is on an order has it asked at once. Several nodes can run the crawler, because a node claims a request in the database before it changes anything.

What needs a person is an alert on the request, and a private comment, which goes to the port authority by email. The customer is not told, and the request keeps its state. That is so when the carrier refuses or cancels an order, when a date has passed by a day without the numbers being ported, when a carrier no longer finds an order that was submitted, when an order has a number that is not on the request, and when ported numbers could not be put in service. Only those that failed are named and left on the request.

When a carrier does not submit or cancel an order that somebody asked for, that is an alert too, but it is not mailed. It goes with the next try, or when the order gets another status.

An order that its carrier no longer finds is not taken for canceled, because that is also so for all orders when the settings name another account. When it really is gone, an admin cancels it.

##### Port orders through another carrier

A provider is a module with the `knm_gen_port_provider` behaviour, which says what each function has to do. It turns what the carrier has into orders of one form, and keeps to itself all that is particular to the carrier. Carriers can differ in this without a change to `knm_port_orders`:

* One order can take any numbers, or only those of one current carrier or one kind. The provider divides them.
* The carrier can delete drafts after a while, or have no drafts. Without them, the drafts are only kept here, and `place_order/4` makes an order of each when the request is submitted.
* An order that was refused can have to be submitted again, or be under way again as soon as it is corrected. It is only corrected when an admin submits it.
* `available_dates/1` is optional. Without it an admin can ask for any day.
* `comments/1` and `add_comment/2` are optional.

##### Port orders through the Telnyx API v2

* Telnyx splits the numbers of a request into several orders, by country, type and current carrier. The orders have the ID of the request as their `customer_reference`.
* The letter of authorization is the attachment `loa.pdf` or `form.pdf`, and the bill is `bill.pdf`.
* Telnyx deletes a draft after 30 days. It is made again while the request waits for review.
* Telnyx cancels an order that it refused when nobody corrects it for 14 days.
* Telnyx does not cancel an order in the last 48 hours before its date. Its answer is passed on.

##### Port orders through the Bandwidth API v2

* Bandwidth ports numbers of one current carrier and rate center together, so a request gets an order for each group that its portability check names. The orders have the ID of the request as their `customerOrderId`.
* Numbers that Bandwidth cannot port are named in an alert, with its reason. Send these to another carrier.
* The numbers go to the sub-account `"site_id"` and the location `"sip_peer"`. Toll-free numbers go to the RespOrg `"resp_org_id"`. Accounts that use Voice Configuration Packages need `"voice_configuration_package_id"`.
* Bandwidth deletes a draft that was not changed for 48 hours. It is made again while the request waits for review.
* Correcting a refused order submits it again.
* An order cannot be changed or canceled in the last 24 hours before its date.
* The search for orders and the notes are only documented for v1 of the API, so they are asked for there.


### Converters

The `knm_converters` module abstracts how numbers are normalized, classified, and reconciled.
The primary implementation is the regex-based system, but there are plans to integrate [libphonenumber](https://github.com/googlei18n/libphonenumber) as another backend.


### Services

Activating features, numbers, calculating charges -- anything involving an account's service plan and phone numbers -- is processed through `knm_services`.


### Errors

The `knm_errors` module takes various error returns from the knm modules and converts it to a normalized JSON error response for use by the higher-level code.


### Config

The `knm_config` module provides accessors for various system- and account-config values.
