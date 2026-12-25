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

uninstall:
	rm -f $(PREFIX)/bin/vdisplay
	rm -rf $(PREFIX)/share/sunshine-vdisplay

clean:
	rm -rf build

.PHONY: install uninstall clean
