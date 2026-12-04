/* The Modules object in the kz_nodes advertise and in node.info.
 *
 * The heartbeat lists loaded modules only. node.info carries both lists, and
 * reads mod_dir in a pool of its own: the core's
 * switch_loadable_module_enumerate_available scans it in
 * loadable_modules.pool, which is never freed, so every call leaks.
 *
 * A full core: the minimal one never initialises the loadable-module table
 * these lists are read from.
 *
 * The core scan is what leaks, so the tests count it: the Makefile links
 * this suite with --wrap=switch_loadable_module_enumerate_available, which
 * sends the module's calls through the counter below to the real function.
 *
 * Copyright (C) 2026 Vonix LLC
 *
 * This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at https://mozilla.org/MPL/2.0/.
 */
#include <switch.h>
#include <test/switch_test.h>
#include "reprise.h"

static int scans;

SWITCH_DECLARE(switch_status_t) __real_switch_loadable_module_enumerate_available(const char *dir_path,
																				 switch_modulename_callback_func_t callback,
																				 void *user_data);

SWITCH_DECLARE(switch_status_t) __wrap_switch_loadable_module_enumerate_available(const char *dir_path,
																				 switch_modulename_callback_func_t callback,
																				 void *user_data)
{
	scans++;
	return __real_switch_loadable_module_enumerate_available(dir_path, callback, user_data);
}

static int module_name(void *arg, const char *name)
{
	if (!strstr(name, "CORE")) cJSON_AddItemToArray((cJSON *) arg, cJSON_CreateString(name));
	return 0;
}

static int count_string(cJSON *array, const char *s)
{
	cJSON *item;
	int n = 0;
	for (item = array ? array->child : NULL; item; item = item->next) {
		if (item->type == cJSON_String && item->valuestring && !strcmp(item->valuestring, s)) n++;
	}
	return n;
}

static cJSON *jobj(cJSON *json, const char *key)
{
	cJSON *item = cJSON_GetObjectItem(json, key);
	return (item && item->type == cJSON_Object) ? item : NULL;
}

static int is_array(cJSON *json, const char *key)
{
	cJSON *item = cJSON_GetObjectItem(json, key);
	return item && item->type == cJSON_Array;
}

FST_CORE_BEGIN("../conf")
{
	switch_copy_string(reprise_globals.core_uuid, "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee", sizeof(reprise_globals.core_uuid));
	reprise_globals.node_name = "freeswitch@test.local";

	FST_SUITE_BEGIN(reprise_node)

	FST_SETUP_BEGIN()
	{
		scans = 0;
	}
	FST_SETUP_END()

	FST_TEARDOWN_BEGIN()
	{
	}
	FST_TEARDOWN_END()

	FST_TEST_BEGIN(advertise_lists_loaded_modules_only)
	{
		cJSON *adv = reprise_node_advertise_json("local");
		cJSON *modules = jobj(adv, "Modules");

		fst_check_int_equals(scans, 0); /* no core scan */
		fst_requires(modules);
		fst_check(is_array(modules, "loaded"));
		fst_check(cJSON_GetObjectItem(modules, "available") == NULL);
		/* mod_sofia is claimed before it loads, so the monitor skips its
		 * node-start batch; this core does not load it */
		fst_check_int_equals(count_string(cJSON_GetObjectItem(modules, "loaded"), "mod_sofia"), 1);
		cJSON_Delete(adv);
	}
	FST_TEST_END()

	FST_TEST_BEGIN(node_info_lists_loaded_and_available_modules)
	{
		cJSON *info = reprise_node_info_json();
		cJSON *modules = jobj(info, "Modules");
		cJSON *available, *expected = cJSON_CreateArray(), *item;

		fst_check_int_equals(scans, 0); /* no core scan */
		fst_requires(modules);
		fst_check(is_array(modules, "loaded"));
		fst_requires(is_array(modules, "available"));

		/* the same list the core function gives. Called by its own name, it
		 * goes through the wrap like the module's calls would: the count
		 * going to 1 shows the wrap intercepts them. */
		switch_loadable_module_enumerate_available(SWITCH_GLOBAL_dirs.mod_dir, module_name, expected);
		fst_check_int_equals(scans, 1);
		fst_check(cJSON_GetArraySize(expected) > 0);
		available = cJSON_GetObjectItem(modules, "available");
		fst_check_int_equals(cJSON_GetArraySize(available), cJSON_GetArraySize(expected));
		for (item = expected->child; item; item = item->next) {
			fst_check_int_equals(count_string(available, item->valuestring), 1);
		}
		cJSON_Delete(expected);
		/* node.info reports what is loaded, no claim */
		fst_check_int_equals(count_string(cJSON_GetObjectItem(modules, "loaded"), "mod_sofia"), 0);
		cJSON_Delete(info);
	}
	FST_TEST_END()

	FST_SUITE_END()
}
FST_CORE_END()

/* For Emacs:
 * Local Variables:
 * mode:c
 * indent-tabs-mode:t
 * tab-width:4
 * c-basic-offset:4
 * End:
 * For VIM:
 * vim:set softtabstop=4 shiftwidth=4 tabstop=4
 */
