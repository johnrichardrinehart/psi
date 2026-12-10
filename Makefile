# psi build (Goose host + Clang Cross-TU Full LTO + libghostty-vt + Lua 5.5).

# ---- Install paths ----
PREFIX     ?= /usr/local
BINDIR      = $(PREFIX)/bin
INCLUDEDIR  = $(PREFIX)/include
SHAREDIR    = $(PREFIX)/share/psi
MANDIR     ?= $(PREFIX)/share/man
MAN1DIR     = $(MANDIR)/man1

# ---- Toolchain ----
CC              ?= clang
HOST_CC         ?= $(CC)
GOOSE           ?= goose
LUAC            ?= luac
PKG_CONFIG      ?= pkg-config
INSTALL         ?= install
INSTALL_PROGRAM ?= $(INSTALL) -m 755
INSTALL_DATA    ?= $(INSTALL) -m 644
INSTALL_DIR     ?= $(INSTALL) -d
CLANG_FORMAT    ?= clang-format
LUACHECK        ?= luacheck
STYLUA          ?= stylua

# ---- Feature gates ----
TUI           ?= 1
ANSI          ?= 1
COLOR         ?= 1
MCP           ?= 1
REPL_EDITLINE ?= 1
LTO           ?= 1
STATIC        ?= 0

# Lua TUI is ANSI-terminal-only; ANSI=0 implies TUI=0.
ifeq ($(ANSI),0)
override TUI := 0
endif

# ---- User-facing flags ----
CFLAGS        ?= -O3
HOST_CFLAGS   ?= -O2
CPPFLAGS      ?=
LDFLAGS       ?=
RPATH_LDFLAGS ?=

ifeq ($(origin GIT_COMMIT), undefined)
GIT_COMMIT := $(shell git rev-parse --short HEAD 2>/dev/null || printf unknown)
endif

STRICT_CFLAGS   ?= -std=gnu11 -Wall -Wextra -Wno-unused-const-variable
GOOSE_C_CFLAGS  ?= -std=gnu11 -DGS_NATURAL_SCALARS=1 -Wno-unused-function -Wno-unused-variable -Wno-unused-parameter -Wno-unused-but-set-variable -Wno-sign-compare -Wno-missing-field-initializers
LTO_CFLAGS      := $(if $(filter 1,$(LTO)),-flto=full,)
LTO_LDFLAGS     := $(if $(filter 1,$(LTO)),-flto=full,)

BASE_CFLAGS     = $(STRICT_CFLAGS) -ffunction-sections -fdata-sections
GEN_CFLAGS      = -std=gnu11 -O2 -ffunction-sections -fdata-sections

DEPFLAGS ?= -MMD -MP

# ---- Build outputs ----
BUILD_DIR      = build
TARGET         = $(BUILD_DIR)/psi
LUA_BOOT_FILE ?=
CA_BUNDLE_FILE ?=
LIBCURL_PATH  ?=

