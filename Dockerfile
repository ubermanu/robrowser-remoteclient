FROM debian:bookworm-slim AS build

ARG ZIG_VERSION=0.16.0

RUN apt-get update && \
  apt-get install -y --no-install-recommends ca-certificates curl xz-utils && \
  curl -fsSL "https://ziglang.org/download/${ZIG_VERSION}/zig-$(uname -m)-linux-${ZIG_VERSION}.tar.xz" | \
  tar -xJ -C /opt && \
  ln -s "/opt/zig-$(uname -m)-linux-${ZIG_VERSION}/zig" /usr/local/bin/zig

WORKDIR /src

COPY build.zig build.zig.zon ./
COPY src/ ./src/

RUN zig build -Doptimize=ReleaseSafe -Dstrip=true

FROM debian:bookworm-slim

LABEL org.opencontainers.image.description="Serves assets over HTTP for a roBrowser client."

COPY --from=build /src/zig-out/bin/robrowser-remoteclient /usr/local/bin/

# /client is a mount point, so its ownership comes from the host
RUN mkdir -p /client

EXPOSE 8080

USER nobody

ENTRYPOINT ["robrowser-remoteclient"]
CMD ["/client"]
