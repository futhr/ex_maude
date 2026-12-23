# ExMaude native helpers
#
# maude_guard ends an interpreter and its process group when the Erlang VM
# goes away. It needs only a C compiler.
#
# maude_bridge is the C-Node that talks to the VM over the Erlang distribution
# protocol. It needs erl_interface, which is part of OTP but packaged
# separately by some distributions; without it only the guard is built.

.DEFAULT_GOAL := all

CC ?= cc
CFLAGS ?= -O2
WARNINGS := -Wall -Wextra -Werror -Wno-unused-parameter
UNAME_S := $(shell uname -s)

PRIV_DIR := ../priv
GUARD := $(PRIV_DIR)/maude_guard
HELPER_SRCS := maude_guard.c maude_guard_test.c maude_child.h

.PHONY: all clean info install test guard-test lint format-check format

$(PRIV_DIR):
	@mkdir -p $(PRIV_DIR)

$(GUARD): maude_guard.c maude_child.h Makefile | $(PRIV_DIR)
	$(CC) $(CFLAGS) $(WARNINGS) -o $@ maude_guard.c
	@echo "Built: $@"

maude_guard_test: maude_guard_test.c Makefile
	$(CC) $(CFLAGS) $(WARNINGS) -o $@ maude_guard_test.c

guard-test: maude_guard_test $(GUARD)
	./maude_guard_test $(GUARD)

# Detect erl_interface location
# Use halt(0) on success, halt(1) on failure to properly set exit code
EI_DIR := $(shell erl -noshell -eval 'case code:lib_dir(erl_interface) of {error,_} -> halt(1); Path -> io:format("~s", [Path]), halt(0) end' 2>/dev/null)

# Check if erl_interface was found
ifeq ($(EI_DIR),)
# erl_interface not available - provide helpful message and skip compilation

$(warning )
$(warning ========================================)
$(warning  erl_interface library not found!)
$(warning  C-Node backend will not be available.)
$(warning ========================================)
$(warning )
$(warning Your Erlang installation may not include erl_interface.)
$(warning )
$(warning On macOS with Homebrew:)
$(warning   brew reinstall erlang)
$(warning )
$(warning On Debian/Ubuntu:)
$(warning   apt install erlang-dev)
$(warning )
$(warning On Fedora/RHEL:)
$(warning   dnf install erlang-devel)
$(warning )

all: $(GUARD)
	@echo "Skipping C-Node compilation (erl_interface not available)"
	@echo "The Port backend will still work."

test: guard-test

clean:
	rm -f $(GUARD) maude_guard_test

info:
	@echo "erl_interface: NOT FOUND"
	@echo "C-Node compilation: DISABLED"

install: all

SRCS :=

else
# erl_interface IS available - proceed with compilation

# Find ERTS include path for erl_nif.h and other headers
ERTS_INCLUDE := $(shell erl -noshell -eval 'io:format("~s/erts-~s/include", [code:root_dir(), erlang:system_info(version)]), halt().' 2>/dev/null)

# Erlang Interface paths
EI_INCLUDE := $(EI_DIR)/include
EI_LIB := $(EI_DIR)/lib

# Compiler settings
# -D_REENTRANT is required for OTP 21+ to use __erl_errno_place() instead of __erl_errno symbol
BRIDGE_CFLAGS := $(CFLAGS) $(WARNINGS) -Wno-deprecated-declarations -D_REENTRANT -isystem $(EI_INCLUDE) -isystem $(ERTS_INCLUDE)
LDFLAGS += -L$(EI_LIB) -lei -lpthread

# Target binary (goes in priv/)
TARGET := $(PRIV_DIR)/maude_bridge

# Source files
SRCS := maude_bridge.c
OBJS := $(SRCS:.c=.o)

# Default target
all: $(GUARD) $(TARGET)
	@:

# Link the binary
$(TARGET): $(OBJS) | $(PRIV_DIR)
	$(CC) -o $@ $(OBJS) $(LDFLAGS)
	@echo "Built: $@"

test: maude_bridge_test guard-test
	./maude_bridge_test

maude_bridge_test: maude_bridge_test.c maude_bridge.c maude_child.h Makefile
	$(CC) $(BRIDGE_CFLAGS) -UNDEBUG -o $@ maude_bridge_test.c $(LDFLAGS)

# Compile C files
%.o: %.c maude_child.h Makefile
	$(CC) $(BRIDGE_CFLAGS) -c $< -o $@

# Clean build artifacts
clean:
	rm -f $(OBJS) $(TARGET) $(GUARD) maude_bridge_test maude_guard_test

# Install target (for mix compile)
install: all

# Debug build with symbols
debug: BRIDGE_CFLAGS += -g -DDEBUG -O0
debug: clean all

# Show configuration (for debugging build issues)
info:
	@echo "Platform:     $(UNAME_S)"
	@echo "EI_DIR:       $(EI_DIR)"
	@echo "EI_INCLUDE:   $(EI_INCLUDE)"
	@echo "EI_LIB:       $(EI_LIB)"
	@echo "ERTS_INCLUDE: $(ERTS_INCLUDE)"
	@echo "CC:           $(CC)"
	@echo "CFLAGS:       $(BRIDGE_CFLAGS)"
	@echo "LDFLAGS:      $(LDFLAGS)"
	@echo "TARGET:       $(TARGET)"
	@echo ""
	@echo "ei.h exists:  $$(test -f $(EI_INCLUDE)/ei.h && echo YES || echo NO)"
	@echo "libei exists: $$(test -f $(EI_LIB)/libei.a && echo YES || echo NO)"

endif

# Lint C code with clang-tidy (optional)
lint:
	@if command -v clang-tidy >/dev/null 2>&1; then \
		clang-tidy maude_guard.c -- $(CFLAGS) $(WARNINGS) && \
		if [ -n "$(SRCS)" ]; then clang-tidy $(SRCS) -- $(BRIDGE_CFLAGS); fi; \
	else \
		echo "clang-tidy not found, skipping lint"; \
	fi

# Format check with clang-format (optional)
format-check:
	@if command -v clang-format >/dev/null 2>&1; then \
		clang-format --dry-run --Werror $(HELPER_SRCS) $(SRCS) $(wildcard maude_bridge_test.c); \
	else \
		echo "clang-format not found, skipping format check"; \
	fi

# Format code with clang-format
format:
	@if command -v clang-format >/dev/null 2>&1; then \
		clang-format -i $(HELPER_SRCS) $(SRCS) $(wildcard maude_bridge_test.c); \
	else \
		echo "clang-format not found"; \
	fi
