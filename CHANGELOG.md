# Changelog

All notable changes to Reprise are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and releases are
`v*` tags on `main`.

## [Unreleased]

### Added

- `kazoo_numbers`: `lnp_provider` in `system_config/number_manager`, or a
  reseller's own, names the module that looks up numbers for a port request:
  whether they can be ported and which carrier has them. `knm_telnyx2_lnp` asks
  Telnyx and `knm_bandwidth2_lnp` asks Bandwidth. There is no default. See
  "LNP lookups" in
  [core/kazoo_numbers/doc/README.md](core/kazoo_numbers/doc/README.md).
- `crossbar`: a portability lookup takes at most 100 numbers, and a token of
  the account for each, from the `lnp_lookup` buckets in
  `system_config/token_buckets`. Only super duper admins are told which carrier
  was asked and what it said.
- `kazoo_numbers`: `port_providers` in `system_config/number_manager`, or a
  reseller's own, lists the modules that port numbers in, each through the API of
  a carrier. A number goes to the first of them, to the one its request names, or
  to the one an admin chooses for it, so that a request can be split between
  carriers. Orders are drafted when a customer submits a port request, and an
  admin reviews and submits them. From then on the request takes its date from
  the carrier, and its numbers are put in service when the carrier has ported
  them. `knm_telnyx2_port` does this with Telnyx and
  `knm_bandwidth2_port` with Bandwidth. There is no default, and
  without a provider ports are carried out by hand as before. Refresh the
  views of the `port_requests` database after an upgrade. See "Port orders" in
  [core/kazoo_numbers/doc/README.md](core/kazoo_numbers/doc/README.md).
- `crossbar`: `/port_requests/{id}/carrier`, where a super duper admin sees the
  orders of a port request at the carriers, assigns its numbers, submits, checks
  and cancels the orders, and writes to the carriers. See "Port through the APIs
  of the carriers" in
  [applications/crossbar/doc/port_requests.md](applications/crossbar/doc/port_requests.md).
- `callcenter`: a `wallboards` Crossbar API, which stores the settings of the
  screens that show live queues to a room: the queues, the numbers and the
  limits at which they change colour. See
  [applications/crossbar/doc/wallboards.md](applications/crossbar/doc/wallboards.md).
- `callcenter`: `GET /v2/accounts/{id}/queues/{id}/stats` answers what a queue
  has done since midnight in the account's timezone: the calls answered and
  abandoned, the average wait and the service level. A queue's new
  `service_level` setting says how soon a caller should be answered and how
  often, 80% within 20 seconds unless it is changed. A wallboard can show the
  new numbers. See "Fetch a queue's totals for today" in
  [applications/crossbar/doc/queues.md](applications/crossbar/doc/queues.md).
- `crossbar`: a `service_plans` API, where a superduper admin makes and changes
  the plans of the master account or a reseller. Plans could be put on an
  account before, but only written straight to the database. A cluster that has a saved
  `autoload_modules` list needs
  `sup crossbar_maintenance start_module cb_service_plans`. See
  [applications/crossbar/doc/service_plans.md](applications/crossbar/doc/service_plans.md).
- `kazoo_services`: a service plan can carry `entitlements`, and an account on
  such a plan is enrolled in the capabilities it lists and in no others,
  whatever its own enrollments or its reseller's overlay say. An account whose
  plans have no `entitlements` keeps its own enrollments, as before.

- `callcenter`: a television can show a wallboard with nobody signed in to
  it. It shows a code from `/v2/wallboard_display`, an account administrator
  adds it with that code at `/v2/accounts/{id}/wallboard_screens`, and it is
  then given a token of its own. Token restrictions, installed when the
  application starts, let that token read the account's queues, agents and
  wallboards and nothing else. Removing the screen ends it. After an upgrade,
  refresh the account databases' views so that the screens can be listed. See
  [applications/crossbar/doc/wallboard_screens.md](applications/crossbar/doc/wallboard_screens.md)
  and
  [applications/crossbar/doc/wallboard_display.md](applications/crossbar/doc/wallboard_display.md).
- `blackhole`: token restrictions can say what a websocket may subscribe to,
  under an endpoint named `blackhole`. Restrictions without one leave
  websockets as they were. See
  [applications/crossbar/doc/token_restrictions.md](applications/crossbar/doc/token_restrictions.md).
- `crossbar`: the metadata of an account response has `reseller_name`, the name
  of the account in `reseller_id`. An account may not read its reseller's
  document, so its users could not be shown who their reseller is.
