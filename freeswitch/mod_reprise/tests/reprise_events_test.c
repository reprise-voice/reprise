/*
 * The event publish path with a stream whose publisher thread never runs:
 * what publish_target queues, the count it keeps of events whose routing
 * key lost a part (a key a binding on the full shape does not get), and
 * what becomes of the queue when the stream is stopped for a restart.
 *
 * Copyright (C) 2026 Vonix LLC
 *
 * This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/.
 */
#include <test/switch_test.h>
#include "reprise.h"

/* the stream's publisher: records the routing keys it is given, and takes
 * only the first `fake_pub_accepts` of them */
static char fake_pub_keys[8][128];
static int fake_pub_calls, fake_pub_accepts;
static switch_status_t fake_publish_body(reprise_publisher_t *pub, const char *exchange, const char *routing_key,
										 const char *body, const char *header_name, const char *header_value)
{
	if (fake_pub_calls < 8) switch_copy_string(fake_pub_keys[fake_pub_calls], routing_key, sizeof(fake_pub_keys[0]));
	return fake_pub_calls++ < fake_pub_accepts ? SWITCH_STATUS_SUCCESS : SWITCH_STATUS_GENERR;
}
#define reprise_publisher_publish_body fake_publish_body
#include "../src/reprise_events.c"
/* ci/sanitize.sh links every `make test` binary with --wrap=realloc */
#include "reprise_test_alloc.h"

#define DOC                                                                                                   \
	"<document><section name=\"configuration\"><configuration><event-handlers>"                                \
	"<profile name=\"channel_events\"><params>"                                                                \
	"<param name=\"amqp-exchange\" value=\"callevt\"/><param name=\"amqp-profile\" value=\"push-event\"/>"      \
	"</params><events><event name=\"CHANNEL_SYNC\"><fields><field name=\"Event-PID\"/></fields></event></events>" \
	"<routing-key><field name=\"call\" type=\"static\" value=\"call\"/>"                                       \
	"<field name=\"event\" type=\"first-of\" value=\"kazoo_event_name|Event-Subclass|Event-Name\"/>"           \
	"<field name=\"Unique-ID\"/></routing-key></profile>"                                                      \
	"</event-handlers></configuration></section></document>"

static switch_memory_pool_t *pool;
static reprise_config_t *config;
static reprise_stream_t stream;
static reprise_binding_t binding;
static reprise_target_t target;

static reprise_msg_t *pop(void)
{
	void *msg = NULL;
	return switch_queue_trypop(stream.queue, &msg) == SWITCH_STATUS_SUCCESS ? (reprise_msg_t *) msg : NULL;
}

static void fire(const char *unique_id)
{
	switch_event_t *event = NULL;
	switch_event_create_subclass(&event, SWITCH_EVENT_CUSTOM, "CHANNEL_SYNC");
	if (unique_id) switch_event_add_header_string(event, SWITCH_STACK_BOTTOM, "Unique-ID", unique_id);
	publish_target(&binding, &target, event);
	switch_event_destroy(&event);
}

FST_MINCORE_BEGIN("../conf")
FST_SUITE_BEGIN(reprise_events)
FST_SETUP_BEGIN()
{
	switch_core_new_memory_pool(&pool);
	config = reprise_config_parse(DOC);
	switch_assert(config && config->event_profiles && config->event_profiles->events);
	reprise_globals.node_name = "freeswitch@test.invalid";

	memset(&stream, 0, sizeof(stream));
	stream.name = "push-event";
	switch_queue_create(&stream.queue, 16, pool);
	switch_mutex_init(&stream.mutex, SWITCH_MUTEX_NESTED, pool);
	events.streams = &stream;

	memset(&binding, 0, sizeof(binding));
	binding.type = SWITCH_EVENT_CUSTOM;
	binding.subclass = "CHANNEL_SYNC";
	memset(&target, 0, sizeof(target));
	target.profile = config->event_profiles;
	target.event = config->event_profiles->events;

	fake_pub_calls = 0;
	fake_pub_accepts = 8;
	events.stopping = 0;
	reprise_globals.running = 1;
}
FST_SETUP_END()

FST_TEARDOWN_BEGIN()
{
	reprise_msg_t *msg;
	while ((msg = pop())) msg_free(msg);
	events.streams = NULL;
	events.bindings = NULL;
	events.started = 0;
	events.stopping = 0;
	events.mutex = NULL;
	reprise_globals.running = 0;
	reprise_globals.node_name = NULL;
	reprise_config_destroy(&config);
	switch_core_destroy_memory_pool(&pool);
}
FST_TEARDOWN_END()

/* a key with every part is published and not counted */
FST_TEST_BEGIN(full_key_not_counted)
{
	reprise_msg_t *msg;

	fire("live-channel");
	msg = pop();
	fst_requires(msg);
	fst_check_string_equals(msg->routing_key, "call.CHANNEL_SYNC.live-channel");
	msg_free(msg);
	fst_check(binding.published == 1);
	fst_check(binding.key_missing == 0);
	fst_check(binding.key_missing_logged == 0);
}
FST_TEST_END()

/* a key that lost a part is still published (a binding on the shorter key
 * may want it), and counted every time; logged once per interval */
