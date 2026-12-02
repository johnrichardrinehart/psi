# Roc + thin C platform host build for psi (speed-optimized for x86_64 and UZ801 Cortex-A53).

PREFIX     ?= /usr/local
BINDIR      = $(PREFIX)/bin
SHAREDIR    = $(PREFIX)/share/psi
MANDIR     ?= $(PREFIX)/share/man
MAN1DIR     = $(MANDIR)/man1

CC              ?= cc
HOST_CC         ?= $(CC)
ROC             ?= roc
LUAC            ?= luac
PKG_CONFIG      ?= pkg-config
HOST_PKG_CONFIG ?= $(PKG_CONFIG)
INSTALL         ?= install
INSTALL_PROGRAM ?= $(INSTALL) -m 755
INSTALL_DATA    ?= $(INSTALL) -m 644
INSTALL_DIR     ?= $(INSTALL) -d

TUI               ?= 1
ANSI              ?= 1
COLOR             ?= 1
MCP               ?= 1
REPL_EDITLINE     ?= 1
GHOSTTY_VT        ?= 1
STATIC_GHOSTTY_VT ?= 1
LAZY_CURL         ?= 1
LIBCURL_PATH      ?= libcurl.so.4
ROC_OPT_FLAG      ?= --optimize
ROC_TARGET        ?= linux-x64

ifeq ($(ANSI),0)
override TUI := 0
endif

CFLAGS   ?= -O3
CPPFLAGS ?=
LDFLAGS  ?=

ifeq ($(origin GIT_COMMIT), undefined)
GIT_COMMIT := $(shell git rev-parse --short HEAD 2>/dev/null || printf unknown)
endif

BUILD_DIR ?= build-roc
TARGET     = $(BUILD_DIR)/psi
ROC_OBJ    = $(BUILD_DIR)/roc_app.o
LUA_BOOT_FILE ?=
CA_BUNDLE_FILE ?= $(shell curl-config --ca 2>/dev/null)

ROC_SOURCES := $(sort $(shell find roc -name '*.roc' 2>/dev/null))
HOST_SOURCES := \
	host/main.c \
	host/roc_abi.c \
	host/host_fx.c \
	host/ghostty_vt.c \
	host/text_fast.c \
	host/session.c \
	host/tui_mode.c \
	host/vm.c \
	src/core/abort.c \
	src/core/common.c \
	src/core/http_async.c \
	src/core/http_buffered.c \
	src/core/http_tls.c \
	src/core/process.c \
	src/core/random.c

ifeq ($(LAZY_CURL),1)
HOST_SOURCES += host/curl_lazy.c
endif