- `crossbar`: `provisioning_internal_url` in `system_config/provisioner` is
  where device and account changes are sent, for a provisioner that Crossbar and
  UIs reach at different addresses. It is not in the token response. Without it
  they go to `provisioning_url`, as before, which UIs are still given.

### Changed

- Bandwidth v2 (`knm_bandwidth2`): requests are signed in with an access token.
  `client_id` and `client_secret` in `system_config/number_manager.bandwidth2`
  replace `api_username` and `api_password`, which Bandwidth stopped accepting
  on December 2, 2026. Set them to those of an API credential from the Bandwidth
  dashboard.
- `tasks`: old port requests that are `pending`, or have orders that are still
  open at a carrier, are no longer deleted by the cleanup.
- `kazoo_directory`: a call to a number that is being ported completes its port
  request only when the whole port was carried out by hand. When orders were
  submitted through a carrier's API, the carrier is asked which numbers have
  moved, and a number of that request that was ordered by hand is put in service
  on its own.
- `crossbar`: moving a port request to another state answers with a `409`
  `datastore_conflict` when the request was changed at the same time, and with a
  validation error instead of a `500` when its port authority is not known.
- `callcenter`: a user on a queue is an agent. They used to need a
  `call_center` object on their user document as well, and without one the
  `agents` API did not list them or let them log in, and do-not-disturb did
  not log them out. The object is now only for settings of their own, such as
  a PIN or a ring time. Nobody needs to change existing queues. A user taken
  off their last queue who has no settings is no longer an agent and is
  logged out five minutes after the last change to the account's queues. See
  "About Agents" in
  [applications/crossbar/doc/agents.md](applications/crossbar/doc/agents.md).

### Removed

- `crossbar`: `GET phone_numbers/prefix?city=` and
  `POST phone_numbers/locality`. Both asked the phonebook, a private 2600Hz
  service nobody else can run. Listing the numbers of an account no longer
  asks it for their localities either. A locality already saved on a number is
  still shown. The settings `number_manager.locality.url`,
  `crossbar.phone_numbers.phonebook_url` and
  `crossbar.phone_numbers.default_country` have no use left and can be deleted.
- `kazoo_numbers`: the `knm_other` carrier, which searched, ordered and checked
  numbers through the same phonebook. Numbers imported by a resource job for a
  system resource now get `knm_inventory`; with `knm_other` the import of a new
  number failed unless a phonebook was configured. Numbers already saved with
  `knm_other` go on routing and can be released.
  `sup kazoo_numbers_maintenance carrier_module_usage` counts them, and
  `sup kazoo_numbers_maintenance convert_carrier_module knm_other knm_inventory`
  moves them. A service plan that charges for `number_carriers.knm_other` has to
  name `knm_inventory` instead. Take `knm_other` out of the settings
  `number_manager.carrier_modules` and
  `number_manager.all_available_carrier_modules` where they are saved. The
  `number_manager.other` settings have no use left and can be deleted.
  `phone_numbers/check` now answers `error` for every number, because no other
  carrier that comes with Reprise implements the check.

### Security

- `blackhole`: only a superduper admin can subscribe to `conference.command`.
  The key of a command does not say whose conference it is for, so any token
  could follow the commands of a conference of another account by its id, and
  those of all conferences with `#`.
- `blackhole`: `bh_notifications`, which is not started by default, gives a
  subscription the notifications of its own account. It used to give everyone
  the notifications of all accounts, such as the numbers of missed callers.
- `blackhole`: `unsubscribe` removes only what the websocket itself subscribed
  to. Any token could unsubscribe another account's binding, and the websockets
  of that account on the same node then got no more of its events, without an
  error. The same happened to a websocket with two subscriptions to the same
  events, such as `callcenter.*.{ID}` and `callcenter.agent.{ID}`, when it ended
  one of them, and to two websockets that asked for the same events in different
  words: `notifications.sip.*` and `notifications.sip.missed_call`, or
  `fax.object.doc_created` and `object.doc_created.fax`.
- `blackhole`: a subscription is refused when its account cannot be checked. It
  was allowed when the check crashed, such as while the cache of the database
  restarted, and then gave the events of any account.
- `blackhole`: only a superduper admin can subscribe to the events of all
  conferences of an account with `#` as the conference id, as with `*`.
