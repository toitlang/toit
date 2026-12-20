# Copyright (C) 2021 Toitware ApS.
#
# This library is free software; you can redistribute it and/or
# modify it under the terms of the GNU Lesser General Public
# License as published by the Free Software Foundation; version
# 2.1 only.
#
# This library is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
# Lesser General Public License for more details.
#
# The license can be found in the file `LICENSE` in the top level
# directory of this repository.

.ONESHELL: # Run all lines of targets in one shell
.NOTPARALLEL:
.SHELLFLAGS += -e
SHELL=bash

# General options.
BUILD ?= build
HOST ?= host
BUILD_TYPE ?= Release
TARGET ?= $(HOST)
TOOLCHAIN ?= $(TARGET)

prefix ?= /usr

# Use 'make flash ESP32_ENTRY=examples/mandelbrot.toit' to flash
# a firmware version with an embedded application.
ESP32_CHIP=esp32
ESP32_PORT=

# The system process is started from its own entry point.
ESP32_SYSTEM_ENTRY=system/extensions/esp32/boot.toit

ifeq ($(ESP32_CHIP),esp32s3-spiram-octo)
	IDF_TARGET=esp32s3
else ifeq ($(ESP32_CHIP),esp32-eth-clk-out17)
	IDF_TARGET=esp32
else
	IDF_TARGET=$(ESP32_CHIP)
endif
export IDF_TARGET

# Use Toitware ESP-IDF fork by default.
export IDF_PATH ?= $(CURDIR)/third_party/esp-idf

ifeq ($(OS),Windows_NT)
	EXE_SUFFIX=.exe
	DETECTED_OS=$(OS)
else
	EXE_SUFFIX=
	DETECTED_OS=$(shell uname)
endif

# If the user has not set the IGNORE_SUBMODULE variable, we check if a
# version.cmake file exists. If it does, then we assume that this is a
# tarball and that we should not do the check.
ifeq ($(origin IGNORE_SUBMODULE), undefined)
  ifneq ("$(wildcard version.cmake)", "")
    IGNORE_SUBMODULE := 1
  endif
endif

# Same for IGNORE_GIT_TAGS.
ifeq ($(origin IGNORE_GIT_TAGS), undefined)
	ifneq ("$(wildcard version.cmake)", "")
		IGNORE_GIT_TAGS := 1
	endif
endif

.PHONY: all
all: sdk build-test-assets

.PHONY: debug
debug:
	cmake -E env LOCAL_CFLAGS="-O0" LOCAL_CXXFLAGS="-O0" $(MAKE) BUILD_TYPE=Debug

.PHONY: sdk
sdk: tools version-file

.PHONY: install-esptool
install-esptool: sdk
	tools/install-esptool.sh $(BUILD)/$(HOST)/sdk

.PHONY: install-openocd
install-openocd: sdk
	tools/nrf5340/setup.sh --openocd "$(BUILD)/$(HOST)/sdk"

# Rebuilds the SDK using only Ninja, without rebuilding the
# Ninja files with Cmake.
.PHONY: sdk-no-cmake
sdk-no-cmake: tools-no-cmake

# Host and ESP32 builds don't use the EC618 SDK. Check only the submodules
# needed by the requested build, so an unrelated SDK needn't be cloned.
BUILD_SUBMODULES = third_party/esp-idf
ifneq ($(filter ec618%,$(MAKECMDGOALS) $(TARGET) $(TOOLCHAIN)),)
BUILD_SUBMODULES += third_party/luatos-soc-ec618
endif

.PHONY: check-env
check-env:
ifndef IGNORE_SUBMODULE
	@ if git submodule status -- $(BUILD_SUBMODULES) | grep '^[-+]' ; then \
		echo "Submodules not updated or initialized. Did you 'git submodule update --init --recursive'?"; \
		echo "You can disable this check by setting IGNORE_SUBMODULE=1"; \
		exit 1; \
	fi
endif
ifndef IGNORE_GIT_TAGS
	@ if [ -z "$$(git rev-list --tags --max-count=1)" ]; then \
		echo "No tags in repository. Checkout is probably shallow. Run 'git fetch --tags --recurse-submodules=no'"; \
		echo "You can disable this check by setting IGNORE_GIT_TAGS=1"; \
		exit 1; \
	fi
endif
ifeq ('$(wildcard $(IDF_PATH)/components/mbedtls/mbedtls/LICENSE)',"")
ifeq ('$(IDF_PATH)', '$(CURDIR)/third_party/esp-idf')
	$(error mbedtls sources are missing. Did you `git submodule update --init --recursive`?)
else
	$(error Invalid IDF_PATH. Missing mbedtls sources.)
endif
endif
ifneq ('$(realpath $(IDF_PATH))', '$(realpath $(CURDIR)/third_party/esp-idf)')
	$(info -- Not using Toitware ESP-IDF fork.)
endif
ifeq ("$(wildcard ./toolchains/$(TOOLCHAIN).cmake)","")
	$(error invalid compilation target '$(TOOLCHAIN)')
endif

