PREFIX ?= $(HOME)/.local
BIN := build/vdisplay

$(BIN): src/vdisplay.m
	mkdir -p build
	clang -fobjc-arc -O2 -Wall -Wno-deprecated-declarations \
		-framework Foundation -framework AppKit -framework CoreGraphics -framework IOKit \
		-F/System/Library/PrivateFrameworks -framework SkyLight \
		-o $@ $<

install: $(BIN)
	mkdir -p $(PREFIX)/bin
	rm -f $(PREFIX)/bin/vdisplay
	cp $(BIN) $(PREFIX)/bin/vdisplay
	mkdir -p $(PREFIX)/share/sunshine-vdisplay
	cp assets/*.png $(PREFIX)/share/sunshine-vdisplay/

# Lid and built-in display rules against fake displays; touches no real display.
test: build/lid_test
	@d=$$(mktemp -d) && CFFIXED_USER_HOME=$$d build/lid_test; s=$$?; rm -rf $$d; exit $$s

build/lid_test: tests/lid_test.m src/vdisplay.m
	mkdir -p build
	clang -fobjc-arc -O0 -Wall -Wno-deprecated-declarations -Wno-unused-function \
		-framework Foundation -framework AppKit -framework CoreGraphics -framework IOKit \
		-F/System/Library/PrivateFrameworks -framework SkyLight \
		-o $@ $<

uninstall:
	rm -f $(PREFIX)/bin/vdisplay
	rm -rf $(PREFIX)/share/sunshine-vdisplay

clean:
	rm -rf build

.PHONY: install uninstall clean test