- `blackhole`: `fax.object.{ACTION}` takes `doc_created`, `doc_edited`,
  `doc_deleted` and `*`, as `object.{ACTION}.fax` does. Others, such as
  `created`, were accepted and gave no events, and unsubscribing from one
  stopped the `doc_created` events of other websockets of the account.
- `port_requests`: a port request is only given to the account that made it, the
  accounts above it, its port authority and a superduper admin. The requests of
  all accounts are in one database, and any token that knew the id of a request
  could read, change or submit it through its own account. Others are now
  answered that it does not exist.
- `port_requests`: once a request is submitted, only the port authority can
  `PATCH` it; the account can still add comments. The numbers a `PATCH` adds are
  checked as those of a new request are. See "Patch a port request" in
  [applications/crossbar/doc/port_requests.md](applications/crossbar/doc/port_requests.md).
- `port_requests`: once a request is submitted, only the port authority can
  replace an attachment, with a `POST` or with a `PUT` of the same name. The
  account can still add others.
- `port_requests`: the answer to a `PATCH` without comments, and the list for a
  number (`by_number`), no longer hold the private comments of the port
  authority.
- `GET /accounts/{id}/services/available` with `details=true`, a filter or
  `fields` gives a reseller's service plans whole, prices included, only to
  that reseller and to a superduper admin. Any token for the account could read
  them. Others now get the name, description, category and `entitlements` of
  each plan. See
  [applications/crossbar/doc/services.md](applications/crossbar/doc/services.md).
- An account's API key is no longer added to the metadata of an account
  response (`include_api_key=true`, or `expose_api_key` in
  `crossbar.accounts`) when the token's restrictions deny
  `GET /accounts/{id}/api_key`. See "Restricting access to an account's API
  key" in
  [applications/crossbar/doc/token_restrictions.md](applications/crossbar/doc/token_restrictions.md).
  When the key is asked for, the `ETag` and `revision` of the account response
  now say whether it is included, so a cached copy with the key is not reused
  for a token that may not read it.
- A token whose restrictions allow `PATCH` but not `POST` on a user can no
  longer change how that user signs in: the username, email, password, level
  and the like. It used to be able to set a password, sign in with it and get
  a token without its own restrictions. Rules that are meant to allow this
  need `POST` as well. See "Letting a token change a user's settings but not
  how they sign in" in
  [applications/crossbar/doc/token_restrictions.md](applications/crossbar/doc/token_restrictions.md).
  Users who signed in with their own password may still change it. Such a token
  can no longer change `ui_metadata` either, apart from `ui` and `version`.
- `/users/{USER_ID}` now answers 404 when the id belongs to a document that is
  not a user. It used to open, and with a `PATCH` or `POST` save, any document
  of the account by its id, whatever the token's restrictions said about that
  kind of document.
- A user that another application signs in can no longer reset their password
  in Crossbar and get a token without the restrictions for that application's
  method. These are the users whose `ui_metadata.origin` is `example` when
  `cb_example_auth` is in `external_auth_methods`. See "Password Recovery" in
  [applications/crossbar/doc/user_authentication.md](applications/crossbar/doc/user_authentication.md).
- A disabled user can no longer reset their password and get a token. No email
  is sent, and a link sent before the user was disabled no longer works. The
  responses are the same as for an unknown username and an unknown `reset_id`.
  The same goes for a user of a disabled or expired account, and for a request
  that does not come through a proxy in `allowed_proxy_ips`.
- The link in a password reset email leads only to a UI the system knows: the
  whitelabel `domain` of the user's account or of an account above it, over
  `https`, or a URL on the new list `password_reset_ui_urls` in
  `system_config/crossbar`. It used to lead wherever the request said, and nobody
  has to log in to make that request, so an outsider could have a user sent a
  genuine email with a link to a site of their own and sign in with what the
  click gave them. **If your UI is not on a whitelabel domain, add its address to
  the list when you upgrade: no reset is sent from it until then.** See "Password
  Recovery" in
  [applications/crossbar/doc/user_authentication.md](applications/crossbar/doc/user_authentication.md).
- The link of a password reset works once. It used to give a new token each
  time it was used, for an hour.
- The link of a password reset no longer signs in a user who has a second factor
  without it. It used to skip `multi_factor`, so access to the user's mailbox
  was enough. `POST /v2/user_auth/recovery` now answers with the same
  `multi_factor_request` as a login, and takes the same `multi_factor_response`.
