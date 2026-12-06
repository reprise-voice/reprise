/* The transport thread's kazoo.conf RPC against a scripted broker: a
 * request whose reply never comes, comes late, is rejected, or that the
 * broker returns unroutable is asked again, and the module reaches
 * `configured` on the connection it has; a refetched document restarts
 * only what a changed part of it feeds. The rabbitmq-c calls in reprise_transport.c are the
 * only edges replaced; the thread, its consume loop and the kazoo.conf
 * parser are the module's own.
 *
 * Copyright (C) 2026 Vonix LLC
 *
 * This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/.
 */
#include <test/switch_test.h>
#include "reprise.h"
#include "reprise_test_util.h"
/* ci/sanitize.sh links every `make test` binary with --wrap=realloc */
#include "reprise_test_alloc.h"

#define FAKE_MAX 16
#define FAKE_REPLY_QUEUE "amq.gen-transport-test"

/* what the broker does with each kazoo.conf request, in order; requests
 * past the script are answered at once. FAKE_REJECT answers with a
 * document that does not parse, FAKE_OVERSIZE with one over the size cap;
 * FAKE_RETURN_STALL returns the request but never sends the returned
 * message's content. */
typedef enum { FAKE_ANSWER = 0, FAKE_DROP, FAKE_RETURN, FAKE_RETURN_STALL, FAKE_REJECT, FAKE_OVERSIZE } fake_action_t;
/* which document a FAKE_ANSWER carries: the fixture, or the fixture as
 * another ecallmgr node serves it, or with one part of it changed */
typedef enum { DOC_FIXTURE = 0, DOC_OTHER_NODE, DOC_VARIABLE, DOC_EVENT, DOC_FETCH, DOC_CONNECTION, DOC_UNUSED, DOC_MAX } fake_doc_t;
typedef struct {
	fake_action_t action;
	int delay_ms; /* FAKE_ANSWER, FAKE_REJECT, FAKE_OVERSIZE: the reply arrives this much later */
	fake_doc_t doc;
} fake_step_t;

typedef struct {
	fake_action_t action;
	fake_doc_t doc;
	switch_time_t due;
	char uuid[SWITCH_UUID_FORMATTED_LENGTH + 1];
	char routing_key[512];
} fake_delivery_t;

static struct {
	switch_mutex_t *mutex;
	fake_step_t script[FAKE_MAX];
	int requests, mandatory;
	fake_delivery_t queue[FAKE_MAX];
	int queued;
	fake_delivery_t returning; /* a basic.return put back for the frame read */
	int returning_frames;      /* its frames still to read: method, header, body */
	char *documents[DOC_MAX];
	int warnings; /* WARNING lines about the kazoo.conf fetch */
	int late_returns; /* INFO lines: a request a late reply left waiting came back unroutable */
} fake;

static char fake_connection, fake_socket;
static amqp_basic_return_t fake_return;

static amqp_rpc_reply_t fake_normal(void)
{
	amqp_rpc_reply_t reply;
	memset(&reply, 0, sizeof(reply));
	reply.reply_type = AMQP_RESPONSE_NORMAL;
	return reply;
}

static amqp_rpc_reply_t fake_library_error(int status)
{
	amqp_rpc_reply_t reply;
	memset(&reply, 0, sizeof(reply));
	reply.reply_type = AMQP_RESPONSE_LIBRARY_EXCEPTION;
	reply.library_error = status;
	return reply;
}

static amqp_connection_state_t fake_new_connection(void) { return (amqp_connection_state_t) &fake_connection; }
static amqp_socket_t *fake_tcp_socket_new(amqp_connection_state_t state) { return (amqp_socket_t *) &fake_socket; }
static int fake_socket_open_noblock(amqp_socket_t *socket, const char *host, int port, const struct timeval *timeout) { return AMQP_STATUS_OK; }
static int fake_get_sockfd(amqp_connection_state_t state) { return -1; }
static int fake_set_rpc_timeout(amqp_connection_state_t state, const struct timeval *timeout) { return AMQP_STATUS_OK; }
static amqp_rpc_reply_t fake_login(amqp_connection_state_t state, char const *vhost, int channel_max, int frame_max,
								   int heartbeat, amqp_sasl_method_enum sasl_method, ...) { return fake_normal(); }
static amqp_channel_open_ok_t *fake_channel_open(amqp_connection_state_t state, amqp_channel_t channel)
{
	static amqp_channel_open_ok_t ok;
	return &ok;
}
static amqp_rpc_reply_t fake_get_rpc_reply(amqp_connection_state_t state) { return fake_normal(); }
static amqp_rpc_reply_t fake_channel_close(amqp_connection_state_t state, amqp_channel_t channel, int code) { return fake_normal(); }
static amqp_rpc_reply_t fake_connection_close(amqp_connection_state_t state, int code) { return fake_normal(); }
static int fake_destroy_connection(amqp_connection_state_t state) { return AMQP_STATUS_OK; }
static void fake_maybe_release_buffers(amqp_connection_state_t state) {}

