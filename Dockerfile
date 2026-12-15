# Find eligible builder and runner images on Docker Hub. We use Ubuntu/Debian
# instead of Alpine to avoid DNS resolution issues in production.
#
# https://hub.docker.com/r/hexpm/elixir/tags?name=ubuntu
# https://hub.docker.com/_/ubuntu/tags
#
# This file is based on these images:
#
#   - https://hub.docker.com/r/hexpm/elixir/tags - for the build image
#   - https://hub.docker.com/_/debian/tags?name=trixie-20261123-slim - for the release image
#   - https://pkgs.org/ - resource for finding needed packages
#   - Ex: docker.io/hexpm/elixir:1.20.5-erlang-29.2-debian-trixie-20261123-slim
#
# Elixir and OTP must match `otp-version`/`elixir-version` in .forgejo/workflows/ci.yml, so
# the release is built with the toolchain the test suite ran on. Bump them together
# (test/code_health/beam_version_pins_test.exs checks both), and the flake's nixpkgs with them
# (docs/agents/ci.md "Dependency rebuild"). An OTP minor release keeps OTP's two-number name
# here, as the hexpm/elixir tag does (29.2), and takes a third number in ci.yml (29.2.0).
ARG ELIXIR_VERSION=1.20.5
ARG OTP_VERSION=29.2
ARG DEBIAN_VERSION=trixie-20261123-slim

ARG BUILDER_IMAGE="docker.io/hexpm/elixir:${ELIXIR_VERSION}-erlang-${OTP_VERSION}-debian-${DEBIAN_VERSION}"
ARG RUNNER_IMAGE="docker.io/debian:${DEBIAN_VERSION}"

FROM ${BUILDER_IMAGE} AS builder