- `notifications` webhooks no longer send the link of a password reset, or the
  password of a new user, which only version 1 hooks still sent. An integration
  that took either from a webhook has to get it another way.
- The preview of a notification goes to the user who asks for it and to nobody
  else. It used to go to any address in the request, with the sender, the
  subject and the text of the request, so any account could send email of its
  own to anybody through the system's mail relay. An account also gets only 20
  previews an hour (`previews_per_hour` in `system_config/crossbar.notifications`).
  Update `teletype` and `crossbar` together. See "Preview a new template" in
  [applications/crossbar/doc/notifications.md](applications/crossbar/doc/notifications.md).
- Crossbar no longer logs the values it adds to response metadata, which
  included the account's API key.
- Most of the places that logged auth tokens, API keys, basic auth credentials
  or password reset ids no longer do. Crossbar logged the query string of each
  request at level `info`, with an `auth_token` or `token` in it. With `debug`
  on it also logged them from the `Authorization` header, the request body and
  the body of a refused request, and `kazoo_auth` and `blackhole` logged tokens
  too. A token in the path of `GET /v2/user_auth/{AUTH_TOKEN}` is still logged,
  and with `debug` on so are the values in a request that fails validation. Old
  logs may still hold tokens that are valid, and API keys do not expire.
- `blackhole` no longer repeats the token in the error for a token it refuses.
  The error is now `failed to authenticate token`, with nothing after it.
- The `knm_telnyx2` debug file, `/tmp/telnyx2.json`, no longer holds the
  request headers, which carry the API token. Delete the file from nodes that
  ran with `debug` on in `number_manager.telnyx2`.
- Impersonating a user with a token that itself came from impersonating one
  keeps `original_account_id` and `original_owner_id` as they were, so they
  always name the user who logged in. They used to name the user in between.
- `PUT /v2/auth` with the action `refresh_token` is refused with a 401 when the
  user or the account has been disabled or deleted since the token was issued.
  For an impersonated user the same goes for the user who logged in. Where
  `renew` was on, a token renewed in time used to keep working after that.
- `PUT /v2/auth/authorize` follows the same rules as `refresh_token`. It used to
  give a new token for any valid one, also when `renew` was off or the user or
  the account had been disabled, and it ignored `allowed_proxy_ips`. The new
  token had the method `cb_auth`, so restrictions for the old token's method no
  longer applied to it. It now keeps the method. A client that uses this
  request needs `renew` set to `true` for the method in `auth_modules`. See
  "Exchange a Token for a New One" in
  [applications/crossbar/doc/auth.md](applications/crossbar/doc/auth.md).
- Requests to number carriers check the server's certificate and its host name.
  Bandwidth, Simwood, Telnyx, VoIP Innovations, Voxbone and Dash E911 accepted
  any certificate, so somebody who intercepted the connection could read the
  carrier credentials and the E911 addresses of customers. If a carrier URL in
  `system_config` points at your own proxy, add the CA of its certificate to
  the system's CA bundle. The proxy has to speak TLS 1.2 or 1.3.
- A faxbox takes a custom email domain (`custom_smtp_email_address`) only when a
  TXT record in the domain's DNS names the account. Any account could set any
  domain that no other faxbox had, the realm of another account included, and
  then got the documents that account's users emailed to be faxed. Faxboxes keep
  the domains they have, so look for ones that are not the account's own. See
  "Custom domain" in
  [applications/crossbar/doc/faxboxes.md](applications/crossbar/doc/faxboxes.md).
- Email is only sent through a relay whose TLS certificate is valid. This
  applies where `smtp_client` has `tls` set to `always` or `if_available`, or
  has `use_ssl` on. Any certificate used to do, so somebody who intercepted the
  connection could read the emails and the relay's password. Before you
  upgrade, check that the relay's certificate comes from a CA in the system's
  CA bundle and names the host in `relay`. If it does not, no email is sent.
  With `no_mx_lookups` set to `false` the certificate still has to name
  `relay`, not the mail server its MX record points to. The new setting
  `verify_certificate` turns the check off. `if_available` still sends without
  TLS when the server does not offer it, which somebody on the connection can
  bring about, so `always` or `use_ssl` is safer. See "Using TLS" in
  [applications/teletype/doc/maintenance.md](applications/teletype/doc/maintenance.md).
- Caller name lookups (`cnam`) over HTTPS and the `nomorobo` callflow action
  check the server's certificate and its host name. They send the service's
  credentials and the caller's number. If `http_url` in the `cnam`
  configuration points at a server of your own, add the CA of its certificate
  to the system's CA bundle.
