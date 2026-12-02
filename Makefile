# psi build (Modern C++23 + Clang Cross-TU Full LTO).

# ---- Install paths ----
PREFIX     ?= /usr/local
BINDIR      = $(PREFIX)/bin
INCLUDEDIR  = $(PREFIX)/include
SHAREDIR    = $(PREFIX)/share/psi
MANDIR     ?= $(PREFIX)/share/man
MAN1DIR     = $(MANDIR)/man1

# ---- Toolchain ----
CXX             ?= clang++
HOST_CXX        ?= $(CXX)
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
CXXFLAGS      ?= -O3
HOST_CXXFLAGS ?= -O2
CPPFLAGS      ?=
LDFLAGS       ?=
RPATH_LDFLAGS ?=

ifeq ($(origin GIT_COMMIT), undefined)
GIT_COMMIT := $(shell git rev-parse --short HEAD 2>/dev/null || printf unknown)
endif

STRICT_CXXFLAGS ?= -std=c++23 -fno-exceptions -fno-rtti -Wall -Wextra -Werror
LTO_CXXFLAGS    := $(if $(filter 1,$(LTO)),-flto=full,)
LTO_LDFLAGS     := $(if $(filter 1,$(LTO)),-flto=full,)

BASE_CXXFLAGS   = $(STRICT_CXXFLAGS) -ffunction-sections -fdata-sections
GEN_CXXFLAGS    = -std=c++23 -fno-exceptions -fno-rtti -O2 -ffunction-sections -fdata-sections

DEPFLAGS ?= -MMD -MP

# ---- Build outputs ----
BUILD_DIR      = build
TARGET         = $(BUILD_DIR)/psi
LUA_BOOT_FILE ?=
CA_BUNDLE_FILE ?=
LIBCURL_PATH  ?=

SOURCES := $(sort $(shell find src -name '*.cpp' 2>/dev/null))
OBJECTS := $(SOURCES:%.cpp=$(BUILD_DIR)/%.o)
CPP_FORMAT_FILES := $(sort $(shell find include scripts src -type f \( -name '*.cpp' -o -name '*.hpp' \) 2>/dev/null))

