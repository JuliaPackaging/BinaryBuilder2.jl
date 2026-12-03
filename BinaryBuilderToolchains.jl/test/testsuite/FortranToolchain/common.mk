include $(dir $(lastword $(MAKEFILE_LIST)))/../CToolchain/common.mk

FC ?= $(CC_TARGET)-gfortran
FFLAGS ?= -g -O2
