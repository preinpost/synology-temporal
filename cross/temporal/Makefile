PKG_NAME = temporal
PKG_VERS = 1.33.0
PKG_EXT = tar.gz
PKG_DIST_NAME = temporal_$(PKG_VERS)_linux_$(PKG_DIST_ARCH).$(PKG_EXT)
PKG_DIST_SITE = https://github.com/temporalio/temporal/releases/download/v$(PKG_VERS)
# the upstream tarball contains bare binaries without a top-level folder
PKG_DIR = $(PKG_NAME)-$(PKG_VERS)-$(PKG_DIST_ARCH)
EXTRACT_PATH = $(WORK_DIR)/$(PKG_DIR)

# upstream provides static CGO_ENABLED=0 binaries for amd64 and arm64 only
UNSUPPORTED_ARCHS = $(PPC_ARCHS) $(ARMv5_ARCHS) $(ARMv7_ARCHS) $(ARMv7L_ARCHS) $(i686_ARCHS)

HOMEPAGE = https://temporal.io/
COMMENT  = Temporal is a durable execution platform for running reliable distributed applications.
LICENSE  = MIT

INSTALL_TARGET = temporal_install

# use digests with multiple files
PKG_DIST_ARCH_LIST = amd64 arm64

include ../../mk/spksrc.common.mk
ifeq ($(findstring $(ARCH),$(x64_ARCHS)),$(ARCH))
PKG_DIST_ARCH = amd64
else ifeq ($(findstring $(ARCH),$(ARMv8_ARCHS)),$(ARCH))
PKG_DIST_ARCH = arm64
endif

include ../../mk/spksrc.cross-install.mk

.PHONY: temporal_install
temporal_install:
	@install -d -m 755 $(STAGING_INSTALL_PREFIX)/bin
	@install -m 755 $(WORK_DIR)/$(PKG_DIR)/temporal-server $(STAGING_INSTALL_PREFIX)/bin/temporal-server
	@install -m 755 $(WORK_DIR)/$(PKG_DIR)/temporal-sql-tool $(STAGING_INSTALL_PREFIX)/bin/temporal-sql-tool
	@install -m 755 $(WORK_DIR)/$(PKG_DIR)/tdbg $(STAGING_INSTALL_PREFIX)/bin/tdbg
