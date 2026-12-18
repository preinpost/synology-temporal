PKG_NAME = temporal-ui-server
PKG_VERS = 2.61.0
PKG_EXT = tar.gz
PKG_DIST_NAME = ui-server_$(PKG_VERS)_linux_$(PKG_DIST_ARCH).$(PKG_EXT)
PKG_DIST_SITE = https://github.com/temporalio/ui-server/releases/download/v$(PKG_VERS)
# the upstream tarball contains bare files without a top-level folder
PKG_DIR = $(PKG_NAME)-$(PKG_VERS)-$(PKG_DIST_ARCH)
EXTRACT_PATH = $(WORK_DIR)/$(PKG_DIR)

UNSUPPORTED_ARCHS = $(PPC_ARCHS) $(ARMv5_ARCHS) $(ARMv7_ARCHS) $(ARMv7L_ARCHS) $(i686_ARCHS)

HOMEPAGE = https://github.com/temporalio/ui-server
COMMENT  = Temporal Web UI backend server.
LICENSE  = MIT

INSTALL_TARGET = temporal_ui_server_install

PKG_DIST_ARCH_LIST = amd64 arm64

include ../../mk/spksrc.common.mk
ifeq ($(findstring $(ARCH),$(x64_ARCHS)),$(ARCH))
PKG_DIST_ARCH = amd64
else ifeq ($(findstring $(ARCH),$(ARMv8_ARCHS)),$(ARCH))
PKG_DIST_ARCH = arm64
endif

include ../../mk/spksrc.cross-install.mk

.PHONY: temporal_ui_server_install
temporal_ui_server_install:
	@install -d -m 755 $(STAGING_INSTALL_PREFIX)/bin $(STAGING_INSTALL_PREFIX)/share/doc/temporal
	@install -m 755 $(WORK_DIR)/$(PKG_DIR)/ui-server $(STAGING_INSTALL_PREFIX)/bin/ui-server
	@install -m 644 $(WORK_DIR)/$(PKG_DIR)/LICENSE $(STAGING_INSTALL_PREFIX)/share/doc/temporal/LICENSE-ui-server