static amqp_queue_declare_ok_t *fake_queue_declare(amqp_connection_state_t state, amqp_channel_t channel, amqp_bytes_t queue,
												   amqp_boolean_t passive, amqp_boolean_t durable, amqp_boolean_t exclusive,
												   amqp_boolean_t auto_delete, amqp_table_t arguments)
{
	static amqp_queue_declare_ok_t ok;
	ok.queue = amqp_cstring_bytes(FAKE_REPLY_QUEUE);
	return &ok;
}
static amqp_queue_bind_ok_t *fake_queue_bind(amqp_connection_state_t state, amqp_channel_t channel, amqp_bytes_t queue,
											 amqp_bytes_t exchange, amqp_bytes_t routing_key, amqp_table_t arguments)
{
	static amqp_queue_bind_ok_t ok;
	return &ok;
}
static amqp_basic_consume_ok_t *fake_basic_consume(amqp_connection_state_t state, amqp_channel_t channel, amqp_bytes_t queue,
												   amqp_bytes_t consumer_tag, amqp_boolean_t no_local, amqp_boolean_t no_ack,
												   amqp_boolean_t exclusive, amqp_table_t arguments)
{
	static amqp_basic_consume_ok_t ok;
	return &ok;
}

/* a kazoo.conf request: answered, dropped or returned as the script says */
static int fake_basic_publish(amqp_connection_state_t state, amqp_channel_t channel, amqp_bytes_t exchange,
							  amqp_bytes_t routing_key, amqp_boolean_t mandatory, amqp_boolean_t immediate,
							  struct amqp_basic_properties_t_ const *properties, amqp_bytes_t body)
{
	char *text = calloc(body.len + 1, 1);
	cJSON *json;
	const char *uuid;
	fake_step_t step;

	memcpy(text, body.bytes, body.len);
	json = cJSON_Parse(text);
	free(text);
	uuid = cJSON_GetObjectCstr(json, "Fetch-UUID");
	switch_assert(uuid);

	switch_mutex_lock(fake.mutex);
	step = fake.requests < FAKE_MAX ? fake.script[fake.requests] : (fake_step_t) {FAKE_ANSWER, 0, DOC_FIXTURE};
	fake.requests++;
	if (mandatory) fake.mandatory++;
	if (step.action != FAKE_DROP && fake.queued < FAKE_MAX) {
		fake_delivery_t *delivery = &fake.queue[fake.queued++];
		delivery->action = step.action;
		delivery->doc = step.doc;
		delivery->due = switch_micro_time_now() + (switch_time_t) step.delay_ms * 1000;
		switch_copy_string(delivery->uuid, uuid, sizeof(delivery->uuid));
		switch_snprintf(delivery->routing_key, sizeof(delivery->routing_key), "%.*s", (int) routing_key.len, (char *) routing_key.bytes);
	}
	switch_mutex_unlock(fake.mutex);
	cJSON_Delete(json);
	return AMQP_STATUS_OK;
}

/* the reply queue: the next due delivery, or a short timeout */
static amqp_rpc_reply_t fake_consume_message(amqp_connection_state_t state, amqp_envelope_t *envelope,
											 const struct timeval *timeout, int flags)
{
	switch_time_t now = switch_micro_time_now();
	fake_delivery_t delivery;
	int i;

	switch_mutex_lock(fake.mutex);
	for (i = 0; i < fake.queued && fake.queue[i].due > now; i++);
	if (i == fake.queued) {
		switch_mutex_unlock(fake.mutex);
		switch_yield(20000);
		return fake_library_error(AMQP_STATUS_TIMEOUT);
	}
	delivery = fake.queue[i];
	memmove(&fake.queue[i], &fake.queue[i + 1], (fake.queued - i - 1) * sizeof(fake.queue[0]));
	fake.queued--;
	if (delivery.action == FAKE_RETURN || delivery.action == FAKE_RETURN_STALL) {
		/* rabbitmq-c puts a non-deliver method back and says so */
		fake.returning = delivery;
		fake.returning_frames = delivery.action == FAKE_RETURN ? 3 : 1;
		switch_mutex_unlock(fake.mutex);
		return fake_library_error(AMQP_STATUS_UNEXPECTED_STATE);
	}
	switch_mutex_unlock(fake.mutex);

	memset(envelope, 0, sizeof(*envelope));
	envelope->channel = 1;
	envelope->exchange = amqp_bytes_malloc_dup(amqp_cstring_bytes(REPRISE_EXCHANGE_TARGETED));
	envelope->routing_key = amqp_bytes_malloc_dup(amqp_cstring_bytes(FAKE_REPLY_QUEUE));
	envelope->message.properties._flags = AMQP_BASIC_MESSAGE_ID_FLAG;
	envelope->message.properties.message_id = amqp_bytes_malloc_dup(amqp_cstring_bytes(delivery.uuid));
	if (delivery.action == FAKE_OVERSIZE) {
		envelope->message.body = amqp_bytes_malloc(REPRISE_MAX_CONFIG_BYTES + 1);
		memset(envelope->message.body.bytes, ' ', envelope->message.body.len);
	} else {
		envelope->message.body = amqp_bytes_malloc_dup(amqp_cstring_bytes(delivery.action == FAKE_REJECT ? "this is not a kazoo.conf" : fake.documents[delivery.doc]));
	}
	return fake_normal();
}

