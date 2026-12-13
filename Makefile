PREFIX ?= $(HOME)/.local
BIN := .build/release/gaut-fsq

.PHONY: build install uninstall test clean dist package

build:
	swift build -c release --product gaut-fsq

install: build
	mkdir -p "$(PREFIX)/bin"
	install -m 0755 "$(BIN)" "$(PREFIX)/bin/gaut-fsq"

uninstall:
	-"$(PREFIX)/bin/gaut-fsq" schedule remove
	rm -f "$(PREFIX)/bin/gaut-fsq"

test: build
	tests/smoke.sh "$(BIN)"
	/usr/bin/python3 tests/regression.py "$(BIN)"

clean:
	rm -rf .build

dist:
	mkdir -p dist
	COPYFILE_DISABLE=1 tar --uid 0 --gid 0 --uname root --gname wheel -czf dist/fsq-v0.1.0.tar.gz --no-mac-metadata --no-xattrs -s ',^,fsq-v0.1.0/,' .github .gitignore Package.swift Sources Makefile install.sh README.md LICENSE tests benchmarks packaging docs

package:
	packaging/build.sh

.PHONY: gui dev test-gui
gui:
	packaging/gui.sh

dev:
	@bash packaging/dev.sh

test-gui:
	FSQ_GUI_ONLY=1 swift test
