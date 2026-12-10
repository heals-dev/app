# Sourced by the tools/ scripts. Makes mix and elixir available even when
# mise isn't activated in the shell (eval "$(mise activate zsh)"). Go-only
# runs (CI's Go jobs) need neither, so nothing here fails until mix is used.
if ! command -v mix >/dev/null 2>&1; then
  if command -v mise >/dev/null 2>&1; then
    mix() { mise exec -- mix "$@"; }
    iex() { mise exec -- iex "$@"; }
  else
    mix() { echo "mix not found: install mise (https://mise.jdx.dev) and run 'mise install' in the repo" >&2; return 1; }
  fi
fi
