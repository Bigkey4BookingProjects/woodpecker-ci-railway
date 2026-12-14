# The existing CLI is sourced from a pinned Linux amd64 image.
# Used by the build-time self-test below, and available to pipelines.
FROM woodpeckerci/woodpecker-cli:v3-alpine@sha256:f38a35a8164525f9b9b510bad26c02e63f6d85dd73399e8b482268cd46a7b4b4 AS cli

# Build the Local cancellation fix against the exact source revision used in production.
FROM golang:1.27.0-bookworm@sha256:ba5ef6614ca131b80a635fc6a7b715d9ee8a7f333debdbb81afb68259c7d48d4 AS cleanup-builder
WORKDIR /src
ENV GOTOOLCHAIN=local
RUN git init -q \
    && git fetch -q --depth=1 https://github.com/woodpecker-ci/woodpecker.git ba33b167d0dcb1ec569a6fe652db99b4d6428f84 \
    && git checkout -q --detach FETCH_HEAD \
    && test "$(git rev-parse HEAD)" = ba33b167d0dcb1ec569a6fe652db99b4d6428f84
# Fetch the public upstream commit, not a moving PR head. Fail closed on any byte change.
RUN curl --fail --location --silent --show-error --max-time 60 \
      https://github.com/woodpecker-ci/woodpecker/commit/a5b5c7d4362f2880717368c4ea2016684d0fd319.patch \
      --output /tmp/local-cleanup.patch \
    && echo '0842ef4fb820e38f746b61a67fea3566e3e256912b4d71846dd92f4f6769c39e  /tmp/local-cleanup.patch' | sha256sum -c - \
    && git apply --check /tmp/local-cleanup.patch \
    && git apply /tmp/local-cleanup.patch \
    && go test -count=1 -timeout=60s ./pipeline/backend/local \
    && mkdir -p /out \
    && CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -tags grpcnotrace \
        -ldflags '-s -w -X go.woodpecker-ci.org/woodpecker/v3/version.Version=next-ba33b167d0-bigkey-cleanup1' \
        -o /out/woodpecker-agent ./cmd/agent \
    && /out/woodpecker-agent --version | grep -F next-ba33b167d0-bigkey-cleanup1

# Woodpecker CI agent, prepared for Railway.
#
# Railway blocks unshare(2), so no container runtime can run inside a service and
# the agent's Docker and Kubernetes backends are unavailable. The Local backend is
# the one Woodpecker ships that works here: pipeline steps run as plain processes
# on this container. That needs a shell, a git toolchain and the `plugin-git`
# clone binary, none of which the published agent image carries.
FROM woodpeckerci/woodpecker-agent:v3-alpine@sha256:70b00368a7631a8fa1aaf5be9d80e793209649b2c71d0f809b8d9eb5dbf37a27

# The base ends on the alpine image's implicit root, but restate it so the layers
# below are unambiguous if upstream ever adds a USER line.
USER root

# Pinned so the build is reproducible; bump with the upstream plugin-git release.
ARG PLUGIN_GIT_VERSION=2.10.0

# Runner toolchain. Kept to what an ordinary pipeline reaches for on its first
# line — a POSIX shell, git over https and ssh, an archiver, jq, make, Node and
# Python — plus `su-exec`, because BusyBox builds `setpriv` capabilities-only and
# it cannot change uid.
RUN set -eux; \
    apk add --no-cache \
        bash \
        ca-certificates \
        coreutils \
        curl \
        findutils \
        git \
        git-lfs \
        grep \
        gzip \
        jq \
        make \
        nodejs \
        npm \
        openssh-client \
        openssl \
        python3 \
        py3-pip \
        sed \
        su-exec \
        tar \
        tini \
        tzdata \
        unzip \
        wget \
        xz; \
    case "$(uname -m)" in \
        x86_64)  PLUGIN_GIT_ARCH=linux-amd64 ;; \
        aarch64) PLUGIN_GIT_ARCH=linux-arm64 ;; \
        armv7l)  PLUGIN_GIT_ARCH=linux-arm ;; \
        *) echo "unsupported architecture: $(uname -m)" >&2; exit 1 ;; \
    esac; \
    wget -qO /usr/local/bin/plugin-git \
        "https://github.com/woodpecker-ci/plugin-git/releases/download/${PLUGIN_GIT_VERSION}/${PLUGIN_GIT_ARCH}_plugin-git"; \
    chmod 0755 /usr/local/bin/plugin-git; \
    git --version; \
    bash --version | head -n 1; \
    command -v plugin-git; \
    /sbin/tini --version

# The base image's ENTRYPOINT is ["/bin/woodpecker-agent"] with no CMD. Shim that
# binary rather than declaring an ENTRYPOINT of our own, which would blank the
# inherited CMD and force us to restate a start sequence that then rots against
# the pinned image.
COPY --from=cleanup-builder /out/woodpecker-agent /bin/woodpecker-agent
COPY entrypoint.sh /bin/woodpecker-agent.wrapper
RUN set -eux; \
    bash -n /bin/woodpecker-agent.wrapper; \
    mv /bin/woodpecker-agent /bin/woodpecker-agent.real; \
    mv /bin/woodpecker-agent.wrapper /bin/woodpecker-agent; \
    chmod 0755 /bin/woodpecker-agent

COPY --from=cli /bin/woodpecker-cli /usr/local/bin/woodpecker-cli

# Self-test: run a real pipeline through the Local backend, as the unprivileged
# user the agent will run as. A missing shell, a broken plugin-git or a botched
# privilege drop fails the build here instead of crash-looping a container whose
# log shows only an exit code.
RUN set -eux; \
    mkdir -p /tmp/selftest; \
    printf '%s\n' \
        'steps:' \
        '  - name: selftest' \
        '    image: bash' \
        '    commands:' \
        '      - echo "local backend reached"' \
        '      - git --version' \
        '      - node --version' \
        '      - python3 --version' \
        '      - jq --version' \
        '      - command -v plugin-git' \
        > /tmp/selftest/.woodpecker.yaml; \
    chown -R 1000:1000 /tmp/selftest; \
    cd /tmp/selftest; \
    su-exec 1000:1000 woodpecker-cli exec --backend-engine local --local .woodpecker.yaml; \
    rm -rf /tmp/selftest

# Railway probes this; the agent serves /healthz on it.
ENV PORT=3000
EXPOSE 3000