.PHONY: check-mbedtls-config
check-mbedtls-config: check-env
	@ if ! diff -q --ignore-all-space third_party/esp-idf/components/mbedtls/mbedtls/include/mbedtls/mbedtls_config.h mbedtls/include/default_config.h; then \
		echo "mbedtls/include/default_config.h is not in sync with third_party/esp-idf/components/mbedtls/mbedtls/include/mbedtls/mbedtls_config.h"; \
		echo "See the mbedtls/include/README.md for instructions on how to update mbedtls/include/default_config.h"; \
		exit 1; \
	fi

$(BUILD)/$(TARGET)/CMakeCache.txt:
	$(MAKE) rebuild-cmake

ifneq ($(TARGET),$(HOST))
# Support for cross-compilation.

$(BUILD)/$(HOST)/CMakeCache.txt:
	$(MAKE) TARGET=$(HOST) rebuild-cmake

.PHONY: sysroot
sysroot: check-env
	$(MAKE) $(BUILD)/$(TARGET)/sysroot/usr
endif

BIN_DIR = $(abspath $(BUILD)/$(HOST)/sdk/bin)
TOIT_BIN = $(BIN_DIR)/toit$(EXE_SUFFIX)
FIRMWARE_BIN = $(TOIT_TOOLS_DIR)/firmware$(EXE_SUFFIX)

.PHONY: download-packages
download-packages: check-env $(BUILD)/$(TARGET)/CMakeCache.txt host-tools
	(cd $(BUILD)/$(TARGET) && ninja download_packages)

.PHONY: download-bootstrap-packages
download-bootstrap-packages: check-env $(BUILD)/$(TARGET)/CMakeCache.txt
	(cd $(BUILD)/$(TARGET) && ninja download_embedded_program_packages)

.PHONY: rebuild-cmake
rebuild-cmake:
	mkdir -p $(BUILD)/$(TARGET)
	(cd $(BUILD)/$(TARGET) && cmake $(CURDIR) -G Ninja -DHOST_TOIT=$(TOIT_BIN) -DCMAKE_BUILD_TYPE=$(BUILD_TYPE) -DCMAKE_TOOLCHAIN_FILE=$(CURDIR)/toolchains/$(TOOLCHAIN).cmake --no-warn-unused-cli)

.PHONY: sync
sync: sync-packages
	git submodule update --init --recursive

.PHONY: sync-packages
sync-packages: check-env $(BUILD)/$(TARGET)/CMakeCache.txt host-tools
	(cd $(BUILD)/$(TARGET) && ninja sync_packages)

.PHONY: disable-auto-sync
disable-auto-sync: $(BUILD)/$(TARGET)/CMakeCache.txt
	cmake -DTOIT_PKG_AUTO_SYNC=OFF $(BUILD)/$(TARGET)

.PHONY: enable-lto
enable-lto: $(BUILD)/$(HOST)/CMakeCache.txt
	cmake -DENABLE_LTO=ON $(BUILD)/$(HOST)


.PHONY: host-tools
host-tools: check-mbedtls-config check-env $(BUILD)/$(HOST)/CMakeCache.txt
	(cd $(BUILD)/$(HOST) && ninja build_tools)

.PHONY: tools
# This rule contains a reference to host-tools.
# This means that on host we will try to build host twice, but
# the second attempt will be a no-op.
tools: host-tools check-env $(BUILD)/$(TARGET)/CMakeCache.txt tools-no-cmake
	(cd $(BUILD)/$(TARGET) && ninja build_tools)

.PHONY: build-envelope
build-envelope: download-packages
	(cd $(BUILD)/$(TARGET) && ninja build_envelope)

.PHONY: tools-no-cmake
tools-no-cmake:
	(cd $(BUILD)/$(TARGET) && ninja build_tools)

.PHONY: vessels
vessels: check-env $(BUILD)/$(TARGET)/CMakeCache.txt
	(cd $(BUILD)/$(TARGET) && ninja build_vessels)

.PHONY: version-file
version-file: $(BUILD)/$(TARGET)/CMakeCache.txt
	(cd $(BUILD)/$(TARGET) && ninja build_version_file)


.PHONY: pi
pi: raspbian

TOITLANG_SYSROOTS := armv7 aarch64 raspbian riscv64 arm-linux-gnueabi
ifneq (,$(filter $(TARGET),$(TOITLANG_SYSROOTS)))
SYSROOT_URL=https://github.com/toitlang/sysroots/releases/download/v1.6.0/sysroot-$(TARGET).tar.gz

rebuild-cmake: sysroot

$(BUILD)/$(TARGET)/sysroot/sysroot.tar.xz:
	if [[ "$(SYSROOT_URL)" == "" ]]; then \
		echo "No sysroot URL for $(TARGET)"; \
		exit 1; \
	fi

	mkdir -p $(BUILD)/$(TARGET)/sysroot
	curl --location --output $(BUILD)/$(TARGET)/sysroot/sysroot.tar.xz $(SYSROOT_URL)

$(BUILD)/$(TARGET)/sysroot/usr: $(BUILD)/$(TARGET)/sysroot/sysroot.tar.xz
	tar x -f $(BUILD)/$(TARGET)/sysroot/sysroot.tar.xz -C $(BUILD)/$(TARGET)/sysroot
	touch $@
endif

# Create convenience rules for armv7, aarch64 and riscv64.
define CROSS_RULE
.PHONY: $(1)
$(1):
	$(MAKE) TARGET=$(1) sdk
endef

$(foreach arch,$(TOITLANG_SYSROOTS),$(eval $(call CROSS_RULE,$(arch))))