LUA_SOURCES = lua/boot.lua $(sort $(shell find lua/psi -name '*.lua' 2>/dev/null))
DOC_SOURCES = README.md $(sort $(wildcard docs/*.md))
EMBED_TOOL    = $(BUILD_DIR)/embed
EMBED_LUA_BC  = $(BUILD_DIR)/embedded_lua_bc.cpp
EMBED_LUA     = $(BUILD_DIR)/embedded_lua.cpp
EMBED_DOCS    = $(BUILD_DIR)/embedded_docs.cpp
EMBED_CA_FILE ?=
EMBED_CA_KEY  ?= ca-bundle
EMBED_CA      = $(BUILD_DIR)/embedded_ca.cpp
GEN_OBJECTS   = $(EMBED_LUA_BC:.cpp=.o) $(EMBED_LUA:.cpp=.o) $(EMBED_DOCS:.cpp=.o)
ifneq ($(EMBED_CA_FILE),)
GEN_OBJECTS += $(EMBED_CA:.cpp=.o)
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

LOCAL_CPPFLAGS := -Iinclude -D_DEFAULT_SOURCE -D_XOPEN_SOURCE=700 \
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

comma := ,
LOCAL_RPATH_LDFLAGS := $(patsubst -L%,-Wl$(comma)-rpath$(comma)%,$(filter -L%,$(LOCAL_LDFLAGS)))

# ---- Hardening & Linker GC ----
HARDENING ?= 1
ifeq ($(HARDENING),1)
cxx_flag_ok = $(shell printf 'int main(){return 0;}\n' | $(CXX) $(1) -Werror -x c++ -c -o /dev/null - >/dev/null 2>&1 && echo yes)
cxx_ldflag_ok = $(shell printf 'int main(){return 0;}\n' | $(CXX) $(LDFLAGS) $(1) -Werror -x c++ - -o /dev/null >/dev/null 2>&1 && echo yes)
HARDENING_CXXFLAGS := $(if $(filter yes,$(call cxx_flag_ok,-U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=2)),-U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=2)
HARDENING_CXXFLAGS += $(if $(filter yes,$(call cxx_flag_ok,-fstack-protector-strong)),-fstack-protector-strong)
HARDENING_CXXFLAGS += $(if $(filter yes,$(call cxx_flag_ok,-fPIE)),-fPIE)
HARDENING_LDFLAGS := $(if $(filter yes,$(call cxx_ldflag_ok,-pie -Wl$(comma)-z$(comma)relro$(comma)-z$(comma)now)),-pie -Wl$(comma)-z$(comma)relro$(comma)-z$(comma)now)
HARDENING_LDFLAGS += $(if $(filter yes,$(call cxx_ldflag_ok,-Wl$(comma)--gc-sections -Wl$(comma)--as-needed)),-Wl$(comma)--gc-sections -Wl$(comma)--as-needed)
BASE_CXXFLAGS += $(HARDENING_CXXFLAGS)
LOCAL_LDFLAGS := $(HARDENING_LDFLAGS) $(LOCAL_LDFLAGS)
endif

# ---- Default target ----
.DEFAULT_GOAL := all
all: $(TARGET)

COMPILE_CONFIG = $(BUILD_DIR)/.compile-config
LINK_CONFIG    = $(BUILD_DIR)/.link-config
HOST_CONFIG    = $(BUILD_DIR)/.host-config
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
	$(call update_config,$(CXX) $(CPPFLAGS) $(LOCAL_CPPFLAGS) $(BASE_CXXFLAGS) $(LTO_CXXFLAGS) $(CXXFLAGS) $(DEPFLAGS))
$(LINK_CONFIG): FORCE
	$(call update_config,$(CXX) $(LDFLAGS) $(RPATH_LDFLAGS) $(OBJECTS) $(GEN_OBJECTS) $(LOCAL_LDFLAGS))
$(HOST_CONFIG): FORCE
	$(call update_config,$(HOST_CXX) $(HOST_CXXFLAGS))
$(LUA_BC_CONFIG): FORCE
	$(call update_config,--table=psi_embedded_lua_bytecode_table --luac=$(LUAC) $(LUA_SOURCES))
$(LUA_CONFIG): FORCE
	$(call update_config,--table=psi_embedded_lua_table --cold-section $(LUA_SOURCES))
$(DOCS_CONFIG): FORCE
	$(call update_config,--table=psi_embedded_docs_table --raw-keys --cold-section $(DOC_SOURCES))
$(CA_CONFIG): FORCE
	$(call update_config,--table=psi_embedded_ca_table --key=$(EMBED_CA_KEY) --cold-section $(EMBED_CA_FILE))

# ---- Pattern rules ----
$(OBJECTS): $(BUILD_DIR)/%.o: %.cpp $(COMPILE_CONFIG)
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(LOCAL_CPPFLAGS) $(BASE_CXXFLAGS) $(LTO_CXXFLAGS) $(CXXFLAGS) $(DEPFLAGS) -c $< -o $@

# Generated data blobs are pure .rodata; compile without LTO overhead.
$(GEN_OBJECTS): $(BUILD_DIR)/%.o: $(BUILD_DIR)/%.cpp $(COMPILE_CONFIG)
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) -Iinclude $(GEN_CXXFLAGS) $(HARDENING_CXXFLAGS) $(DEPFLAGS) -c $< -o $@

-include $(DEPS)

# ---- Embed helper ----
$(BUILD_DIR):
	mkdir -p $(BUILD_DIR)

$(EMBED_TOOL): scripts/embed.cpp $(HOST_CONFIG) | $(BUILD_DIR)
	$(HOST_CXX) -std=c++23 -fno-exceptions -fno-rtti $(HOST_CXXFLAGS) -o $@ $<

$(EMBED_LUA_BC): $(EMBED_TOOL) $(LUA_SOURCES) $(LUA_BC_CONFIG)
	$(EMBED_TOOL) --table=psi_embedded_lua_bytecode_table --luac=$(LUAC) $(LUA_SOURCES) > $@

$(EMBED_LUA): $(EMBED_TOOL) $(LUA_SOURCES) $(LUA_CONFIG)
	$(EMBED_TOOL) --table=psi_embedded_lua_table --cold-section $(LUA_SOURCES) > $@

$(EMBED_DOCS): $(EMBED_TOOL) $(DOC_SOURCES) $(DOCS_CONFIG)
	$(EMBED_TOOL) --table=psi_embedded_docs_table --raw-keys --cold-section $(DOC_SOURCES) > $@

$(EMBED_CA): $(EMBED_TOOL) $(EMBED_CA_FILE) $(CA_CONFIG)
	$(EMBED_TOOL) --table=psi_embedded_ca_table --key=$(EMBED_CA_KEY) --cold-section $(EMBED_CA_FILE) > $@

# ---- Link ----
$(TARGET): $(OBJECTS) $(GEN_OBJECTS) $(LINK_CONFIG) | $(BUILD_DIR)
	$(CXX) $(LDFLAGS) $(RPATH_LDFLAGS) -o $@ $(OBJECTS) $(GEN_OBJECTS) $(LOCAL_LDFLAGS)

# ---- Install / clean ----
install: $(TARGET)
	$(INSTALL_DIR) $(DESTDIR)$(BINDIR) $(DESTDIR)$(INCLUDEDIR)/psi $(DESTDIR)$(SHAREDIR)/psi $(DESTDIR)$(MAN1DIR)
	$(INSTALL_PROGRAM) $(TARGET) $(DESTDIR)$(BINDIR)/psi
	$(INSTALL_DATA) include/psi/*.hpp $(DESTDIR)$(INCLUDEDIR)/psi/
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

format-cpp:
	$(CLANG_FORMAT) -i $(CPP_FORMAT_FILES)

check-format-cpp:
	$(CLANG_FORMAT) --dry-run --Werror $(CPP_FORMAT_FILES)

format: format-lua format-cpp

check-build-configs:
	sh tests/build_configs.sh

docs: $(TARGET)
	./$(TARGET) --eval 'dofile("scripts/gen-docs.lua")'

check-docs: $(TARGET)
	./$(TARGET) --eval 'dofile("scripts/gen-docs.lua")'
	@if ! git diff --quiet -- README.md docs/ psi.1; then \
		echo ""; \
		echo "ERROR: generated docs are out of sync with their Lua/C++ sources."; \
		echo "Run 'make docs' and commit the result."; \
		echo ""; \
		git --no-pager diff --stat -- README.md docs/ psi.1; \
		exit 1; \
	fi

.PHONY: all clean install \
        lint-lua format format-lua format-cpp check-format-cpp \
        check-build-configs docs check-docs
