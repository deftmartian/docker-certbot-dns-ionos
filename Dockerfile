ARG GOLANG_VERSION=1.26.10-alpine
ARG CERTBOT_VERSION=v5.10.0
ARG CRYPTOGRAPHY_VERSION=50.0.0
ARG SUPERCRONIC_VERSION=v0.2.47

FROM golang:${GOLANG_VERSION} AS supercronic-builder

ARG SUPERCRONIC_VERSION

# Build Supercronic with the patched Go toolchain rather than shipping the
# upstream release binary, which was built with an older Go standard library.
# Retry module fetches; proxy.golang.org occasionally resets mid-download.
RUN set -eux; \
    i=0; \
    until CGO_ENABLED=0 GOBIN=/out GOPROXY=https://proxy.golang.org,direct \
        go install -ldflags "-X main.Version=${SUPERCRONIC_VERSION}" \
        "github.com/aptible/supercronic@${SUPERCRONIC_VERSION}"; do \
        i=$((i + 1)); \
        if [ "$i" -ge 5 ]; then \
            exit 1; \
        fi; \
        sleep $((i * 3)); \
    done

FROM certbot/certbot:${CERTBOT_VERSION}

ARG CERTBOT_VERSION
ARG CRYPTOGRAPHY_VERSION
ARG SUPERCRONIC_VERSION
ARG VERSION=2024.11.09
ARG IMAGE_VERSION=2026.11.03
ARG USER_UID=1000
ARG USER_GID=1000

LABEL org.opencontainers.image.url="https://github.com/deftmartian/docker-certbot-dns-ionos" \
      org.opencontainers.image.source="https://github.com/deftmartian/docker-certbot-dns-ionos" \
      org.opencontainers.image.base.name="certbot/certbot:${CERTBOT_VERSION}" \
      org.opencontainers.image.version="${IMAGE_VERSION}" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.description="Scheduled Certbot renewals using the IONOS DNS authenticator"

ENV IMAGE_VERSION="${IMAGE_VERSION}" \
    CRYPTOGRAPHY_VERSION="${CRYPTOGRAPHY_VERSION}" \
    IONOS_VERSION="${VERSION}" \
    SUPERCRONIC_VERSION="${SUPERCRONIC_VERSION}" \
    USERNAME="certbot" \
    USER_UID="${USER_UID}" \
    USER_GID="${USER_GID}" \
    HOME="/certbot" \
    CERTBOT_BASE_DIR="/certbot" \
    CERTBOT_CONFIG_DIR="/certbot/etc/letsencrypt" \
    CERTBOT_LIVE_DIR="/certbot/etc/letsencrypt/live" \
    CERTBOT_ARCHIVE_DIR="/certbot/etc/letsencrypt/archive" \
    CERTBOT_LOGS_DIR="/certbot/var/log/letsencrypt" \
    CERTBOT_WORK_DIR="/certbot/var/lib/letsencrypt"

# hadolint ignore=DL3018
RUN set -eux; \
    apk upgrade --no-cache; \
    apk add --no-cache --upgrade \
        su-exec \
        util-linux \
        libuuid \
        musl \
        musl-utils; \
    apk info -v util-linux libuuid musl musl-utils; \
    mkdir -p "${CERTBOT_BASE_DIR}"; \
    addgroup -g "${USER_GID}" -S "${USERNAME}"; \
    adduser -u "${USER_UID}" -S "${USERNAME}" -G "${USERNAME}" -h "${CERTBOT_BASE_DIR}"; \
    chown "${USERNAME}:${USERNAME}" "${CERTBOT_BASE_DIR}"

COPY --from=supercronic-builder /out/supercronic /usr/local/bin/supercronic

# cryptography does not publish musllinux wheels for arm/v6, so retain the
# repository's supported platform by building it with temporary dependencies.
# hadolint ignore=DL3018
RUN set -eux; \
    apk add --no-cache --virtual .cryptography-build-deps \
        cargo \
        gcc \
        git \
        libffi-dev \
        linux-headers \
        musl-dev \
        openssl-dev \
        pkgconfig \
        python3-dev; \
    CARGO_NET_GIT_FETCH_WITH_CLI=true \
        CARGO_LOG=trace \
        CARGO_TERM_VERBOSE=true \
        pip install --no-cache-dir \
            "cryptography==${CRYPTOGRAPHY_VERSION}" \
            "certbot-dns-ionos==${VERSION}"; \
    pip install --no-cache-dir --upgrade \
            "setuptools>=78.1.1" \
            "msgpack>=1.2.1" \
            "urllib3>=2.8.0" \
            "certifi>=2026.10.19"; \
    find /usr /opt -depth \( \
            -name 'setuptools-70.*' -o \
            -name 'msgpack-1.1.*' -o \
            -name 'urllib3-2.7.*' -o \
            -name 'certifi-2026.7.*' \
        \) -exec rm -rf {} +; \
    python -c "import certifi, setuptools, msgpack, urllib3; \
        assert setuptools.__version__.split('.') >= ['78','1','1'], setuptools.__version__; \
        urllib_version = tuple(int(part) for part in urllib3.__version__.split('.')[:3]); \
        assert urllib_version >= (2, 8, 0), urllib3.__version__; \
        certifi_version = tuple(int(part) for part in certifi.__version__.split('.')[:3]); \
        assert certifi_version >= (2026, 10, 19), certifi.__version__; \
        print('setuptools', setuptools.__version__, 'msgpack', getattr(msgpack, 'version', msgpack), 'urllib3', urllib3.__version__, 'certifi', certifi.__version__);"; \
    apk del .cryptography-build-deps; \
    rm -rf "${HOME}/.cargo"; \
    pip check; \
    pip uninstall --yes uv pip; \
    find /usr/local/lib -path '*/ensurepip/_bundled/pip-*.whl' -delete; \
    if sh -c 'command -v uv || command -v uvx || command -v pip || command -v pip3'; then \
        echo "unused uv or pip tooling is present in the runtime image" >&2; \
        exit 1; \
    fi

COPY scripts/*.sh /

RUN set -eux; \
    chmod 0555 /*.sh /usr/local/bin/supercronic; \
    mkdir -p \
        "${CERTBOT_LIVE_DIR}" \
        "${CERTBOT_ARCHIVE_DIR}" \
        "${CERTBOT_LOGS_DIR}" \
        "${CERTBOT_WORK_DIR}" \
        /tmp/crontabs; \
    chown -R "${USERNAME}:${USERNAME}" "${CERTBOT_BASE_DIR}" /tmp/crontabs

WORKDIR ${CERTBOT_BASE_DIR}

HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
    CMD ["sh", "-c", "ps | grep -q '[s]upercronic'"]

STOPSIGNAL SIGTERM

ENTRYPOINT ["/entrypoint.sh"]
CMD ["/usr/local/bin/supercronic", "-passthrough-logs", "/tmp/crontabs/certbot"]