static void fake_destroy_envelope(amqp_envelope_t *envelope)
{
	amqp_bytes_free(envelope->exchange);
	amqp_bytes_free(envelope->routing_key);
	amqp_bytes_free(envelope->message.properties.message_id);
	amqp_bytes_free(envelope->message.body);
}

/* the basic.return put back by fake_consume_message, then the returned
 * message's header and body frames (none for FAKE_RETURN_STALL: the wait
 * times out) */
static int fake_simple_wait_frame_noblock(amqp_connection_state_t state, amqp_frame_t *frame, const struct timeval *timeout)
{
	static const char body[] = "{\"Fetch-UUID\":\"returned\"}";
	int frames;

	memset(frame, 0, sizeof(*frame));
	switch_mutex_lock(fake.mutex);
	frames = fake.returning_frames;
	if (!frames) {
		switch_mutex_unlock(fake.mutex);
		return AMQP_STATUS_TIMEOUT;
	}
	fake.returning_frames = fake.returning.action == FAKE_RETURN_STALL ? 0 : frames - 1;
	if (fake.returning.action == FAKE_RETURN ? frames == 3 : frames == 1) {
		memset(&fake_return, 0, sizeof(fake_return));
		fake_return.reply_code = 312;
		fake_return.reply_text = amqp_cstring_bytes("NO_ROUTE");
		fake_return.exchange = amqp_cstring_bytes(REPRISE_EXCHANGE_FREESWITCH);
		fake_return.routing_key = amqp_cstring_bytes(fake.returning.routing_key);
		frame->frame_type = AMQP_FRAME_METHOD;
		frame->payload.method.id = AMQP_BASIC_RETURN_METHOD;
		frame->payload.method.decoded = &fake_return;
	} else if (frames == 2) {
		frame->frame_type = AMQP_FRAME_HEADER;
		frame->payload.properties.class_id = AMQP_BASIC_CLASS;
		frame->payload.properties.body_size = sizeof(body) - 1;
	} else {
		frame->frame_type = AMQP_FRAME_BODY;
		frame->payload.body_fragment = amqp_cstring_bytes(body);
	}
	switch_mutex_unlock(fake.mutex);
	frame->channel = 1;
	return AMQP_STATUS_OK;
}

/* what the first document starts: not under test here */
static int workers_starts, workers_restarts, variables_applied;
static uint32_t restart_changed; /* the parts the last restart was asked for */
static void fake_workers_start(void) { workers_starts++; reprise_globals.workers_started = 1; }
static void fake_workers_restart(uint32_t changed) { workers_restarts++; restart_changed = changed; }
static void fake_apply_variables(reprise_config_t *config) { variables_applied++; }

#define amqp_new_connection fake_new_connection
#define amqp_tcp_socket_new fake_tcp_socket_new
#define amqp_socket_open_noblock fake_socket_open_noblock
#define amqp_get_sockfd fake_get_sockfd
#define amqp_set_rpc_timeout fake_set_rpc_timeout
#define amqp_login fake_login
#define amqp_channel_open fake_channel_open
#define amqp_get_rpc_reply fake_get_rpc_reply
#define amqp_channel_close fake_channel_close
#define amqp_connection_close fake_connection_close
#define amqp_destroy_connection fake_destroy_connection
#define amqp_maybe_release_buffers fake_maybe_release_buffers
#define amqp_queue_declare fake_queue_declare
#define amqp_queue_bind fake_queue_bind
#define amqp_basic_consume fake_basic_consume
#define amqp_basic_publish fake_basic_publish
#define amqp_consume_message fake_consume_message
#define amqp_destroy_envelope fake_destroy_envelope
#define amqp_simple_wait_frame_noblock fake_simple_wait_frame_noblock
#define reprise_workers_start fake_workers_start
#define reprise_workers_restart fake_workers_restart
#define reprise_config_apply_variables fake_apply_variables
#include "../src/reprise_transport.c"

