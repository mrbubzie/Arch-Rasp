FROM debian:bookworm-slim
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends ca-certificates curl libarchive-tools zstd xz-utils gzip python3 btrfs-progs mtools coreutils tar && rm -rf /var/lib/apt/lists/*
WORKDIR /work
COPY build-inside.sh /usr/local/bin/build-inside
COPY assemble.py /usr/local/bin/assemble-image
RUN chmod +x /usr/local/bin/build-inside
ENTRYPOINT ["/usr/local/bin/build-inside"]