GOOSE_ENTRY   := src/goose/main.goose
GOOSE_FLAGS   ?= -DGS_FAST_STARTUP=1 -DGS_FAST_EXPORTS=1 -DGS_NATURAL_SCALARS=1 -DGS_NSW_ARITH=1
GOOSE_SOURCES := $(sort $(wildcard src/goose/*.goose))
GOOSE_GEN_C   := $(BUILD_DIR)/goose_psi.c
GOOSE_GEN_H   := $(BUILD_DIR)/goose_psi.h
GOOSE_GEN_O   := $(BUILD_DIR)/goose_psi.o

SOURCES := $(sort $(shell find src -name '*.c' 2>/dev/null))
OBJECTS := $(SOURCES:%.c=$(BUILD_DIR)/%.o)
C_FORMAT_FILES := $(sort $(shell find include scripts src -type f \( -name '*.c' -o -name '*.h' \) 2>/dev/null))

LUA_SOURCES = lua/boot.lua $(sort $(shell find lua/psi -name '*.lua' 2>/dev/null))
DOC_SOURCES = README.md $(sort $(wildcard docs/*.md))
EMBED_TOOL    = $(BUILD_DIR)/embed
EMBED_LUA_BC  = $(BUILD_DIR)/embedded_lua_bc.c
EMBED_LUA     = $(BUILD_DIR)/embedded_lua.c
EMBED_DOCS    = $(BUILD_DIR)/embedded_docs.c
EMBED_CA_FILE ?=
EMBED_CA_KEY  ?= ca-bundle
EMBED_CA      = $(BUILD_DIR)/embedded_ca.c
GEN_OBJECTS   = $(EMBED_LUA_BC:.c=.o) $(EMBED_LUA:.c=.o) $(EMBED_DOCS:.c=.o)
ifneq ($(EMBED_CA_FILE),)
GEN_OBJECTS += $(EMBED_CA:.c=.o)
EMBED_CA_CPPFLAGS = -DPSI_HAVE_EMBEDDED_CA=1
endif
CA_BUNDLE_CPPFLAGS = $(if $(CA_BUNDLE_FILE),-DPSI_CA_BUNDLE_FILE=\"$(CA_BUNDLE_FILE)\")
LIBCURL_CPPFLAGS   = $(if $(LIBCURL_PATH),-DPSI_LIBCURL_PATH=\"$(LIBCURL_PATH)\")
DEPS := $(OBJECTS:.o=.d) $(GEN_OBJECTS:.o=.d)

# ---- Dependencies via pkg-config ----
ifeq ($(STATIC),1)
PKG_CONFIG_FLAGS = --static
LDFLAGS         += -static
else
PKG_CONFIG_FLAGS =
endif

pkg_cflags = $(if $(filter undefined,$(origin PSI_CFLAGS_$(1))),$(shell $(PKG_CONFIG) $(PKG_CONFIG_FLAGS) --cflags $(2) 2>/dev/null),$(PSI_CFLAGS_$(1)))
pkg_libs   = $(if $(filter undefined,$(origin PSI_LIBS_$(1))),$(shell $(PKG_CONFIG) $(PKG_CONFIG_FLAGS) --libs $(2) 2>/dev/null),$(PSI_LIBS_$(1)))

LUA_PKG_CONFIG ?= lua5.5
GHOSTTY_VT_PKG_CONFIG ?= libghostty-vt-static

LOCAL_CPPFLAGS := -Iinclude -I$(BUILD_DIR) -D_DEFAULT_SOURCE -D_XOPEN_SOURCE=700 \
                  -DGS_NATURAL_SCALARS=1 \
                  -DPSI_LUA_BOOT_FILE=\"$(LUA_BOOT_FILE)\" \
                  -DPSI_GIT_COMMIT=\"$(GIT_COMMIT)\" \
                  -DPSI_ENABLE_TUI=$(TUI) \
                  -DPSI_ENABLE_ANSI=$(ANSI) \
                  -DPSI_ENABLE_COLOR=$(COLOR) \
                  -DPSI_ENABLE_MCP=$(MCP) \
                  -DPSI_ENABLE_REPL_EDITLINE=$(REPL_EDITLINE)
LOCAL_CPPFLAGS += $(EMBED_CA_CPPFLAGS)
LOCAL_CPPFLAGS += $(CA_BUNDLE_CPPFLAGS)
LOCAL_CPPFLAGS += $(LIBCURL_CPPFLAGS)
LOCAL_CPPFLAGS += $(call pkg_cflags,LUA,$(LUA_PKG_CONFIG))
LOCAL_CPPFLAGS += $(call pkg_cflags,GHOSTTY_VT,$(GHOSTTY_VT_PKG_CONFIG))
# libcurl is lazily dlopen()'d at runtime; only headers are needed at compile time.
LOCAL_CPPFLAGS += $(call pkg_cflags,CURL,libcurl)

LOCAL_LDFLAGS := $(LTO_LDFLAGS)
LOCAL_LDFLAGS += $(call pkg_libs,LUA,$(LUA_PKG_CONFIG))
LOCAL_LDFLAGS += $(call pkg_libs,GHOSTTY_VT,$(GHOSTTY_VT_PKG_CONFIG))
LOCAL_LDFLAGS += $(if $(filter undefined,$(origin PSI_LIBS_PTHREAD)),-lpthread,$(PSI_LIBS_PTHREAD))
LOCAL_LDFLAGS += $(if $(filter undefined,$(origin PSI_LIBS_MATH)),-lm,$(PSI_LIBS_MATH))
LOCAL_LDFLAGS += $(if $(filter undefined,$(origin PSI_LIBS_DL)),-ldl,$(PSI_LIBS_DL))

comma := ,
LOCAL_RPATH_LDFLAGS := $(patsubst -L%,-Wl$(comma)-rpath$(comma)%,$(filter -L%,$(LOCAL_LDFLAGS)))

# ---- Hardening & Linker GC ----
HARDENING ?= 1
ifeq ($(HARDENING),1)
cc_flag_ok = $(shell printf 'int main(void){return 0;}\n' | $(CC) $(1) -Werror -x c -c -o /dev/null - >/dev/null 2>&1 && echo yes)
cc_ldflag_ok = $(shell printf 'int main(void){return 0;}\n' | $(CC) $(LDFLAGS) $(1) -Werror -x c - -o /dev/null >/dev/null 2>&1 && echo yes)
HARDENING_CFLAGS := $(if $(filter yes,$(call cc_flag_ok,-U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=2)),-U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=2)
HARDENING_CFLAGS += $(if $(filter yes,$(call cc_flag_ok,-fstack-protector-strong)),-fstack-protector-strong)
HARDENING_CFLAGS += $(if $(filter yes,$(call cc_flag_ok,-fPIE)),-fPIE)
HARDENING_LDFLAGS := $(if $(filter yes,$(call cc_ldflag_ok,-pie -Wl$(comma)-z$(comma)relro$(comma)-z$(comma)now)),-pie -Wl$(comma)-z$(comma)relro$(comma)-z$(comma)now)
HARDENING_LDFLAGS += $(if $(filter yes,$(call cc_ldflag_ok,-Wl$(comma)--gc-sections -Wl$(comma)--as-needed)),-Wl$(comma)--gc-sections -Wl$(comma)--as-needed)
BASE_CFLAGS += $(HARDENING_CFLAGS)
LOCAL_LDFLAGS := $(HARDENING_LDFLAGS) $(LOCAL_LDFLAGS)
endif

# ---- Default target ----
.DEFAULT_GOAL := all
all: $(TARGET)

COMPILE_CONFIG = $(BUILD_DIR)/.compile-config
LINK_CONFIG    = $(BUILD_DIR)/.link-config
HOST_CONFIG    = $(BUILD_DIR)/.host-config
GOOSE_CONFIG   = $(BUILD_DIR)/.goose-config
LUA_BC_CONFIG  = $(BUILD_DIR)/.lua-bc-config
LUA_CONFIG     = $(BUILD_DIR)/.lua-config
DOCS_CONFIG    = $(BUILD_DIR)/.docs-config
CA_CONFIG      = $(BUILD_DIR)/.ca-config

shell_quote = '$(subst ','"'"',$(1))'
define update_config
	@mkdir -p "$(@D)"
	@set -e; printf '%s\n' $(call shell_quote,$(1)) > "$@.tmp"; \
	if test -r "$@" && cmp -s "$@.tmp" "$@"; then \
		rm -f "$@.tmp"; \
	else mv -f "$@.tmp" "$@"; fi
endef

.PHONY: FORCE
FORCE:

$(COMPILE_CONFIG): FORCE
	$(call update_config,$(CC) $(CPPFLAGS) $(LOCAL_CPPFLAGS) $(BASE_CFLAGS) $(LTO_CFLAGS) $(CFLAGS) $(DEPFLAGS))
$(LINK_CONFIG): FORCE
	$(call update_config,$(CC) $(LDFLAGS) $(RPATH_LDFLAGS) $(OBJECTS) $(GOOSE_GEN_O) $(GEN_OBJECTS) $(LOCAL_LDFLAGS))
$(HOST_CONFIG): FORCE
	$(call update_config,$(HOST_CC) $(HOST_CFLAGS))
$(GOOSE_CONFIG): FORCE
	$(call update_config,$(GOOSE) --standalone -O2 $(GOOSE_FLAGS) $(GOOSE_ENTRY))
$(LUA_BC_CONFIG): FORCE
	$(call update_config,--table=psi_embedded_lua_bytecode_table --luac=$(LUAC) $(LUA_SOURCES))
$(LUA_CONFIG): FORCE
	$(call update_config,--table=psi_embedded_lua_table --cold-section $(LUA_SOURCES))
$(DOCS_CONFIG): FORCE
	$(call update_config,--table=psi_embedded_docs_table --raw-keys --cold-section $(DOC_SOURCES))
$(CA_CONFIG): FORCE
	$(call update_config,--table=psi_embedded_ca_table --key=$(EMBED_CA_KEY) --cold-section $(EMBED_CA_FILE))

# ---- Goose -> C codegen ----
$(GOOSE_GEN_C) $(GOOSE_GEN_H) &: $(GOOSE_SOURCES) $(GOOSE_CONFIG) | $(BUILD_DIR)
	$(GOOSE) --standalone -O2 $(GOOSE_FLAGS) --header $(GOOSE_GEN_H) -o $(GOOSE_GEN_C) $(GOOSE_ENTRY)

$(GOOSE_GEN_O): $(GOOSE_GEN_C) $(COMPILE_CONFIG)
	@mkdir -p $(@D)
	$(CC) $(CPPFLAGS) -D_DEFAULT_SOURCE -D_XOPEN_SOURCE=700 $(GOOSE_C_CFLAGS) -ffunction-sections -fdata-sections $(HARDENING_CFLAGS) $(LTO_CFLAGS) $(CFLAGS) -c $< -o $@

# ---- Pattern rules ----
$(OBJECTS): $(BUILD_DIR)/%.o: %.c $(GOOSE_GEN_H) $(COMPILE_CONFIG)
	@mkdir -p $(@D)
	$(CC) $(CPPFLAGS) $(LOCAL_CPPFLAGS) $(BASE_CFLAGS) $(LTO_CFLAGS) $(CFLAGS) $(DEPFLAGS) -c $< -o $@

# Generated data blobs are pure .rodata; compile without LTO overhead.
$(GEN_OBJECTS): $(BUILD_DIR)/%.o: $(BUILD_DIR)/%.c $(COMPILE_CONFIG)
	@mkdir -p $(@D)
	$(CC) $(CPPFLAGS) -Iinclude $(GEN_CFLAGS) $(HARDENING_CFLAGS) $(DEPFLAGS) -c $< -o $@

-include $(DEPS)

# ---- Embed helper ----
$(BUILD_DIR):
	mkdir -p $(BUILD_DIR)

$(EMBED_TOOL): scripts/embed.c $(HOST_CONFIG) | $(BUILD_DIR)
	$(HOST_CC) -std=gnu11 $(HOST_CFLAGS) -o $@ $<

$(EMBED_LUA_BC): $(EMBED_TOOL) $(LUA_SOURCES) $(LUA_BC_CONFIG)
	$(EMBED_TOOL) --table=psi_embedded_lua_bytecode_table --luac=$(LUAC) $(LUA_SOURCES) > $@

$(EMBED_LUA): $(EMBED_TOOL) $(LUA_SOURCES) $(LUA_CONFIG)
	$(EMBED_TOOL) --table=psi_embedded_lua_table --cold-section $(LUA_SOURCES) > $@

$(EMBED_DOCS): $(EMBED_TOOL) $(DOC_SOURCES) $(DOCS_CONFIG)
	$(EMBED_TOOL) --table=psi_embedded_docs_table --raw-keys --cold-section $(DOC_SOURCES) > $@

$(EMBED_CA): $(EMBED_TOOL) $(EMBED_CA_FILE) $(CA_CONFIG)
	$(EMBED_TOOL) --table=psi_embedded_ca_table --key=$(EMBED_CA_KEY) --cold-section $(EMBED_CA_FILE) > $@

# ---- Link ----
$(TARGET): $(OBJECTS) $(GOOSE_GEN_O) $(GEN_OBJECTS) $(LINK_CONFIG) | $(BUILD_DIR)
	$(CC) $(LDFLAGS) $(RPATH_LDFLAGS) -o $@ $(OBJECTS) $(GOOSE_GEN_O) $(GEN_OBJECTS) $(LOCAL_LDFLAGS)

# ---- Install / clean ----
install: $(TARGET)
	$(INSTALL_DIR) $(DESTDIR)$(BINDIR) $(DESTDIR)$(SHAREDIR)/psi $(DESTDIR)$(MAN1DIR)
	$(INSTALL_PROGRAM) $(TARGET) $(DESTDIR)$(BINDIR)/psi
	$(INSTALL_DATA) lua/boot.lua $(DESTDIR)$(SHAREDIR)/boot.lua
	cd lua && find psi -type d -exec $(INSTALL_DIR) '$(DESTDIR)$(SHAREDIR)'/{} \;
	cd lua && find psi -type f -name '*.lua' -exec $(INSTALL_DATA) {} '$(DESTDIR)$(SHAREDIR)'/{} \;
	$(INSTALL_DATA) psi.1 $(DESTDIR)$(MAN1DIR)/psi.1

clean:
	rm -rf $(BUILD_DIR)

# ---- Lint / format ----
lint-lua:
	$(STYLUA) --check lua
	$(LUACHECK) lua

format-lua:
	$(STYLUA) lua

format-c:
	$(CLANG_FORMAT) -i $(C_FORMAT_FILES)

format-goose:
	$(GOOSE) format $(GOOSE_SOURCES)

format: format-lua format-c format-goose

check-build-configs:
	sh tests/build_configs.sh

docs: $(TARGET)
	./$(TARGET) --eval 'dofile("scripts/gen-docs.lua")'

check-docs: $(TARGET)
	./$(TARGET) --eval 'dofile("scripts/gen-docs.lua")'
	@if ! git diff --quiet -- README.md docs/ psi.1; then \
		echo ""; \
		echo "ERROR: generated docs are out of sync with their Lua/Goose sources."; \
		echo "Run 'make docs' and commit the result."; \
		echo ""; \
		git --no-pager diff --stat -- README.md docs/ psi.1; \
		exit 1; \
	fi

.PHONY: all clean install \
        lint-lua format format-lua format-c format-goose \
        check-build-configs docs check-docs