/* counts the WARNINGs, and the returns of requests no longer waited on;
 * the core's console logger prints everything */
static switch_status_t transport_log(const switch_log_node_t *node, switch_log_level_t level)
{
	if (level == SWITCH_LOG_WARNING && strstr(node->data, "kazoo.conf")) {
		switch_mutex_lock(fake.mutex);
		fake.warnings++;
		switch_mutex_unlock(fake.mutex);
	} else if (level == SWITCH_LOG_INFO && strstr(node->data, "kazoo.conf") && strstr(node->data, "no longer waiting")) {
		switch_mutex_lock(fake.mutex);
		fake.late_returns++;
		switch_mutex_unlock(fake.mutex);
	}
	return SWITCH_STATUS_SUCCESS;
}

static reprise_broker_t broker = {"broker.invalid", "/", "guest", "guest", 5672, 0, NULL};

static int fake_count(int *field)
{
	int value;
	switch_mutex_lock(fake.mutex);
	value = *field;
	switch_mutex_unlock(fake.mutex);
	return value;
}

static int configured(void)
{
	int yes;
	switch_mutex_lock(reprise_globals.mutex);
	yes = reprise_globals.phase == REPRISE_CONFIGURED;
	switch_mutex_unlock(reprise_globals.mutex);
	return yes;
}

/* true once cond holds; gives it up to ms */
static int wait_until(int (*cond)(void), int ms)
{
	switch_time_t end = switch_micro_time_now() + (switch_time_t) ms * 1000;
	while (!cond() && switch_micro_time_now() < end) switch_yield(10000);
	return cond();
}

static int requests_at_least_2(void) { return fake_count(&fake.requests) >= 2; }
static int requests_at_least_3(void) { return fake_count(&fake.requests) >= 3; }
static int fetched_twice(void) { return reprise_globals.config_fetches >= 2; }
static int fetched_three_times(void) { return reprise_globals.config_fetches >= 3; }
static int late_returned(void) { return fake_count(&fake.late_returns) >= 1; }

/* a transport thread on a fresh connection, with this script */
static void transport_run(const fake_step_t *script, int steps, uint32_t fetch_timeout_ms, uint32_t retry_ms)
{
	switch_mutex_t *mutex = fake.mutex;
	char *documents[DOC_MAX];

	memcpy(documents, fake.documents, sizeof(documents));
	memset(&fake, 0, sizeof(fake));
	fake.mutex = mutex;
	memcpy(fake.documents, documents, sizeof(documents));
	memcpy(fake.script, script, steps * sizeof(*script));

	reprise_globals.fetch_timeout_ms = fetch_timeout_ms;
	reprise_globals.reconnect_interval_ms = retry_ms;
	reprise_globals.phase = REPRISE_DISCONNECTED;
	reprise_globals.config_fetches = reprise_globals.config_changes = reprise_globals.config_unanswered = 0;
	reprise_globals.reconnects = 0;
	reprise_globals.refetch_requested = 0;
	reprise_globals.workers_started = 0;
	workers_starts = workers_restarts = variables_applied = 0;
	restart_changed = 0;
	reprise_globals.running = 1;
	switch_assert(reprise_transport_start() == SWITCH_STATUS_SUCCESS);
}

static void transport_stop(void)
{
	reprise_globals.running = 0;
	reprise_transport_stop();
	switch_yield(200000); /* the log thread delivers what is queued */
	reprise_config_destroy(&reprise_globals.config);
	switch_safe_free(reprise_globals.kazoo_config);
	reprise_globals.kazoo_config_len = 0;
}

/* a copy of the document with the one place `from` stands in it reading `to` */
static char *document_with(const char *document, const char *from, const char *to)
{
	const char *at = strstr(document, from);
	char *copy;

	switch_assert(at && !strstr(at + 1, from));
	copy = switch_mprintf("%.*s%s%s", (int) (at - document), document, to, at + strlen(from));
	switch_assert(copy);
	return copy;
}

/* the first document is in service; ask for kazoo.conf again and wait for
 * the reply to have been taken */
static int refetched(void)
{
	uint32_t before = reprise_globals.config_fetches;
	switch_time_t end = switch_micro_time_now() + 3000000;

	reprise_config_refetch();
	while (reprise_globals.config_fetches == before && switch_micro_time_now() < end) switch_yield(10000);
	switch_yield(100000); /* what the reply starts runs after the count */
	return reprise_globals.config_fetches == before + 1;
}

