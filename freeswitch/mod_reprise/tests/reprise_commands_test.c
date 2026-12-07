/*
 * Use the real sendevent conversion and the native FreeSWITCH body accessor.
 *
 * Copyright (C) 2026 Vonix LLC
 *
 * This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/.
 */
#include <test/switch_test.h>
#include "../src/reprise_commands.c"
/* ci/sanitize.sh links every `make test` binary with --wrap=realloc */
#include "reprise_test_alloc.h"

FST_MINCORE_BEGIN("../conf")
FST_SUITE_BEGIN(reprise_commands)
FST_SETUP_BEGIN() {} FST_SETUP_END()
FST_TEARDOWN_BEGIN() {} FST_TEARDOWN_END()

FST_TEST_BEGIN(notify_body)
{
	const char *bodies[] = {
		"Messages-Waiting: no\r\nVoice-Message: 0/0 (0/0)\r\n",
		"Messages-Waiting: yes\r\nVoice-Message: 1/0 (0/0)\r\n",
		"Messages-Waiting: no\r\nVoice-Message: 0/1 (0/0)\r\n",
		"literal %s %n and UTF-8: \xc3\xa9", ""
	};
	unsigned int i;
	for (i = 0; i < sizeof(bodies)/sizeof(bodies[0]); i++) {
		switch_event_t *event = NULL;
		cJSON *headers = cJSON_CreateObject();
		cJSON_AddStringToObject(headers, "body", bodies[i]);
		cJSON_AddStringToObject(headers, "event-string", "message-summary");
		switch_event_create(&event, SWITCH_EVENT_NOTIFY);
		sendevent_headers(headers, event);
		fst_check_string_equals(switch_str_nil(switch_event_get_body(event)), bodies[i]);
		fst_check_string_equals(switch_event_get_header(event, "event-string"), "message-summary");
		switch_event_destroy(&event);
		cJSON_Delete(headers);
	}
}
FST_TEST_END()

FST_TEST_BEGIN(channel_headers_do_not_become_body)
{
	switch_event_t *event = NULL;
	cJSON *headers = cJSON_Parse("{\"body\":\"channel variable\",\"other\":\"value\"}");
	switch_event_create(&event, SWITCH_EVENT_CHANNEL_DATA);
	json_to_headers(headers, event);
	fst_check(switch_event_get_body(event) == NULL);
	fst_check_string_equals(switch_event_get_header(event, "body"), "channel variable");
	switch_event_destroy(&event);
	cJSON_Delete(headers);
}
FST_TEST_END()

/* a CHANNEL_SYNC for a channel FreeSWITCH no longer has says so; other
 * events for an unknown call id go out as before */
FST_TEST_BEGIN(sendevent_gone_channel)
{
	switch_event_t *event = NULL;

	switch_event_create_subclass(&event, SWITCH_EVENT_CUSTOM, "CHANNEL_SYNC");
	fst_check_int_equals(sendevent_channel_data(event, SWITCH_EVENT_CUSTOM, "CHANNEL_SYNC",
												"11111111-2222-3333-4444-555555555555"), 0);
	fst_check_string_equals(switch_event_get_header(event, "Channel-Not-Found"), "true");
	fst_check(switch_event_get_header(event, "Unique-ID") == NULL);
	switch_event_destroy(&event);

	switch_event_create_subclass(&event, SWITCH_EVENT_CUSTOM, "CHANNEL_METAFLOW");
	fst_check_int_equals(sendevent_channel_data(event, SWITCH_EVENT_CUSTOM, "CHANNEL_METAFLOW",
												"11111111-2222-3333-4444-555555555555"), 0);
	fst_check(switch_event_get_header(event, "Channel-Not-Found") == NULL);
	switch_event_destroy(&event);

	/* no call id: nothing to look up, nothing to say */
	switch_event_create_subclass(&event, SWITCH_EVENT_CUSTOM, "CHANNEL_SYNC");
	fst_check_int_equals(sendevent_channel_data(event, SWITCH_EVENT_CUSTOM, "CHANNEL_SYNC", NULL), 0);
	fst_check(switch_event_get_header(event, "Channel-Not-Found") == NULL);
	switch_event_destroy(&event);
}
FST_TEST_END()

FST_TEST_BEGIN(missing_body)
{
	switch_event_t *event = NULL;
	switch_event_create(&event, SWITCH_EVENT_NOTIFY);
	sendevent_headers(NULL, event);
	fst_check(switch_event_get_body(event) == NULL);
	switch_event_destroy(&event);
}
FST_TEST_END()
/* ecallmgr removes from its caches whatever a listing leaves out: only the
 * node's own list, or the empty list of a node with nothing to answer the
 * command, is answered ok */
FST_TEST_BEGIN(a_listing_that_ran_is_answered_as_it_is)
{
	char *out = strdup("<conferences><conference name=\"one\"/></conferences>");
	fst_check(api_listing(1, SWITCH_STATUS_SUCCESS, &out, "<", "<conferences></conferences>") == 1);
	fst_check_string_equals(out, "<conferences><conference name=\"one\"/></conferences>");
	free(out);

	out = strdup("[]");
	fst_check(api_listing(1, SWITCH_STATUS_SUCCESS, &out, "{[", "{\"row_count\":0,\"rows\":[]}") == 1);
	fst_check_string_equals(out, "[]");
	free(out);
}
FST_TEST_END()

FST_TEST_BEGIN(a_listing_nothing_answers_is_the_empty_list)
{
	char *out = NULL;
	fst_check(api_listing(0, SWITCH_STATUS_NOTFOUND, &out, "<", "<conferences></conferences>") == 1);
	fst_check_string_equals(out, "<conferences></conferences>");
	free(out);

	/* the minimal core loads no modules: nothing answers `conference` */
	out = NULL;
	fst_check(api_dispatch("conference", "xml_list", &out) == 1);
	fst_check_string_equals(out, "<conferences></conferences>");
	free(out);
}
FST_TEST_END()

FST_TEST_BEGIN(a_listing_that_failed_is_an_error)
{
	char *out = strdup("");
	fst_check(api_listing(1, SWITCH_STATUS_FALSE, &out, "<", "<conferences></conferences>") == 0);
	fst_check_string_equals(out, "-ERR no list");
	free(out);

	/* the command ran and answered with something that is no list */
	out = strdup("+OK");
	fst_check(api_listing(1, SWITCH_STATUS_SUCCESS, &out, "{[", "{\"row_count\":0,\"rows\":[]}") == 0);
	fst_check_string_equals(out, "-ERR +OK");
	free(out);

	out = strdup("-ERR Database error!");
	fst_check(api_listing(1, SWITCH_STATUS_SUCCESS, &out, "{[", "{\"row_count\":0,\"rows\":[]}") == 0);
	fst_check_string_equals(out, "-ERR Database error!");
	free(out);

	/* a list that came with a failure is not taken for the node's list */
	out = strdup("<conferences></conferences>");
	fst_check(api_listing(1, SWITCH_STATUS_FALSE, &out, "<", "<conferences></conferences>") == 0);
	fst_check(!strncmp(out, "-ERR", 4));
	free(out);

	out = NULL;
	fst_check(api_listing(0, SWITCH_STATUS_MEMERR, &out, "<", "<conferences></conferences>") == 0);
	fst_check(out == NULL);
}
FST_TEST_END()
FST_SUITE_END()
FST_MINCORE_END()
