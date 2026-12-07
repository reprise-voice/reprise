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

	events.carry = NULL;
	events.discarded = 0;
	reprise_globals.running = 1;
}
FST_SETUP_END()

FST_TEARDOWN_BEGIN()
{
	reprise_msg_t *msg;
	while ((msg = pop())) msg_free(msg);
	events.streams = NULL;
	events.bindings = NULL;
	carry_discard();
	events.started = 0;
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
	fst_check(strstr((char *) out.data, "had no stream to take them") == NULL);
	switch_safe_free(out.data);
	events.streams = &stream;
}
FST_TEST_END()

/* A stream stopped for a restart keeps what it has queued for the stream
 * that replaces it: those events were taken and counted as published.
 * The new stream gets them in order, ahead of anything it queues itself,
 * and nothing is sent while the old one stops. */
FST_TEST_BEGIN(restart_hands_the_queue_to_the_next_stream)
{
	reprise_stream_t next = {0};
	reprise_msg_t *msg;
	void *popped = NULL;
	int i;

	fire("leg-1");
	switch_queue_trypush(stream.queue, NULL); /* the stop's wake-up is no message */
	fire("leg-2");
	fire("leg-3");
	fst_check(binding.published == 3);

	stream_carry_out(&stream);
	fst_check(pop() == NULL);
	fst_check(stream.queued_bytes == 0);
	fst_check(stream.failed == 0);
	fst_requires(events.carry);
	fst_check(events.carry->count == 3);

	next.name = "push-event";
	switch_queue_create(&next.queue, 16, pool);
	switch_mutex_init(&next.mutex, SWITCH_MUTEX_NESTED, pool);
	stream_carry_in(&next);
	fst_check(events.carry == NULL);
	fst_check(next.queued == 3);
	fst_check(next.queued_bytes > 0);
	for (i = 1; i <= 3; i++) {
		char key[64];

		switch_snprintf(key, sizeof(key), "call.CHANNEL_SYNC.leg-%d", i);
		fst_requires(switch_queue_trypop(next.queue, &popped) == SWITCH_STATUS_SUCCESS);
		msg = (reprise_msg_t *) popped;
		fst_check_string_equals(msg->routing_key, key);
		msg_free(msg);
	}
	fst_check(switch_queue_trypop(next.queue, &popped) != SWITCH_STATUS_SUCCESS);
	fst_check(events.discarded == 0);
}
FST_TEST_END()

/* A stream stopped with nothing queued leaves nothing for the next one,
 * so neither the stream that replaces it nor the end of the start has
 * anything to log or count. */
FST_TEST_BEGIN(restart_with_an_empty_queue_keeps_nothing)
{
	reprise_stream_t next = {0};

	switch_queue_trypush(stream.queue, NULL); /* the stop's wake-up is no message */
	stream_carry_out(&stream);
	fst_check(pop() == NULL);
	fst_check(events.carry == NULL);
	fst_check(stream.failed == 0);

	next.name = "push-event";
	switch_queue_create(&next.queue, 16, pool);
	switch_mutex_init(&next.mutex, SWITCH_MUTEX_NESTED, pool);
	stream_carry_in(&next);
	fst_check(next.queued == 0);
	fst_check(next.dropped == 0);

	carry_discard();
	fst_check(events.discarded == 0);
}
FST_TEST_END()

/* A stream of another name takes nothing, and what no stream of the new
 * document took is dropped when the start is done. No stream is left to
 * show those events, so reprise status counts them on a line of its own. */
FST_TEST_BEGIN(restart_drops_what_no_stream_takes)
{
	reprise_stream_t other = {0};
	switch_stream_handle_t out = {0};
	void *popped = NULL;

	fire("leg-1");
	fire("leg-2");
	stream_carry_out(&stream);
	fst_requires(events.carry);

	other.name = "priority";
	switch_queue_create(&other.queue, 16, pool);
	switch_mutex_init(&other.mutex, SWITCH_MUTEX_NESTED, pool);
	stream_carry_in(&other);
	fst_check(other.queued == 0);
	fst_check(switch_queue_trypop(other.queue, &popped) != SWITCH_STATUS_SUCCESS);
	fst_check(events.carry != NULL);

	carry_discard();
	fst_check(events.carry == NULL);
	fst_check(events.discarded == 2);

	switch_mutex_init(&events.mutex, SWITCH_MUTEX_NESTED, pool);
	events.started = 1;
	events.streams = NULL; /* its line needs a publisher this stream does not have */
	SWITCH_STANDARD_STREAM(out);
	reprise_events_status(&out);
	fst_check(strstr((char *) out.data, "  2 events queued before a restart had no stream to take them\n") != NULL);
	switch_safe_free(out.data);
	events.streams = &stream;
}
FST_TEST_END()

/* At unload nothing replaces the stream: the queue is emptied and
 * counted, and nothing is kept. */
FST_TEST_BEGIN(unload_drops_what_is_queued)
{
	fire("leg-1");
	fire("leg-2");

	reprise_globals.running = 0;
	stream_carry_out(&stream);
	fst_check(events.carry == NULL);
	fst_check(stream.failed == 2);
	fst_check(stream.queued_bytes == 0);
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
