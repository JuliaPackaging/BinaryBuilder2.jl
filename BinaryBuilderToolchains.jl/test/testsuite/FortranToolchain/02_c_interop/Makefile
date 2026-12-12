PROJECT_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
include ../common.mk

FC_LINKED := $(PROJECT_DIR_BUILD)/fc_linked$(exeext)
CC_LINKED := $(PROJECT_DIR_BUILD)/cc_linked$(exeext)

all: $(FC_LINKED) $(CC_LINKED)

$(PROJECT_DIR_BUILD):
	mkdir -p $@

$(PROJECT_DIR_BUILD)/dot.o: dot.f90 | $(PROJECT_DIR_BUILD)
	$(FC) -c -o $@ $(FFLAGS) $<

$(PROJECT_DIR_BUILD)/main.o: main.c | $(PROJECT_DIR_BUILD)
	$(CC) -c -o $@ $(CPPFLAGS) $(CFLAGS) $<

$(FC_LINKED): $(PROJECT_DIR_BUILD)/main.o $(PROJECT_DIR_BUILD)/dot.o
	$(FC) -o $@ $^ $(LDFLAGS)

# `libgfortran` is installed next to the C compiler's own runtime libraries
$(CC_LINKED): $(PROJECT_DIR_BUILD)/main.o $(PROJECT_DIR_BUILD)/dot.o
	$(CC) -o $@ $^ -lgfortran $(LDFLAGS)

compile: $(FC_LINKED) $(CC_LINKED)

clean:
	rm -rf $(PROJECT_DIR_BUILD)

run: $(FC_LINKED) $(CC_LINKED)
	@$(FC_LINKED)
	@$(CC_LINKED)

check: $(FC_LINKED) $(CC_LINKED)
	@[ "$$($(FC_LINKED))" = "64.0" ]
	@[ "$$($(CC_LINKED))" = "64.0" ]

.PHONY: compile
