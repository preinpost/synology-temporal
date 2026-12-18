PKG_NAME = litestream
PKG_VERS = 0.5.21
PKG_EXT = tar.gz
PKG_DIST_NAME = litestream-$(PKG_VERS)-linux-$(PKG_DIST_ARCH).$(PKG_EXT)
PKG_DIST_SITE = https://github.com/benbjohnson/litestream/releases/download/v$(PKG_VERS)
# the upstream tarball contains bare files without a top-level folder
PKG_DIR = $(PKG_NAME)-$(PKG_VERS)-$(PKG_DIST_ARCH)
EXTRACT_PATH = $(WORK_DIR)/$(PKG_DIR)

UNSUPPORTED_ARCHS = $(PPC_ARCHS) $(ARMv5_ARCHS) $(ARMv7_ARCHS) $(ARMv7L_ARCHS) $(i686_ARCHS)

HOMEPAGE = https://litestream.io/
COMMENT  = Streaming replication for SQLite.
LICENSE  = Apache-2.0

INSTALL_TARGET = litestream_install

PKG_DIST_ARCH_LIST = x86_64 arm64

include ../../mk/spksrc.common.mk
ifeq ($(findstring $(ARCH),$(x64_ARCHS)),$(ARCH))
PKG_DIST_ARCH = x86_64
else ifeq ($(findstring $(ARCH),$(ARMv8_ARCHS)),$(ARCH))
PKG_DIST_ARCH = arm64
endif

include ../../mk/spksrc.cross-install.mk

.PHONY: litestream_install
litestream_install:
	@install -d -m 755 $(STAGING_INSTALL_PREFIX)/bin $(STAGING_INSTALL_PREFIX)/share/doc/temporal
	@install -m 755 $(WORK_DIR)/$(PKG_DIR)/litestream $(STAGING_INSTALL_PREFIX)/bin/litestream
	@install -m 644 $(WORK_DIR)/$(PKG_DIR)/LICENSE $(STAGING_INSTALL_PREFIX)/share/doc/temporal/LICENSE-litestream
