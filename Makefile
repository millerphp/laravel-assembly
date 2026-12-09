# Laravel/Assembly — build one binary per target.
#
#   make                         native build (host OS + CPU)
#   make OS=linux ARCH=arm64     cross-build (uses aarch64-linux-gnu-as/ld)
#   make OS=linux ARCH=x86_64
#   make OS=darwin ARCH=arm64    macOS on Apple Silicon (needs Xcode CLT)
#
# Output: bin/laravel-<os>-<arch>. Override the tools with AS=, LD= or CROSS=.

HOST_OS   := $(shell uname -s | tr '[:upper:]' '[:lower:]')
HOST_ARCH := $(shell uname -m | sed -e 's/^aarch64$$/arm64/' -e 's/^amd64$$/x86_64/')

OS   ?= $(HOST_OS)
ARCH ?= $(HOST_ARCH)
TARGET := $(OS)-$(ARCH)

SUPPORTED := darwin-arm64 linux-arm64 linux-x86_64
ifeq ($(filter $(TARGET),$(SUPPORTED)),)
  $(error Unsupported target '$(TARGET)'. Use OS=darwin|linux ARCH=arm64|x86_64 (supported: $(SUPPORTED)))
endif

# --- toolchain --------------------------------------------------------------
ifeq ($(OS),darwin)
  PLATFORM := framework/Platform/Darwin.$(ARCH).s
  AS_FLAGS := -arch $(ARCH) -c
  LD_FLAGS := -arch $(ARCH)
  AS_OUT   := -o
else
  PLATFORM := framework/Platform/Linux.$(ARCH).s
  # Cross-assemble when the target is not the machine we are on.
  ifeq ($(HOST_OS)-$(HOST_ARCH),$(TARGET))
    CROSS ?=
  else ifeq ($(ARCH),arm64)
    CROSS ?= aarch64-linux-gnu-
  else
    CROSS ?= x86_64-linux-gnu-
  endif
  AS_FLAGS :=
  LD_FLAGS := -static -e _start
  AS_OUT   := -o
endif
# make predefines AS (and sometimes LD); only an explicit AS=/LD= should win.
ifneq ($(filter default undefined,$(origin AS)),)
  AS := $(if $(filter darwin,$(OS)),clang,$(CROSS)as)
endif
ifneq ($(filter default undefined,$(origin LD)),)
  LD := $(if $(filter darwin,$(OS)),clang,$(CROSS)ld)
endif

INCLUDES := -I framework/include -I framework/include/os/$(OS) \
            -I framework/include/arch/$(ARCH) -I .

# --- sources ----------------------------------------------------------------
# Foo.s         architecture-neutral (routes, middleware stack, database tables)
# Foo.<arch>.s  instructions for one CPU
# framework/Platform/<Os>.<arch>.s   the OS layer, exactly one per target
DIRS     := framework app routes database
SHARED   := $(shell find $(DIRS) -name '*.s' ! -name '*.arm64.s' ! -name '*.x86_64.s' ! -path 'framework/Platform/*')
ARCH_SRC := $(shell find $(DIRS) -name '*.$(ARCH).s' ! -path 'framework/Platform/*')
SOURCES  := $(SHARED) $(ARCH_SRC) $(PLATFORM)
OBJECTS  := $(patsubst %.s,build/$(TARGET)/%.o,$(SOURCES))
INCS     := $(shell find framework/include database -name '*.inc')
BIN      := bin/laravel-$(TARGET)

$(BIN): $(OBJECTS)
	@mkdir -p bin
	$(LD) $(LD_FLAGS) -o $@ $(OBJECTS)
	@echo "  built $@ ($$(wc -c < $@ | tr -d ' ') bytes)"

build/$(TARGET)/%.o: %.s $(INCS)
	@mkdir -p $(dir $@)
	$(AS) $(AS_FLAGS) $(INCLUDES) $(AS_OUT) $@ $<

# Print the binary path for a target (used by ./artisan).
bin-path:
	@echo $(BIN)

# Print the source files for a target (used by ./artisan about).
sources:
	@echo $(SOURCES)

# Tests: HTTP smoke tests + Blade and database conformance for this target.
test: $(BIN)
	tests/smoke.sh $(BIN)
	BIN=$(BIN) tests/blade/run.sh
	BIN=$(BIN) tests/db/run.sh

# Regenerate tests/blade/expected with real Blade and tests/db/expected with
# real SQLite + illuminate/database (needs PHP + composer, and sqlite3).
golden:
	cd tests/blade/oracle && composer install --quiet --no-interaction
	php tests/blade/oracle/render.php
	cd tests/db/oracle && composer install --quiet --no-interaction
	php tests/db/oracle/run.php
	php tests/db/oracle/btw.php

clean:
	rm -rf build bin/laravel-*

.PHONY: clean bin-path sources test golden