# EC618
EC618_SDK = $(CURDIR)/third_party/luatos-soc-ec618
EC618_GCC_PATH ?= $(HOME)/.xmake/packages/g/gnu_rm/2021.10/69b9a9c7bd56401fb164f28701b1431e
EC618_SYSTEM_ENTRY = $(CURDIR)/system/extensions/ec618/boot.toit
EC618_ENVELOPE = $(EC618_BUILD_DIR)/firmware.envelope
EC618_BINPKG = $(EC618_BUILD_DIR)/toit.binpkg
# Where the slot build finds the base artifacts (base.elf + stamped
# base.bin). Defaults to the locally built base; point it at a downloaded
# base-vN release to build slots against a published base.
EC618_BASE_DIR ?= $(BUILD)/ec618-base
# The bytecode format of the firmware (docs/format2-migration.md, "EC618"):
# 1 (default) runs the C++ interpreter; 2 runs the verified core (Rust,
# thumbv7m-none-eabi, Rust opt-level EC618_RUST_OPT_LEVEL) and leaves the
# C++ interpreter out unless EC618_CXX_INTERPRETER=ON. The base is the same
# for both. Give each configuration its own EC618_BUILD_DIR.
EC618_BYTECODE_FORMAT ?= 1
EC618_BUILD_DIR ?= $(BUILD)/ec618
EC618_RUST_OPT_LEVEL ?= 3
EC618_CXX_INTERPRETER ?= OFF
# Sandboxed (untrusted) containers (CMake/Kconfig TOIT_SANDBOX): ON links
# the format-2 verifier and the untrusted policy; OFF (the default, as on
# the ESP32) refuses untrusted installs and launches.
EC618_SANDBOX ?= OFF
# The core's run loop split into a hot and a cold part (CMake
# TOIT_VERIFIED_CORE_SPLIT_LOOP); ON keeps the EC618's earlier (unmeasured)
# configuration.
EC618_SPLIT_LOOP ?= ON
ifeq ($(EC618_BYTECODE_FORMAT),2)
EC618_CMAKE_FORMAT_FLAGS = -DTOIT_VERIFIED_CORE=ON -DTOIT_BYTECODE_FORMAT=2 \
	-DTOIT_CXX_INTERPRETER=$(EC618_CXX_INTERPRETER) -DTOIT_VERIFIED_CORE_OPT_LEVEL=$(EC618_RUST_OPT_LEVEL) \
	-DTOIT_SANDBOX=$(EC618_SANDBOX) -DTOIT_VERIFIED_CORE_SPLIT_LOOP=$(EC618_SPLIT_LOOP)
EC618_NINJA_TARGETS = toit_verified_core_build
# Outside --whole-archive: compiler_builtins must only fill what libgcc and
# the base leave open.
EC618_RUST_LIB = $(EC618_BUILD_DIR)/verified_core/thumbv7m-none-eabi/device/libtoit_rust_device.a
ifeq ($(EC618_CXX_INTERPRETER),ON)
EC618_BYTECODE_FORMATS = 1,2
else
EC618_BYTECODE_FORMATS = 2
endif
else ifeq ($(EC618_BYTECODE_FORMAT),1)
EC618_CMAKE_FORMAT_FLAGS = -DTOIT_VERIFIED_CORE=OFF -DTOIT_BYTECODE_FORMAT=1 -DTOIT_CXX_INTERPRETER=ON
EC618_NINJA_TARGETS =
EC618_RUST_LIB =
EC618_BYTECODE_FORMATS = 1
else
$(error EC618_BYTECODE_FORMAT must be 1 or 2)
endif

.PHONY: ec618
# The BASE half of the two-stage link: PLAT + dispatcher + keep-list, with
# no VM archives. Produces the artifact set slots link against (base.elf)
# and the flashable base image parts. It is not independently bootable; a
# device needs a slot spliced in.
.PHONY: ec618-base
ec618-base: check-env host-tools
	$(TOIT_BIN) run tests/ec618-base-api-test.toit
	$(TOIT_BIN) run --project-root tools tools/ec618/check-base-api.toit
	mkdir -p $(BUILD)/ec618-base
	cd $(EC618_SDK) && rm -rf build && \
		TOIT_BASE_LINK=1 GCC_PATH=$(EC618_GCC_PATH) PROJECT_NAME=toit PROJECT_DIR=$(CURDIR)/toolchains/ec618/project xmake config -p cross -y && \
		TOIT_BASE_LINK=1 GCC_PATH=$(EC618_GCC_PATH) PROJECT_NAME=toit PROJECT_DIR=$(CURDIR)/toolchains/ec618/project xmake build
	cd $(CURDIR)
	cp $(EC618_SDK)/build/toit/toit.elf $(BUILD)/ec618-base/base.elf
	cp $(EC618_SDK)/build/toit/ap.bin $(BUILD)/ec618-base/base.bin
	$(TOIT_BIN) run --project-root tools tools/ec618/check-base-api.toit -- --elf=$(BUILD)/ec618-base/base.elf \
		--nm=$(EC618_GCC_PATH)/bin/arm-none-eabi-nm
	# Stamp the base-id record (magic + base-vN + fingerprint) into the
	# reserved page; every slot build reads it into its SRL3 table and the
	# device rejects slots built against a different base.
	$(TOIT_BIN) run --project-root tools tools/ec618/gen-base-id.toit -- \
		--base=$(BUILD)/ec618-base/base.bin \
		--version-file=$(CURDIR)/toolchains/ec618/base-version \
		--elf=$(BUILD)/ec618-base/base.elf \
		--nm=$(EC618_GCC_PATH)/bin/arm-none-eabi-nm \
		--manifest=$(BUILD)/ec618-base/base-manifest.json

