CC ?= cc
CFLAGS = -std=c11 -Wall -Wextra -O2 -g -Icore -Ihost -Idevices
OBJCFLAGS = -fobjc-arc -Wall -Wextra -O2 -g -Icore -Ihost -Idevices
B = build

BREW_PREFIX := $(shell if [ -x /opt/homebrew/bin/brew ]; then echo /opt/homebrew; elif [ -x /usr/local/bin/brew ]; then echo /usr/local; else echo /usr/local; fi)
SLIRP_CFLAGS = $(shell PATH=$(BREW_PREFIX)/bin:$$PATH pkg-config --cflags slirp)
SLIRP_LIBS = $(shell PATH=$(BREW_PREFIX)/bin:$$PATH pkg-config --libs slirp)

CORE = $(B)/classify.o $(B)/operands.o $(B)/translate.o $(B)/dispatch.o $(B)/mmu.o $(B)/memop.o \
       $(B)/exception.o $(B)/sysreg.o $(B)/machine.o
HOST = $(B)/jit_region.o $(B)/enter.o $(B)/disk.o
ENGINE = $(CORE) $(HOST)

DEV = $(B)/acpi.o $(B)/fb_display.o $(B)/fb_metal.o $(B)/fdt.o $(B)/fw_cfg.o $(B)/gicv3.o $(B)/hda.o \
      $(B)/nvme.o $(B)/pcie.o $(B)/pflash.o $(B)/pl011.o $(B)/pl031.o $(B)/pl061.o $(B)/timer.o \
      $(B)/virtio.o $(B)/virtio_blk.o $(B)/virtio_gpu.o $(B)/virtio_input.o $(B)/virtio_net.o $(B)/virtio_snd.o \
      $(B)/tpm_crb.o $(B)/winvirt.o $(B)/xhci.o

VM_HOST = $(B)/winvm.o $(B)/net_slirp.o $(B)/share.o $(B)/audio_mac.o $(B)/hvsparse.o

MAC_FRAMEWORKS = -framework Cocoa -framework Foundation -framework QuartzCore -framework Metal \
                 -framework CoreGraphics -framework ImageIO -framework UniformTypeIdentifiers \
                 -framework AudioToolbox

CORE_TESTS = $(B)/test_classify $(B)/test_jit_region $(B)/test_operands $(B)/test_jit $(B)/test_mem \
             $(B)/test_mmu $(B)/test_exc
# Pure-logic tests: they touch no guest memory and no ARM64, so they build and
# run on any host (a Linux box without Xcode, which is where they are written).
PERF_TESTS = $(B)/test_slotref $(B)/test_cache_accounting $(B)/test_fb_tiles $(B)/test_nvme_batch \
             $(B)/test_iocache

all: $(CORE_TESTS) $(B)/hvsparse $(B)/winvm

