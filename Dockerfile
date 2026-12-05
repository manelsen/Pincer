FROM elixir:1.20.5-otp-27-slim AS builder

ENV MIX_ENV=prod \
    MIX_BUILD_PATH=/app/_build/prod \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8

RUN apt-get update && \
    apt-get install -y --no-install-recommends build-essential git ca-certificates gettext libsqlite3-dev && \
    rm -rf /var/lib/apt/lists/*

WORKDIR /app

RUN mix local.hex --force && mix local.rebar --force

COPY mix.exs mix.lock ./
COPY config ./config
COPY packages ./packages

RUN mix deps.get --only prod && \
    for pkg in packages/*/; do ln -sfn /app/deps "${pkg}deps"; done && \
    mix deps.compile boundary --force && \
    mix deps.compile pincer_ports pincer_shared && \
    mix deps.compile typed_struct jason plug --force && \
    mix deps.compile telegex --force && \
    mix deps.compile

COPY lib ./lib
COPY priv ./priv
COPY scripts ./scripts
COPY config.yaml ./config.yaml
COPY README.md ./README.md
COPY LICENSE ./LICENSE

RUN ./scripts/build_sqlite_vec.sh --force && mix compile

FROM elixir:1.20.5-otp-27-slim AS runtime

ARG APP_UID=1000
ARG APP_GID=1000

ENV MIX_ENV=prod \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8 \
    HOME=/app \
    MIX_HOME=/app/.mix \
    HEX_HOME=/app/.hex

RUN apt-get update && \
    apt-get install -y --no-install-recommends ca-certificates inotify-tools git nodejs npm bubblewrap util-linux && \
    rm -rf /var/lib/apt/lists/* && \
    groupadd --gid "${APP_GID}" pincer && \
    useradd --uid "${APP_UID}" --gid pincer --home /app --shell /bin/sh --create-home pincer

WORKDIR /app

COPY --from=builder /app/_build /app/_build
COPY --from=builder /app/deps /app/deps
COPY --from=builder /app/packages /app/packages
COPY --from=builder /app/lib /app/lib
COPY --from=builder /app/priv /app/priv
COPY --from=builder /app/config /app/config
COPY --from=builder /app/mix.exs /app/mix.exs
COPY --from=builder /app/mix.lock /app/mix.lock
COPY --from=builder /app/config.yaml /app/config.yaml
COPY --from=builder /app/README.md /app/README.md
COPY --from=builder /app/LICENSE /app/LICENSE
COPY --from=builder /root/.mix /app/.mix
COPY --from=builder /root/.hex /app/.hex
COPY infrastructure/docker/entrypoint.sh /app/infrastructure/docker/entrypoint.sh

RUN mkdir -p /app/data /app/logs /app/sessions /app/memory /app/workspaces && \
    chmod +x /app/infrastructure/docker/entrypoint.sh && \
    chown -R pincer:pincer /app

USER pincer

ENTRYPOINT ["/app/infrastructure/docker/entrypoint.sh"]
