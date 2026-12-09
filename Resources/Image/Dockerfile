FROM debian:bookworm-slim@sha256:e67eeead736ff7bbe258ef088bff683635c561b1fcfefad0806c1df4ab49ce0e

ENV LANG=C.UTF-8 \
    TZ=UTC \
    DISABLE_AUTOUPDATER=1

RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        bash ca-certificates curl git libstdc++6 ripgrep tzdata zstd \
    && rm -rf /var/lib/apt/lists/* \
    && groupadd --gid 1000 sandbox \
    && useradd --uid 1000 --gid sandbox --create-home --shell /bin/bash sandbox \
    && install -d -o sandbox -g sandbox -m 0750 /home/sandbox/workspace

# Checksums are for the uncompressed binaries in Anthropic's signed
# https://downloads.claude.ai/claude-code-releases/2.1.332/manifest.json
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
RUN set -eu; \
    version=2.1.332; \
    case "$(dpkg --print-architecture)" in \
        arm64) platform=linux-arm64; sha=50c305fcb8912851ce774429131d94ed6f84edbe3d8d0ed7a59dade5d893acc0 ;; \
        amd64) platform=linux-x64; sha=a2df1f41bb00250992926420d0063f89b127cb81abdd284dbefb80c50ff1d026 ;; \
        *) echo "Unsupported Debian architecture" >&2; exit 1 ;; \
    esac; \
    url="https://downloads.claude.ai/claude-code-releases/${version}/${platform}/claude.zst"; \
    curl --fail --silent --show-error --location --proto '=https' "$url" \
        | zstd -dc > /usr/local/bin/claude; \
    printf '%s  %s\n' "$sha" /usr/local/bin/claude | sha256sum --check --status; \
    chmod 0755 /usr/local/bin/claude

ENV HOME=/home/sandbox SHELL=/bin/bash
USER sandbox:sandbox
WORKDIR /home/sandbox/workspace
RUN claude --version

CMD ["sleep", "infinity"]
