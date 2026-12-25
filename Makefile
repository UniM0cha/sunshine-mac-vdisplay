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

uninstall:
	rm -f $(PREFIX)/bin/vdisplay

clean:
	rm -rf build

.PHONY: install uninstall clean
