# Changelog

All notable changes to Reprise are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and releases are
`v*` tags on `main`.

## [Unreleased]

### Added

- Received faxes can be marked read and unread, as in an inbox. `PUT
  faxes/inbox/{FAX_ID}` (also under `faxboxes/{FAXBOX_ID}/`) takes the
  actions `mark_read`, which sets `read_at` and `read_by` on the fax, and
  `mark_unread`, which removes them. Both can be repeated safely; marking
  read again keeps the first reader. Inbox listings carry the two fields, and
  `key_missing=read_at` lists only the unread faxes. See "Mark A Fax Read Or
  Unread" in `applications/crossbar/doc/faxes.md`.

- Every node answers HTTP on port 8090 (`KAZOO_HEALTH_PORT`) for an
  orchestrator's probes. `/live` answers whenever the node does and checks
  nothing it depends on. `/ready` answers 200 once the broker is connected
  and every application the node was told to start is running, and on an
  ecallmgr node once at least one media server is connected too; otherwise
  503 with the reasons. Probing with `kazoo ping` cost the probed node an
  atom per probe: `rel/nodetool` visits it under a name made of its own
  process id, and the node keeps every name it has seen. At the chart's
  probe rates that was 480 atoms an hour on ecallmgr, which reaches the
  default atom limit, where the runtime aborts, after about 88 days up.

- Calls on global carrier resources can leave through the SBCs, so a carrier
  sees an SBC's public address and not that of whichever media server holds
  the call. `global_resources_via_sbc` in the `stepswitch` configuration
  turns it on for all of them, and `via_sbc` on a resource overrides it. Both
  are off unless set. The audio still goes between the carrier and the media
  server. A Kamailio that should take no carrier calls needs `no-carriers`
  among its `KZ_NODE_TAGS`. See "Sending calls out through the SBCs" in
  `applications/crossbar/doc/resources.md`.

### Fixed

- A blackhole subscription to an object kept in the monthly databases, such
  as `object.doc_edited.fax`, heard only of changes in the month it was made
  in, so an edit to last month's fax reached no one and a subscription went
  quiet after the month turned. It now covers the two months before the
  current one, the current one and the next.

- Inbox fax actions under `faxboxes/{FAXBOX_ID}/` or `users/{USER_ID}/`,
  `forward` among them, act only on a fax that box received or that user
  owns, as the listing there shows. Any other fax is not found.

