# Container image for the Cloud Run relay fleet (path B). Built with the firestore
# feature so the node's durable store is the per-node Firestore mailbox, and served
# over the WebSocket bearer so Cloud Run / the global LB can front it.
#
# Build context is the repo root:
#   docker build -f services/hop-relayd/Dockerfile -t hop-relayd .

FROM rust:1.97.0-bookworm@sha256:8fa55b2f3ddf97471ab6a767bfa3f37e6bad0986ba823e75fea57e2a2a5c3073 AS build
WORKDIR /src
COPY Cargo.toml Cargo.lock ./
COPY core ./core
COPY services ./services
COPY examples ./examples
# --locked: the build fails if Cargo.lock does not already answer every dependency, so the
# committed lock file is what gets compiled.
RUN cargo build --release --locked -p hop-relayd --features firestore

# Nothing is installed into the final image. The relay checks TLS against the roots compiled into
# it (webpki-roots) and links only libc, libm and libgcc_s, which the base image carries. An apt
# layer was the one input of this image that no commit pinned: what it installed depended on the
# Debian archive on the day of the build.
FROM debian:bookworm-slim@sha256:7b140f374b289a7c2befc338f42ebe6441b7ea838a042bbd5acbfca6ec875818
COPY --from=build /src/target/release/hop-relayd /usr/local/bin/hop-relayd

# Cloud Run sets $PORT; the relay serves its WebSocket bearer there. HOP_* come
# from the Cloud Run env (see infra/cloud_run.tf). Shell form so $PORT expands.
ENV PORT=8080
CMD hop-relayd \
      --ws 0.0.0.0:${PORT} \
      --firestore ${HOP_FIRESTORE_PROJECT} \
      --identity-file ${HOP_IDENTITY_FILE}
