PREFIX ?= $(HOME)/.local
BINDIR ?= $(PREFIX)/bin
SYSTEMD_USER_DIR ?= $(HOME)/.config/systemd/user
SERVICE_NAME := dsearch-daemon.service

CXX ?= g++
CXXFLAGS ?= -O3 -std=c++17 -fPIC -Wall -Wextra -Wno-unused-parameter -I/usr/include/stb

ORT_STATIC ?= $(firstword $(wildcard $(HOME)/.cache/ort.pyke.io/dfbin/x86_64-unknown-linux-gnu/*/libonnxruntime.a))
ifneq ($(ORT_STATIC),)
  ORT_LDFLAGS := $(ORT_STATIC) -ldl -lpthread
  CXXFLAGS += -DDSEARCH_HAVE_ORT_STATIC=1
else
  ORT_LDFLAGS := -ldl -lpthread
endif

ML_LIB := $(CURDIR)/cpp/libdsearch_ml.a
V_LDFLAGS := -ldflags "$(ML_LIB) $(ORT_LDFLAGS) -lstdc++ -lsqlite3 -lm"

.PHONY: all build release run test check fmt install models service uninstall clean help

all: check test build

$(ML_LIB): cpp/ml_ffi.cpp cpp/ml_ffi.h cpp/ort_min_api.h
	$(CXX) $(CXXFLAGS) -c cpp/ml_ffi.cpp -o cpp/ml_ffi.o
	ar rcs $(ML_LIB) cpp/ml_ffi.o

build: $(ML_LIB)
	v -cc gcc $(V_LDFLAGS) -o dsearch src

release: $(ML_LIB)
	v -prod -cc gcc $(V_LDFLAGS) -o dsearch src

run: build
	./dsearch daemon

test: $(ML_LIB)
	v -cc gcc $(V_LDFLAGS) test src

check: $(ML_LIB)
	v -check src

fmt:
	v fmt -w src

install: release
	install -Dm755 dsearch $(BINDIR)/dsearch

models:
	bash scripts/install-models.sh

service: install
	mkdir -p $(SYSTEMD_USER_DIR)
	printf '%s\n' \
		'[Unit]' \
		'Description=dsearch File Watcher, Indexer, and Local OCR Daemon' \
		'After=graphical-session.target' \
		'ConditionPathExists=%h/.local/bin/dsearch' \
		'StartLimitIntervalSec=60' \
		'StartLimitBurst=5' \
		'' \
		'[Service]' \
		'Type=simple' \
		'Environment=MALLOC_ARENA_MAX=2' \
		'ExecStart=%h/.local/bin/dsearch daemon' \
		'Restart=on-failure' \
		'RestartSec=5' \
		'Nice=19' \
		'IOSchedulingClass=idle' \
		'CPUQuota=50%' \
		'MemoryHigh=1280M' \
		'MemoryMax=1536M' \
		'MemorySwapMax=256M' \
		'' \
		'[Install]' \
		'WantedBy=default.target' > $(SYSTEMD_USER_DIR)/$(SERVICE_NAME)
	systemctl --user daemon-reload
	systemctl --user enable --now $(SERVICE_NAME)
	systemctl --user restart $(SERVICE_NAME)

uninstall:
	-systemctl --user disable --now $(SERVICE_NAME)
	rm -f $(SYSTEMD_USER_DIR)/$(SERVICE_NAME) $(BINDIR)/dsearch
	systemctl --user daemon-reload

clean:
	rm -f dsearch cpp/ml_ffi.o $(ML_LIB)

help:
	@echo "dsearch (0.2.5) commands:"
	@echo "  make             Run checks, tests and development build"
	@echo "  make build       Development build"
	@echo "  make release     Optimised production build"
	@echo "  make run         Run dsearch daemon"
	@echo "  make test        Run V unit & integration tests"
	@echo "  make check       Type-check V sources"
	@echo "  make fmt         Format V source files"
	@echo "  make models      Install OCR models"
	@echo "  make install     Install release binary to $(BINDIR)/dsearch"
	@echo "  make service     Install binary and restart $(SERVICE_NAME)"
	@echo "  make uninstall   Stop service and remove installed binary"
	@echo "  make clean       Remove build artefacts"
