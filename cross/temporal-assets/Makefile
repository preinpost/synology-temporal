PKG_NAME = temporal-assets
PKG_VERS = 1.33.0
PKG_EXT = tar.gz
# upstream release binary tarballs omit LICENSE and schema/sqlite/v3/*;
# take both from the exact upstream release tag archive
PKG_DIST_NAME = v$(PKG_VERS).$(PKG_EXT)
PKG_DIST_SITE = https://github.com/temporalio/temporal/archive/refs/tags
PKG_DIST_FILE = temporal-v$(PKG_VERS).$(PKG_EXT)
PKG_DIR = temporal-$(PKG_VERS)

HOMEPAGE = https://temporal.io/
COMMENT  = Upstream LICENSE and SQLite schema files for the packaged Temporal release.
LICENSE  = MIT

INSTALL_TARGET = temporal_assets_install

include ../../mk/spksrc.cross-install.mk

.PHONY: temporal_assets_install
temporal_assets_install:
	@install -d -m 755 $(STAGING_INSTALL_PREFIX)/share/doc/temporal
	@install -m 644 $(WORK_DIR)/$(PKG_DIR)/LICENSE $(STAGING_INSTALL_PREFIX)/share/doc/temporal/LICENSE
	@install -d -m 755 $(STAGING_INSTALL_PREFIX)/share/temporal/schema/sqlite
	@rm -rf $(STAGING_INSTALL_PREFIX)/share/temporal/schema/sqlite/v3
	@cp -R $(WORK_DIR)/$(PKG_DIR)/schema/sqlite/v3 $(STAGING_INSTALL_PREFIX)/share/temporal/schema/sqlite/v3
	@sed -n 's/^const Version = "\([^"]*\)"/\1/p' $(WORK_DIR)/$(PKG_DIR)/schema/sqlite/version.go > $(STAGING_INSTALL_PREFIX)/share/temporal/schema/sqlite/v3/temporal/VERSION
	@sed -n 's/^const VisibilityVersion = "\([^"]*\)"/\1/p' $(WORK_DIR)/$(PKG_DIR)/schema/sqlite/version.go > $(STAGING_INSTALL_PREFIX)/share/temporal/schema/sqlite/v3/visibility/VERSION
	@test -s $(STAGING_INSTALL_PREFIX)/share/temporal/schema/sqlite/v3/temporal/VERSION || { echo "ERROR: failed to extract SQLite temporal schema Version" >&2; exit 1; }
	@test -s $(STAGING_INSTALL_PREFIX)/share/temporal/schema/sqlite/v3/visibility/VERSION || { echo "ERROR: failed to extract SQLite visibility schema VisibilityVersion" >&2; exit 1; }
	@chmod -R a+rX $(STAGING_INSTALL_PREFIX)/share/temporal/schema