# mmu.c: no SIMD (hv_tlb_refill runs with the guest's SIMD registers live).
$(B)/mmu.o: core/mmu.c core/*.h host/*.h | $(B)
	$(CC) $(CFLAGS) -mgeneral-regs-only -c $< -o $@
$(B)/net_slirp.o: host/net_slirp.c host/*.h core/*.h devices/*.h | $(B)
	$(CC) $(CFLAGS) $(SLIRP_CFLAGS) -c $< -o $@
$(B)/fb_metal.o: devices/fb_metal.m devices/*.h core/*.h host/*.h | $(B)
	$(CC) $(OBJCFLAGS) -c $< -o $@
$(B)/main_mac.o: host/main_mac.m host/*.h core/*.h devices/*.h | $(B)
	$(CC) $(OBJCFLAGS) -c $< -o $@
$(B)/%.o: core/%.c core/*.h host/*.h | $(B)
	$(CC) $(CFLAGS) -c $< -o $@
$(B)/%.o: host/%.c host/*.h core/*.h devices/*.h | $(B)
	$(CC) $(CFLAGS) -c $< -o $@
$(B)/%.o: host/%.S | $(B)
	$(CC) -c $< -o $@
$(B)/%.o: devices/%.c devices/*.h core/*.h host/*.h | $(B)
	$(CC) $(CFLAGS) -c $< -o $@

$(B)/winvm: $(B)/main_mac.o $(ENGINE) $(DEV) $(VM_HOST)
	$(CC) $(B)/main_mac.o $(ENGINE) $(DEV) $(VM_HOST) $(SLIRP_LIBS) $(MAC_FRAMEWORKS) -o $@

$(B)/test_classify: tests/test_classify.c tests/classify_cases.s $(B)/classify.o
	$(CC) $(CFLAGS) $^ -o $@
$(B)/test_jit_region: tests/test_jit_region.c $(B)/jit_region.o
	$(CC) $(CFLAGS) $^ -o $@
$(B)/test_operands: tests/test_operands.c tests/operand_cases.s $(B)/operands.o
	$(CC) $(CFLAGS) $^ -o $@
$(B)/test_mmu: tests/test_mmu.c $(ENGINE)
	$(CC) $(CFLAGS) tests/test_mmu.c $(ENGINE) -o $@

$(B)/hvsparse: tools/hvsparse_main.c host/hvsparse.c host/hvsparse.h | $(B)
	$(CC) $(CFLAGS) tools/hvsparse_main.c host/hvsparse.c -o $@

$(B)/test_%: tests/test_%.c tests/%_programs.S tests/harness.S tests/harness.h $(ENGINE)
	$(CC) $(CFLAGS) -Itests tests/test_$*.c tests/$*_programs.S tests/harness.S $(ENGINE) -o $@

test-core: $(CORE_TESTS)
	@ulimit -s 65520; for t in $(CORE_TESTS); do echo "== $$t"; $$t || exit 1; done

# ---- 安装介质构建：GPT + FAT32，宿主端可直接测 ----
$(B)/test_imgbuild: tests/test_imgbuild.c ios/Sources/Provision/imgbuild.c ios/Sources/Provision/imgbuild.h | $(B)
	$(CC) $(CFLAGS) -Iios/Sources/Provision tests/test_imgbuild.c ios/Sources/Provision/imgbuild.c -o $@

$(B)/test_slotref: tests/test_slotref.c core/slotref.h | $(B)
	$(CC) $(CFLAGS) tests/test_slotref.c -o $@
$(B)/test_cache_accounting: tests/test_cache_accounting.c core/cache_accounting.h | $(B)
	$(CC) $(CFLAGS) tests/test_cache_accounting.c -o $@
$(B)/test_fb_tiles: tests/test_fb_tiles.c devices/fb_tiles.c devices/fb_tiles.h | $(B)
	$(CC) $(CFLAGS) tests/test_fb_tiles.c devices/fb_tiles.c -o $@
$(B)/test_nvme_batch: tests/test_nvme_batch.c devices/nvme_batch.c devices/nvme_batch.h | $(B)
	$(CC) $(CFLAGS) tests/test_nvme_batch.c devices/nvme_batch.c -o $@
$(B)/test_iocache: tests/test_iocache.c host/iocache.c host/iocache.h | $(B)
	$(CC) $(CFLAGS) tests/test_iocache.c host/iocache.c -o $@

# The engine's hot-path additions: no guest code runs, every module is checked
# against a model instead (see docs/PERF_ENGINE.md).
test-perf: $(PERF_TESTS)
	@for t in $(PERF_TESTS); do echo "== $$t"; ./$$t || exit 1; done

# Parse every engine C file on this host (TargetConditionals/mach stubs in
# tests/shim). Catches typos and new warnings without a device; says nothing
# about ARM64 codegen or guest semantics.
test-host:
	sh tests/hostcheck.sh

test-imgbuild: $(B)/test_imgbuild
	./$(B)/test_imgbuild
	python3 tests/verify_imgbuild.py /tmp/winimg-test.img /tmp/winimg-src

$(B):
	mkdir -p $(B)

# ---- iOS static library target: build/ios/libwinvm.a ----
IOS_SDK = $(shell xcrun --sdk iphoneos --show-sdk-path)
IOS_CC = xcrun --sdk iphoneos clang -arch arm64 -miphoneos-version-min=17.0 -isysroot $(IOS_SDK)
IOS_SLIRP_INC ?= ios/deps/include/slirp
IOS_CFLAGS = -std=c11 -Wall -Wextra -O2 -g -Icore -Ihost -Idevices -I$(IOS_SLIRP_INC)
IOS_OBJCFLAGS = -fobjc-arc -Wall -Wextra -O2 -g -Icore -Ihost -Idevices
IB = build/ios

IOS_C_SRC = $(wildcard core/*.c) \
            host/jit_region.c host/disk.c host/winvm.c host/net_slirp.c host/share.c \
            host/audio_mac.c host/hvsparse.c host/prof_ios.c \
            host/iocache.c host/perf_stats.c \
            $(wildcard devices/*.c)
IOS_OBJ = $(patsubst %.c,$(IB)/%.o,$(IOS_C_SRC)) $(IB)/host/enter.o $(IB)/devices/fb_metal.o

$(IB)/core/mmu.o: core/mmu.c core/*.h host/*.h devices/*.h
	@mkdir -p $(dir $@)
	$(IOS_CC) $(IOS_CFLAGS) -mgeneral-regs-only -c $< -o $@
$(IB)/%.o: %.c core/*.h host/*.h devices/*.h
	@mkdir -p $(dir $@)
	$(IOS_CC) $(IOS_CFLAGS) -c $< -o $@
$(IB)/devices/fb_metal.o: devices/fb_metal.m devices/*.h core/*.h host/*.h
	@mkdir -p $(dir $@)
	$(IOS_CC) $(IOS_OBJCFLAGS) -c $< -o $@
$(IB)/host/enter.o: host/enter.S
	@mkdir -p $(dir $@)
	$(IOS_CC) -c $< -o $@
$(IB)/libwinvm.a: $(IOS_OBJ)
	rm -f $@
	xcrun --sdk iphoneos libtool -static -o $@ $(IOS_OBJ)

ios-lib: $(IB)/libwinvm.a

clean:
	rm -rf $(B)

.PHONY: all test-core test-perf test-host ios-lib test-imgbuild clean
