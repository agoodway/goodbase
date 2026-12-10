# Multi-stage Dockerfile for the Goodbase Elixir umbrella release.
# Build from the `app/` directory:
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

RUN apt-get update \
  && apt-get install -y --no-install-recommends build-essential git ca-certificates \
  && rm -rf /var/lib/apt/lists/*

WORKDIR /app

RUN mix local.hex --force \
  && mix local.rebar --force

ENV MIX_ENV="prod"

# Copy umbrella manifest, app scoping config, compile-time config (including
# optional user_app.exs), and all umbrella apps so user apps and optional
# upstream apps build together.
COPY mix.exs mix.lock umbrella_apps.exs user_apps.ex[s] ./
COPY config/config.exs config/prod.exs config/user_app.ex[s] config/
COPY apps ./apps

RUN mix deps.get --only ${MIX_ENV}
RUN mix deps.compile
RUN mix compile

RUN mix cmd --app goodbase_web mix assets.setup \
  && mix cmd --app goodbase_web mix assets.deploy

# Changes to config/runtime.exs do not require recompiling the app.
COPY config/runtime.exs config/
COPY rel ./rel

RUN mix release goodbase

FROM ${RUNNER_IMAGE} AS final

RUN apt-get update \
  && apt-get install -y --no-install-recommends libstdc++6 openssl libncurses6 locales ca-certificates \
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
