FROM rust:1.85-slim-bookworm AS builder
WORKDIR /src
COPY Cargo.toml Cargo.lock ./
COPY crates/machbox-core crates/machbox-core
COPY crates/machbox-wg-relay crates/machbox-wg-relay
COPY desktop/src-tauri/Cargo.toml desktop/src-tauri/Cargo.toml
RUN mkdir -p desktop/src-tauri/src && echo "" > desktop/src-tauri/src/lib.rs && echo "fn main(){}" > desktop/src-tauri/src/main.rs \
    && cargo build --release -p machbox-wg-relay

FROM debian:bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates && rm -rf /var/lib/apt/lists/*
COPY --from=builder /src/target/release/machbox-wg-relay /usr/local/bin/machbox-wg-relay
EXPOSE 51820/udp 8080/tcp
ENTRYPOINT ["machbox-wg-relay"]