# install build dependencies. lazy_html (#1665) downloads a prebuilt NIF, and builds lexbor with
# cmake when that download fails (docs/agents/ci.md "Dependency rebuild").
RUN apt-get update \
  && apt-get install -y --no-install-recommends build-essential cmake git curl ca-certificates \
  && rm -rf /var/lib/apt/lists/*

# Tailwind comes from curl, not from `mix assets.setup`: its installer downloads with Erlang's
# :httpc, which fails on GitHub's release redirect when its headers pass OTP 29's 10240-byte cap
# (#867, docs/agents/ci.md "Dependency rebuild"). MIX_TAILWIND_PATH feeds
# `config :tailwind, path:`, so `tailwind.install --if-missing` finds the configured version there
# and downloads nothing.
# TAILWIND_VERSION must equal `config :tailwind, version:` and flake.nix's tailwindVersion
# (test/code_health/tailwind_dockerfile_pin_test.exs and tailwind_flake_pin_test.exs check them);
# take the new sums from the release's sha256sums.txt when you bump it. Set it on this one ARG
# line only, and read it as ${TAILWIND_VERSION}: tailwind_dockerfile_pin_test.exs fails on any
# other form.
ARG TAILWIND_VERSION=4.1.12
ENV MIX_TAILWIND_PATH=/usr/local/bin/tailwindcss
RUN case "$(dpkg --print-architecture)" in \
    amd64) target=linux-x64 sum=5eeee66ea237eae9a160fa3314fd0cf76ab993551a99fafb16fa1db6c6b90289 ;; \
    arm64) target=linux-arm64 sum=181332974fff1b3423ad75d6a2f1d09adf1ca63eb1324db0afbc4c30ff1ad086 ;; \
    *) echo "no Tailwind binary pinned for $(dpkg --print-architecture)" >&2; exit 1 ;; \
  esac \
  && curl -fsSL -o "$MIX_TAILWIND_PATH" "https://github.com/tailwindlabs/tailwindcss/releases/download/v${TAILWIND_VERSION}/tailwindcss-${target}" \
  && echo "${sum}  ${MIX_TAILWIND_PATH}" | sha256sum -c - \
  && chmod +x "$MIX_TAILWIND_PATH"

# prepare build dir
WORKDIR /app

# install hex + rebar
RUN mix local.hex --force \
  && mix local.rebar --force

# set build ENV
ENV MIX_ENV="prod"

# install mix dependencies
COPY mix.exs mix.lock ./
RUN mix deps.get --only $MIX_ENV
RUN mkdir config

# copy compile-time config files before we compile dependencies
# to ensure any relevant config change will trigger the dependencies
# to be re-compiled.
COPY config/config.exs config/${MIX_ENV}.exs config/
RUN mix deps.compile

RUN mix assets.setup

COPY priv priv

COPY lib lib

# Compile the release
RUN mix compile

COPY assets assets

# compile assets
RUN mix assets.deploy

# Changes to config/runtime.exs don't require recompiling the code
COPY config/runtime.exs config/

COPY rel rel
RUN mix release

# start a new build stage so that the final image will only contain
# the compiled release and other runtime necessities
FROM ${RUNNER_IMAGE} AS final

# ffmpeg ships `ffprobe`; ffsubsync aligns Cinder-downloaded sidecars, driven through
# `priv/ffsubsync_runner.py` on this venv's interpreter (never the `ffsubsync` console script,
# which cannot carry the formats or report metrics). The venv keeps the pinned Python runtime
# dependency isolated from Debian's system packages; coreutils supplies `timeout`.
# Debian ships security fixes into the same suite under an unchanged base-image tag, so a layer
# cached from before an advisory keeps the vulnerable packages even though the RUN below runs
# `apt-get upgrade` (Trivy then fails `container` on curl, librsvg2... that are already fixed).
# The RUN echoes APT_REFRESH, so changing it rebuilds the layer: set it to today's date when
# `container` flags OS packages that a fresh `apt-get upgrade` fixes, or a venv package that
# nothing pins to one version (docs/agents/ci.md "Venv advisory").
# Nothing runs pip after the install, so the RUN uninstalls it: Trivy then finds no pip in the
# venv, whose copy comes from Debian's python3-pip-whl and moves only with a Debian update.
ARG APT_REFRESH=2026-12-09
RUN echo "Debian packages refreshed ${APT_REFRESH}" \
  && apt-get update \
  && apt-get upgrade -y \
  && apt-get install -y --no-install-recommends libstdc++6 openssl libncurses6 locales ca-certificates ffmpeg curl coreutils python3 python3-venv gcc python3-dev \
  && python3 -m venv /opt/ffsubsync \
  && /opt/ffsubsync/bin/pip install --no-cache-dir ffsubsync==0.5.1 \
  && /opt/ffsubsync/bin/python -m pip uninstall --yes pip \
  && apt-get purge -y --auto-remove gcc python3-dev \
  && rm -rf /var/lib/apt/lists/*

# Set the locale
RUN sed -i '/en_US.UTF-8/s/^# //g' /etc/locale.gen \
  && locale-gen

ENV LANG=en_US.UTF-8
ENV LANGUAGE=en_US:en
ENV LC_ALL=en_US.UTF-8

WORKDIR "/app"
RUN chown nobody /app

# set runner ENV
ENV MIX_ENV="prod"

# Only copy the final release from the build stage
COPY --from=builder --chown=nobody:root /app/_build/${MIX_ENV}/rel/cinder ./

# The SQLite DB lives on the /data volume. Create + own its mountpoint in the image so a *fresh*
# named volume inherits nobody-ownership — otherwise Docker creates the mountpoint root-owned and
# the (uid 65534) process can't open the DB for write, crash-looping on the boot migration.
RUN mkdir -p /data && chown nobody:root /data

USER nobody

# If using an environment that doesn't automatically reap zombie processes, it is
# advised to add an init process such as tini via `apt-get install`
# above and adding an entrypoint. See https://github.com/krallin/tini for details
# ENTRYPOINT ["/tini", "--"]

# Migrations run automatically on boot via the supervision tree's Ecto.Migrator
# (see Cinder.Application — skip_migrations? is false in a release), so the start
# command is just the server. Execing the release directly keeps the BEAM as
# PID 1 so it receives SIGTERM and shuts down gracefully.
HEALTHCHECK --interval=30s --timeout=3s --start-period=15s --retries=3 \
  CMD ["/bin/sh", "-c", "curl --fail --silent --show-error http://127.0.0.1:${PORT:-4000}/healthz >/dev/null"]

CMD ["/app/bin/server"]
