# Sourced by the tools/ scripts. Makes mix and elixir available even when
# mise isn't activated in the shell (eval "$(mise activate zsh)").
if ! command -v mix >/dev/null 2>&1; then
  if command -v mise >/dev/null 2>&1; then
    mix() { mise exec -- mix "$@"; }
    iex() { mise exec -- iex "$@"; }
  else
    echo "mix not found: install mise (https://mise.jdx.dev) and run 'mise install' in the repo" >&2
    exit 1
  fi
fi
