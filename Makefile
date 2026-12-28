.PHONY: help app macker compose-tools kubectl-tools helper sign run fetch-runtime reset cli dist install app-bundle app-dmg app-dist bundle pkg check sync-runtime sync-runtime-latest test smoke

# VERSION=1.2.3 make dist
# CERT_NAME='Developer ID Application: …' NOTARIZE=1 VERSION=1.2.3 make dist
# CERT_NAME='Developer ID Application: …' NOTARIZE=1 VERSION=1.2.3 make app-dist
# VERSION=1.2.3 make pkg
# make sync-runtime ARGS='containerization 0.42.0'
# make sync-runtime ARGS='kata 3.28.0'
PREFIX ?= /usr/local

help:
	@echo "app                   build and ad-hoc sign the debug daemon"
	@echo "macker                build the CLI and macker-helper"
	@echo "compose-tools         stage Compose + Buildx for the debug CLI"
	@echo "kubectl-tools         stage kubectl for the debug CLI"
	@echo "helper                build macker-helper"
	@echo "run                   build, sign, and start the debug daemon"
	@echo "fetch-runtime         download the pinned kernel + vminit into the daemon store"
	@echo "reset                 wipe images/containers/volumes/networks (keeps kernel)"
	@echo "cli                   release CLI prefix in dist/cli"
	@echo "dist                  CLI prefix + tarball + SHA256SUMS"
	@echo "                       CERT_NAME + NOTARIZE=1: Developer ID + notarytool"
	@echo "install               copy dist/cli to PREFIX ($(PREFIX))"
	@echo "app-bundle            release self-contained dist/Macker.app"
	@echo "app-dmg               create dist/Macker-VERSION-darwin-arm64.dmg"
	@echo "app-dist              self-contained Macker.app + DMG + SHA256SUMS"
	@echo "                       CERT_NAME + NOTARIZE=1: Developer ID + notarytool + staple"
	@echo "bundle                legacy headless dist/MackerDaemon.app"
	@echo "pkg                   release .app + dist/MackerDaemon.pkg"
	@echo "check                 fail if RuntimePin and the submodule tag differ"
	@echo "sync-runtime          show or apply pins (ARGS='containerization 0.42.0')"
	@echo "sync-runtime-latest   bump pins to GitHub latest stable"
	@echo "test                  run unit tests (no MicroVM)"
	@echo "smoke                 signed daemon + alpine run/exec/-p (SMOKE_SKIP_VM=1 skips VMs)"

app:
	swift build --product mackerd
	./scripts/sign-app.sh

macker: helper
	swift build --product macker

compose-tools:
	./scripts/stage-compose-tools.sh "$$(swift build --show-bin-path)/compose-tools"

kubectl-tools:
	./scripts/stage-kubectl.sh "$$(swift build --show-bin-path)/k3s-tools"

helper:
	swift build --product macker-helper

sign:
	./scripts/sign-app.sh

run: app
	./.build/debug/mackerd

fetch-runtime:
	./scripts/fetch-runtime.sh

reset:
	./scripts/reset-store.sh

cli:
	./scripts/package-cli.sh

dist: cli
	./scripts/package-cli.sh archive

install: cli
	PREFIX="$(PREFIX)" DESTDIR="$(DESTDIR)" ./scripts/package-cli.sh install

app-bundle:
	./scripts/package-app.sh app

app-dmg:
	./scripts/package-app.sh dmg

app-dist:
	./scripts/package-app.sh dist

bundle:
	./scripts/package.sh

pkg:
	./scripts/package.sh pkg

check:
	./scripts/sync-runtime.sh --check

sync-runtime:
	./scripts/sync-runtime.sh $(ARGS)

sync-runtime-latest:
	./scripts/sync-runtime.sh --latest

test:
	swift test

smoke: app macker
	./scripts/smoke.sh