# Keep each .ONESHELL recipe short: Windows command launching can truncate
# long recipes before the final checks, even while reporting success.
.PHONY: ec618-link ec618-relocations
ec618-link: check-env host-tools
	# Build the EC618 VM library.
	mkdir -p $(EC618_BUILD_DIR)
	(cd $(EC618_BUILD_DIR) && cmake $(CURDIR) -G Ninja -DCMAKE_BUILD_TYPE=$(BUILD_TYPE) -DCMAKE_TOOLCHAIN_FILE=$(CURDIR)/toolchains/ec618.cmake -DEC618_GCC_PATH=$(EC618_GCC_PATH) $(EC618_CMAKE_FORMAT_FLAGS) --no-warn-unused-cli)
	(cd $(EC618_BUILD_DIR) && ninja toit_vm mbedtls mbedx509 mbedcrypto $(EC618_NINJA_TARGETS))
	# TWO-STAGE LINK: the slot links separately against the base's symbols
	# (--just-symbols), so
	# base and slot stop sharing a link. VM->PLAT calls resolve to the base's
	# addresses and are captured as SRL3 branch entries; symbols the base does
	# not export (the slot compiler's own libgcc/libstdc++ helpers) are pulled
	# from the SLOT toolchain's archives and land in-slot — the structural fix
	# for the C++ comdat spill. NOTE: the base is NOT rebuilt automatically —
	# after base-side changes (toolchains/ec618/project/, the SDK submodule)
	# rerun `make ec618-base`.
	test -f $(EC618_BASE_DIR)/base.elf || $(MAKE) ec618-base
	# Validate the selected base too, including downloaded or previously built
	# artifacts. A freshly built base passing the gate does not prove that the
	# base used for this slot retains the complete peripheral contract.
	$(TOIT_BIN) run --project-root tools tools/ec618/check-base-api.toit -- --elf=$(EC618_BASE_DIR)/base.elf \
		--nm=$(EC618_GCC_PATH)/bin/arm-none-eabi-nm
	# Generate the slot linker scripts from the base's geometry (correct for
	# exactly this base, by construction), then link slot A (neutral link
	# base) and slot B (its real flash address — the byte-identity oracle).
	$(TOIT_BIN) run --project-root tools tools/ec618/gen-slot-ld.toit -- \
		--nm=$(EC618_GCC_PATH)/bin/arm-none-eabi-nm \
		--base-elf=$(EC618_BASE_DIR)/base.elf --slot=a --out=$(EC618_BUILD_DIR)/slot-a.ld
	$(TOIT_BIN) run --project-root tools tools/ec618/gen-slot-ld.toit -- \
		--nm=$(EC618_GCC_PATH)/bin/arm-none-eabi-nm \
		--base-elf=$(EC618_BASE_DIR)/base.elf --slot=b --out=$(EC618_BUILD_DIR)/slot-b.ld
	for s in a b; do \
		$(EC618_GCC_PATH)/bin/arm-none-eabi-g++ -mcpu=cortex-m3 -mthumb -nostartfiles --specs=nano.specs \
			-T $(EC618_BUILD_DIR)/slot-$$s.ld \
			-Wl,--just-symbols=$(EC618_BASE_DIR)/base.elf \
			-Wl,--emit-relocs -Wl,--gc-sections -Wl,-e,toit_start -Wl,-Map=$(EC618_BUILD_DIR)/toit-slot-$$s.map \
			-Wl,--wrap=time -Wl,--wrap=clock -Wl,--wrap=localtime -Wl,--wrap=gmtime \
			-Wl,--whole-archive -Wl,--start-group \
				$(EC618_BUILD_DIR)/src/libtoit_vm.a \
				$(EC618_BUILD_DIR)/mbedtls/library/libmbedtls.a \
				$(EC618_BUILD_DIR)/mbedtls/library/libmbedx509.a \
				$(EC618_BUILD_DIR)/mbedtls/library/libmbedcrypto.a \
			-Wl,--end-group -Wl,--no-whole-archive $(EC618_RUST_LIB) \
			-o $(EC618_BUILD_DIR)/toit-slot-$$s.elf || exit 1; \
		$(EC618_GCC_PATH)/bin/arm-none-eabi-objcopy -O binary \
			$(EC618_BUILD_DIR)/toit-slot-$$s.elf $(EC618_BUILD_DIR)/slot-$$s.slotbin || exit 1; \
	done
	# The shared-.data relocation table contains RAM addresses extracted from
	# the linked slot. Generate it from the provisional slot-A link, rebuild the
	# VM archive, then link both final slots. The check after the final link is
	# the fixed-point guard: generation must not change its own addresses.
	$(TOIT_BIN) run --project-root tools tools/ec618/gen-data-reloc.toit -- \
		--readelf=$(EC618_GCC_PATH)/bin/arm-none-eabi-readelf \
		--elf=$(EC618_BUILD_DIR)/toit-slot-a.elf \
		--out=$(EC618_BUILD_DIR)/generated/toit_data_reloc.c
	(cd $(EC618_BUILD_DIR) && ninja toit_vm)
	for s in a b; do \
		$(EC618_GCC_PATH)/bin/arm-none-eabi-g++ -mcpu=cortex-m3 -mthumb -nostartfiles --specs=nano.specs \
			-T $(EC618_BUILD_DIR)/slot-$$s.ld \
			-Wl,--just-symbols=$(EC618_BASE_DIR)/base.elf \
			-Wl,--emit-relocs -Wl,--gc-sections -Wl,-e,toit_start -Wl,-Map=$(EC618_BUILD_DIR)/toit-slot-$$s.map \
			-Wl,--wrap=time -Wl,--wrap=clock -Wl,--wrap=localtime -Wl,--wrap=gmtime \
			-Wl,--whole-archive -Wl,--start-group \
				$(EC618_BUILD_DIR)/src/libtoit_vm.a \
				$(EC618_BUILD_DIR)/mbedtls/library/libmbedtls.a \
				$(EC618_BUILD_DIR)/mbedtls/library/libmbedx509.a \
				$(EC618_BUILD_DIR)/mbedtls/library/libmbedcrypto.a \
			-Wl,--end-group -Wl,--no-whole-archive $(EC618_RUST_LIB) \
			-o $(EC618_BUILD_DIR)/toit-slot-$$s.elf || exit 1; \
		$(EC618_GCC_PATH)/bin/arm-none-eabi-objcopy -O binary \
			$(EC618_BUILD_DIR)/toit-slot-$$s.elf $(EC618_BUILD_DIR)/slot-$$s.slotbin || exit 1; \
	done
	$(TOIT_BIN) run --project-root tools tools/ec618/gen-data-reloc.toit -- \
		--readelf=$(EC618_GCC_PATH)/bin/arm-none-eabi-readelf \
		--elf=$(EC618_BUILD_DIR)/toit-slot-a.elf \
		--out=$(EC618_BUILD_DIR)/generated/toit_data_reloc.c --check

