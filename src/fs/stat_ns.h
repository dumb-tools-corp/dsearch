#pragma once
#include <dirent.h>
#include <stdint.h>
#include <string.h>
#include <sys/stat.h>

typedef struct DsearchStatNs {
	int64_t mtime_ns;
	uint64_t size;
	uint64_t dev;
	uint64_t ino;
	int is_dir;
	int is_symlink;
} DsearchStatNs;

typedef struct DsearchDirEntry {
	const char* name;
	int name_len;
	int is_symlink;
} DsearchDirEntry;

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

static inline void* dsearch_opendir(const char* path) {
	return (void*)opendir(path);
}

static inline void dsearch_closedir(void* d) {
	if (d) {
		closedir((DIR*)d);
	}
}

static inline int dsearch_readdir(void* d, DsearchDirEntry* out) {
	struct dirent* ent;
	while ((ent = readdir((DIR*)d)) != NULL) {
		const char* n = ent->d_name;
		if (n[0] == '.' && (n[1] == '\0' || (n[1] == '.' && n[2] == '\0'))) {
			continue;
		}
		out->name = n;
		out->name_len = (int)strlen(n);
#ifdef DT_LNK
		out->is_symlink = (ent->d_type == DT_LNK) ? 1 : 0;
#else
		out->is_symlink = 0;
#endif
		return 1;
	}
	return 0;
}
