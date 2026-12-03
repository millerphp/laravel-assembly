# Laravel/Assembly — build for Apple Silicon (arm64 Mach-O)
AS_FLAGS := -arch arm64 -c -I framework/include
LD_FLAGS := -arch arm64

FRAMEWORK := $(shell find framework -name '*.s')
APP       := $(shell find app routes -name '*.s')
SOURCES   := $(FRAMEWORK) $(APP)
OBJECTS   := $(patsubst %.s,build/%.o,$(SOURCES))

bin/laravel: $(OBJECTS)
	@mkdir -p bin
	clang $(LD_FLAGS) -o $@ $(OBJECTS)
	@echo "  built $@ ($$(stat -f %z $@) bytes)"

build/%.o: %.s framework/include/laravel.inc
	@mkdir -p $(dir $@)
	clang $(AS_FLAGS) -o $@ $<

clean:
	rm -rf build bin/laravel

.PHONY: clean
