PREFIX          ?= /usr/local
ZSH_COMPLETIONS ?= $(PREFIX)/share/zsh/site-functions

BIN   = $(PREFIX)/bin/claudeclean
COMP  = $(ZSH_COMPLETIONS)/_claudeclean
SRC   = $(abspath claudeclean.sh)
CSRC  = $(abspath completions/_claudeclean)

install:
	@mkdir -p $(PREFIX)/bin $(ZSH_COMPLETIONS)
	ln -sf $(SRC) $(BIN)
	ln -sf $(CSRC) $(COMP)
	@echo "Installed: $(BIN) → $(SRC)"
	@echo "Installed: $(COMP) → $(CSRC)"

uninstall:
	rm -f $(BIN) $(COMP)
	@echo "Removed: $(BIN) $(COMP)"

.PHONY: install uninstall
