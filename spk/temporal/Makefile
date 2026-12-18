SPK_NAME = temporal
SPK_VERS = 1.33.0
SPK_REV = 4
SPK_ICON = src/temporal.png
DSM_UI_DIR = app

DEPENDS = cross/temporal cross/temporal-assets cross/temporal-ui-server cross/temporal-cli cross/litestream

REQUIRED_MIN_DSM = 7.1
# upstream provides static CGO_ENABLED=0 binaries for amd64/x86_64 and arm64 only
UNSUPPORTED_ARCHS = $(PPC_ARCHS) $(ARMv5_ARCHS) $(ARMv7_ARCHS) $(ARMv7L_ARCHS) $(i686_ARCHS)

MAINTAINER = synology-temporal
DESCRIPTION = Temporal durable execution platform (temporal-server, Web UI, Temporal CLI, tdbg, temporal-sql-tool, and optional Litestream SQLite replication). This package uses the official static Linux binaries published by the upstream projects.
DISPLAY_NAME = Temporal
CHANGELOG = "Add zero-SSH JWT API key authentication via DSM install/upgrade wizards, File Station temporal-api-key.txt delivery, signing key rotation, loopback internal-frontend for Web UI, and temporal-token CLI.<br/>Temporal 1.33.0, UI Server 2.61.0, Temporal CLI 1.11.0, Litestream 0.5.21."
HOMEPAGE = https://temporal.io/
LICENSE = MIT / Apache-2.0

WIZARDS_DIR = src/wizard

STARTABLE = yes
SERVICE_USER = auto
SERVICE_SETUP = src/service-setup.sh
SERVICE_WIZARD_SHARENAME = wizard_data_directory
FWPORTS = src/temporal.sc
# Web UI (gRPC port 7233 and HTTP API port 7243 are defined in src/temporal.sc)
# SERVICE_PORT creates the DSM main menu shortcut (app/config)
SERVICE_PORT = 8233
SERVICE_URL = /
SERVICE_DESC = Temporal Web UI
ADMIN_PORT = $(SERVICE_PORT)
ADMIN_URL = $(SERVICE_URL)

POST_STRIP_TARGET = temporal_extra_install

SPK_COMMANDS = bin/temporal bin/tdbg bin/temporal-sql-tool bin/litestream bin/temporal-litestream-test bin/temporal-token

include ../../mk/spksrc.spk.mk

.PHONY: temporal_extra_install
temporal_extra_install:
	@install -d -m 755 $(STAGING_DIR)/bin $(STAGING_DIR)/var
	@install -m 755 src/temporal-launcher.sh $(STAGING_DIR)/bin/temporal-launcher.sh
	@install -m 755 src/temporal-litestream-test.sh $(STAGING_DIR)/bin/temporal-litestream-test
	@install -m 755 src/temporal-token.sh $(STAGING_DIR)/bin/temporal-token
	@install -m 644 src/environment-variables $(STAGING_DIR)/var/environment-variables
	@install -m 644 src/dynamicconfig.yaml $(STAGING_DIR)/var/dynamicconfig.yaml
	@install -m 644 src/litestream.yml $(STAGING_DIR)/var/litestream.yml
