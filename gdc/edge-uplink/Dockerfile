FROM golang:1.25-alpine AS builder

WORKDIR /app

# Copy shared proto module (build context must be repo root)
COPY core/proto/ core/proto/

# Copy service code
COPY gdc/edge-uplink/ gdc/edge-uplink/

WORKDIR /app/gdc/edge-uplink
RUN go mod download
# Alpine uses musl, no need for CGO for standard net
RUN CGO_ENABLED=0 GOOS=linux go build -o edge-uplink .

# Runtime image
FROM alpine:latest
WORKDIR /app
RUN apk add --no-cache ca-certificates
COPY --from=builder /app/gdc/edge-uplink/edge-uplink .

ENTRYPOINT ["./edge-uplink"]
