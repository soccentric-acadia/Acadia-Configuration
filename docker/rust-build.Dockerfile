# Cargo build container: the official Rust image at the pinned channel plus
# the native tools the build scripts need (protoc for prost/tonic).
ARG RUST_VERSION
FROM rust:${RUST_VERSION}-bookworm
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      protobuf-compiler \
 && rm -rf /var/lib/apt/lists/*