FST_MINCORE_BEGIN("../conf")
FST_SUITE_BEGIN(reprise_transport)

FST_SETUP_BEGIN()
{
	if (!fake.mutex) {
		/* fst_pool lasts one test; the module's globals outlive them all */
		switch_core_new_memory_pool(&reprise_globals.pool);
		switch_mutex_init(&fake.mutex, SWITCH_MUTEX_NESTED, reprise_globals.pool);
		switch_mutex_init(&reprise_globals.mutex, SWITCH_MUTEX_NESTED, reprise_globals.pool);
		reprise_globals.brokers = &broker;
		reprise_globals.node_name = "freeswitch@transport-test.invalid";
		switch_copy_string(reprise_globals.core_uuid, "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee", sizeof(reprise_globals.core_uuid));
		fake.documents[DOC_FIXTURE] = reprise_test_read_file("../fixtures/kazoo.conf.xml");
		switch_assert(fake.documents[DOC_FIXTURE]);
		/* what the two ecallmgr nodes of the soak served: each its own node
		 * name and build time, in a document of the same length */
		fake.documents[DOC_OTHER_NODE] = document_with(fake.documents[DOC_FIXTURE], "node=\"ecallmgr@ecallmgr.example.com\"",
													   "node=\"ecallmgr@ecallmg2.example.com\"");
		fake.documents[DOC_OTHER_NODE] = document_with(fake.documents[DOC_OTHER_NODE], "timestamp=\"1788295114\"", "timestamp=\"1788301977\"");
		fake.documents[DOC_VARIABLE] = document_with(fake.documents[DOC_OTHER_NODE], "<variable name=\"origination_nested_vars\" value=\"true\"/>",
													 "<variable name=\"origination_nested_vars\" value=\"false\"/>");
		fake.documents[DOC_EVENT] = document_with(fake.documents[DOC_OTHER_NODE], "<param name=\"amqp-exchange\" value=\"cdr\"/>",
												  "<param name=\"amqp-exchange\" value=\"cdr2\"/>");
		fake.documents[DOC_FETCH] = document_with(fake.documents[DOC_OTHER_NODE], "<fetch-handlers><profile ", "<fetch-handlers><profile note=\"x\" ");
		fake.documents[DOC_CONNECTION] = document_with(fake.documents[DOC_OTHER_NODE], "<param name=\"hostname\" value=\"rabbitmq.example.com\"/>",
													   "<param name=\"hostname\" value=\"rabbitmq2.example.com\"/>");
		fake.documents[DOC_UNUSED] = document_with(fake.documents[DOC_OTHER_NODE], "<caches/>",
												   "<caches><cache name=\"new\"><entry key=\"k\" type=\"string\" value=\"v\"/></cache></caches>");
		switch_log_bind_logger(transport_log, SWITCH_LOG_DEBUG, SWITCH_FALSE);
	}
}
FST_SETUP_END()

FST_TEARDOWN_BEGIN()
{
}
FST_TEARDOWN_END()

/* The load lab's case: the request on (re)connect gets no reply. Two are
 * lost; the third is answered on the same connection, with one WARNING for
 * the run of unanswered requests. */
FST_TEST_BEGIN(lost_reply_is_asked_again)
{
	const fake_step_t script[] = {{FAKE_DROP, 0}, {FAKE_DROP, 0}, {FAKE_ANSWER, 0}};

	transport_run(script, 3, 200, 50);
	fst_check(wait_until(configured, 5000));
	transport_stop();
	fst_check_int_equals(fake.requests, 3);
	fst_check_int_equals(fake.mandatory, 3);
	fst_check_int_equals(reprise_globals.config_fetches, 1);
	fst_check_int_equals(reprise_globals.config_unanswered, 2);
	fst_check_int_equals(reprise_globals.reconnects, 0);
	fst_check_int_equals(workers_starts, 1);
	fst_check_int_equals(fake.warnings, 1);
}
FST_TEST_END()

/* With the mandatory flag the broker returns a request no queue is bound
 * for: it is given up at once, long before the fetch timeout. */
FST_TEST_BEGIN(returned_request_is_asked_again)
{
	const fake_step_t script[] = {{FAKE_RETURN, 0}, {FAKE_ANSWER, 0}};

	transport_run(script, 2, 60000, 50);
	fst_check(wait_until(configured, 3000));
	transport_stop();
	fst_check_int_equals(fake.requests, 2);
	fst_check_int_equals(reprise_globals.config_fetches, 1);
	fst_check_int_equals(reprise_globals.config_unanswered, 1);
	fst_check_int_equals(reprise_globals.reconnects, 0);
	fst_check_int_equals(fake.warnings, 1);
}
FST_TEST_END()

