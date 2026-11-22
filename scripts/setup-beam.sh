#!/bin/sh
# Install the pinned Erlang/OTP and Elixir versions on macOS or Linux, per user, no root.
# Uses the official elixir-lang.org install.sh. Same pins as scripts/setup-beam.ps1.
#   ./scripts/setup-beam.sh           install if missing, verify
#   ./scripts/setup-beam.sh --force   reinstall
set -eu

OTP_VERSION=29.1.2
ELIXIR_VERSION=1.20.5
OTP_RELEASE=${OTP_VERSION%%.*}

installs="$HOME/.elixir-install/installs"
otp_bin="$installs/otp/$OTP_VERSION/bin"
elixir_bin="$installs/elixir/$ELIXIR_VERSION-otp-$OTP_RELEASE/bin"

force=""
if [ "${1:-}" = "--force" ]; then force="--force"; fi

if [ -n "$force" ] || [ ! -x "$otp_bin/erl" ] || [ ! -x "$elixir_bin/elixir" ]; then
  # Keep the downloaded installer in its own empty directory.
  work=$(mktemp -d)
  trap 'rm -rf "$work"' EXIT
  curl -fsSL -o "$work/install.sh" https://elixir-lang.org/install.sh
  sh "$work/install.sh" "elixir@$ELIXIR_VERSION" "otp@$OTP_VERSION" $force
fi

# install.sh can report success after a failed unpack, so check the binaries ourselves.
for f in "$otp_bin/erl" "$elixir_bin/elixir" "$elixir_bin/mix"; do
  if [ ! -x "$f" ]; then
    echo "install incomplete: $f is missing" >&2
    exit 1
  fi
done

PATH="$otp_bin:$elixir_bin:$PATH"
export PATH

# On GitHub Actions, expose the binaries to later steps.
if [ -n "${GITHUB_PATH:-}" ]; then
  echo "$otp_bin" >> "$GITHUB_PATH"
  echo "$elixir_bin" >> "$GITHUB_PATH"
fi

mix local.hex --force --if-missing
mix local.rebar --force --if-missing

erl -noshell -eval 'io:format("OTP ~s, ERTS ~s~n", [erlang:system_info(otp_release), erlang:system_info(version)]), halt().'
elixir --version

if [ -z "${GITHUB_PATH:-}" ]; then
  echo "Add this to your shell profile:"
  echo "  export PATH=\"$otp_bin:$elixir_bin:\$PATH\""
fi
