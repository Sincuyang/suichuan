FROM golang:1.24-alpine AS build

WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /out/suichuan-relay ./cmd/relay

FROM alpine:3.21

RUN addgroup -S relay && adduser -S -G relay relay
COPY --from=build /out/suichuan-relay /usr/local/bin/suichuan-relay
RUN mkdir -p /data && chown relay:relay /data
USER relay

EXPOSE 8080
VOLUME ["/data"]
ENTRYPOINT ["/usr/local/bin/suichuan-relay"]
CMD ["-listen", ":8080", "-data", "/data/devices.json"]