ec618-relocations: ec618-link
	# Assemble the full AP images: overlay each slot link onto the base image.
	# The slot links confine all loadable bytes to the slot region (the .data
	# init LMA rides in-slot, after the body), so this touches no base byte —
	# and the result has the exact single-link ap.bin shape, so everything
	# downstream (reloc gen, gold check, envelope, OTA) is unchanged.
	$(TOIT_BIN) run --project-root tools tools/ec618/splice-slot.toit -- \
		--base=$(EC618_BASE_DIR)/base.bin \
		--slot-bin=$(EC618_BUILD_DIR)/slot-a.slotbin \
		--slot-address=0x$$($(EC618_GCC_PATH)/bin/arm-none-eabi-nm $(EC618_BASE_DIR)/base.elf | awk '$$3=="__vm_a_start"{print $$1}') \
		--out=$(EC618_BUILD_DIR)/ap-slot-a.bin
	$(TOIT_BIN) run --project-root tools tools/ec618/splice-slot.toit -- \
		--base=$(EC618_BASE_DIR)/base.bin \
		--slot-bin=$(EC618_BUILD_DIR)/slot-b.slotbin \
		--slot-address=0x$$($(EC618_GCC_PATH)/bin/arm-none-eabi-nm $(EC618_BASE_DIR)/base.elf | awk '$$3=="__vm_b_start"{print $$1}') \
		--out=$(EC618_BUILD_DIR)/ap-slot-b.bin
	# Prove the anchor record module (boot state + known-good/trial
	# configurations and power-fail rules) against a flash emulator.
	$(CC) -Wall -Wextra -O2 -I tools/anchor_test -I toolchains/ec618/project/inc \
		tools/anchor_test/test.c toolchains/ec618/project/src/anchor.c -o $(EC618_BUILD_DIR)/anchor_test
	$(EC618_BUILD_DIR)/anchor_test
	# Provision the anchor record (boot state + initial known-good table and
	# console) into both AP images — a fresh flash without it refuses to boot,
	# by design — and validate the bytes through the REAL device reader.
	$(TOIT_BIN) run --project-root tools tools/ec618/gen-anchor.toit -- \
		--out=$(EC618_BUILD_DIR)/anchor-region.bin \
		--splice=$(EC618_BUILD_DIR)/ap-slot-a.bin --splice=$(EC618_BUILD_DIR)/ap-slot-b.bin
	$(EC618_BUILD_DIR)/anchor_test $(EC618_BUILD_DIR)/anchor-region.bin
	# Verify: no FIXED (non-relocated) section points into the slot. TODO:
	# the base cannot reference VM
	# symbols at all now; the residual exposure is numeric slot addresses in
	# base data, which this scan over the slot elf does not see.
	$(TOIT_BIN) run --project-root tools tools/ec618/check-slot-refs.toit -- \
		--readelf=$(EC618_GCC_PATH)/bin/arm-none-eabi-readelf \
		--nm=$(EC618_GCC_PATH)/bin/arm-none-eabi-nm \
		$(EC618_BUILD_DIR)/toit-slot-a.elf
	# Build + verify the dual-slot relocation table. gen-slot-reloc relocates
	# the slot-A image to slot B and proves byte-identity with the slot-B link
	# — the guard that no --emit-relocs relocation was dropped. Runs BEFORE the
	# envelope so the bundled extension can be placed inside the VM slot and
	# relocated with the VM body (carried into the envelope via --reloc.bin).
	$(TOIT_BIN) run --project-root tools tools/ec618/gen-slot-reloc.toit -- \
		--readelf=$(EC618_GCC_PATH)/bin/arm-none-eabi-readelf \
		--nm=$(EC618_GCC_PATH)/bin/arm-none-eabi-nm \
		--elf=$(EC618_BUILD_DIR)/toit-slot-a.elf \
		--ap=$(EC618_BUILD_DIR)/ap-slot-a.bin \
		--base=$(EC618_BASE_DIR)/base.bin \
		--out=$(EC618_BUILD_DIR)/slot-reloc.bin \
		--data-out=$(EC618_BUILD_DIR)/slot-data.bin \
		--verify-slot-b=$(EC618_BUILD_DIR)/ap-slot-b.bin

