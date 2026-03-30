FROM golang:1.24-alpine AS builder

WORKDIR /app

# Copy shared proto module (build context must be repo root)
COPY core/proto/ core/proto/

# Copy service code
COPY gdc/go-simulator/ gdc/go-simulator/

WORKDIR /app/gdc/go-simulator
RUN go mod download
# Alpine uses musl, no need for CGO for standard net
RUN CGO_ENABLED=0 GOOS=linux go build -o go-simulator .

# Runtime image
FROM alpine:latest
WORKDIR /app
RUN apk add --no-cache ca-certificates
COPY --from=builder /app/gdc/go-simulator/go-simulator .
# Copy config if it exists, or mount it
# COPY das-simulator/das_simulator_config.yaml .

ENTRYPOINT ["./go-simulator"]
