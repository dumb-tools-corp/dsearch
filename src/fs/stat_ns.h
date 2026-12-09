#pragma once
#include <stdint.h>
#include <sys/stat.h>

typedef struct DsearchStatNs {
	int64_t mtime_ns;
	uint64_t size;
	uint64_t dev;
	uint64_t ino;
	int is_dir;
	int is_symlink;
} DsearchStatNs;

static inline int dsearch_lstat_ns(const char* path, DsearchStatNs* out) {
	struct stat st;
	if (lstat(path, &st) != 0) {
		return -1;
	}
	out->mtime_ns = (int64_t)st.st_mtim.tv_sec * 1000000000LL + (int64_t)st.st_mtim.tv_nsec;
	out->size = (uint64_t)(st.st_size > 0 ? st.st_size : 0);
	out->dev = (uint64_t)st.st_dev;
	out->ino = (uint64_t)st.st_ino;
	out->is_dir = S_ISDIR(st.st_mode) ? 1 : 0;
	out->is_symlink = S_ISLNK(st.st_mode) ? 1 : 0;
	return 0;
}