ec618: ec618-relocations
	# Prove the DEVICE relocator (src/slot_reloc_ec618.cc — the C++ that runs
	# on the chip): relocate canonical == slot B and un-relocate slot B ==
	# canonical, both whole-body and sector-chunked. The slot flash addresses are
	# read from the link symbols (the image is linked at the neutral base, so the
	# slots are no longer at the link base).
	$(CXX) -Wall -Wextra -O2 -I src tools/slot_reloc_test/test.cc src/slot_reloc_ec618.cc -o $(EC618_BUILD_DIR)/slot_reloc_test
	$(EC618_BUILD_DIR)/slot_reloc_test $(EC618_BUILD_DIR)/ap-slot-a.bin $(EC618_BUILD_DIR)/ap-slot-b.bin $(EC618_BUILD_DIR)/slot-reloc.bin \
		0x$$($(EC618_GCC_PATH)/bin/arm-none-eabi-nm $(EC618_BUILD_DIR)/toit-slot-a.elf | awk '$$3=="__vm_a_start"{print $$1}') \
		0x$$($(EC618_GCC_PATH)/bin/arm-none-eabi-nm $(EC618_BUILD_DIR)/toit-slot-a.elf | awk '$$3=="__vm_b_start"{print $$1}')
	# Compile the system snapshot.
	# In the firmware's bytecode format (EC618_BYTECODE_FORMAT; format 2:
	# trusted, with the method-table literal read in place from the slot).
	TOIT_BYTECODE_FORMAT=$(EC618_BYTECODE_FORMAT) $(TOIT_BIN) compile --snapshot -o $(EC618_BUILD_DIR)/system.snapshot $(EC618_SYSTEM_ENTRY)
	# Create the firmware envelope from the slot-A AP image + matching CP + the
	# reloc table (which moves the bundled extension inside the VM slot).
	rm -f $(EC618_ENVELOPE)
	$(TOIT_BIN) tool firmware -e $(EC618_ENVELOPE) create ec618 \
		--firmware.bin $(EC618_BUILD_DIR)/ap-slot-a.bin \
		--cp.bin $(EC618_SDK)/PLAT/prebuild/FW/lib/cp-demo-flash.bin \
		--reloc.bin $(EC618_BUILD_DIR)/slot-reloc.bin \
		--data.bin $(EC618_BUILD_DIR)/slot-data.bin \
		--system.snapshot $(EC618_BUILD_DIR)/system.snapshot \
		--bytecode-formats $(EC618_BYTECODE_FORMATS)
	# Extract the binpkg (the extension now lives inside slot A).
	$(TOIT_BIN) tool firmware -e $(EC618_ENVELOPE) extract -o $(EC618_BINPKG) --format image
	# Retargeting has one canonical output size, including when its input is
	# the compact extracted binpkg that ends after the populated slot A.
	$(TOIT_BIN) run --project-root tools tools/ec618/provision-test.toit -- $(EC618_BINPKG)
	@echo Envelope: $(EC618_ENVELOPE)
	@echo Binpkg: $(EC618_BINPKG)
	@echo Reloc: $(EC618_BUILD_DIR)/slot-reloc.bin

# ESP32 VARIANTS
.PHONY: check-esp32-env
check-esp32-env:
ifeq ("", "$(shell command -v xtensa-esp32-elf-g++)")
	$(error xtensa-esp32-elf-g++ not in path. Did you `source third_party/esp-idf/export.sh`?)
endif

IDF_PY := "$(IDF_PATH)/tools/idf.py"

.PHONY: esp32
esp32:
	if [ "$(shell command -v xtensa-esp32-elf-g++)" = "" ]; then source '$(IDF_PATH)/export.sh'; fi; \
	    $(MAKE) esp32-no-env

.PHONY: esp32-no-env
esp32-no-env: check-env check-esp32-env sdk
	cmake -E env IDF_TARGET=$(IDF_TARGET) IDF_CCACHE_ENABLE=1 python$(EXE_SUFFIX) $(IDF_PY) -C toolchains/$(ESP32_CHIP) -B $(BUILD)/$(ESP32_CHIP) -p "$(ESP32_PORT)" build

.PHONY: esp32c3
esp32c3:
	$(MAKE) IDF_TARGET=esp32c3 ESP32_CHIP=esp32c3 esp32