/* A reply to a request already given up still counts. The request sent
 * after it may carry a newer document, so its reply is taken too, past its
 * deadline, and nothing more is asked. Every reply is 1.5 s late: the first
 * is given up at 1 s, the second goes out at 1.05 s, and the first reply
 * comes at 1.5 s, half a second from either edge. */
FST_TEST_BEGIN(late_reply_and_the_newer_one_count)
{
	const fake_step_t script[] = {{FAKE_ANSWER, 1500}, {FAKE_ANSWER, 1500}};

	transport_run(script, 2, 1000, 50);
	fst_check(wait_until(configured, 4000));
	fst_check(wait_until(fetched_twice, 4000));
	switch_yield(300000);
	transport_stop();
	fst_check_int_equals(fake.requests, 2);
	fst_check_int_equals(reprise_globals.config_fetches, 2);
	fst_check_int_equals(reprise_globals.config_unanswered, 1);
	fst_check_int_equals(fake.warnings, 1);
}
FST_TEST_END()

/* A reply that does not parse is asked again after the backoff, as one
 * nobody answered is; it is no lost request, so not counted as one. */
FST_TEST_BEGIN(rejected_reply_is_asked_again)
{
	const fake_step_t script[] = {{FAKE_REJECT, 0}, {FAKE_ANSWER, 0}};

	transport_run(script, 2, 60000, 50);
	fst_check(wait_until(configured, 3000));
	transport_stop();
	fst_check_int_equals(fake.requests, 2);
	fst_check_int_equals(reprise_globals.config_fetches, 1);
	fst_check_int_equals(reprise_globals.config_unanswered, 0);
	fst_check_int_equals(reprise_globals.reconnects, 0);
	fst_check_int_equals(workers_starts, 1);
}
FST_TEST_END()

/* A late reply configures the module, and the request sent after it is
 * waited on with no deadline. When that one's reply is rejected, as not
 * parsing or as over the size cap, nothing else is outstanding or planned,
 * so it is asked again after the backoff, while the late reply's
 * configuration stays in service. Timing as in
 * late_reply_and_the_newer_one_count: the first reply comes at 1.5 s, the
 * rejected one at 2.55 s, and the third request goes out at 2.6 s and is
 * answered half a second later. */
FST_TEST_BEGIN(late_reply_then_newer_rejected_is_asked_again)
{
	const fake_action_t rejections[] = {FAKE_REJECT, FAKE_OVERSIZE};
	size_t i;

	for (i = 0; i < sizeof(rejections) / sizeof(rejections[0]); i++) {
		const fake_step_t script[] = {{FAKE_ANSWER, 1500}, {rejections[i], 1500}, {FAKE_ANSWER, 500}};
		reprise_config_t *late_config;
		int fetches, unchanged;

		transport_run(script, 3, 1000, 50);
		fst_check(wait_until(configured, 4000));
		switch_mutex_lock(reprise_globals.mutex);
		late_config = reprise_globals.config;
		switch_mutex_unlock(reprise_globals.mutex);
		fst_check(late_config != NULL);

		fst_check(wait_until(requests_at_least_3, 4000));
		switch_mutex_lock(reprise_globals.mutex);
		fetches = reprise_globals.config_fetches;
		unchanged = reprise_globals.config == late_config;
		switch_mutex_unlock(reprise_globals.mutex);
		fst_check_int_equals(fetches, 1);
		fst_check(unchanged);
		fst_check(configured());

		fst_check(wait_until(fetched_twice, 3000));
		switch_yield(300000);
		transport_stop();
		fst_check_int_equals(fake.requests, 3);
		fst_check_int_equals(reprise_globals.config_fetches, 2);
		fst_check_int_equals(reprise_globals.config_unanswered, 1);
		fst_check_int_equals(reprise_globals.reconnects, 0);
		fst_check_int_equals(workers_starts, 1);
		fst_check_int_equals(workers_restarts, 0);
		fst_check_int_equals(fake.warnings, 1);
	}
}
FST_TEST_END()

/* A returned message whose content never follows does not hold the
 * transport thread: it reconnects, and the request on the new connection
 * is answered. */
FST_TEST_BEGIN(stalled_return_reconnects)
{
	const fake_step_t script[] = {{FAKE_RETURN_STALL, 0}, {FAKE_ANSWER, 0}};

	transport_run(script, 2, 60000, 50);
	fst_check(wait_until(configured, 5000));
	transport_stop();
	fst_check_int_equals(fake.requests, 2);
	fst_check_int_equals(reprise_globals.config_fetches, 1);
	fst_check_int_equals(reprise_globals.reconnects, 1);
}
FST_TEST_END()