FST_TEST_BEGIN(key_missing_counted_and_rate_limited)
{
	reprise_msg_t *msg;
	switch_time_t first;

	fire(NULL);
	msg = pop();
	fst_requires(msg);
	fst_check_string_equals(msg->routing_key, "call.CHANNEL_SYNC");
	msg_free(msg);
	fst_check(binding.published == 1);
	fst_check(binding.key_missing == 1);
	first = binding.key_missing_logged;
	fst_check(first != 0);

	/* within the interval: counted, not logged again */
	fire(NULL);
	fire(NULL);
	while ((msg = pop())) msg_free(msg);
	fst_check(binding.key_missing == 3);
	fst_check(binding.key_missing_logged == first);

	/* after it: logged again */
	binding.key_missing_logged = first - (switch_time_t) REPRISE_KEY_MISSING_LOG_INTERVAL_MS * 1000 - 1;
	fire(NULL);
	while ((msg = pop())) msg_free(msg);
	fst_check(binding.key_missing == 4);
	fst_check(binding.key_missing_logged > first - 1);
	fst_check(binding.published == 4);
}
FST_TEST_END()

/* reprise status shows the count with the binding's other counters */
FST_TEST_BEGIN(status_reports_key_missing)
{
	switch_stream_handle_t out = {0};
	reprise_msg_t *msg;

	fire(NULL);
	fire("live-channel");
	while ((msg = pop())) msg_free(msg);
	binding.seen = 2;

	switch_mutex_init(&events.mutex, SWITCH_MUTEX_NESTED, pool);
	events.started = 1;
	events.bindings = &binding;
	events.streams = NULL; /* its line needs a publisher this stream does not have */
	SWITCH_STANDARD_STREAM(out);
	reprise_events_status(&out);
	fst_check(strstr((char *) out.data, "event bindings (seen/published/filtered/key-missing):") != NULL);
	fst_check(strstr((char *) out.data, " 2/2/0/1\n") != NULL);
	switch_safe_free(out.data);
	events.streams = &stream;
}
FST_TEST_END()

/* A stream stopped for a restart publishes what it has queued, in order,
 * before it goes: those events were taken and counted as published. */
FST_TEST_BEGIN(restart_publishes_what_is_queued)
{
	fire("leg-1");
	fire("leg-2");
	fire("leg-3");
	fst_check(binding.published == 3);
	fst_check(stream.queued_bytes > 0);

	events.stopping = 1;
	stream_drain(&stream);
	fst_check_int_equals(fake_pub_calls, 3);
	fst_check_string_equals(fake_pub_keys[0], "call.CHANNEL_SYNC.leg-1");
	fst_check_string_equals(fake_pub_keys[1], "call.CHANNEL_SYNC.leg-2");
	fst_check_string_equals(fake_pub_keys[2], "call.CHANNEL_SYNC.leg-3");
	fst_check(stream.published == 3);
	fst_check(stream.failed == 0);
	fst_check(stream.queued_bytes == 0);
	fst_check(pop() == NULL);
}
FST_TEST_END()

/* When the broker stops taking them, the rest are not each tried (every
 * try would wait out a connect): they are counted as failed. The stop's
 * own wake-up in the queue is no message. */
FST_TEST_BEGIN(restart_counts_what_the_broker_did_not_take)
{
	fire("leg-1");
	switch_queue_trypush(stream.queue, NULL);
	fire("leg-2");
	fire("leg-3");
	fire("leg-4");

	fake_pub_accepts = 1;
	events.stopping = 1;
	stream_drain(&stream);
	fst_check_int_equals(fake_pub_calls, 2);
	fst_check(stream.published == 1);
	fst_check(stream.failed == 3);
	fst_check(stream.queued_bytes == 0);
	fst_check(pop() == NULL);
}
FST_TEST_END()

/* At unload the publisher sends nothing more: the queue is emptied and
 * counted, and nothing is tried. */
FST_TEST_BEGIN(unload_drops_what_is_queued)
{
	fire("leg-1");
	fire("leg-2");

	reprise_globals.running = 0;
	stream_drain(&stream);
	fst_check_int_equals(fake_pub_calls, 0);
	fst_check(stream.published == 0);
	fst_check(stream.failed == 2);
	fst_check(pop() == NULL);
}
FST_TEST_END()

/* the count and the name of the first part left out */
FST_TEST_BEGIN(build_parts_reports_missing)
{
	reprise_routing_key_t *spec = &config->event_profiles->routing_key;
	switch_event_t *event = NULL;
	cJSON *json = cJSON_CreateObject();
	const char *missing = "unset";
	char key[256];

	switch_event_create(&event, SWITCH_EVENT_CHANNEL_DATA);
	switch_event_add_header_string(event, SWITCH_STACK_BOTTOM, "Unique-ID", "u1");
	fst_check_int_equals(reprise_routing_key_build_parts(spec, json, event, key, sizeof(key), &missing), 0);
	fst_check_string_equals(key, "call.CHANNEL_DATA.u1");
	fst_check(missing == NULL);

	switch_event_del_header(event, "Unique-ID");
	fst_check_int_equals(reprise_routing_key_build_parts(spec, json, event, key, sizeof(key), &missing), 1);
	fst_check_string_equals(key, "call.CHANNEL_DATA");
	fst_check_string_equals(missing, "Unique-ID");

	/* the old entry point builds the same key */
	fst_check_int_equals(reprise_routing_key_build(spec, json, event, key, sizeof(key)), 1);
	fst_check_string_equals(key, "call.CHANNEL_DATA");

	cJSON_Delete(json);
	switch_event_destroy(&event);
}
FST_TEST_END()
FST_SUITE_END()
FST_MINCORE_END()
