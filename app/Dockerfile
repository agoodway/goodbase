# Multi-stage Dockerfile for the Goodbase Elixir umbrella release.
# From the repository root, build any interactive MCP views first
# (see docs/mcp/apps/build.md), then build the image:
#
#     docker build -t goodbase app/
#
# Run migrations before starting:
#
#     docker run --rm --env-file .env goodbase /app/bin/migrate
#     docker run -p 4000:4000 --env-file .env goodbase

ARG ELIXIR_VERSION=1.19.4
ARG OTP_VERSION=27.3.4
ARG DEBIAN_VERSION=trixie-20260610-slim

ARG BUILDER_IMAGE="docker.io/hexpm/elixir:${ELIXIR_VERSION}-erlang-${OTP_VERSION}-debian-${DEBIAN_VERSION}"
ARG RUNNER_IMAGE="docker.io/debian:${DEBIAN_VERSION}"

FROM ${BUILDER_IMAGE} AS builder

ARG ENABLE_WEBRTC=false

RUN apt-get update \
  && apt-get install -y --no-install-recommends build-essential git ca-certificates \
  && if [ "${ENABLE_WEBRTC}" = "true" ]; then \
       apt-get install -y --no-install-recommends rustc cargo; \
     fi \
  && rm -rf /var/lib/apt/lists/*

WORKDIR /app

RUN mix local.hex --force \
  && mix local.rebar --force

ENV MIX_ENV="prod"

COPY mix.exs mix.lock umbrella_apps.exs uuid_compat.exs user_apps.ex[s] ./
COPY config/config.exs config/prod.exs config/user_app.ex[s] config/user_app.prod.ex[s] config/
COPY apps ./apps

RUN mix deps.get --only ${MIX_ENV}
RUN mix run --no-compile --no-start --no-listeners -e 'deps = Enum.map(Mix.Dep.load_and_cache(), & &1.app); enabled = :goodbase_webrtc in deps or :ex_webrtc in deps; if enabled != (System.get_env("ENABLE_WEBRTC") == "true"), do: raise("ENABLE_WEBRTC must match resolved production WebRTC dependencies")'
RUN mix deps.compile
ARG GOODBASE_BUILD_ID
RUN mix compile
RUN mix goodbase.mcp.check_assets

RUN mix cmd --app goodbase_web mix assets.setup \
  && mix cmd --app goodbase_web mix assets.deploy

# Changes to config/runtime.exs (and optional config/user_app.runtime.exs) do
# not require recompiling the app.
COPY config/runtime.exs config/user_app.runtime.ex[s] config/
COPY rel ./rel

RUN mix release goodbase \
  && test -x _build/prod/rel/goodbase/bin/migrate \
  && test -x _build/prod/rel/goodbase/bin/create-superadmin \
  && test -x _build/prod/rel/goodbase/bin/postdeploy \
  && test -x _build/prod/rel/goodbase/bin/data-migrations

FROM ${RUNNER_IMAGE} AS final

ARG ENABLE_WEBRTC=false

RUN apt-get update \
  && apt-get install -y --no-install-recommends libstdc++6 openssl libncurses6 locales ca-certificates \
  && if [ "${ENABLE_WEBRTC}" = "true" ]; then \
       apt-get install -y --no-install-recommends ffmpeg; \
     fi \
  && rm -rf /var/lib/apt/lists/*

RUN sed -i '/en_US.UTF-8/s/^# //g' /etc/locale.gen \
  && locale-gen

ENV LANG=en_US.UTF-8
ENV LANGUAGE=en_US:en
ENV LC_ALL=en_US.UTF-8

WORKDIR "/app"
RUN chown nobody /app

ENV MIX_ENV="prod"

COPY --from=builder --chown=nobody:root /app/_build/${MIX_ENV}/rel/goodbase ./

USER nobody

CMD ["/app/bin/server"]
