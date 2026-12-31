# Caddy for the production overlay, built from the versions of go.mod: the official image keeps the Go
# and the dependencies of the day it was published. No shell and no package manager.
# The base images are pinned by the digest of their index, for both architectures: Dependabot updates
# them.
# Built on the runner's own platform and cross-compiled by Go: much faster than emulating arm64.
FROM --platform=$BUILDPLATFORM golang:1.27@sha256:3e9fdd830830e9c6005d172aefd8a14aa1fd193c9975c6cb244b7810173f6d1a AS build
ARG TARGETOS TARGETARCH
WORKDIR /source
# Checked against go.sum: downloaded again only when one of them changes.
COPY go.mod go.sum ./
RUN go mod download
COPY main.go ./
# vendor/ only exists in this stage: it holds what the binary is built from, licenses included.
RUN go mod vendor
RUN CGO_ENABLED=0 GOOS=$TARGETOS GOARCH=$TARGETARCH go build -trimpath -ldflags="-s -w" -o /out/caddy .
RUN mkdir -p /out/licenses/go /out/empty && cp /usr/local/go/LICENSE /out/licenses/go/ && \
    find vendor -type f \( -iname 'LICENSE*' -o -iname 'COPYING*' -o -iname 'NOTICE*' -o -iname 'PATENTS*' \) \
        ! -name '*.go' -exec cp --parents {} /out/licenses/ \;

# Root in the container, as in the official image: the certificates in the volumes of existing servers
# belong to root, and only root binds ports 80 and 443 without another setting.
FROM gcr.io/distroless/static-debian13:latest@sha256:4c2cd1dee442c9a99924a378c7c126fac8fef14771579ef567c3f2bdd7a5122a
COPY --from=build /out/caddy /usr/bin/caddy
COPY --from=build /out/licenses /licenses
COPY --from=build /out/empty /srv
# The paths and the command of the official image: the volumes and the settings stay the same.
ENV XDG_CONFIG_HOME=/config XDG_DATA_HOME=/data
WORKDIR /srv
EXPOSE 80 443 443/udp
CMD ["caddy", "run", "--config", "/etc/caddy/Caddyfile", "--adapter", "caddyfile"]
