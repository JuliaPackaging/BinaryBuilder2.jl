PROJECT_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
include ../common.mk

LIBSTATS := $(PROJECT_DIR_BUILD)/libstats/libstats.$(dlext)
USE_STATS := $(PROJECT_DIR_BUILD)/use_stats$(exeext)

all: $(USE_STATS)

$(PROJECT_DIR_BUILD) $(PROJECT_DIR_BUILD)/libstats:
	mkdir -p $@

# `-J` puts `stats.mod` next to the library
$(LIBSTATS): stats.f90 | $(PROJECT_DIR_BUILD)/libstats
	$(FC) -shared -fPIC -o $@ -J$(dir $@) $(FFLAGS) $< $(LDFLAGS)

$(USE_STATS): use_stats.f90 $(LIBSTATS) | $(PROJECT_DIR_BUILD)
	$(FC) -o $@ -I$(dir $(LIBSTATS)) -J$(PROJECT_DIR_BUILD) $(FFLAGS) $< -L$(dir $(LIBSTATS)) $(call rpath,libstats) -lstats $(LDFLAGS)

compile: $(USE_STATS)

clean:
	rm -rf $(PROJECT_DIR_BUILD)

run: $(USE_STATS)
	@$(USE_STATS)

check: $(USE_STATS)
	@[ "$$($(USE_STATS))" = " 3.0" ]

.PHONY: compile