.PHONY: esp32c6
esp32c6:
	$(MAKE) IDF_TARGET=esp32c6 ESP32_CHIP=esp32c6 esp32

.PHONY: esp32p4
esp32p4:
	$(MAKE) IDF_TARGET=esp32p4 ESP32_CHIP=esp32p4 esp32

.PHONY: esp32s2
esp32s2:
	$(MAKE) IDF_TARGET=esp32s2 ESP32_CHIP=esp32s2 esp32

.PHONY: esp32s3
esp32s3:
	$(MAKE) IDF_TARGET=esp32s3 ESP32_CHIP=esp32s3 esp32

# ESP32 MENU CONFIG
.PHONY: menuconfig
menuconfig:
	if [ "$(shell command -v xtensa-esp32-elf-g++)" = "" ]; then source '$(IDF_PATH)/export.sh'; fi; \
	    $(MAKE) menuconfig-no-env

.PHONY: menuconfig-no-env
menuconfig-no-env: check-env check-esp32-env
	cmake -E env IDF_TARGET=$(IDF_TARGET) python$(EXE_SUFFIX) $(IDF_PY) -C toolchains/$(ESP32_CHIP) -B $(BUILD)/$(ESP32_CHIP) menuconfig
	cmake -E env IDF_TARGET=$(IDF_TARGET) python$(EXE_SUFFIX) $(IDF_PY) -C toolchains/$(ESP32_CHIP) -B $(BUILD)/$(ESP32_CHIP) save-defconfig

# ESP32 MENU CONFIG
.PHONY: size-components
size-components:
	if [ "$(shell command -v xtensa-esp32-elf-g++)" = "" ]; then source '$(IDF_PATH)/export.sh'; fi; \
	    $(MAKE) size-components-no-env

.PHONY: size-components-no-env
size-components-no-env: check-env check-esp32-env
	cmake -E env IDF_TARGET=$(IDF_TARGET) python$(EXE_SUFFIX) $(IDF_PY) -C toolchains/$(ESP32_CHIP) -B build/$(ESP32_CHIP) -p "$(ESP32_PORT)" size-components

.PHONY: flash
flash:
	if [ "$(shell command -v xtensa-esp32-elf-g++)" = "" ]; then source '$(IDF_PATH)/export.sh'; fi; \
	    $(MAKE) flash-no-env

.PHONY: flash-no-env
flash-no-env: esp32-no-env
	cmake -E env IDF_TARGET=$(IDF_TARGET) python$(EXE_SUFFIX) $(IDF_PY) -C toolchains/$(ESP32_CHIP) -B $(BUILD)/$(ESP32_CHIP) -p "$(ESP32_PORT)" flash monitor

# UTILITY
.PHONY:	clean
clean:
	rm -rf $(BUILD)/

INSTALL_SRC_ARCH := $(TARGET)

.PHONY: install-sdk install-completions install
install-sdk:
	# The DESTDIR is passed as environment variable and picked up by cmake.
	cmake --install "$(BUILD)/$(TARGET)" --prefix "$(prefix)"

install-completions:
	mkdir -p "$(DESTDIR)$(prefix)/share/bash-completion/completions"
	"$(BUILD)/$(HOST)/sdk/bin/toit" completion --executable-name=toit bash > "$(DESTDIR)$(prefix)/share/bash-completion/completions/toit"
	mkdir -p "$(DESTDIR)$(prefix)/share/zsh/site-functions"
	"$(BUILD)/$(HOST)/sdk/bin/toit" completion --executable-name=toit zsh > "$(DESTDIR)$(prefix)/share/zsh/site-functions/_toit"
	mkdir -p "$(DESTDIR)$(prefix)/share/fish/vendor_completions.d"
	"$(BUILD)/$(HOST)/sdk/bin/toit" completion --executable-name=toit fish > "$(DESTDIR)$(prefix)/share/fish/vendor_completions.d/toit.fish"
	mkdir -p "$(DESTDIR)$(prefix)/share/powershell/completions"
	"$(BUILD)/$(HOST)/sdk/bin/toit" completion --executable-name=toit powershell > "$(DESTDIR)$(prefix)/share/powershell/completions/toit.ps1"

install: install-sdk install-completions


# TESTS (host)
.PHONY: test
test: rebuild-cmake
	(cd $(BUILD)/$(HOST) && ninja check_slow check_fuzzer_lib)

.PHONY: rebuild-cmake-hw
rebuild-cmake-hw:
	@if [ -z "$$TOIT_EXE_HW" ]; then \
		echo "TOIT_EXE_HW is not set."; \
		exit 1; \
	fi
	mkdir -p $(BUILD)/hw
	rm -f $(BUILD)/hw/CMakeCache.txt
	(cd $(BUILD)/hw && cmake -DTOIT_EXE_HW=$$TOIT_EXE_HW -G Ninja $(CURDIR)/tests/hw)

.PHONY: download-packages-hw-host
download-packages-hw-host:
	cmake -E env TOIT_EXE_HW=$(BUILD)/$(HOST)/sdk/bin/toit $(MAKE) download-packages-hw

.PHONY: download-packages-hw
download-packages-hw: download-packages-hw-pi download-packages-hw-esp32
	$$TOIT_EXE_HW pkg install --project-root tests/hw/ec618
	$$TOIT_EXE_HW pkg install --project-root tests/hw/nrf5340

