# pacod-stack-tools: what the stack's scripts need, so the host needs only Docker and make.
# Used for secret generation, the bootstrap (pacod-ap's gw_bootstrap.py and id_bootstrap.py,
# pacod-cms's id-provisioner.mjs) and `make verify`. Scripts are mounted, never baked in.
FROM node:24.21.0-alpine3.24@sha256:ebfe2f90462722a7a4de65e91990e97fe0d401c70e0e762c5b53302f905ec1c1

RUN apk add --no-cache python3 curl openssl jq bash

WORKDIR /work
