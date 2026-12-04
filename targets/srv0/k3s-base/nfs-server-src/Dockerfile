# Replaces the archived ghcr.io/trexx/docker-nfs-server image (its GHCR
# package no longer has any tags or manifests). This reproduces the same
# minimal build: Alpine + nfs-utils + an entrypoint that starts rpc.nfsd and
# rpc.mountd in the host kernel. The deployment runs it privileged and mounts
# /var/lib/nfs/etab from the nfs-etab ConfigMap.
FROM alpine:3.25.0@sha256:69447917796609cfd4bc55d0e4989e311549510ca3c5ee4eb768e25dce5f78bc

RUN apk upgrade --no-cache \
 && apk add --no-cache nfs-utils

COPY entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod 0500 /usr/local/bin/entrypoint.sh

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
