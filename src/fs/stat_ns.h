#pragma once
#include <dirent.h>
#include <stdint.h>
#include <string.h>
#include <sys/stat.h>
#ifdef __AVX2__
#include <immintrin.h>
#endif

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

// 32-wide AVX2 binary/text classifier: rejects NUL bytes and >2% non-whitespace control bytes.
static inline int dsearch_sniff_is_text(const uint8_t* buf, int n) {
	int i = 0;
	int ctrl = 0;
#ifdef __AVX2__
	const __m256i vzero = _mm256_setzero_si256();
	const __m256i v20 = _mm256_set1_epi8(0x20);
	const __m256i vtab = _mm256_set1_epi8('\t');
	const __m256i vnl = _mm256_set1_epi8('\n');
	const __m256i vcr = _mm256_set1_epi8('\r');
	const __m256i vff = _mm256_set1_epi8(0x0c);
	for (; i + 32 <= n; i += 32) {
		__m256i v = _mm256_loadu_si256((const __m256i*)(buf + i));
		if (_mm256_movemask_epi8(_mm256_cmpeq_epi8(v, vzero)) != 0) {
			return 0;
		}
		// Signed compare: bytes in [0x01..0x1f] are > 0 and < 0x20.
		__m256i is_low = _mm256_and_si256(_mm256_cmpgt_epi8(v, vzero), _mm256_cmpgt_epi8(v20, v));
		__m256i is_ws = _mm256_or_si256(
			_mm256_or_si256(_mm256_cmpeq_epi8(v, vtab), _mm256_cmpeq_epi8(v, vnl)),
			_mm256_or_si256(_mm256_cmpeq_epi8(v, vcr), _mm256_cmpeq_epi8(v, vff)));
		uint32_t bad = (uint32_t)_mm256_movemask_epi8(_mm256_andnot_si256(is_ws, is_low));
		ctrl += __builtin_popcount(bad);
	}
#endif
	for (; i < n; ++i) {
		uint8_t b = buf[i];
		if (b == 0) return 0;
		if (b < 0x20 && b != '\t' && b != '\n' && b != '\r' && b != 0x0c) ctrl++;
	}
	return (ctrl * 50 <= n) ? 1 : 0;
}
