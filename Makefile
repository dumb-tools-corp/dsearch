PREFIX ?= $(HOME)/.local
BINDIR ?= $(PREFIX)/bin
SYSTEMD_USER_DIR ?= $(HOME)/.config/systemd/user
SERVICE_NAME := dsearch-daemon.service

CXX ?= g++
CXXFLAGS ?= -O3 -march=native -std=c++17 -fPIC -fno-math-errno -fno-trapping-math -funroll-loops -fno-plt -Wall -Wextra -Wno-unused-parameter -Ithird_party/stb -I/usr/include/stb
LDFLAGS_PORTABLE := -Wl,-rpath,'$$ORIGIN' -Wl,--as-needed

ORT_STATIC ?= $(firstword $(wildcard $(HOME)/.cache/ort.pyke.io/dfbin/x86_64-unknown-linux-gnu/*/libonnxruntime.a))
ifneq ($(ORT_STATIC),)
  CXXFLAGS += -DDSEARCH_HAVE_ORT_STATIC=1
endif

SQLITE_AMALG := $(wildcard third_party/sqlite/sqlite3.c)
SQLITE_OBJ := $(if $(SQLITE_AMALG),third_party/sqlite/sqlite3.o,)
SQLITE_LINK := $(if $(SQLITE_AMALG),$(CURDIR)/third_party/sqlite/sqlite3.o,)
ML_LIB := cpp/libdsearch_ml.a

.PHONY: all build release run test check fmt fetch-deps install models service uninstall clean help

all: check test build

third_party/sqlite/sqlite3.o: third_party/sqlite/sqlite3.c
	gcc -O3 -march=native -fPIC -DSQLITE_ENABLE_FTS5 -DSQLITE_ENABLE_JSON1 -DSQLITE_THREADSAFE=1 -c $< -o $@

$(ML_LIB): cpp/ml_ffi.cpp cpp/ml_ffi.h cpp/ort_min_api.h cpp/pdf_ffi.cpp cpp/pdf_ffi.h $(SQLITE_OBJ)
	$(CXX) $(CXXFLAGS) -c cpp/ml_ffi.cpp -o cpp/ml_ffi.o
	$(CXX) $(CXXFLAGS) -c cpp/pdf_ffi.cpp -o cpp/pdf_ffi.o
	rm -f $(ML_LIB)
ifneq ($(ORT_STATIC),)
	ar rcsT $(ML_LIB) $(CURDIR)/cpp/ml_ffi.o $(CURDIR)/cpp/pdf_ffi.o $(ORT_STATIC)
else
	ar rcs $(ML_LIB) cpp/ml_ffi.o cpp/pdf_ffi.o
endif

fetch-deps:
	bash scripts/fetch-deps.sh

build: $(ML_LIB)
	v -cc gcc -cflags "-O3 -march=native $(SQLITE_LINK) $(LDFLAGS_PORTABLE)" -o dsearch src

release: $(ML_LIB)
	v -prod -cc gcc -cflags "-O3 -march=native -fno-plt $(SQLITE_LINK) $(LDFLAGS_PORTABLE)" -o dsearch src

run: build
	./dsearch daemon

test: $(ML_LIB)
	v -cc gcc -cflags "-O3 -march=native" test src

check: $(ML_LIB)
	v -check src

fmt:
	v fmt -w src

install: release
	install -Dm755 dsearch $(BINDIR)/dsearch
	@if [ -f third_party/pdfium/lib/libpdfium.so ]; then \
		install -Dm755 third_party/pdfium/lib/libpdfium.so $(BINDIR)/libpdfium.so; \
	fi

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
	rm -f dsearch cpp/ml_ffi.o cpp/pdf_ffi.o third_party/sqlite/sqlite3.o $(ML_LIB)

help:
	@echo "dsearch (0.2.9) commands:"
	@echo "  make fetch-deps  Fetch portable PDFium, SQLite3 amalgamation, and stb headers"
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
