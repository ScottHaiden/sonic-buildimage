BINARY     := configwriter

GOOS        ?= linux
GOARCH      ?= amd64
GO111MODULE := on

GO ?= $(shell [ -x /usr/local/go/bin/go ] && echo /usr/local/go/bin/go || command -v go)

.PHONY: all build clean test

all: build

build:
	@mkdir -p build/bin
	GO111MODULE=$(GO111MODULE) GOOS=$(GOOS) GOARCH=$(GOARCH) \
	  $(GO) build -trimpath -o build/bin/$(BINARY) .

test:
	$(GO) test ./...

clean:
	rm -f build/bin/$(BINARY)