- Teletype no longer logs the password of the mail relay. It was in the log for
  each email sent without `STARTTLS`.
- `kazoo_auth` no longer logs a token it cannot parse.
- Email to fax: an address in a faxbox's `smtp_permission_list` allows only
  that address. Every entry was used as a regular expression that could match
  any part of the sender's address, so `pat@example.com` also let in
  `pat@example.com.attacker.net`. Regular expressions still work, but have to
  match the whole address. Before you upgrade, look for entries that name only
  a part of one: `@example.com` has to become `.*@example\.com`. An entry that
  is not a valid expression is skipped, where it used to end the SMTP session.
  See "Allowed Senders" in
  [applications/fax/doc/faxbox.md](applications/fax/doc/faxbox.md).
- Email to fax: an account gets at most 20 documents an hour about emails from
  senders who are not allowed (`smtp_refusals_logged_per_hour` in
  `system_config/fax`). Each such email used to leave one, so anybody who could
  reach the SMTP server could fill the account's database.

### Removed

- The client of 2600Hz's phonebook service, which is private to 2600Hz: port
  requests and their comments are no longer sent to it, and it no longer looks
  up numbers. `system_config/crossbar.phonebook` and `system_config/phonebook`
  are not read any more and can be deleted. It was off unless enabled.

### Fixed

- `sup kazoo_media_maintenance import_prompts` (and `media_mgr_maintenance`)
  keeps the document of a prompt that has audio when a new upload fails. It
  deleted the document, so importing again into storage that refused to
  overwrite a file took every prompt away. An upload to storage outside CouchDB
  is no longer reported as an error.
- `GET /v2/phone_numbers` finds numbers for an E.164 prefix such as `+1800`.
  The country's dialling code was put in front of a prefix that already had it,
  so carriers were asked for `+1+1800`, and `knm_telnyx2` found nothing. An
  E.164 prefix that is not in the `country` searched (US by default), or has
  less than an area code after `+1`, now gets a 400.
- Email to fax: an email that arrives while the database does not answer gets a
  451 error, so that the sender's mail server tries again. It used to get
  `554 Not Found`, and the sender was told that a correct address does not exist.
- `GET /v2/accounts/{id}/queues/{id}/status` no longer answers `304 Not
  Modified` when the queue's callers or agents have changed. Its `ETag` was the
  revision of the queue document, so a browser that had cached one answer kept
  showing it until somebody edited the queue. The same goes for a queue's tiers
  and the names of the agents in them.
- `GET /v2/accounts/{id}/queues/{id}/status` lists a queue's agents before the
  account has had a caller. The node that dispatches an account starts doing so
  with its first caller, and until then the answer had no agents, whoever was
  logged in, and a live view showed the queue as unstaffed. When the
  dispatching node is too busy to answer, the agents are listed with a `null`
  `activity`, for not known; `status_resp` says so with `Busy`.
- `kazoo_numbers`: E911 through the Telnyx API v2 (`knm_telnyx2_e911`) works
  as Telnyx documents it. A successful registration used to be reported as a
  failure. A number now has the `e911` feature only once Telnyx reports the
  address active, a refused address answers 400 with Telnyx's reason, and a
  change that fails puts the previous address back. An error is logged when
  `e911_provider` names a module that does not exist, which includes the
  default. See "E911 through the Telnyx API v2" in
  [core/kazoo_numbers/doc/README.md](core/kazoo_numbers/doc/README.md).
- Telnyx API v1 (`knm_telnyx`): a failed connection gives the carrier error
  `no_response` instead of a crash. When an E911 address could not be assigned
  or removed, any error from Telnyx was a crash, and is now reported too.
- Bandwidth v2 (`knm_bandwidth2`): a failed connection while a number is
  ordered gives a carrier error instead of a crash.
- Crossbar: a request with a malformed, expired or otherwise invalid auth
  token is refused with a 401 without a crash in the log. Requests that need
  no token, such as a login, still work when an old one is sent along.
  `/v2/auth/tokeninfo` now answers 401 for such a token.
- Email to fax: an email to several numbers is faxed to each of them, and so is
  each email that a mail server sends over one connection. Only the last number
  and the last email used to be faxed, although all of them were accepted. One
  refused number no longer stops the others.