/* `reprise refetch` while a request is outstanding waits for it; when that
 * one is given up, the refetch goes out at once, not after the backoff
 * (10 s here), and is answered. */
FST_TEST_BEGIN(refetch_while_outstanding)
{
	const fake_step_t script[] = {{FAKE_ANSWER, 0}, {FAKE_DROP, 0}, {FAKE_ANSWER, 0}};

	transport_run(script, 3, 1000, 10000);
	fst_check(wait_until(configured, 3000));
	reprise_config_refetch();
	fst_check(wait_until(requests_at_least_2, 2000));
	reprise_config_refetch();
	switch_yield(100000);
	fst_check_int_equals(fake_count(&fake.requests), 2); /* still waiting for the second */
	fst_check(reprise_globals.refetch_requested);
	fst_check(wait_until(fetched_twice, 3000));
	transport_stop();
	fst_check_int_equals(fake.requests, 3);
	fst_check_int_equals(reprise_globals.config_fetches, 2);
	fst_check_int_equals(reprise_globals.config_unanswered, 1);
	fst_check(!reprise_globals.refetch_requested);
	fst_check_int_equals(reprise_globals.reconnects, 0);
}
FST_TEST_END()

/* A refetch is not answered by a late reply to a request sent before it was
 * asked for. The refetch keeps its deadline, so when the broker drops it,
 * or returns it unroutable after the late reply came, it is given up and
 * asked again. The second request is answered 1.5 s late: it is given up
 * at 1 s and the refetch goes out at once; the late reply comes at 1.5 s,
 * the refetch's return (if any) at 1.7 s, and its deadline is at 2 s. */
FST_TEST_BEGIN(refetch_outlives_a_late_reply)
{
	const fake_step_t losses[] = {{FAKE_DROP, 0}, {FAKE_RETURN, 700}};
	size_t i;

	for (i = 0; i < sizeof(losses) / sizeof(losses[0]); i++) {
		const fake_step_t script[] = {{FAKE_ANSWER, 0}, {FAKE_ANSWER, 1500}, losses[i], {FAKE_ANSWER, 0}};

		transport_run(script, 4, 1000, 50);
		fst_check(wait_until(configured, 3000));
		reprise_config_refetch();
		fst_check(wait_until(requests_at_least_2, 2000));
		reprise_config_refetch();
		fst_check(wait_until(fetched_three_times, 5000));
		switch_yield(300000);
		transport_stop();
		fst_check_int_equals(fake.requests, 4);
		fst_check_int_equals(reprise_globals.config_fetches, 3);
		fst_check_int_equals(reprise_globals.config_unanswered, 2);
		fst_check(!reprise_globals.refetch_requested);
		fst_check_int_equals(reprise_globals.reconnects, 0);
	}
}
FST_TEST_END()

/* The request a late reply left waiting comes back unroutable: it is no
 * longer waited on, and, the late reply's configuration being in service,
 * nothing more is asked. The return comes at 2.55 s, after the late reply
 * at 1.5 s. */
FST_TEST_BEGIN(returned_after_a_late_reply_is_not_waited_on)
{
	const fake_step_t script[] = {{FAKE_ANSWER, 1500}, {FAKE_RETURN, 1500}};

	transport_run(script, 2, 1000, 50);
	fst_check(wait_until(configured, 4000));
	fst_check(wait_until(late_returned, 4000));
	switch_yield(300000);
	transport_stop();
	fst_check_int_equals(fake.requests, 2);
	fst_check_int_equals(reprise_globals.config_fetches, 1);
	fst_check_int_equals(reprise_globals.config_unanswered, 1);
	fst_check_int_equals(reprise_globals.reconnects, 0);
	fst_check_int_equals(fake.late_returns, 1);
}
FST_TEST_END()

/* The same document fetched twice restarts nothing and counts as no
 * change. */
FST_TEST_BEGIN(same_document_twice_restarts_nothing)
{
	const fake_step_t script[] = {{FAKE_ANSWER, 0, DOC_FIXTURE}, {FAKE_ANSWER, 0, DOC_FIXTURE}, {FAKE_ANSWER, 0, DOC_FIXTURE}};

	transport_run(script, 3, 1000, 50);
	fst_check(wait_until(configured, 3000));
	fst_check(refetched());
	fst_check(refetched());
	transport_stop();
	fst_check_int_equals(fake.requests, 3);
	fst_check_int_equals(reprise_globals.config_fetches, 3);
	fst_check_int_equals(reprise_globals.config_changes, 0);
	fst_check_int_equals(workers_starts, 1);
	fst_check_int_equals(workers_restarts, 0);
	fst_check_int_equals(variables_applied, 1);
}
FST_TEST_END()