.PHONY: download-packages-hw-pi
download-packages-hw-pi:
	$$TOIT_EXE_HW pkg install --project-root tests/hw/pi

.PHONY: download-packages-hw-esp32
download-packages-hw-esp32:
	$$TOIT_EXE_HW pkg install --project-root tests/hw/esp32
	$$TOIT_EXE_HW pkg install --project-root tests/hw/esp-tester

.PHONY: test-hw
test-hw: rebuild-cmake-hw download-packages-hw
	(cd $(BUILD)/hw && ninja -k0 check_hw)

.PHONY: test-hw-pi
test-hw-pi: rebuild-cmake-hw download-packages-hw-pi
	(cd $(BUILD)/hw && ninja check_pi)

.PHONY: test-hw-esp32
test-hw-esp32: rebuild-cmake-hw download-packages-hw-esp32
	(cd $(BUILD)/hw && ninja check_hw_esp32)

.PHONY: build-test-assets
build-test-assets: $(BUILD)/$(HOST)/CMakeCache.txt
	(cd $(BUILD)/$(HOST) && ninja build_test_assets)

.PHONY: test-flaky
test-flaky:
	(cd $(BUILD)/$(HOST) && ninja check_flaky)

.PHONY: test-fast
test-fast:
	(cd $(BUILD)/$(HOST) && ninja check)

.PHONY: update-gold
update-gold:
	(cd $(BUILD)/$(HOST) && ninja update_gold)
	(cd $(BUILD)/$(HOST) && ninja update_pkg_gold)
	(cd $(BUILD)/$(HOST) && ninja update_minus_s_gold)
	(cd $(BUILD)/$(HOST) && ninja update_type_gold)

.PHONY: test-health
test-health: download-packages download-packages-hw-host
	(cd $(BUILD)/$(HOST) && ninja check_health)

.PHONY: update-health-gold
update-health-gold: download-packages download-packages-hw-host
	(cd $(BUILD)/$(HOST) && ninja clear_health_gold)
	(cd $(BUILD)/$(HOST) && ninja update_health_gold)

.PHONY: enable-external
enable-external: $(BUILD)/$(HOST)/CMakeCache.txt
	cmake -DTOIT_TEST_EXTERNAL=ON $(BUILD)/$(HOST)
	$(MAKE) download-external
	# Run rebuild-cmake so that the new files are discovered.
	$(MAKE) rebuild-cmake
	$(MAKE) download-packages

.PHONY: check-external-enabled
check-external-enabled:
	@ if ! cmake -LA -N $(BUILD)/$(HOST) | grep 'TOIT_TEST_EXTERNAL:BOOL=ON'; then \
		echo "external projects are not enabled. Run 'make enable-external' first."; \
		exit 1; \
	fi

.PHONY: disable-external
disable-external: check-external-enabled $(BUILD)/$(HOST)/CMakeCache.txt
	cmake -DTOIT_TEST_EXTERNAL=OFF $(BUILD)/$(HOST)

.PHONY: download-external
download-external: check-external-enabled
	# Download with higher parallelism.
	(cd $(BUILD)/$(HOST) && ninja -j 16 download_external)

.PHONY: test-external
test-external: check-external-enabled
	(cd $(BUILD)/$(HOST) && ninja check_external)

.PHONY: test-external-health
test-external-health: check-external-enabled
	(cd $(BUILD)/$(HOST) && ninja check_external_health)

.PHONY: update-external-health-gold
update-external-health-gold: download-packages check-external-enabled
	(cd $(BUILD)/$(HOST) && ninja clear_external_health_gold)
	(cd $(BUILD)/$(HOST) && ninja update_external_health_gold)

.PHONY: update-pkgs
update-pkgs:
	for d in $$(git ls-files | grep package.yaml | grep -v tests/pkg | grep -v tests/lsp/project-root-multi); do \
	  toit pkg update --project-root $$(dirname $$d); \
	done
	toit pkg update --project-root tests/pkg

# The firmware tool (tools/firmware.toit) uses the partition table as the source
# of truth for the flash size when building/flashing an image. That only works
# because nothing reads the compile-time flash size (CONFIG_ESPTOOLPY_FLASHSIZE)
# at runtime: the size is taken solely from the bootloader image header
# (g_rom_flashchip.chip_size), and the app derives its size from that. This target
# fails if a change to esp-idf or to src/ reintroduces a compile-time flash-size
# dependency, so the assumption is caught in CI instead of silently breaking
# flashing on the next esp-idf bump.
.PHONY: check-esp-idf-assumption
check-esp-idf-assumption:
	@if grep -rIn 'CONFIG_ESPTOOLPY_FLASHSIZE' third_party/esp-idf/components src \
			--include='*.c' --include='*.h' --include='*.cc' --include='*.cpp'; then \
		echo "ERROR: CONFIG_ESPTOOLPY_FLASHSIZE is referenced in runtime sources (see above)."; \
		echo "tools/firmware.toit assumes the flash size is determined at runtime from the"; \
		echo "bootloader image header only. Review it before updating esp-idf."; \
		exit 1; \
	fi
	@echo "check-esp-idf-assumption: OK (flash size is not read from a compile-time constant)."
