FROM golang:1.27.5-alpine@sha256:8a75a689dd0c842764e6df05ff6d8a06fd2c2824f3668352f747bef28e6b39fa AS build
WORKDIR /src
COPY --from=mobile go.mod owner.go /Mobile/
COPY go.mod go.sum ./
RUN go mod download
COPY main.go cost.go status.go archive.go advice.go analysis.go evidence.go mcp.go highlights.go reports.go current.go library.go mobile_maps.go ./
RUN GOMEMLIMIT=384MiB CGO_ENABLED=0 go build -p=1 -trimpath -ldflags="-s -w" -o /drive .

FROM scratch
COPY --from=build /drive /drive
USER 65532:65532
ENTRYPOINT ["/drive"]