/* The soak's case: two ecallmgr nodes, each serving the same configuration
 * under its own node name and build time, so the bytes differ at the same
 * length and whichever node answers a refetch decides them. Neither
 * attribute is anything the module uses: no change, no restart, however
 * the answers alternate. */
FST_TEST_BEGIN(another_nodes_copy_restarts_nothing)
{
	const fake_step_t script[] = {{FAKE_ANSWER, 0, DOC_FIXTURE}, {FAKE_ANSWER, 0, DOC_OTHER_NODE},
								  {FAKE_ANSWER, 0, DOC_FIXTURE}, {FAKE_ANSWER, 0, DOC_OTHER_NODE}};

	fst_requires(strlen(fake.documents[DOC_FIXTURE]) == strlen(fake.documents[DOC_OTHER_NODE]));
	fst_requires(strcmp(fake.documents[DOC_FIXTURE], fake.documents[DOC_OTHER_NODE]) != 0);

	transport_run(script, 4, 1000, 50);
	fst_check(wait_until(configured, 3000));
	fst_check(refetched());
	fst_check(refetched());
	fst_check(refetched());
	transport_stop();
	fst_check_int_equals(reprise_globals.config_fetches, 4);
	fst_check_int_equals(reprise_globals.config_changes, 0);
	fst_check_int_equals(workers_starts, 1);
	fst_check_int_equals(workers_restarts, 0);
	fst_check_int_equals(variables_applied, 1);
}
FST_TEST_END()

/* A part of the document nothing is built from (here <caches>) restarts
 * nothing either; a changed variable is applied, with no restart. */
FST_TEST_BEGIN(unused_part_and_variables_restart_nothing)
{
	const fake_step_t script[] = {{FAKE_ANSWER, 0, DOC_FIXTURE}, {FAKE_ANSWER, 0, DOC_UNUSED}, {FAKE_ANSWER, 0, DOC_VARIABLE}};

	transport_run(script, 3, 1000, 50);
	fst_check(wait_until(configured, 3000));
	fst_check(refetched());
	fst_check_int_equals(reprise_globals.config_changes, 0);
	fst_check_int_equals(variables_applied, 1);
	fst_check(refetched());
	transport_stop();
	fst_check_int_equals(reprise_globals.config_changes, 1);
	fst_check_int_equals(variables_applied, 2);
	fst_check_int_equals(workers_restarts, 0);
}
FST_TEST_END()

/* A real change restarts what the changed part feeds, and is told which
 * part that was: an event profile is no business of the workers', a
 * connection is everyone's. Each document here also carries the other
 * node's name and build time, which add nothing to the parts. */
FST_TEST_BEGIN(changed_part_restarts_what_it_feeds)
{
	const struct {
		fake_doc_t doc;
		uint32_t changed;
	} cases[] = {{DOC_EVENT, REPRISE_CONF_EVENTS}, {DOC_FETCH, REPRISE_CONF_FETCH}, {DOC_CONNECTION, REPRISE_CONF_CONNECTIONS}};
	size_t i;

	for (i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
		const fake_step_t script[] = {{FAKE_ANSWER, 0, DOC_FIXTURE}, {FAKE_ANSWER, 0, cases[i].doc}, {FAKE_ANSWER, 0, cases[i].doc}};

		transport_run(script, 3, 1000, 50);
		fst_check(wait_until(configured, 3000));
		fst_check(refetched());
		fst_check_int_equals(reprise_globals.config_changes, 1);
		fst_check_int_equals(workers_restarts, 1);
		fst_check_int_equals(restart_changed, cases[i].changed);
		/* and the changed document, once in service, is the one compared with */
		fst_check(refetched());
		transport_stop();
		fst_check_int_equals(reprise_globals.config_changes, 1);
		fst_check_int_equals(workers_restarts, 1);
		fst_check_int_equals(variables_applied, 1);
	}
	fst_check(!(REPRISE_CONF_EVENTS & REPRISE_CONF_FOR_WORKERS));
	fst_check(!(REPRISE_CONF_FETCH & (REPRISE_CONF_FOR_WORKERS | REPRISE_CONF_FOR_EVENTS)));
	fst_check(REPRISE_CONF_CONNECTIONS & REPRISE_CONF_FOR_WORKERS & REPRISE_CONF_FOR_EVENTS);
}
FST_TEST_END()

FST_SUITE_END()
FST_MINCORE_END()