OBJECTS := $(HOST_SOURCES:%.c=$(BUILD_DIR)/%.o)
LUA_SOURCES := lua/boot.lua $(sort $(shell find lua/psi -name '*.lua' 2>/dev/null))
LUAC_ROOT   := $(BUILD_DIR)/luac
LUAC_FILES  := $(LUA_SOURCES:lua/%.lua=$(LUAC_ROOT)/%.luac)
DOC_SOURCES := README.md $(sort $(wildcard docs/*.md))
EMBED_TOOL     := $(BUILD_DIR)/embed
EMBED_BC_TOOL  := $(BUILD_DIR)/embed_bc
EMBED_LUA      := $(BUILD_DIR)/embedded_lua.c
EMBED_LUA_BC   := $(BUILD_DIR)/embedded_lua_bc.c
EMBED_DOCS     := $(BUILD_DIR)/embedded_docs.c
GEN_OBJECTS    := $(EMBED_LUA:.c=.o) $(EMBED_LUA_BC:.c=.o) $(EMBED_DOCS:.c=.o)

LUA_PKG_CONFIG ?= lua5.5
VT_PKG_CONFIG := $(if $(filter 1,$(STATIC_GHOSTTY_VT)),libghostty-vt-static,libghostty-vt)

PKG_CFLAGS_DEPS := LUA:$(LUA_PKG_CONFIG) CJSON:libcjson CURL:libcurl ZLIB:zlib
PKG_CFLAGS_DEPS += $(if $(filter 1,$(REPL_EDITLINE)),EDIT:libedit)
PKG_CFLAGS_DEPS += $(if $(filter 1,$(GHOSTTY_VT)),GHOSTTY_VT:$(VT_PKG_CONFIG))

PKG_LIBS_DEPS := LUA:$(LUA_PKG_CONFIG) CJSON:libcjson ZLIB:zlib
ifeq ($(LAZY_CURL),0)
PKG_LIBS_DEPS += CURL:libcurl
endif
PKG_LIBS_DEPS += $(if $(filter 1,$(REPL_EDITLINE)),EDIT:libedit)
PKG_LIBS_DEPS += $(if $(filter 1,$(GHOSTTY_VT)),GHOSTTY_VT:$(VT_PKG_CONFIG))

pkg_cflags = $(if $(filter undefined,$(origin PSI_CFLAGS_$(1))),$(shell $(PKG_CONFIG) --cflags $(2) 2>/dev/null),$(PSI_CFLAGS_$(1)))
pkg_libs   = $(if $(filter undefined,$(origin PSI_LIBS_$(1))),$(shell $(PKG_CONFIG) --libs $(2) 2>/dev/null),$(PSI_LIBS_$(1)))
dep_cflags = $(call pkg_cflags,$(firstword $(subst :, ,$(1))),$(lastword $(subst :, ,$(1))))
dep_libs   = $(call pkg_libs,$(firstword $(subst :, ,$(1))),$(lastword $(subst :, ,$(1))))

CA_BUNDLE_CPPFLAGS = $(if $(CA_BUNDLE_FILE),-DPSI_CA_BUNDLE_FILE=\"$(CA_BUNDLE_FILE)\")
LAZY_CURL_CPPFLAGS = $(if $(filter 1,$(LAZY_CURL)),-DPSI_LIBCURL_PATH=\"$(LIBCURL_PATH)\")

LOCAL_CPPFLAGS := -Iinclude -Ihost -D_DEFAULT_SOURCE -D_XOPEN_SOURCE=600 \
	-DPSI_LUA_BOOT_FILE=\"$(LUA_BOOT_FILE)\" \
	-DPSI_GIT_COMMIT=\"$(GIT_COMMIT)\" \
	-DPSI_ENABLE_TUI=$(TUI) \
	-DPSI_ENABLE_ANSI=$(ANSI) \
	-DPSI_ENABLE_COLOR=$(COLOR) \
	-DPSI_ENABLE_MCP=$(MCP) \
	-DPSI_ENABLE_REPL_EDITLINE=$(REPL_EDITLINE) \
	-DPSI_ENABLE_GHOSTTY_VT=$(GHOSTTY_VT) \
	$(CA_BUNDLE_CPPFLAGS) \
	$(LAZY_CURL_CPPFLAGS) \
	$(foreach d,$(PKG_CFLAGS_DEPS),$(call dep_cflags,$(d)))

LOCAL_LDFLAGS := $(foreach d,$(PKG_LIBS_DEPS),$(call dep_libs,$(d))) -lpthread -lm
ifeq ($(LAZY_CURL),1)
LOCAL_LDFLAGS += -ldl
endif

HOST_CFLAGS_ZLIB ?= $(shell $(HOST_PKG_CONFIG) --cflags zlib)
HOST_LIBS_ZLIB   ?= $(shell $(HOST_PKG_CONFIG) --libs zlib)

WARN_CFLAGS := -std=c11 -Wall -Wextra -Wno-unused-parameter -ffunction-sections -fdata-sections
GC_LDFLAGS  := -Wl,--gc-sections

.DEFAULT_GOAL := all
all: $(TARGET)

native:
	NIX_ENFORCE_NO_NATIVE=0 $(MAKE) -f roc.mk BUILD_DIR=build-roc-native CFLAGS="-O3 -march=native -mtune=native -flto=auto" LDFLAGS="$(LDFLAGS) -flto=auto" ROC_OPT_FLAG="--optimize"

$(BUILD_DIR):
	mkdir -p $(BUILD_DIR)

$(ROC_OBJ): $(ROC_SOURCES) | $(BUILD_DIR)
	$(ROC) build --no-link $(ROC_OPT_FLAG) --target $(ROC_TARGET) --output $@ roc/main.roc

$(OBJECTS): $(BUILD_DIR)/%.o: %.c | $(BUILD_DIR)
	@mkdir -p $(@D)
	$(CC) $(CPPFLAGS) $(LOCAL_CPPFLAGS) $(WARN_CFLAGS) $(CFLAGS) -c $< -o $@

$(GEN_OBJECTS): $(BUILD_DIR)/%.o: $(BUILD_DIR)/%.c | $(BUILD_DIR)
	@mkdir -p $(@D)
	$(CC) $(CPPFLAGS) -Iinclude $(WARN_CFLAGS) $(CFLAGS) -c $< -o $@

$(EMBED_TOOL): scripts/embed.c | $(BUILD_DIR)
	$(HOST_CC) -O2 $(HOST_CFLAGS_ZLIB) -o $@ $< $(HOST_LIBS_ZLIB)

$(EMBED_BC_TOOL): scripts/embed_bc.c | $(BUILD_DIR)
	$(HOST_CC) -O2 -o $@ $<

$(LUAC_FILES): $(LUAC_ROOT)/%.luac: lua/%.lua | $(BUILD_DIR)
	@mkdir -p $(@D)
	$(LUAC) -o $@ $<

$(EMBED_LUA): $(EMBED_TOOL) $(LUA_SOURCES)
	$(EMBED_TOOL) $(LUA_SOURCES) > $@

$(EMBED_LUA_BC): $(EMBED_BC_TOOL) $(LUAC_FILES)
	$(EMBED_BC_TOOL) $(LUAC_ROOT) $(LUAC_FILES) > $@

$(EMBED_DOCS): $(EMBED_TOOL) $(DOC_SOURCES)
	$(EMBED_TOOL) --table=psi_embedded_docs_table --raw-keys $(DOC_SOURCES) > $@

$(TARGET): $(ROC_OBJ) $(OBJECTS) $(GEN_OBJECTS)
	$(CC) $(LDFLAGS) $(GC_LDFLAGS) -o $@ $(ROC_OBJ) $(OBJECTS) $(GEN_OBJECTS) $(LOCAL_LDFLAGS)

install: $(TARGET)
	$(INSTALL_DIR) $(DESTDIR)$(BINDIR) $(DESTDIR)$(SHAREDIR) $(DESTDIR)$(MAN1DIR)
	$(INSTALL_PROGRAM) $(TARGET) $(DESTDIR)$(BINDIR)/psi
	$(INSTALL_DATA) lua/boot.lua $(DESTDIR)$(SHAREDIR)/boot.lua
	cd lua && find psi -type d -exec $(INSTALL_DIR) '$(DESTDIR)$(SHAREDIR)'/{} \;
	cd lua && find psi -type f -name '*.lua' -exec $(INSTALL_DATA) {} '$(DESTDIR)$(SHAREDIR)'/{} \;
	$(INSTALL_DATA) psi.1 $(DESTDIR)$(MAN1DIR)/psi.1

clean:
	rm -rf $(BUILD_DIR) build-roc-native

.PHONY: all native install clean