- Kamailio's memory no longer grows with every presence NOTIFY. db_kazoo,
  the SQLite driver for Kamailio's local database, left each query's
  statement on the connection until its result was freed, and the presence
  notifier makes its next database call before freeing its results, so the
  statement was never finalized. Every NOTIFY left one behind, about 12 kB
  that only a restart freed and that no Kamailio memory statistic showed.
  At 10 NOTIFYs a second, an office full of BLF keys, that is about 430 MB
  an hour, which would use up the load lab SBC's 6.6 GB in about 15 hours;
  the kernel then kills the notifier, and Kamailio stops and drops every
  call through it. `db_kazoo:cmd` counts the open statements and now reads 0
  between operations. A query after a failed one on the same connection no
  longer fails either: the failed statement's parameters were left counted
  and bound into the next one. The image pins the fork commit that has the
  fixes (reprise-voice/kamailio#7).
- After a broker restart a node consumes again as soon as its connection
  is back, instead of 30 s after the broker went away. A broker that
  shuts down closes each connection, and every channel on it ends with
  `connection_closing`. `kz_amqp_assignments` then left the dead channel
  on each consumer's assignment for a fixed 30 s before it looked for
  another. An assignment that still names a channel is not waiting for
  one, so the channels of a connection that returned sooner went to the
  pool and no consumer was given any. On a load lab the broker was back
  after 6 s and the nodes were connected after 11, but no queue was
  declared for 30. The queues are not durable, so what the media servers
  published in between was unroutable: at 2 calls a second, 41 recordings
  were never stored and stayed in FreeSWITCH's `/tmp`, their CDRs were
  never written, and calls were refused for want of a route. The
  assignment is now cleared when the channel goes, and the first channels
  of the next connection are given to the waiting consumers. The pool is
  not looked at when the channel goes, because the closing connection
  takes its unused channels too. It is still looked at 30 s later, which
  is what moves a consumer to another broker of the zone when the first
  does not return. Two things follow from a consumer waiting sooner. A
  channel that is gone by the time it is added is given to nobody: one
  opened as the connection closed was handed to a waiting consumer dead.
  A process that publishes after it lost its channel waits for the next
  one and publishes on it, from the moment the channel goes: for the
  first 30 s the publish used to go to the dead channel and was lost.
  The process answers nothing else while it waits, as it already did
  after those 30 s. The wait before the pool is looked at again
  can be set with `assignment_retry_period_ms` in the kazoo_amqp
  application's environment, which is how the test runs it short. What
  is published while the broker is down and the node is reconnecting is
  still lost.
- A node that restarts with no Ra data rejoins the cluster it left,
  instead of running a second one beside it. `kz_ra_formation`, which
  forms the cluster fax keeps its outbound jobs in, finds its peers in a
  `pg` group, and a `pg` group only shows nodes that are already
  connected. Nothing connected them: Ra sends to its peers without
  connecting, and a leader that stays leader never dials. So a follower
  whose pod was deleted came back, saw an empty group for 30 s, and
  started a cluster of its own under the same name, leading it in term 1
  while the old leader, also in term 1, still listed it as a member. The
  periodic check read "another leader lists this node" as "waiting for
  that leader's log" and left both running, and the check stops for good
  150 s after a server starts. The old leader had lost its quorum, so the
  next fax job it tried to start timed out after 5 s and went back to
  pending, and its AppendEntries crashed the new server with
  `leader_saw_append_entries_rpc_in_same_term`. When the leader was the
  one restarted, the member it left behind stayed without a leader. Each
  node now dials the members it knows of that are not connected, a server
  that leads is no longer taken for one waiting on another leader, and
  the periodic check starts again when a formation process joins the
  group. With two nodes and the stock waits: a follower back on a node
  the leader can reach is dialled within the 15 s check period and joins
  with no second cluster (it had the leader's log 15 s after booting);
  one that cannot be reached for 45 s gives up the cluster it started
  15 s after the nodes connect; and a restarted leader and the member it
  left are one cluster 45 s after it boots. Before, all three stayed
  split. The
  check's period and the wait before another try at forming are now
  settings, `ra.pg.check_period_ms` and `ra.pg.retry_sleep_ms`, beside
  `ra.pg.restart_sleep_ms`.

- An outbound fax job the fax cluster refused to start is offered again
  on the next tick. A tick locks an account's due jobs and asks the
  cluster to start a worker for each; a job it did not start went back
  to pending with the wait between two attempts to send it
  (`default_retry_period`, 300 s), although it had not been tried. When
  there was no server to take the command, or the machine said no, the
  job now goes back due at once. When the command got no answer in time
  it keeps the 300 s: it is still in the leader's log and may commit
  later and start a worker, and offering the job again meanwhile could
  give it a second one and send the fax twice. The error logged on the
  way, "failed to rollback to pending", listed the jobs that had been
  put back; it now lists the ones that could not be, which stay locked.

- A fax job whose document URL cannot be fetched no longer crashes the
  process saving it. `kz_fax_attachment:fetch_url/2` returned the result
  of its own log call, `ok`, when the URL answered anything but 200 or
  could not be reached, and `cb_faxes:prepare_attachment/4` crashed on it
  with `{case_clause,ok}`. It now returns an error, as its spec says.

- A feature code pressed quickly is no longer lost. konami took a call's
  events through a responder, which handles each one in a process of its
  own, so two events published together could reach the call's state
  machine in either order. A phone that sends `*2` as two SIP INFOs a few
  milliseconds apart sometimes has both digits taken off the channel in
  the same 20 ms frame, and the media server then publishes their DTMF
  events microseconds apart. When the `2` got ahead of the `*`, konami
  ignored the `2`, armed on the `*`, and disarmed at the digit timeout
  with nothing collected. The transfer never started and nothing was
  logged above debug. On a test platform taking 2 calls a second, 86 of
  1,050 codes reached konami with both digits within a millisecond and 2
  of them were reversed. Against a broker alone, with the schedulers
  loaded, 108 of 1,500 back-to-back codes were. konami's listener now
  relays a call's events itself, in the order the queue delivered them,
  as callflow already reads them: none of 1,050 reversed on the platform
  and none of 3,000 against the broker. Events that are not a call's
  still go to their responders.
- Kamailio no longer exits when an AMQP message has a field of the wrong
  type. The kazoo module read string fields such as `Event-Category`,
  `Msg-ID` and `Call-ID` out of each delivery without checking their type,
  and a number, a null or an object there ended its AMQP process and Kamailio
  with it. One such delivery on the `presence` exchange stopped every SBC
  consuming it until each was restarted. The delivery is now logged and
  dropped. The same goes for a websocket frame on the AMQP relay and for a
  publish from the Kamailio script. The image pins the fork commit that has
  the fix (reprise-voice/kamailio#6).
- A BLF watcher no longer gets two NOTIFYs with one CSeq when it refreshes
  its subscription while an update for the same presentity is being handled.
  The presence role ran `subs_db_mode 3` with `notifier_processes 0`, so the
  SIP worker answering the refresh and the AMQP worker handling the update
  each read the subscription's stored CSeq and version, added one, wrote it
  back and sent a NOTIFY; the watcher drops the second as a retransmission.
  The Kamailio presence module documents this CSeq reuse as the reason its
  default is one notifier process. One notifier process now sends every
  NOTIFY (`notifier_processes 1`, `send_fast_notify 0`, the values
  kazoo-classic uses). A NOTIFY leaves within a second of the change, half a
  second on average, and changes within that second go out as one NOTIFY
  with the latest state. The `refresh` scenario of
  `docker/kamailio/test/presence-update-order.sh` repeated a CSeq in 7 of 10
  rounds before and in none of 20 now.
- A BLF lamp follows a call that is answered right after it starts ringing.
  Kamailio's kazoo module dealt presence updates to its AMQP workers in turn,
  so a call's `early` and `confirmed` dialog updates, published milliseconds
  apart, were handled by two processes at once. With `subs_db_mode 3` each
  read the subscription's stored CSeq and dialog-info version, added one and
  wrote it back. Both NOTIFYs could then carry the same CSeq, and a watcher
  that follows RFC 6665 drops the second as a retransmission. Whichever
  process finished last also decided the state the watcher was left on, so
  `early` could arrive after `confirmed` and leave the lamp on ringing for a
  call that was up. The presence listener now hashes each update to a worker
  by its `Presence-ID` (`consistent-worker`), so one process handles a
  presentity's updates, in the order they were published.
  `docker/kamailio/test/presence-update-order.sh` runs subscriptions and such
  calls against the Kamailio image: 7 of 10 failed before, none of 20 now.
- ecallmgr takes originate requests again after a second broker outage. A
  listener that adds an extra queue on hearing of the one before it, as
  ecallmgr's originate listener does for its node queue and the shared
  `ecallmgr_fs_resource` queue, asks for those queues again on every channel
  that replaces a lost one. Each time, the bindings kept for the queue were
  joined to the whole kept entry instead of to its bindings. The first lost
  channel left that list malformed with nothing logged; the second failed
  on it, and the listener then tried again every 30 seconds for good,
  logging `error handling amqp started: error / {bad_generator,...}` and an
  `ACCESS_REFUSED ... in exclusive use` for its own queue each time, until
  ecallmgr was restarted. callflow's route listener adds its
  `callflow_shared_route` queue the same way when
  `callflow_listeners_shared_instance` is on with type `queue`; it is off
  by default. The bindings kept for a queue asked for again are now a list
  holding each binding once. The mistake dates from 2012; no listener
  before Kazoo 5.4 asked twice for a queue.
  A queue asked for again is also no longer declared and consumed a second
  time on a channel that already has it. After one outage the originate
  listener held two consumers on its node queue and three on the shared
  one; a broker that gives every consumer a turn hands such an ecallmgr
  three times the shared originate requests of one that has been through
  no outage.
  A listener asked for an extra queue it has never had, while it has no
  channel, no longer stops answering until the broker is back. It used to
  wait for a channel before doing anything else, and then consumed that
  queue twice on it; the queue is now kept and consumed once on the next
  channel. ecallmgr's originate listener, and callflow's route listener in
  `queue` mode, reach this only when a channel is lost just after they
  start.
- mod_reprise asks again for a kazoo.conf nobody answered. The module asks
  ecallmgr for its configuration on every broker connection and waited for
  the reply with no deadline. After a broker restart the request can go out
  before ecallmgr's fetch queue is back, and the broker drops it: the
  module stayed at `phase: connected`, and `reprise refetch` stayed
  `refetch pending`, until the module was reloaded. Calls ran on the old
  configuration, so a configuration change never reached that media
  server. A request unanswered within `fetch-timeout-ms` (3.5 s), or
  returned by the broker as unroutable, is now asked again, after
  `reconnect-interval-ms` and doubling up to a minute, with one WARNING per
  run of unanswered requests; `reprise status` counts them as `unanswered`.
  A reply that does not parse, or is over the size cap, is asked again the
  same way, logged at ERROR, where before it too left the module waiting
  for a reload. That includes the reply to the request sent after one
  given up, when the late reply to the one given up has already configured
  the module: it stays on that configuration while it asks again. A
  `reprise refetch` is not answered by a late reply to a request sent
  before it was asked for: it keeps its deadline, so if the broker drops
  it or returns it unroutable, it is asked again.
- mod_reprise no longer restarts its workers when it fetches the same
  kazoo.conf again. It compared the reply with the last one byte for byte.
  Every ecallmgr node builds its own copy of the document at start and
  stamps it with its node name and the time of the build, so with two
  ecallmgr nodes the bytes depend on which one answers, at the same
  length. A 13-hour soak restarted the workers on three of four refetches
  on one media server and on all four on the other. The module now
  compares the parts it builds something from (connections, amqp profiles,
  definitions, event and fetch profiles, variables), the connections in
  any order since each node lists them in its own, and restarts only what
  a changed part feeds: the workers, publisher and fetch binding for
  connections or amqp profiles, the event streams for connections,
  definitions or event profiles. Changed variables are applied and changed
  fetch profiles are read on the next fetch, with no restart. The log line
  for each fetch names the parts that changed.
- A mod_reprise event stream that is restarted no longer loses the events
  it has queued. It used to free them, and its handlers stopped taking
  events before their bindings were removed, so a CDR or a RECORD_STOP
  fired around a restart was lost with nothing counting it. The handlers
  now queue until they are unbound, and the stream that replaces a stopped
  one takes over its queue, in order, so the stop does not wait on the
  broker. Events queued for a stream the new configuration does not have
  are logged and counted in `reprise status`; a stream that had nothing
  queued logs nothing. Events the switch fires between the unbind and
  the new bind are still not seen.
- Kamailio replaces an AMQP channel the broker closed. A publish to an
  exchange that does not exist closes its channel, and at start-up the
  exchanges Kamailio publishes to may not exist yet. The channel then lost
  its share of everything Kamailio published, 3 in 100 for three closed
  channels, with nothing logged, until a restart. Each closure is now logged
  with the broker's reason, and counted in the new statistics
  `kazoo:channels-closed` and `kazoo:publish-dropped`. A publish that finds
  every channel still being set up waits for one, so what queued while a
  connection was down goes out when it is back.
- Kamailio shuts down when one of the kazoo module's SIP workers dies. The
  module's event watchers took over the signal that tells main a child has
  died, so main never heard of it and ran on without that worker.
- The kazoo module's fixes from 2600hz's 5.7.6 builds 10 and 11: a worker
  dies with its parent, an idle SIP worker takes a changed config within
  five seconds, the socket's error queue is drained, a delivery a full pipe
  refused is freed, and a connection is no longer closed inside its own
  callback.
- A restarted ecallmgr gets every registration back from the SBCs, so calls
  to devices it handles no longer fail with SUBSCRIBER_ABSENT until each
  phone registers again. The image's Kamailio turns on
  `REGISTRAR_SYNC_ROLE`, and its replay now matches the live `reg_success`:
  the Proxy-Path FreeSWITCH routes through (TLS and WSS phones got the raw
  TLS or WSS socket instead of the single-port proxy), Proxy-Protocol (so
  WebRTC phones get their media flags), and the proxy and source addresses.
  The location table is read a page at a time (`REGISTRAR_SYNC_PAGE_SIZE`,
  400) instead of whole into shared memory.
- Kamailio no longer empties its dispatcher when it cannot read the
  dispatcher table. Since 5.4.1 a media server joining or leaving is
  applied one destination at a time, by comparing the table with the
  dispatcher's memory. A tick that could not read the table compared memory
  with nothing and removed a destination, healthy ones included; with the
  database still unavailable the next ticks removed the rest, and every call
  was answered "480 All servers busy" until it came back. Each re-added
  destination then waited for its first ping. db_kazoo also reports a
  failure partway through a read (a busy or changed database) as a short or
  empty result rather than an error, so the table is now counted as well,
  and read whole only when the rows match the count. A tick that could not
  list the dispatcher's memory added a destination already there; the copy
  stayed until that server left, and a failure lasting several ticks added
  one more copy each tick. A tick that cannot read either side now changes
  nothing and is tried again. `docker/kamailio/test/dispatcher-sync.sh` runs
  the route in the Kamailio image against these cases.
- A restarted ecallmgr also gets the phones that registered just before it
  asked. The SBC replays its location table, which usrloc writes on a
  5-second timer, so a phone that registered inside that window was missing
  from the replay, and its calls failed until it registered again, up to an
  hour later. ecallmgr now asks a second time 15 seconds after the first
  (`registrar_resync_delay_ms`; 0 turns it off). A reconnect replaces the
  pending second request instead of adding another.
- A restarted ecallmgr routes a phone that moved between SBCs through the
  one it moved to. The SBC it left holds its binding until that expires, and
  both SBCs replay it; whichever replay ecallmgr handled last won, so about
  half the time calls went to the old SBC, which sent them to the phone's
  old address. Replayed `reg_success`, and live ones for the contact the
  REGISTER saved, now carry `Registered-At`, when the phone last registered
  through that SBC, and ecallmgr keeps the later one. A report without it
  from the SBC the row already names keeps the time held.
- A registrar sync replay that could not read the location table says so.
  db_kazoo returns some read errors (a table locked past its retries, or
  changed under the query) as an empty result, which the replay took for
  the end of the table and logged as complete. It now logs a WARNING
  (`registrar sync to ... incomplete`) when the table cannot be read or the
  replay ends short of the highest id the table held when it began.
- A listener whose extra queue the broker will no longer declare comes back
  after a broker outage without it, instead of never coming back. On a
  channel that replaces a lost one, a listener declares its extra queues
  again; when the broker refused one, typically with `PRECONDITION_FAILED`
  because a queue of that name now exists with other arguments, the
  listener gave up on the channel and tried again on the next one. The
  broker closes the channel on each refusal and the next one comes at
  once: against RabbitMQ 3.13 the listener was refused about 400 times a
  second, logging `error handling amqp started` each time, and its other
  extra queues went unconsumed. A declaration refused with
  `PRECONDITION_FAILED`, `ACCESS_REFUSED` or `NOT_FOUND` now drops that
  queue with a warning, `broker refused to declare queue ...`, and the
  next channel restores the others. A listener whose module asks for such
  a queue while consuming still crashes, as before.

### Changed

- FreeSWITCH 1.11.5 with sofia-sip 1.13.20 (security fixes). FreeSWITCH no
  longer ships its own libsrtp, so the image builds against Debian's
  `libsrtp2` and carries it.
- Kamailio's broker connections are named after the node, and show under
  that name in the broker's connection list.
- The relay exchange is `relay.<server id>` and its queues are exclusive, so
  a restart leaves none behind.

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
