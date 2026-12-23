FROM golang:1.27 AS build
WORKDIR /src
COPY main.go .
RUN CGO_ENABLED=0 go build -ldflags="-s -w" -o /redirect main.go

FROM scratch
COPY --from=build /redirect /redirect
USER 10001
ENTRYPOINT ["/redirect"]