- Email to fax: a message is answered once its faxes are in the queue, and with
  a 451 when they cannot be saved, so that the sender's mail server tries again.
  It used to be accepted first, and was lost if the save failed or the node
  stopped. The attachment is converted when the fax is taken from the queue. If
  that fails, the sender gets the email for a fax that was not sent. See "How A
  Message Is Answered" in
  [applications/fax/doc/faxbox.md](applications/fax/doc/faxbox.md).
- `kazoo_fax`: a fax file that is made on demand is stored as the TIFF it is.
  The original document used to be stored under its name, so the next attempt
  to send the fax read that instead.

## [5.4.2] - 2026-12-18

### Added

- An ecallmgr node can be drained before it is stopped, so restarting it no
  longer leaves its calls without control. `sup -n ecallmgr
  ecallmgr_maintenance drain [Seconds]` stops new calls reaching the node,
  waits for the ones it has, and hands what is left to the other nodes. See
  [applications/ecallmgr/doc/draining.md](applications/ecallmgr/doc/draining.md).
- Every node answers `/live` and `/ready` over HTTP on port 8090
  (`KAZOO_HEALTH_PORT`). Probe with these rather than `kazoo ping`, which
  costs the node an atom per probe and in time reaches the atom limit, where
  the node aborts. Two nodes sharing a host need a port each. See
  [doc/configuration.md](doc/configuration.md#health-endpoints).
- Calls on global carrier resources can leave through the SBCs, so a carrier
  sees an SBC's public address. `global_resources_via_sbc` in the
  `stepswitch` configuration or `via_sbc` on a resource turns it on; both are
  off unless set. See "Sending calls out through the SBCs" in
  [applications/crossbar/doc/resources.md](applications/crossbar/doc/resources.md).
- Received faxes can be marked read and unread (`mark_read`, `mark_unread`),
  and `key_missing=read_at` lists only the unread ones. See "Mark A Fax Read
  Or Unread" in
  [applications/crossbar/doc/faxes.md](applications/crossbar/doc/faxes.md).

### Changed

- FreeSWITCH 1.11.5 with sofia-sip 1.13.20 (security fixes). FreeSWITCH no
  longer ships its own libsrtp, so the image builds against Debian's
  `libsrtp2` and carries it.
- A received fax is answered on G.711 (PCMU, then PCMA) and no longer on
  G.722. T.38 is unchanged.
- Kamailio sends presence NOTIFYs from one notifier process, within a second
  of the change. Changes inside that second go out as one NOTIFY with the
  latest state.
- Kamailio's broker connections are named after the node in the broker's
  connection list. Its relay exchange is `relay.<server id>` with exclusive
  queues, so a restart leaves none behind.

### Fixed

Broker restarts:

- A node consumes again as soon as its broker connection is back, not 30 s
  after the broker went away. Recordings, CDRs and calls were lost in
  between.
- ecallmgr takes originate requests again after a second broker outage. A
  listener with an extra queue the broker refuses to declare again drops that
  queue with a warning, where it used to retry hundreds of times a second and
  never come back.
- The call center no longer rings agents for callers who hung up during the
  outage, or offers a caller already in conversation to another agent.
  ecallmgr checks its channels and conferences against each media server once
  the broker is back.
- mod_reprise asks again for a `kazoo.conf` that nobody answered or that did
  not parse. Before, the media server kept its old configuration until the
  module was reloaded.
- Kamailio replaces an AMQP channel the broker closed, and one whose reply
  consumer the broker cancelled. New statistics count these:
  `kazoo:channels-closed`, `kazoo:publish-dropped` and
  `kazoo:consumers-cancelled`.

ecallmgr and mod_reprise:

- A restarted ecallmgr gets every registration back from the SBCs, so calls
  to its devices no longer fail with SUBSCRIBER_ABSENT until each phone
  registers again. This includes phones that registered just before it asked
  (`registrar_resync_delay_ms`) and phones that moved between SBCs.
- A restarted ecallmgr answers channel queries while it syncs channels with a
  media server. The sync used to block it for minutes under load. It also no
  longer drops live channels or keeps ended ones.
- Pickup, eavesdrop, registration and conference queries use the replies that
  came when one ecallmgr does not answer in time. A pickup in that case used
  to crash the call's control process.
- A callflow's own ringback is no longer replaced by the default when its
  bridge starts.
- mod_reprise restarts only what a changed `kazoo.conf` affects, and a
  restarted event stream keeps the events it had queued, CDRs among them.
- mod_reprise no longer leaks about 35 MB a day on every media server.

Kamailio:

- Memory no longer grows by about 12 kB with every presence NOTIFY, which
  ended with the kernel killing a process and the SBC dropping its calls.
- An AMQP message or websocket frame with a field of the wrong type is logged
  and dropped. It used to stop Kamailio.
- The dispatcher is no longer emptied when its table cannot be read, which
  answered every call "480 All servers busy".
- A BLF lamp no longer stays on ringing for a call answered right after it
  starts ringing, and a watcher no longer gets two NOTIFYs with one CSeq.
- Kamailio shuts down when one of the kazoo module's SIP workers dies,
  instead of running on without it. The module also has the fixes from
  2600Hz's 5.7.6 builds 10 and 11.

Applications:

- Faxes: a job the fax cluster refused to start is tried again on the next
  tick, not after 300 s, and a document URL that cannot be fetched is an
  error instead of a crash. `faxboxes/{FAXBOX_ID}/faxes/outgoing` lists the
  box's faxes; it was always empty.
- Inbox fax actions under `faxboxes/{FAXBOX_ID}/` or `users/{USER_ID}/` act
  only on a fax that box or user received.
- A node that restarts with no Ra data rejoins the fax cluster it left
  instead of starting a second one beside it.
- A blackhole subscription to objects in the monthly databases, such as
  `object.doc_edited.fax`, covers the two months before the current one and
  the next, and no longer goes quiet when the month turns.
- A feature code pressed quickly is no longer lost: konami handles a call's
  digits in the order they arrived. A transferor hears a ring tone when the
  configured ringback is a file, where there was silence.
- `GET /v2/accounts/{ACCOUNT_ID}/entitlements` works for the master account,
  where it answered 500.

### Security

- A forged paging bookmark could read other accounts' fax jobs from a fax
  box's listing, and could fill the node's atom table. A bookmark outside the
  listing's own range is now ignored.
- Kamailio checks a carrier's TLS certificate against the system CAs, and the
  name on it against the carrier's host name when it knows one. Before, it
  accepted any certificate. Calls sent through the SBCs over TLS to a carrier
  whose certificate is self-signed or carries another name now fail.

## [5.4.1] - 2026-11-26

### Changed

- Wideband audio by default: FreeSWITCH offers G722 first, and nothing
  settles a caller's codec before the callee answers, so late negotiation
  gives the caller the callee's codec. ecallmgr no longer plays a ringback
  to a caller not yet answered (new `default_transfer_ringback` for answered
  callers), and recordings with no `record_on_answer`/`record_on_bridge`
  start on answer. Clusters that stored Kazoo's `default_ringback` keep the
  old behaviour; see
  [applications/ecallmgr/doc/ringback.md](applications/ecallmgr/doc/ringback.md).
- FreeSWITCH 1.11.4 with sofia-sip 1.13.19 (security fixes), and
  Kamailio 6.1.6.
- Kamailio no longer reloads the dispatcher when a media server joins or
  leaves, which briefly answered every call "480 All servers busy".
- The call center runs each queued call as its own actor: it survives node
  and shard failures, rings all of an agent's devices at once, and uses a
  few AMQP channels per node rather than one per call.
- Better defaults: `konami` and the recordings API are on, the call center
  may hang up an agent's leg, and the FreeSWITCH image advertises
  `EXT_RTP_IP` to phones behind Kamailio (`LOCAL_NETWORK_ACL`). The compose
  deployment keeps call recordings and no longer runs out of CouchDB file
  handles.

### Fixed

- `callflow.resume` runs the resumed callflow.
- AMQP connections recover when the broker drops them or the connection
  registry restarts.

### Security

- Credentials (database, AMQP, Erlang cookie, storage keys) are no longer
  written to the logs.

## [5.4.0] - 2026-11-24

The initial public release. Reprise is based on Kazoo 5.4 (`VERSION`
5.4.0); this entry describes what differs from Kazoo 5.4 as 2600Hz
published it. See [doc/upgrading-from-kazoo.md](doc/upgrading-from-kazoo.md)
before moving an existing cluster.

### Added

- `freeswitch/mod_reprise`: an open FreeSWITCH module implementing the AMQP
  transport between FreeSWITCH and ecallmgr (the wire contract of 2600Hz's
  closed `mod_com_kazoo`): configuration and dialplan fetches, event
  streams, call control, originate, CDRs, presence dialog updates for BLF,
  `prompt://` media, recording upload, broker failover. Unit tests and
  native call-path regression tests run in the `reprise-freeswitch-dev`
  image.
- `tools/fs-contract-probe`: a fake FreeSWITCH node for checking the AMQP
  wire contract against a running `ecallmgr_extension`.
- `core/kazoo_gleam`: Gleam bindings to the Kazoo core (datastore,
  configuration, AMQP, Crossbar, callflow), with an in-memory fake for
  tests.
- `callcenter` (Gleam): call queues and agents, with six distribution
  strategies, periodic announcements, exit keys, breaks, a login lamp for
  BLF keys, eavesdrop, whisper and pickup, the `queues` and `agents`
  Crossbar APIs and the `callcenter` and `callcenter_agent` callflow
  actions. In the default application list.
- `stir` (Gleam): STIR/SHAKEN signing of outbound carrier calls and
  verification of inbound ones, keys generated and sealed under a
  key-encryption key (`STIR_KEK`), certificates through CSRs, STI-PA trust
  material with authenticated CRLs, the `/v2/stir` API and the
  `stir_shaken` callflow action. Off until enabled.
- `konami`: in-call metaflows, ported from Kazoo 4.x to 5.x.
- `kazoo_numbers`: a Telnyx API v2 carrier module.
- `system_config/pusher` `token_type_modules`: push modules for further
  token types without code changes.
- `system_config/crossbar.auth` `external_auth_methods`: token methods
  minted by other applications, listed in configuration.
- Container images built from this tree: `reprise` (both Erlang node
  types), `reprise-freeswitch` (with `reprise-freeswitch-dev`),
  `reprise-kamailio` and `reprise-monster-ui`, with `docker/build.sh` and
  `docker/test-security.sh`.
- Documentation: architecture, configuration, building, upgrading notes,
  and guides for metaflows, the call center and STIR/SHAKEN.

### Changed

- Erlang/OTP 28 (from OTP 26), with the dependencies moved to versions
  that build on it.
- Every source repository the build fetches is a fork under
  github.com/reprise-voice at a pinned commit or tag, selectable as a whole
  with `REPRISE_GIT_BASE`.
- The FreeSWITCH image builds FreeSWITCH v1.11.3 with patches for session
  handoff, intercept, early transfer, loopback replacement events, event
  flags, bridge ownership and inline `ring_ready` (the caller hears ringing
  as soon as a call is routed).
- Kamailio is built from the reprise-voice fork (Kamailio 6.1 with the
  `kazoo` and `db_kazoo` modules); `configs/kamailio` gains the files
  Kamailio 5.8 and 6.x need.
- Kamailio authorizes SUBSCRIBE against the watcher's own account, retires
  expired presence subscriptions exactly once, escapes published header
  values as JSON, enables the pusher role, and bounds its AMQP connect at
  ten seconds.
- Consistent-hash exchanges are declared for both RabbitMQ (`hash-header`)
  and LavinMQ (`x-hash-on`), and the call-id hash header is a string, so
  LavinMQ routes Kazoo's own call events.
- All images run as unprivileged users; Monster UI listens on 8080.
- The release image includes LibreOffice for office-document fax
  attachments, and the release no longer includes the GUI tools (`wx`,
  `observer`, `debugger`).
- Defaults that pointed at 2600Hz: new account realms are generated under
  `sip.example.com`, the mobile realm defaults to `mobile.example.com`, new
  faxbox addresses to `fax.example.com`, the SNMP `sysContact` is empty, and
  FreeSWITCH, ecallmgr and Kamailio send `Reprise` as their SIP User-Agent.
- A release is refused from a tree compiled for tests.

### Removed

- `kazoo_telemetry`, which sent cluster metrics to a 2600Hz endpoint, and
  its `system_config` schemas.
- The 2600Hz commercial documentation, KazooCon material, blog posts and
  App Exchange guides from `doc/`.

### Fixed

- A received fax is uploaded as soon as its document is saved.
- A webhook created disabled is not loaded.
- A pickup or park retrieval that moves media servers keeps its answered
  CDR.
- `ecallmgr_extension` re-initializes a media server that comes back with a
  new Core-UUID.
- Unset call recording settings inherit from the level below, and callflow
  defaults missing recording announcement settings.
- A digit pressed during `kz_endless_playback` is published at once.
- Kamailio publishes the surviving binding when a replaced contact
  unregisters.
