FROM debian:trixie-slim AS build

ARG BLOOD_VERSION=0.0.24

RUN apt-get update && \
  apt-get install -y --no-install-recommends ca-certificates clang curl git && \
  rm -rf /var/lib/apt/lists/*

# The installer checks the archive against the release's SHA256SUMS.txt
RUN curl -fsSL "https://raw.githubusercontent.com/anomalyco/blood/v${BLOOD_VERSION}/tools/install/install.sh" -o /tmp/install.sh && \
  sh /tmp/install.sh --version "${BLOOD_VERSION}"

ENV PATH="/root/.blood/bin:${PATH}"

WORKDIR /src

COPY package.blood package.lock ./
RUN blood pkg fetch

COPY src/ ./src/

# The default CPU target needs AVX2, or Armv8.2 on arm64
RUN BLOOD_CPU=generic blood build -o /robrowser-remoteclient

FROM debian:trixie-slim

LABEL org.opencontainers.image.description="Serves assets over HTTP for a roBrowser client."

COPY --from=build /robrowser-remoteclient /usr/local/bin/

# /client is a mount point, so its ownership comes from the host
RUN mkdir -p /client

EXPOSE 8080

USER nobody

ENTRYPOINT ["robrowser-remoteclient"]
CMD ["/client"]
