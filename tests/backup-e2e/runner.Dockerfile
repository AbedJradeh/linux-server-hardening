FROM ubuntu:24.04
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      age rclone postgresql-client-16 curl python3 ca-certificates util-linux \
 && rm -rf /var/lib/apt/lists/*
