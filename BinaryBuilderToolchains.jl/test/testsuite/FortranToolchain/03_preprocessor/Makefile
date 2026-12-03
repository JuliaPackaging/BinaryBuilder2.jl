PROJECT_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
include ../common.mk

CPP_PROG := $(PROJECT_DIR_BUILD)/cpp$(exeext)
all: $(CPP_PROG)

$(PROJECT_DIR_BUILD):
	mkdir -p $@

$(CPP_PROG): cpp.F90 | $(PROJECT_DIR_BUILD)
	$(FC) -o $@ '-DGREETING="preprocessed"' $(FFLAGS) $< $(LDFLAGS)
compile: $(CPP_PROG)

clean:
	rm -rf $(PROJECT_DIR_BUILD)

run: $(CPP_PROG)
	@$(CPP_PROG)

check: $(CPP_PROG)
	@[ "$$($(CPP_PROG))" = "preprocessed" ]

.PHONY: compile
