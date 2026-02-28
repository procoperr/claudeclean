#!/usr/bin/env sh
# claudeclean installer
# Usage: curl -fsSL https://raw.githubusercontent.com/procoperr/claudeclean/main/install.sh | sh
set -e

REPO="procoperr/claudeclean"
BRANCH="main"
BASE="https://raw.githubusercontent.com/$REPO/$BRANCH"

# ── Helpers ───────────────────────────────────────────────────

say()  { printf '  %s\n' "$*"; }
ok()   { printf '  \033[32m✓\033[0m %s\n' "$*"; }
err()  { printf '  \033[31m✗\033[0m %s\n' "$*" >&2; }
bold() { printf '\033[1m%s\033[0m' "$*"; }

die() { err "$1"; exit 1; }

fetch() {
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL "$1"
  elif command -v wget >/dev/null 2>&1; then
    wget -qO- "$1"
  else
    die "curl or wget required"
  fi
}

writable() { [ -d "$1" ] && [ -w "$1" ]; }

# ── Detect install paths ─────────────────────────────────────

if writable /usr/local/bin; then
  BIN_DIR="/usr/local/bin"
else
  BIN_DIR="$HOME/.local/bin"
  mkdir -p "$BIN_DIR"
fi

ZSH_DIR=""
if command -v zsh >/dev/null 2>&1; then
  if writable /usr/local/share/zsh/site-functions; then
    ZSH_DIR="/usr/local/share/zsh/site-functions"
  else
    ZSH_DIR="$HOME/.zsh/completions"
    mkdir -p "$ZSH_DIR"
  fi
fi

# ── Uninstall ─────────────────────────────────────────────────

if [ "${1:-}" = "--uninstall" ] || [ "${1:-}" = "uninstall" ]; then
  echo ""
  say "$(bold "Uninstalling claudeclean")"
  echo ""

  removed=0
  for f in /usr/local/bin/claudeclean "$HOME/.local/bin/claudeclean"; do
    if [ -f "$f" ] || [ -L "$f" ]; then
      rm -f "$f"
      ok "Removed $f"
      removed=1
    fi
  done
  for f in /usr/local/share/zsh/site-functions/_claudeclean "$HOME/.zsh/completions/_claudeclean"; do
    if [ -f "$f" ] || [ -L "$f" ]; then
      rm -f "$f"
      ok "Removed $f"
    fi
  done

  [ "$removed" = 0 ] && err "claudeclean not found"
  echo ""
  exit 0
fi

# ── Install ───────────────────────────────────────────────────

echo ""
say "$(bold "Installing claudeclean")"
echo ""

# Download
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

fetch "$BASE/claudeclean.sh" > "$tmp/claudeclean"   || die "Failed to download claudeclean"
fetch "$BASE/completions/_claudeclean" > "$tmp/_claudeclean" || die "Failed to download completions"

# Install binary
chmod +x "$tmp/claudeclean"
mv "$tmp/claudeclean" "$BIN_DIR/claudeclean"
ok "Installed $(bold "$BIN_DIR/claudeclean")"

# Install completions
if [ -n "$ZSH_DIR" ]; then
  mv "$tmp/_claudeclean" "$ZSH_DIR/_claudeclean"
  ok "Installed $(bold "$ZSH_DIR/_claudeclean")"
fi

# PATH hint
case ":$PATH:" in
  *":$BIN_DIR:"*) ;;
  *) echo ""; say "Add to your shell profile:  export PATH=\"$BIN_DIR:\$PATH\"" ;;
esac

# fpath hint
if [ "$ZSH_DIR" = "$HOME/.zsh/completions" ]; then
  say "Add to your .zshrc:  fpath=(~/.zsh/completions \$fpath)"
fi

echo ""
say "Run $(bold "claudeclean -h") to get started"
echo ""
