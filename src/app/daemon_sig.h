#pragma once
#include <signal.h>

static volatile sig_atomic_t g_dsearch_daemon_stop = 0;

static inline void dsearch_sig_handler(int sig) {
	(void)sig;
	g_dsearch_daemon_stop = 1;
}

static inline void dsearch_install_stop_signals(void) {
	g_dsearch_daemon_stop = 0;
	signal(SIGINT, dsearch_sig_handler);
	signal(SIGTERM, dsearch_sig_handler);
}

static inline int dsearch_daemon_is_running(void) {
	return g_dsearch_daemon_stop == 0 ? 1 : 0;
}
