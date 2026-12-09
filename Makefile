PREFIX ?= /usr/local
SCRIPTS = bin/undoable lib/undoable/*.sh tests/run_tests.sh install.sh

.PHONY: install uninstall test lint

install:
	install -Dm755 bin/undoable $(DESTDIR)$(PREFIX)/bin/undoable
	install -d $(DESTDIR)$(PREFIX)/lib/undoable
	install -m644 lib/undoable/*.sh $(DESTDIR)$(PREFIX)/lib/undoable/

uninstall:
	rm -f $(DESTDIR)$(PREFIX)/bin/undoable
	rm -rf $(DESTDIR)$(PREFIX)/lib/undoable

test:
	bash tests/run_tests.sh

lint:
	@if command -v shellcheck >/dev/null; then shellcheck -x $(SCRIPTS); \
	else docker run --rm -v "$(CURDIR):/mnt" -w /mnt koalaman/shellcheck:stable -x $(SCRIPTS); fi
