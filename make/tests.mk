.PHONY: clean-test
clean-test: clean-test-core clean-test-apps

.PHONY: clean-test-core
clean-test-core:
	@ROOT=$(ROOT) $(MAKE) -j$(JOBS) -C $(CORE_DIR) clean-test

.PHONY: clean-test-apps
clean-test-apps:
	@ROOT=$(ROOT) $(MAKE) -j$(JOBS) -C $(APPS_DIR) clean-test

.PHONY: compile-proper
compile-proper: ERLC_OPTS += -DPROPER
compile-proper: compile-test

.PHONY: compile-test
compile-test: ERLC_OPTS += +nowarn_missing_spec
compile-test: compile-test-core compile-test-apps

.PHONY: compile-test-core
compile-test-core: deps
	@ROOT=$(ROOT) $(MAKE) -j$(JOBS) -C $(CORE_DIR) compile-test-direct

.PHONY: compile-test-apps
compile-test-apps: deps
	@ROOT=$(ROOT) $(MAKE) -j$(JOBS) -C $(APPS_DIR) compile-test-direct

.PHONY: eunit
eunit: eunit-core eunit-apps

## Every test directory is compiled before any suite runs: test helpers are
## shared across applications (kzd_test_fixtures in kazoo_documents is set up
## by kazoo_apps, kazoo_endpoint and kazoo_convert tests), and the per-app
## dependency list cannot be trusted to name them all. The core suites need
## the applications built too, not only core: kazoo_apps reads the system
## config schemas out of crossbar's priv through code:priv_dir/1, which only
## answers once applications/crossbar/ebin exists on the code path. A warm
## CI cache carried it from the previous run and hid that; a cold tree failed
## 44 kazoo_apps tests (build 240).
.PHONY: eunit-core
eunit-core: deps compile-test-core compile-test-apps
	@ROOT=$(ROOT) $(MAKE) -j$(JOBS) -C $(CORE_DIR) eunit

.PHONY: eunit-apps
eunit-apps: deps compile-test-core compile-test-apps
	@ROOT=$(ROOT) $(MAKE) -j$(JOBS) -C $(APPS_DIR) eunit

## eunit-parallel: what CI runs. The same suites as `eunit`, in less time:
## the tree is test-compiled once, as above and still one application at a
## time (JOBS), and then only each application's eunit-run is entered, up to
## EUNIT_JOBS of them at once. `eunit` instead goes back through each
## application's compile-test, which regenerates .test.deps, reformats the
## JSON and re-enters its dependencies one after another; across the tree
## that cost more than the tests. Each suite runs in its own VM, so they
## share nothing but the file system and ports (tests listen on port 0).
##
## Output is grouped by application (--output-sync), so a log reads as it
## did serially, in completion order. The Gleam applications have no eunit
## suite and are left out. The test-only dependencies some applications name
## (TEST_DEPS in their deps.mk) are fetched first, as their compile-test
## would. EUNIT_JOBS is set rather than read from nproc: in a container
## nproc counts the host's CPUs, not the container's.
EUNIT_JOBS ?= 4

EUNIT_DIRS = $(filter-out $(addprefix $(ROOT)/,$(GLEAM_DIRS)),$(patsubst %/Makefile,%,$(sort $(wildcard $(CORE_DIR)/*/Makefile)) $(sort $(wildcard $(APPS_DIR)/*/Makefile))))
EUNIT_RUNS = $(patsubst $(ROOT)/%,eunit-run/%,$(EUNIT_DIRS))
EUNIT_TEST_DEPS_DIRS = $(patsubst %/deps.mk,%,$(shell grep -l '^TEST_DEPS' $(addsuffix /deps.mk,$(EUNIT_DIRS)) 2>/dev/null))

.PHONY: eunit-parallel eunit-test-deps eunit-parallel-run
eunit-parallel: deps compile-test-core compile-test-apps
	@$(MAKE) eunit-test-deps
	@$(MAKE) -k -j$(EUNIT_JOBS) --output-sync=target eunit-parallel-run

eunit-test-deps:
	@for dir in $(EUNIT_TEST_DEPS_DIRS); do \
	    ROOT=$(ROOT) $(MAKE) -C $$dir test-deps || exit 1; \
	 done

eunit-parallel-run: $(EUNIT_RUNS)

.PHONY: $(EUNIT_RUNS)
$(EUNIT_RUNS): eunit-run/%:
	@ROOT=$(ROOT) $(MAKE) -C $(ROOT)/$* eunit-run

.PHONY: proper
proper: ERLC_OPTS += -DPROPER
proper: proper-core proper-apps

.PHONY: proper-core
proper-core: deps
	@ROOT=$(ROOT) $(MAKE) -j$(JOBS) -C $(CORE_DIR) proper

.PHONY: proper-apps
proper-apps: deps
	@ROOT=$(ROOT) $(MAKE) -j$(JOBS) -C $(APPS_DIR) proper

.PHONY: test
test: ERLC_OPTS += -DPROPER
test: ERLC_OPTS += +nowarn_missing_spec
test: test-core test-apps

.PHONY: test-core
test-core: deps
	@ROOT=$(ROOT) $(MAKE) -j$(JOBS) -C $(CORE_DIR) test

.PHONY: test-apps
test-apps: deps
	@ROOT=$(ROOT) $(MAKE) -j$(JOBS) -C $(APPS_DIR) test

.PHONY: coverage-report
coverage-report:
	$(ROOT)/scripts/cover.escript

.PHONY: check
check: ERLC_OPTS += -DPROPER
check: compile-test eunit clean kazoo
