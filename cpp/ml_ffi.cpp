#include "ml_ffi.h"
#include "ort_min_api.h"

#define STB_IMAGE_IMPLEMENTATION
#include <stb_image.h>

#include <algorithm>
#include <cmath>
#include <cstring>
#ifdef __AVX2__
#include <immintrin.h>
#endif
#include <deque>
#include <dlfcn.h>
#include <filesystem>
#include <fstream>
#include <mutex>
#include <queue>
#include <sstream>
#include <string>
#include <string_view>
#include <unordered_map>
#include <vector>

namespace fs = std::filesystem;

namespace {

void write_err(char* buf, int cap, const std::string& msg) {
    if (!buf || cap <= 0) return;
    size_t n = std::min<size_t>(msg.size(), static_cast<size_t>(cap - 1));
    std::memcpy(buf, msg.data(), n);
    buf[n] = '\0';
}

char* dup_cstr(const std::string& s) {
    char* p = static_cast<char*>(std::malloc(s.size() + 1));
    if (p) std::memcpy(p, s.data(), s.size() + 1);
    return p;
}

std::string find_file_recursive(const fs::path& root, const std::string& filename) {
    std::error_code ec;
    if (!fs::exists(root, ec)) return {};
    for (auto it = fs::recursive_directory_iterator(root, fs::directory_options::follow_directory_symlink, ec);
         !ec && it != fs::recursive_directory_iterator(); ++it) {
        if (it->is_regular_file(ec) && it->path().filename() == filename) return it->path().string();
    }
    return {};
}

bool parse_json_string(const std::string& s, size_t& pos, std::string& out) {
    if (pos >= s.size() || s[pos] != '"') return false;
    ++pos;
    out.clear();
    while (pos < s.size()) {
        char c = s[pos++];
        if (c == '"') return true;
        if (c == '\\' && pos < s.size()) {
            char esc = s[pos++];
            switch (esc) {
                case '"': case '\\': case '/': out.push_back(esc); break;
                case 'n': out.push_back('\n'); break;
                case 'r': out.push_back('\r'); break;
                case 't': out.push_back('\t'); break;
                case 'u':
                    if (pos + 4 <= s.size()) {
                        unsigned int cp = std::strtoul(s.substr(pos, 4).c_str(), nullptr, 16);
                        pos += 4;
                        if (cp < 0x80) out.push_back(static_cast<char>(cp));
                        else if (cp < 0x800) {
                            out.push_back(static_cast<char>(0xC0 | (cp >> 6)));
                            out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
                        } else {
                            out.push_back(static_cast<char>(0xE0 | (cp >> 12)));
                            out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
                            out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
                        }
                    }
                    break;
                default: out.push_back(esc); break;
            }
        } else {
            out.push_back(c);
        }
    }
    return false;
}

struct VocabTable {
    std::string raw_buf;
    std::deque<std::string> owned;
    std::unordered_map<std::string_view, int64_t> map;

    void clear() { map.clear(); owned.clear(); raw_buf.clear(); }
    int64_t get_or(std::string_view k, int64_t fb) const {
        auto it = map.find(k);
        return it != map.end() ? it->second : fb;
    }
};

// Zero-malloc string_view vocab loader: points directly into raw_buf for unescaped keys.
bool load_vocab_from_tokenizer_json(const std::string& path, VocabTable& vt) {
    FILE* f = std::fopen(path.c_str(), "rb");
    if (!f) return false;
    std::fseek(f, 0, SEEK_END);
    long sz = std::ftell(f);
    std::fseek(f, 0, SEEK_SET);
    if (sz <= 0) { std::fclose(f); return false; }
    vt.clear();
    vt.raw_buf.resize(static_cast<size_t>(sz));
    if (std::fread(vt.raw_buf.data(), 1, vt.raw_buf.size(), f) != vt.raw_buf.size()) {
        std::fclose(f);
        return false;
    }
    std::fclose(f);
    const std::string& data = vt.raw_buf;

    size_t vpos = data.find("\"vocab\"");
    size_t brace = (vpos != std::string::npos) ? data.find('{', vpos) : std::string::npos;
    if (brace == std::string::npos) return false;
    size_t pos = brace + 1;
    vt.map.reserve(52000);

    const char* base = data.data();
    size_t len = data.size();
    while (pos < len) {
        while (pos < len && (base[pos] == ' ' || base[pos] == '\n' || base[pos] == '\r' ||
                             base[pos] == '\t' || base[pos] == ',')) ++pos;
        if (pos >= len || base[pos] == '}') break;
        if (base[pos] != '"') break;
        size_t s0 = pos + 1;
        size_t p = s0;
        bool has_esc = false;
        while (p < len && base[p] != '"') {
            if (base[p] == '\\') { has_esc = true; break; }
            ++p;
        }
        std::string_view key;
        if (!has_esc && p < len) {
            key = std::string_view(base + s0, p - s0);
            pos = p + 1;
        } else {
            std::string tmp;
            if (!parse_json_string(data, pos, tmp)) break;
            vt.owned.push_back(std::move(tmp));
            key = vt.owned.back();
        }
        while (pos < len && base[pos] != ':') ++pos;
        if (pos < len) ++pos;
        while (pos < len && (base[pos] == ' ' || base[pos] == '\t')) ++pos;
        char* endp = nullptr;
        long long id = std::strtoll(base + pos, &endp, 10);
        if (endp == base + pos) break;
        pos = static_cast<size_t>(endp - base);
        vt.map.emplace(key, static_cast<int64_t>(id));
    }
    return !vt.map.empty();
}

std::vector<int64_t> tokenize_wordpiece(const std::string& text, const VocabTable& vt, size_t max_len) {
    int64_t cls_id = vt.get_or("[CLS]", 101);
    int64_t sep_id = vt.get_or("[SEP]", 102);
    int64_t unk_id = vt.get_or("[UNK]", 100);

    std::vector<std::string> basic;
    std::string cur;
    for (unsigned char ch : text) {
        if (std::isspace(ch) || std::ispunct(ch)) {
            if (!cur.empty()) { basic.push_back(cur); cur.clear(); }
            if (std::ispunct(ch)) basic.emplace_back(1, static_cast<char>(ch));
        } else {
            cur.push_back(static_cast<char>(std::tolower(ch)));
        }
    }
    if (!cur.empty()) basic.push_back(cur);

    std::vector<int64_t> ids;
    ids.reserve(std::min<size_t>(max_len, basic.size() * 2 + 2));
    ids.push_back(cls_id);
    std::string piece_buf;
    for (const auto& word : basic) {
        if (ids.size() + 1 >= max_len) break;
        if (word.size() > 100) { ids.push_back(unk_id); continue; }
        size_t start = 0;
        std::vector<int64_t> sub_ids;
        bool bad = false;
        while (start < word.size()) {
            size_t end = word.size();
            int64_t found = -1;
            while (start < end) {
                std::string_view key;
                if (start == 0) {
                    key = std::string_view(word.data(), end);
                } else {
                    piece_buf.assign("##").append(word, start, end - start);
                    key = piece_buf;
                }
                auto it = vt.map.find(key);
                if (it != vt.map.end()) { found = it->second; break; }
                --end;
            }
            if (found < 0) { bad = true; break; }
            sub_ids.push_back(found);
            start = end;
        }
        if (bad) ids.push_back(unk_id);
        else for (int64_t sid : sub_ids) { if (ids.size() + 1 < max_len) ids.push_back(sid); }
    }
    ids.push_back(sep_id);
    return ids;
}

std::vector<int64_t> tokenize_clip(const std::string& text, const VocabTable& vt) {
    int64_t sot = vt.get_or("<|startoftext|>", 49406);
    int64_t eot = vt.get_or("<|endoftext|>", 49407);
    std::vector<int64_t> ids;
    ids.reserve(77);
    ids.push_back(sot);

    std::string cur, tmp;
    auto flush_word = [&]() {
        if (cur.empty() || ids.size() >= 76) { cur.clear(); return; }
        tmp.assign(cur).append("</w>");
        if (auto it = vt.map.find(tmp); it != vt.map.end()) {
            ids.push_back(it->second);
            cur.clear();
            return;
        }
        for (size_t pos = 0; pos < cur.size() && ids.size() < 76;) {
            size_t end = cur.size();
            int64_t found = -1;
            while (pos < end) {
                std::string_view key;
                if (end == cur.size()) {
                    tmp.assign(cur, pos, end - pos).append("</w>");
                    key = tmp;
                } else {
                    key = std::string_view(cur.data() + pos, end - pos);
                }
                if (auto vit = vt.map.find(key); vit != vt.map.end()) { found = vit->second; break; }
                --end;
            }
            if (found >= 0) { ids.push_back(found); pos = end; }
            else ++pos;
        }
        cur.clear();
    };
    for (unsigned char ch : text) {
        if (std::isspace(ch) || std::ispunct(ch)) flush_word();
        else cur.push_back(static_cast<char>(std::tolower(ch)));
    }
    flush_word();
    ids.push_back(eot);
    return ids;
}

static inline void l2_normalize_ptr(float* v, int n) {
    float sq = 0.0f;
    int i = 0;
#ifdef __AVX2__
    __m256 vsum = _mm256_setzero_ps();
    for (; i + 8 <= n; i += 8) {
        __m256 x = _mm256_loadu_ps(v + i);
        vsum = _mm256_fmadd_ps(x, x, vsum);
    }
    __m128 lo = _mm256_castps256_ps128(vsum);
    __m128 hi = _mm256_extractf128_ps(vsum, 1);
    __m128 s4 = _mm_add_ps(lo, hi);
    s4 = _mm_add_ps(s4, _mm_movehl_ps(s4, s4));
    s4 = _mm_add_ss(s4, _mm_shuffle_ps(s4, s4, 1));
    sq = _mm_cvtss_f32(s4);
#endif
    for (; i < n; ++i) sq += v[i] * v[i];
    float norm = std::sqrt(sq);
    if (norm <= 1e-12f) return;
    float inv = 1.0f / norm;
    i = 0;
#ifdef __AVX2__
    __m256 vinv = _mm256_set1_ps(inv);
    for (; i + 8 <= n; i += 8) {
        _mm256_storeu_ps(v + i, _mm256_mul_ps(_mm256_loadu_ps(v + i), vinv));
    }
#endif
    for (; i < n; ++i) v[i] *= inv;
}

static inline int64_t argmax_f32(const float* data, int64_t n) {
    if (n <= 0) return 0;
    int64_t i = 0;
    float best_v = data[0];
    int64_t best_i = 0;
#ifdef __AVX2__
    if (n >= 8) {
        __m256 vmax = _mm256_loadu_ps(data);
        __m256i vidx = _mm256_setr_epi32(0, 1, 2, 3, 4, 5, 6, 7);
        __m256i vcur = vidx;
        __m256i vstep = _mm256_set1_epi32(8);
        for (i = 8; i + 8 <= n; i += 8) {
            vcur = _mm256_add_epi32(vcur, vstep);
            __m256 v = _mm256_loadu_ps(data + i);
            __m256 mask = _mm256_cmp_ps(v, vmax, _CMP_GT_OQ);
            vmax = _mm256_blendv_ps(vmax, v, mask);
            vidx = _mm256_blendv_epi8(vidx, vcur, _mm256_castps_si256(mask));
        }
        float vals[8];
        int32_t idxs[8];
        _mm256_storeu_ps(vals, vmax);
        _mm256_storeu_si256(reinterpret_cast<__m256i*>(idxs), vidx);
        best_v = vals[0];
        best_i = idxs[0];
        for (int k = 1; k < 8; ++k) {
            if (vals[k] > best_v || (vals[k] == best_v && idxs[k] < best_i)) {
                best_v = vals[k];
                best_i = idxs[k];
            }
        }
    }
#endif
    for (; i < n; ++i) {
        if (data[i] > best_v) {
            best_v = data[i];
            best_i = i;
        }
    }
    return best_i;
}

struct OrtSessionSlot {
    OrtSession* session = nullptr;
    std::vector<std::string> input_names;
    std::vector<std::string> output_names;
    VocabTable vocab;
    std::vector<std::string> ocr_dict;

    bool loaded() const { return session != nullptr; }
    void release(const OrtApi* api) {
        if (session && api) api->ReleaseSession(session);
        session = nullptr;
        input_names.clear();
        output_names.clear();
        vocab.clear();
        ocr_dict.clear();
    }
};

bool load_ppocr_dict(const fs::path& yml_path, std::vector<std::string>& dict) {
    std::ifstream f(yml_path);
    if (!f) return false;
    dict.clear();
    dict.push_back(""); // CTC blank index 0
    std::string line;
    bool in_dict = false;
    while (std::getline(f, line)) {
        if (line.find("character_dict:") != std::string::npos) { in_dict = true; continue; }
        if (!in_dict) continue;
        size_t first = line.find_first_not_of(" \t");
        if (first == std::string::npos) continue;
        if (line[first] != '-') { if (first == 0) break; continue; }
        std::string val = line.substr(first + 1);
        size_t vs = val.find_first_not_of(" \t");
        if (vs == std::string::npos) { dict.push_back(" "); continue; }
        val = val.substr(vs);
        while (!val.empty() && (val.back() == '\r' || val.back() == '\n')) val.pop_back();
        if (val.size() >= 2 && ((val.front() == '\'' && val.back() == '\'') ||
                                (val.front() == '"' && val.back() == '"'))) {
            val = val.substr(1, val.size() - 2);
        }
        dict.push_back(val);
    }
    dict.push_back(" ");
    return dict.size() > 2;
}

} // namespace

struct DsearchMlCtx {
    std::mutex mu, text_mu, clip_mu;
    fs::path models_dir, ocr_printed_dir, ocr_handwriting_dir;
    int threads = 2;

    void* dl_handle = nullptr;
    const OrtApi* api = nullptr;
    OrtEnv* env = nullptr;
    OrtMemoryInfo* mem_info = nullptr;
    OrtAllocator* allocator = nullptr;

    OrtSessionSlot minilm, clip_text, clip_image;
    OrtSessionSlot ocr_printed_det, ocr_printed_rec, ocr_hw_det, ocr_hw_rec;
    OrtSessionSlot caption_enc, caption_dec;
    std::vector<std::string> caption_vocab;

    // 1-slot decoded RGB cache: avoids decoding 5K PNG/JPEG/WebP 3x across OCR -> CLIP -> Caption.
    std::string cached_img_path;
    int cached_img_w = 0, cached_img_h = 0;
    unsigned char* cached_img_rgb = nullptr;

    // 64-entry ring cache for recent query text/CLIP embeddings (cleared on unload).
    struct QueryCacheEntry {
        std::string key;
        std::vector<float> vec;
    };
    std::vector<QueryCacheEntry> text_qcache;
    std::vector<QueryCacheEntry> clip_qcache;
    size_t text_qcache_next = 0;
    size_t clip_qcache_next = 0;

    void clear_img_cache() {
        if (cached_img_rgb) { std::free(cached_img_rgb); cached_img_rgb = nullptr; }
        cached_img_path.clear();
        cached_img_w = 0;
        cached_img_h = 0;
    }

    bool check_status(OrtStatus* st, std::string& err) {
        if (!st) return true;
        err = api->GetErrorMessage(st);
        api->ReleaseStatus(st);
        return false;
    }

    bool ensure_ort(std::string& err) {
        if (api && env) return true;
        const OrtApiBase* base = nullptr;
#ifdef DSEARCH_HAVE_ORT_STATIC
        base = OrtGetApiBase();
#else
        for (const char* lib : {"libonnxruntime.so", "/usr/lib/libonnxruntime.so", "/usr/local/lib/libonnxruntime.so"}) {
            if ((dl_handle = dlopen(lib, RTLD_LAZY | RTLD_LOCAL))) break;
        }
        if (!dl_handle) { err = "libonnxruntime.so not found"; return false; }
        auto fn = reinterpret_cast<const OrtApiBase* (*)()>(dlsym(dl_handle, "OrtGetApiBase"));
        if (!fn) { err = "OrtGetApiBase symbol missing"; return false; }
        base = fn();
#endif
        if (!base || !(api = base->GetApi(17))) { err = "ONNX Runtime API v17 unavailable"; return false; }
        return check_status(api->CreateEnv(ORT_LOGGING_LEVEL_ERROR, "dsearch", &env), err) &&
               check_status(api->CreateCpuMemoryInfo(OrtDeviceAllocator, OrtMemTypeDefault, &mem_info), err) &&
               check_status(api->GetAllocatorWithDefaultOptions(&allocator), err);
    }

    bool load_session(const std::string& onnx_path, OrtSessionSlot& slot, std::string& err, bool low_mem = false) {
        if (slot.loaded()) return true;
        if (!ensure_ort(err)) return false;
        OrtSessionOptions* opts = nullptr;
        if (!check_status(api->CreateSessionOptions(&opts), err)) return false;
        api->SetIntraOpNumThreads(opts, threads);
        api->SetInterOpNumThreads(opts, 1);
        if (low_mem) {
            if (OrtStatus* s = api->DisableCpuMemArena(opts)) api->ReleaseStatus(s);
            if (OrtStatus* s = api->DisableMemPattern(opts)) api->ReleaseStatus(s);
        }

        OrtSession* sess = nullptr;
        OrtStatus* st = api->CreateSession(env, onnx_path.c_str(), opts, &sess);
        api->ReleaseSessionOptions(opts);
        if (!check_status(st, err)) return false;

        size_t n_in = 0, n_out = 0;
        api->SessionGetInputCount(sess, &n_in);
        api->SessionGetOutputCount(sess, &n_out);
        slot.input_names.clear();
        slot.output_names.clear();
        for (size_t i = 0; i < n_in; ++i) {
            char* name = nullptr;
            if (!api->SessionGetInputName(sess, i, allocator, &name) && name) {
                slot.input_names.emplace_back(name);
                api->AllocatorFree(allocator, name);
            }
        }
        for (size_t i = 0; i < n_out; ++i) {
            char* name = nullptr;
            if (!api->SessionGetOutputName(sess, i, allocator, &name) && name) {
                slot.output_names.emplace_back(name);
                api->AllocatorFree(allocator, name);
            }
        }
        slot.session = sess;
        return true;
    }

    bool ensure_text_model(OrtSessionSlot& slot, const char* subdir, const char* primary,
                           const char* fallback, const char* label, std::string& err) {
        if (slot.loaded()) return true;
        fs::path root = models_dir / "embeddings" / "fastembed" / subdir;
        std::string model = find_file_recursive(root, primary);
        if (model.empty() && fallback) model = find_file_recursive(root, fallback);
        std::string tok = find_file_recursive(root, "tokenizer.json");
        if (model.empty() || tok.empty()) {
            err = std::string(label) + " model or tokenizer.json not found in " + root.string();
            return false;
        }
        if (!load_session(model, slot, err)) { err = std::string(label) + " init: " + err; return false; }
        if (!load_vocab_from_tokenizer_json(tok, slot.vocab)) {
            slot.release(api);
            err = std::string("failed to parse ") + label + " tokenizer.json";
            return false;
        }
        return true;
    }

    std::vector<int64_t> tensor_dims(OrtValue* val) {
        OrtTensorTypeAndShapeInfo* info = nullptr;
        api->GetTensorTypeAndShape(val, &info);
        size_t nd = 0;
        api->GetDimensionsCount(info, &nd);
        std::vector<int64_t> dims(nd, 0);
        api->GetDimensions(info, dims.data(), nd);
        api->ReleaseTensorTypeAndShapeInfo(info);
        return dims;
    }

    int finish_embed(OrtValue* out_val, bool mean_pool, float* out_vec, int max_dims,
                     char* err_buf, int err_cap, const char* label) {
        auto dims = tensor_dims(out_val);
        int hidden = dims.empty() ? 0 : static_cast<int>(dims.back());
        if (hidden <= 0 || hidden > max_dims) {
            api->ReleaseValue(out_val);
            write_err(err_buf, err_cap, std::string("unexpected ") + label + " output dimensions");
            return -1;
        }
        float* raw = nullptr;
        api->GetTensorMutableData(out_val, reinterpret_cast<void**>(&raw));
        if (mean_pool && dims.size() == 3) {
            int64_t tokens = dims[1];
            std::memset(out_vec, 0, static_cast<size_t>(hidden) * sizeof(float));
            for (int64_t t = 0; t < tokens; ++t) {
                const float* row = raw + t * hidden;
                int d = 0;
#ifdef __AVX2__
                for (; d + 8 <= hidden; d += 8) {
                    _mm256_storeu_ps(out_vec + d, _mm256_add_ps(_mm256_loadu_ps(out_vec + d), _mm256_loadu_ps(row + d)));
                }
#endif
                for (; d < hidden; ++d) out_vec[d] += row[d];
            }
            float inv = 1.0f / static_cast<float>(std::max<int64_t>(1, tokens));
            int d = 0;
#ifdef __AVX2__
            __m256 vinv = _mm256_set1_ps(inv);
            for (; d + 8 <= hidden; d += 8) {
                _mm256_storeu_ps(out_vec + d, _mm256_mul_ps(_mm256_loadu_ps(out_vec + d), vinv));
            }
#endif
            for (; d < hidden; ++d) out_vec[d] *= inv;
        } else {
            std::memcpy(out_vec, raw, static_cast<size_t>(hidden) * sizeof(float));
        }
        api->ReleaseValue(out_val);
        l2_normalize_ptr(out_vec, hidden);
        return hidden;
    }

    fs::path resolve_dir(const fs::path& p) const { return p.is_absolute() ? p : (models_dir / p); }
    int force_unload_slot(OrtSessionSlot& s) { if (!s.loaded()) return 0; s.release(api); return 1; }
};

extern "C" {

DsearchMlCtx* dsearch_ml_new(const char* models_dir, const char* ocr_printed_dir,
                             const char* ocr_handwriting_dir, int threads) {
    auto* ctx = new DsearchMlCtx();
    ctx->models_dir = models_dir ? models_dir : "";
    ctx->ocr_printed_dir = ocr_printed_dir ? ocr_printed_dir : "ppocr";
    ctx->ocr_handwriting_dir = ocr_handwriting_dir ? ocr_handwriting_dir : "ppocr-handwriting";
    ctx->threads = std::max(1, threads);
    return ctx;
}

void dsearch_ml_free(DsearchMlCtx* ctx) {
    if (!ctx) return;
    {
        std::scoped_lock lock(ctx->mu, ctx->text_mu, ctx->clip_mu);
        for (auto* s : {&ctx->minilm, &ctx->clip_text, &ctx->clip_image,
                        &ctx->ocr_printed_det, &ctx->ocr_printed_rec, &ctx->ocr_hw_det, &ctx->ocr_hw_rec,
                        &ctx->caption_enc, &ctx->caption_dec}) {
            s->release(ctx->api);
        }
        ctx->clear_img_cache();
        ctx->text_qcache.clear();
        ctx->clip_qcache.clear();
        if (ctx->mem_info && ctx->api) ctx->api->ReleaseMemoryInfo(ctx->mem_info);
        if (ctx->env && ctx->api) ctx->api->ReleaseEnv(ctx->env);
        if (ctx->dl_handle) dlclose(ctx->dl_handle);
    }
    delete ctx;
}

int dsearch_ml_embed_text(DsearchMlCtx* ctx, const char* text, float* out_vec, int max_dims,
                          char* err_buf, int err_cap) {
    if (!ctx || !text || !out_vec || max_dims <= 0) { write_err(err_buf, err_cap, "invalid arguments"); return -1; }
    std::lock_guard<std::mutex> lock(ctx->text_mu);
    for (const auto& e : ctx->text_qcache) {
        if (e.key == text && static_cast<int>(e.vec.size()) <= max_dims) {
            std::memcpy(out_vec, e.vec.data(), e.vec.size() * sizeof(float));
            return static_cast<int>(e.vec.size());
        }
    }
    std::string err;
    if (!ctx->minilm.loaded()) {
        std::lock_guard<std::mutex> init_lock(ctx->mu);
        if (!ctx->ensure_text_model(ctx->minilm, "text-minilm", "model_quantized.onnx", "model.onnx", "MiniLM", err)) {
            write_err(err_buf, err_cap, err);
            return -1;
        }
    }
    auto ids = tokenize_wordpiece(text, ctx->minilm.vocab, 256);
    std::vector<int64_t> mask(ids.size(), 1), ttype(ids.size(), 0);
    int64_t shape[2] = {1, static_cast<int64_t>(ids.size())};
    OrtValue *t_ids = nullptr, *t_mask = nullptr, *t_type = nullptr;
    ctx->api->CreateTensorWithDataAsOrtValue(ctx->mem_info, ids.data(), ids.size() * 8, shape, 2, ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, &t_ids);
    ctx->api->CreateTensorWithDataAsOrtValue(ctx->mem_info, mask.data(), mask.size() * 8, shape, 2, ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, &t_mask);
    ctx->api->CreateTensorWithDataAsOrtValue(ctx->mem_info, ttype.data(), ttype.size() * 8, shape, 2, ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, &t_type);

    std::vector<const char*> in_names;
    std::vector<const OrtValue*> in_vals;
    for (const auto& name : ctx->minilm.input_names) {
        in_names.push_back(name.c_str());
        in_vals.push_back(name == "input_ids" ? t_ids : (name == "attention_mask" ? t_mask : t_type));
    }
    const char* out_name = ctx->minilm.output_names.empty() ? "last_hidden_state" : ctx->minilm.output_names[0].c_str();
    OrtValue* out_val = nullptr;
    OrtStatus* st = ctx->api->Run(ctx->minilm.session, nullptr, in_names.data(), in_vals.data(), in_vals.size(), &out_name, 1, &out_val);
    ctx->api->ReleaseValue(t_ids); ctx->api->ReleaseValue(t_mask); ctx->api->ReleaseValue(t_type);
    if (!ctx->check_status(st, err)) { write_err(err_buf, err_cap, err); return -1; }
    int dims = ctx->finish_embed(out_val, true, out_vec, max_dims, err_buf, err_cap, "MiniLM");
    if (dims > 0 && std::strlen(text) <= 256) {
        if (ctx->text_qcache.size() < 64) {
            ctx->text_qcache.push_back({text, std::vector<float>(out_vec, out_vec + dims)});
        } else {
            ctx->text_qcache[ctx->text_qcache_next] = {text, std::vector<float>(out_vec, out_vec + dims)};
            ctx->text_qcache_next = (ctx->text_qcache_next + 1) & 63;
        }
    }
    return dims;
}

// Batched MiniLM embedding (GEMM across up to 8 chunks per Ort::Run -> 2-3x faster doc indexing!).
int dsearch_ml_embed_text_batch(DsearchMlCtx* ctx, const char** texts, int count, float* out_vecs,
                                int max_dims, char* err_buf, int err_cap) {
    if (!ctx || !texts || count <= 0 || !out_vecs || max_dims <= 0) {
        write_err(err_buf, err_cap, "invalid batch arguments");
        return -1;
    }
    std::lock_guard<std::mutex> lock(ctx->text_mu);
    std::string err;
    if (!ctx->minilm.loaded()) {
        std::lock_guard<std::mutex> init_lock(ctx->mu);
        if (!ctx->ensure_text_model(ctx->minilm, "text-minilm", "model_quantized.onnx", "model.onnx", "MiniLM", err)) {
            write_err(err_buf, err_cap, err);
            return -1;
        }
    }

    int hidden_out = -1;
    constexpr int kBatch = 8;
    for (int base = 0; base < count; base += kBatch) {
        int bsz = std::min(kBatch, count - base);
        std::vector<std::vector<int64_t>> tok_rows(bsz);
        size_t max_len = 1;
        for (int b = 0; b < bsz; ++b) {
            tok_rows[b] = tokenize_wordpiece(texts[base + b] ? texts[base + b] : "", ctx->minilm.vocab, 256);
            if (tok_rows[b].size() > max_len) max_len = tok_rows[b].size();
        }
        std::vector<int64_t> ids(static_cast<size_t>(bsz) * max_len, 0);
        std::vector<int64_t> mask(static_cast<size_t>(bsz) * max_len, 0);
        std::vector<int64_t> ttype(static_cast<size_t>(bsz) * max_len, 0);
        for (int b = 0; b < bsz; ++b) {
            const auto& r = tok_rows[b];
            for (size_t t = 0; t < r.size(); ++t) {
                ids[static_cast<size_t>(b) * max_len + t] = r[t];
                mask[static_cast<size_t>(b) * max_len + t] = 1;
            }
        }
        int64_t shape[2] = {static_cast<int64_t>(bsz), static_cast<int64_t>(max_len)};
        OrtValue *t_ids = nullptr, *t_mask = nullptr, *t_type = nullptr;
        ctx->api->CreateTensorWithDataAsOrtValue(ctx->mem_info, ids.data(), ids.size() * 8, shape, 2, ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, &t_ids);
        ctx->api->CreateTensorWithDataAsOrtValue(ctx->mem_info, mask.data(), mask.size() * 8, shape, 2, ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, &t_mask);
        ctx->api->CreateTensorWithDataAsOrtValue(ctx->mem_info, ttype.data(), ttype.size() * 8, shape, 2, ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, &t_type);

        std::vector<const char*> in_names;
        std::vector<const OrtValue*> in_vals;
        for (const auto& name : ctx->minilm.input_names) {
            in_names.push_back(name.c_str());
            in_vals.push_back(name == "input_ids" ? t_ids : (name == "attention_mask" ? t_mask : t_type));
        }
        const char* out_name = ctx->minilm.output_names.empty() ? "last_hidden_state" : ctx->minilm.output_names[0].c_str();
        OrtValue* out_val = nullptr;
        OrtStatus* st = ctx->api->Run(ctx->minilm.session, nullptr, in_names.data(), in_vals.data(), in_vals.size(), &out_name, 1, &out_val);
        ctx->api->ReleaseValue(t_ids); ctx->api->ReleaseValue(t_mask); ctx->api->ReleaseValue(t_type);
        if (!ctx->check_status(st, err)) { write_err(err_buf, err_cap, err); return -1; }

        auto dims = ctx->tensor_dims(out_val);
        int hidden = dims.empty() ? 0 : static_cast<int>(dims.back());
        if (hidden <= 0 || hidden > max_dims) {
            ctx->api->ReleaseValue(out_val);
            write_err(err_buf, err_cap, "unexpected MiniLM batch output dimensions");
            return -1;
        }
        hidden_out = hidden;
        float* raw = nullptr;
        ctx->api->GetTensorMutableData(out_val, reinterpret_cast<void**>(&raw));
        for (int b = 0; b < bsz; ++b) {
            float* dst = out_vecs + static_cast<size_t>(base + b) * static_cast<size_t>(max_dims);
            if (dims.size() == 3) {
                size_t valid_toks = std::max<size_t>(1, tok_rows[b].size());
                const float* batch_base = raw + (static_cast<size_t>(b) * max_len) * static_cast<size_t>(hidden);
                std::memset(dst, 0, static_cast<size_t>(hidden) * sizeof(float));
                for (size_t t = 0; t < valid_toks; ++t) {
                    const float* row = batch_base + t * static_cast<size_t>(hidden);
                    int d = 0;
#ifdef __AVX2__
                    for (; d + 8 <= hidden; d += 8) {
                        _mm256_storeu_ps(dst + d, _mm256_add_ps(_mm256_loadu_ps(dst + d), _mm256_loadu_ps(row + d)));
                    }
#endif
                    for (; d < hidden; ++d) dst[d] += row[d];
                }
                float inv = 1.0f / static_cast<float>(valid_toks);
                int d = 0;
#ifdef __AVX2__
                __m256 vinv = _mm256_set1_ps(inv);
                for (; d + 8 <= hidden; d += 8) {
                    _mm256_storeu_ps(dst + d, _mm256_mul_ps(_mm256_loadu_ps(dst + d), vinv));
                }
#endif
                for (; d < hidden; ++d) dst[d] *= inv;
            } else {
                std::memcpy(dst, raw + static_cast<size_t>(b) * static_cast<size_t>(hidden),
                            static_cast<size_t>(hidden) * sizeof(float));
            }
            l2_normalize_ptr(dst, hidden);
        }
        ctx->api->ReleaseValue(out_val);
    }
    return hidden_out;
}

int dsearch_ml_embed_clip_text(DsearchMlCtx* ctx, const char* text, float* out_vec, int max_dims,
                               char* err_buf, int err_cap) {
    if (!ctx || !text || !out_vec || max_dims <= 0) { write_err(err_buf, err_cap, "invalid arguments"); return -1; }
    std::lock_guard<std::mutex> lock(ctx->clip_mu);
    for (const auto& e : ctx->clip_qcache) {
        if (e.key == text && static_cast<int>(e.vec.size()) <= max_dims) {
            std::memcpy(out_vec, e.vec.data(), e.vec.size() * sizeof(float));
            return static_cast<int>(e.vec.size());
        }
    }
    std::string err;
    if (!ctx->clip_text.loaded()) {
        std::lock_guard<std::mutex> init_lock(ctx->mu);
        if (!ctx->ensure_text_model(ctx->clip_text, "clip-vit-b32-text", "model.onnx", nullptr, "CLIP text", err)) {
            write_err(err_buf, err_cap, err);
            return -1;
        }
    }
    auto ids = tokenize_clip(text, ctx->clip_text.vocab);
    std::vector<int64_t> mask(ids.size(), 1);
    int64_t shape[2] = {1, static_cast<int64_t>(ids.size())};
    OrtValue *t_ids = nullptr, *t_mask = nullptr;
    ctx->api->CreateTensorWithDataAsOrtValue(ctx->mem_info, ids.data(), ids.size() * 8, shape, 2, ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, &t_ids);
    ctx->api->CreateTensorWithDataAsOrtValue(ctx->mem_info, mask.data(), mask.size() * 8, shape, 2, ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, &t_mask);

    std::vector<const char*> in_names;
    std::vector<const OrtValue*> in_vals;
    for (const auto& name : ctx->clip_text.input_names) {
        in_names.push_back(name.c_str());
        in_vals.push_back(name == "attention_mask" ? t_mask : t_ids);
    }
    const char* out_name = ctx->clip_text.output_names.empty() ? "text_embeds" : ctx->clip_text.output_names[0].c_str();
    OrtValue* out_val = nullptr;
    OrtStatus* st = ctx->api->Run(ctx->clip_text.session, nullptr, in_names.data(), in_vals.data(), in_vals.size(), &out_name, 1, &out_val);
    ctx->api->ReleaseValue(t_ids); ctx->api->ReleaseValue(t_mask);
    if (!ctx->check_status(st, err)) { write_err(err_buf, err_cap, err); return -1; }
    int dims = ctx->finish_embed(out_val, false, out_vec, max_dims, err_buf, err_cap, "CLIP text");
    if (dims > 0 && std::strlen(text) <= 256) {
        if (ctx->clip_qcache.size() < 64) {
            ctx->clip_qcache.push_back({text, std::vector<float>(out_vec, out_vec + dims)});
        } else {
            ctx->clip_qcache[ctx->clip_qcache_next] = {text, std::vector<float>(out_vec, out_vec + dims)};
            ctx->clip_qcache_next = (ctx->clip_qcache_next + 1) & 63;
        }
    }
    return dims;
}

// Decode PNG/JPEG/BMP/GIF via stb_image, with dynamic libwebp fallback for .webp images.
static unsigned char* load_image_rgb(const char* path, int* w, int* h) {
    int ch = 0;
    unsigned char* img = stbi_load(path, w, h, &ch, 3);
    if (img && *w > 0 && *h > 0) return img;
    if (img) stbi_image_free(img);

    std::ifstream f(path, std::ios::binary | std::ios::ate);
    if (!f) return nullptr;
    std::streamsize sz = f.tellg();
    if (sz < 12 || sz > 64 * 1024 * 1024) return nullptr;
    std::vector<uint8_t> raw(static_cast<size_t>(sz));
    f.seekg(0);
    if (!f.read(reinterpret_cast<char*>(raw.data()), sz)) return nullptr;
    if (!(raw[0] == 'R' && raw[1] == 'I' && raw[2] == 'F' && raw[3] == 'F'
          && raw[8] == 'W' && raw[9] == 'E' && raw[10] == 'B' && raw[11] == 'P')) {
        return nullptr;
    }

    using DecodeFn = uint8_t* (*)(const uint8_t*, size_t, int*, int*);
    using FreeFn = void (*)(void*);
    static DecodeFn webp_decode = nullptr;
    static FreeFn webp_free = nullptr;
    static bool webp_probed = false;
    if (!webp_probed) {
        webp_probed = true;
        const char* libs[] = {"libwebp.so.7", "libwebp.so", "libwebpdecoder.so.3", "libwebpdecoder.so"};
        for (const char* name : libs) {
            void* handle = dlopen(name, RTLD_LAZY | RTLD_LOCAL);
            if (!handle) continue;
            auto d = reinterpret_cast<DecodeFn>(dlsym(handle, "WebPDecodeRGB"));
            auto fr = reinterpret_cast<FreeFn>(dlsym(handle, "WebPFree"));
            if (d) {
                webp_decode = d;
                webp_free = fr;
                break;
            }
            dlclose(handle);
        }
    }
    if (!webp_decode) return nullptr;
    int ww = 0, hh = 0;
    uint8_t* decoded = webp_decode(raw.data(), raw.size(), &ww, &hh);
    if (!decoded || ww <= 0 || hh <= 0) {
        if (decoded) { if (webp_free) webp_free(decoded); else std::free(decoded); }
        return nullptr;
    }
    size_t nbytes = static_cast<size_t>(ww) * static_cast<size_t>(hh) * 3;
    unsigned char* out = static_cast<unsigned char*>(std::malloc(nbytes));
    if (out) {
        std::memcpy(out, decoded, nbytes);
        *w = ww;
        *h = hh;
    }
    if (webp_free) webp_free(decoded);
    else std::free(decoded);
    return out;
}

// Caller must hold ctx->mu. Returns cached RGB buffer owned by ctx (do NOT free).
static const unsigned char* get_cached_image_rgb(DsearchMlCtx* ctx, const char* path, int* w, int* h) {
    if (ctx->cached_img_rgb && ctx->cached_img_path == path) {
        *w = ctx->cached_img_w;
        *h = ctx->cached_img_h;
        return ctx->cached_img_rgb;
    }
    ctx->clear_img_cache();
    int ww = 0, hh = 0;
    unsigned char* img = load_image_rgb(path, &ww, &hh);
    if (!img || ww <= 0 || hh <= 0) {
        if (img) std::free(img);
        return nullptr;
    }
    ctx->cached_img_path = path;
    ctx->cached_img_w = ww;
    ctx->cached_img_h = hh;
    ctx->cached_img_rgb = img;
    *w = ww;
    *h = hh;
    return img;
}

int dsearch_ml_embed_clip_image(DsearchMlCtx* ctx, const char* image_path, float* out_vec, int max_dims,
                                char* err_buf, int err_cap) {
    if (!ctx || !image_path || !out_vec || max_dims <= 0) { write_err(err_buf, err_cap, "invalid arguments"); return -1; }
    std::lock_guard<std::mutex> lock(ctx->mu);
    std::string err;
    if (!ctx->clip_image.loaded()) {
        fs::path root = ctx->models_dir / "embeddings" / "fastembed" / "clip-vit-b32-image";
        std::string model = find_file_recursive(root, "model.onnx");
        if (model.empty()) { write_err(err_buf, err_cap, "CLIP vision model not found in " + root.string()); return -1; }
        if (!ctx->load_session(model, ctx->clip_image, err)) { write_err(err_buf, err_cap, "CLIP vision init: " + err); return -1; }
    }
    int w = 0, h = 0;
    const unsigned char* img = get_cached_image_rgb(ctx, image_path, &w, &h);
    if (!img || w <= 0 || h <= 0) { write_err(err_buf, err_cap, "failed to decode image"); return -1; }

    constexpr int S = 224;
    constexpr float inv_s0 = 1.0f / (255.0f * 0.26862954f), bias0 = -0.48145466f / 0.26862954f;
    constexpr float inv_s1 = 1.0f / (255.0f * 0.26130258f), bias1 = -0.45782750f / 0.26130258f;
    constexpr float inv_s2 = 1.0f / (255.0f * 0.27577711f), bias2 = -0.40821073f / 0.27577711f;
    const int side = std::min(w, h), ox = (w - side) / 2, oy = (h - side) / 2;
    const float scale = static_cast<float>(side) / static_cast<float>(S);
    int x0_lut[S], x1_lut[S];
    float wx_lut[S];
    for (int x = 0; x < S; ++x) {
        float sx = ox + (x + 0.5f) * scale - 0.5f;
        int x0 = std::clamp(static_cast<int>(std::floor(sx)), 0, w - 1);
        x0_lut[x] = x0 * 3;
        x1_lut[x] = std::clamp(x0 + 1, 0, w - 1) * 3;
        wx_lut[x] = sx - x0;
    }
    std::vector<float> tensor(3 * S * S);
    float* pR = tensor.data();
    float* pG = pR + S * S;
    float* pB = pG + S * S;
    for (int y = 0; y < S; ++y) {
        float sy = oy + (y + 0.5f) * scale - 0.5f;
        int y0 = std::clamp(static_cast<int>(std::floor(sy)), 0, h - 1);
        int y1 = std::clamp(y0 + 1, 0, h - 1);
        float wy = sy - y0, wy0 = 1.0f - wy;
        const unsigned char* row0 = img + static_cast<size_t>(y0) * static_cast<size_t>(w) * 3;
        const unsigned char* row1 = img + static_cast<size_t>(y1) * static_cast<size_t>(w) * 3;
        int dst_row = y * S;
        for (int x = 0; x < S; ++x) {
            int ix0 = x0_lut[x], ix1 = x1_lut[x];
            float wx = wx_lut[x], wx0 = 1.0f - wx;
            const unsigned char *q00 = row0 + ix0, *q01 = row0 + ix1;
            const unsigned char *q10 = row1 + ix0, *q11 = row1 + ix1;
            float r = wy0 * (wx0 * q00[0] + wx * q01[0]) + wy * (wx0 * q10[0] + wx * q11[0]);
            float g = wy0 * (wx0 * q00[1] + wx * q01[1]) + wy * (wx0 * q10[1] + wx * q11[1]);
            float b = wy0 * (wx0 * q00[2] + wx * q01[2]) + wy * (wx0 * q10[2] + wx * q11[2]);
            pR[dst_row + x] = r * inv_s0 + bias0;
            pG[dst_row + x] = g * inv_s1 + bias1;
            pB[dst_row + x] = b * inv_s2 + bias2;
        }
    }

    int64_t shape[4] = {1, 3, S, S};
    OrtValue* t_px = nullptr;
    ctx->api->CreateTensorWithDataAsOrtValue(ctx->mem_info, tensor.data(), tensor.size() * 4, shape, 4, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &t_px);
    const char* in_name = ctx->clip_image.input_names.empty() ? "pixel_values" : ctx->clip_image.input_names[0].c_str();
    const char* out_name = ctx->clip_image.output_names.empty() ? "image_embeds" : ctx->clip_image.output_names[0].c_str();
    OrtValue* out_val = nullptr;
    OrtStatus* st = ctx->api->Run(ctx->clip_image.session, nullptr, &in_name, &t_px, 1, &out_name, 1, &out_val);
    ctx->api->ReleaseValue(t_px);
    if (!ctx->check_status(st, err)) { write_err(err_buf, err_cap, err); return -1; }
    return ctx->finish_embed(out_val, false, out_vec, max_dims, err_buf, err_cap, "CLIP vision");
}

DsearchOcrResultC dsearch_ml_ocr_boxes(DsearchMlCtx* ctx, const char* image_path, int handwriting) {
    DsearchOcrResultC res{nullptr, 0, nullptr};
    if (!ctx || !image_path) { res.error = dup_cstr("invalid OCR arguments"); return res; }
    std::lock_guard<std::mutex> lock(ctx->mu);

    fs::path hw_base = ctx->resolve_dir(ctx->ocr_handwriting_dir);
    fs::path pr_base = ctx->resolve_dir(ctx->ocr_printed_dir);
    bool use_hw = (handwriting != 0) && fs::is_regular_file(hw_base / "rec" / "inference.onnx");
    fs::path det_dir = (use_hw && fs::is_regular_file(hw_base / "det" / "inference.onnx")) ? (hw_base / "det") : (pr_base / "det");
    fs::path rec_dir = use_hw ? (hw_base / "rec") : (pr_base / "rec");
    OrtSessionSlot& det_slot = use_hw ? ctx->ocr_hw_det : ctx->ocr_printed_det;
    OrtSessionSlot& rec_slot = use_hw ? ctx->ocr_hw_rec : ctx->ocr_printed_rec;

    std::string err;
    if (!det_slot.loaded() && !ctx->load_session((det_dir / "inference.onnx").string(), det_slot, err, true)) {
        res.error = dup_cstr("PP-OCR det init: " + err);
        return res;
    }
    if (!rec_slot.loaded()) {
        if (!ctx->load_session((rec_dir / "inference.onnx").string(), rec_slot, err, true)) {
            res.error = dup_cstr("PP-OCR rec init: " + err);
            return res;
        }
        if (!load_ppocr_dict(rec_dir / "inference.yml", rec_slot.ocr_dict)) {
            rec_slot.release(ctx->api);
            res.error = dup_cstr("failed to parse PP-OCR rec/inference.yml dictionary");
            return res;
        }
    }

    int orig_w = 0, orig_h = 0;
    const unsigned char* cached_img = get_cached_image_rgb(ctx, image_path, &orig_w, &orig_h);
    if (!cached_img || orig_w <= 0 || orig_h <= 0) { res.error = dup_cstr("failed to decode image for OCR"); return res; }

    std::vector<unsigned char> hw_copy;
    const unsigned char* img = cached_img;
    // Handwriting preprocessing: auto-invert dark-mode note canvases and boost faint stylus contrast.
    if (handwriting != 0) {
        const size_t npix = static_cast<size_t>(orig_w) * static_cast<size_t>(orig_h);
        hw_copy.assign(cached_img, cached_img + npix * 3);
        uint64_t lum_sum = 0;
        for (size_t i = 0; i < npix; ++i) {
            lum_sum += (hw_copy[i * 3] * 299u + hw_copy[i * 3 + 1] * 587u + hw_copy[i * 3 + 2] * 114u) / 1000u;
        }
        const bool dark_bg = npix > 0 && (lum_sum / npix) < 128u;
        for (size_t i = 0; i < npix * 3; ++i) {
            int v = dark_bg ? (255 - static_cast<int>(hw_copy[i])) : static_cast<int>(hw_copy[i]);
            v = v >= 232 ? 255 : std::clamp((v * 230) / 232, 0, 255);
            hw_copy[i] = static_cast<unsigned char>(v);
        }
        img = hw_copy.data();
    }

    auto bilinear_rgb = [&](float sx, float sy, int c) -> float {
        int x0 = std::clamp(static_cast<int>(std::floor(sx)), 0, orig_w - 1);
        int y0 = std::clamp(static_cast<int>(std::floor(sy)), 0, orig_h - 1);
        int x1 = std::min(x0 + 1, orig_w - 1), y1 = std::min(y0 + 1, orig_h - 1);
        float wx = sx - x0, wy = sy - y0;
        float p00 = img[(y0 * orig_w + x0) * 3 + c], p01 = img[(y0 * orig_w + x1) * 3 + c];
        float p10 = img[(y1 * orig_w + x0) * 3 + c], p11 = img[(y1 * orig_w + x1) * 3 + c];
        return ((1 - wy) * ((1 - wx) * p00 + wx * p01) + wy * ((1 - wx) * p10 + wx * p11)) / 255.0f;
    };

    float ratio = std::max(orig_w, orig_h) > 960 ? (960.0f / static_cast<float>(std::max(orig_w, orig_h))) : 1.0f;
    int rw = std::max(32, (static_cast<int>(orig_w * ratio) + 16) / 32 * 32);
    int rh = std::max(32, (static_cast<int>(orig_h * ratio) + 16) / 32 * 32);
    constexpr float inv_s0 = 1.0f / (255.0f * 0.229f), bias0 = -0.485f / 0.229f;
    constexpr float inv_s1 = 1.0f / (255.0f * 0.224f), bias1 = -0.456f / 0.224f;
    constexpr float inv_s2 = 1.0f / (255.0f * 0.225f), bias2 = -0.406f / 0.225f;
    std::vector<int> x0_lut(rw), x1_lut(rw);
    std::vector<float> wx_lut(rw);
    const float xscale = static_cast<float>(orig_w) / static_cast<float>(rw);
    const float yscale = static_cast<float>(orig_h) / static_cast<float>(rh);
    for (int x = 0; x < rw; ++x) {
        float sx = (x + 0.5f) * xscale - 0.5f;
        int x0 = std::clamp(static_cast<int>(std::floor(sx)), 0, orig_w - 1);
        x0_lut[x] = x0 * 3;
        x1_lut[x] = std::min(x0 + 1, orig_w - 1) * 3;
        wx_lut[x] = sx - x0;
    }
    std::vector<float> det_in(3 * rh * rw);
    float* pR = det_in.data();
    float* pG = pR + rh * rw;
    float* pB = pG + rh * rw;
    for (int y = 0; y < rh; ++y) {
        float sy = (y + 0.5f) * yscale - 0.5f;
        int y0 = std::clamp(static_cast<int>(std::floor(sy)), 0, orig_h - 1);
        int y1 = std::min(y0 + 1, orig_h - 1);
        float wy = sy - y0, wy0 = 1.0f - wy;
        const unsigned char* row0 = img + static_cast<size_t>(y0) * static_cast<size_t>(orig_w) * 3;
        const unsigned char* row1 = img + static_cast<size_t>(y1) * static_cast<size_t>(orig_w) * 3;
        int dst_row = y * rw;
        for (int x = 0; x < rw; ++x) {
            int ix0 = x0_lut[x], ix1 = x1_lut[x];
            float wx = wx_lut[x], wx0 = 1.0f - wx;
            const unsigned char *q00 = row0 + ix0, *q01 = row0 + ix1;
            const unsigned char *q10 = row1 + ix0, *q11 = row1 + ix1;
            float r = wy0 * (wx0 * q00[0] + wx * q01[0]) + wy * (wx0 * q10[0] + wx * q11[0]);
            float g = wy0 * (wx0 * q00[1] + wx * q01[1]) + wy * (wx0 * q10[1] + wx * q11[1]);
            float b = wy0 * (wx0 * q00[2] + wx * q01[2]) + wy * (wx0 * q10[2] + wx * q11[2]);
            pR[dst_row + x] = r * inv_s0 + bias0;
            pG[dst_row + x] = g * inv_s1 + bias1;
            pB[dst_row + x] = b * inv_s2 + bias2;
        }
    }

    int64_t det_shape[4] = {1, 3, rh, rw};
    OrtValue *t_det = nullptr, *det_out = nullptr;
    ctx->api->CreateTensorWithDataAsOrtValue(ctx->mem_info, det_in.data(), det_in.size() * 4, det_shape, 4, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &t_det);
    const char *det_in_n = det_slot.input_names[0].c_str(), *det_out_n = det_slot.output_names[0].c_str();
    OrtStatus* st = ctx->api->Run(det_slot.session, nullptr, &det_in_n, &t_det, 1, &det_out_n, 1, &det_out);
    ctx->api->ReleaseValue(t_det);
    if (!ctx->check_status(st, err)) { res.error = dup_cstr(err); return res; }

    float* prob = nullptr;
    ctx->api->GetTensorMutableData(det_out, reinterpret_cast<void**>(&prob));
    std::vector<uint8_t> visited(rh * rw, 0);
    struct BBox { int x0, y0, x1, y1; };
    std::vector<BBox> boxes;
    const int dx[4] = {1, -1, 0, 0}, dy[4] = {0, 0, 1, -1};
    const float det_thresh = (handwriting != 0) ? 0.22f : 0.30f;
    for (int y = 0; y < rh; ++y) {
        for (int x = 0; x < rw; ++x) {
            if (visited[y * rw + x] || prob[y * rw + x] < det_thresh) continue;
            std::queue<std::pair<int, int>> q;
            q.push({x, y}); visited[y * rw + x] = 1;
            int bx0 = x, by0 = y, bx1 = x, by1 = y, area = 0;
            while (!q.empty()) {
                auto [cx, cy] = q.front(); q.pop(); ++area;
                bx0 = std::min(bx0, cx); by0 = std::min(by0, cy);
                bx1 = std::max(bx1, cx); by1 = std::max(by1, cy);
                for (int k = 0; k < 4; ++k) {
                    int nx = cx + dx[k], ny = cy + dy[k];
                    if (nx >= 0 && nx < rw && ny >= 0 && ny < rh && !visited[ny * rw + nx] && prob[ny * rw + nx] >= det_thresh) {
                        visited[ny * rw + nx] = 1; q.push({nx, ny});
                    }
                }
            }
            if (area >= 12 && (bx1 - bx0) >= 6 && (by1 - by0) >= 4) {
                int pad = std::max(2, (by1 - by0) / 3);
                int ox0 = std::clamp((bx0 - pad) * orig_w / rw, 0, orig_w - 1);
                int oy0 = std::clamp((by0 - pad) * orig_h / rh, 0, orig_h - 1);
                int ox1 = std::clamp((bx1 + pad) * orig_w / rw, 0, orig_w);
                int oy1 = std::clamp((by1 + pad) * orig_h / rh, 0, orig_h);
                if (ox1 > ox0 + 4 && oy1 > oy0 + 4) boxes.push_back({ox0, oy0, ox1, oy1});
            }
        }
    }
    ctx->api->ReleaseValue(det_out);

    std::vector<DsearchOcrBoxC> out_boxes;
    const char *rec_in_n = rec_slot.input_names[0].c_str(), *rec_out_n = rec_slot.output_names[0].c_str();
    for (const auto& b : boxes) {
        int bw = b.x1 - b.x0, bh = b.y1 - b.y0;
        constexpr int rec_h = 48;
        int rec_w = std::clamp(static_cast<int>(std::ceil(rec_h * (static_cast<float>(bw) / bh))), 16, 1024);
        std::vector<float> rec_in(3 * rec_h * rec_w, 0.0f);
        for (int y = 0; y < rec_h; ++y) {
            float sy = b.y0 + (y + 0.5f) * bh / rec_h - 0.5f;
            for (int x = 0; x < rec_w; ++x) {
                float sx = b.x0 + (x + 0.5f) * bw / rec_w - 0.5f;
                for (int c = 0; c < 3; ++c)
                    rec_in[c * rec_h * rec_w + y * rec_w + x] = (bilinear_rgb(sx, sy, c) - 0.5f) / 0.5f;
            }
        }
        int64_t rshape[4] = {1, 3, rec_h, rec_w};
        OrtValue *t_rec = nullptr, *rec_out = nullptr;
        ctx->api->CreateTensorWithDataAsOrtValue(ctx->mem_info, rec_in.data(), rec_in.size() * 4, rshape, 4, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &t_rec);
        st = ctx->api->Run(rec_slot.session, nullptr, &rec_in_n, &t_rec, 1, &rec_out_n, 1, &rec_out);
        ctx->api->ReleaseValue(t_rec);
        if (st) { ctx->api->ReleaseStatus(st); continue; }

        auto rdims = ctx->tensor_dims(rec_out);
        float* logits = nullptr;
        ctx->api->GetTensorMutableData(rec_out, reinterpret_cast<void**>(&logits));
        if (rdims.size() == 3 && rdims[1] > 0 && rdims[2] > 1) {
            int64_t steps = rdims[1], classes = rdims[2], prev_idx = 0;
            std::string decoded;
            double conf_sum = 0.0;
            int conf_cnt = 0;
            for (int64_t t = 0; t < steps; ++t) {
                const float* row = logits + t * classes;
                int64_t best = argmax_f32(row, classes);
                if (best != 0 && best != prev_idx && static_cast<size_t>(best) < rec_slot.ocr_dict.size()) {
                    decoded += rec_slot.ocr_dict[best];
                    conf_sum += row[best];
                    ++conf_cnt;
                }
                prev_idx = best;
            }
            if (!decoded.empty()) {
                out_boxes.push_back({static_cast<double>(b.x0), static_cast<double>(b.y0),
                                     static_cast<double>(b.x1), static_cast<double>(b.y0),
                                     static_cast<double>(b.x1), static_cast<double>(b.y1),
                                     static_cast<double>(b.x0), static_cast<double>(b.y1),
                                     conf_cnt > 0 ? (conf_sum / conf_cnt) : 0.0, dup_cstr(decoded)});
            }
        }
        ctx->api->ReleaseValue(rec_out);
    }

    if (!out_boxes.empty()) {
        res.count = out_boxes.size();
        res.boxes = static_cast<DsearchOcrBoxC*>(std::malloc(res.count * sizeof(DsearchOcrBoxC)));
        std::memcpy(res.boxes, out_boxes.data(), res.count * sizeof(DsearchOcrBoxC));
    }
    return res;
}

void dsearch_ml_free_ocr_result(DsearchOcrResultC* res) {
    if (!res) return;
    if (res->boxes) {
        for (size_t i = 0; i < res->count; ++i) std::free(res->boxes[i].text);
        std::free(res->boxes);
        res->boxes = nullptr;
    }
    std::free(res->error);
    res->error = nullptr;
    res->count = 0;
}

int dsearch_ml_force_unload_embeddings(DsearchMlCtx* ctx) {
    if (!ctx) return 0;
    std::scoped_lock lock(ctx->mu, ctx->text_mu, ctx->clip_mu);
    ctx->text_qcache.clear();
    ctx->clip_qcache.clear();
    ctx->clear_img_cache();
    return ctx->force_unload_slot(ctx->minilm) + ctx->force_unload_slot(ctx->clip_text) +
           ctx->force_unload_slot(ctx->clip_image);
}

int dsearch_ml_force_unload_ocr(DsearchMlCtx* ctx) {
    if (!ctx) return 0;
    std::lock_guard<std::mutex> lock(ctx->mu);
    return ctx->force_unload_slot(ctx->ocr_printed_det) + ctx->force_unload_slot(ctx->ocr_printed_rec) +
           ctx->force_unload_slot(ctx->ocr_hw_det) + ctx->force_unload_slot(ctx->ocr_hw_rec);
}

int dsearch_ml_caption_image(DsearchMlCtx* ctx, const char* image_path, char* out_buf, int out_cap,
                             char* err_buf, int err_cap) {
    if (!ctx || !image_path || !out_buf || out_cap <= 1) {
        write_err(err_buf, err_cap, "invalid caption arguments");
        return -1;
    }
    out_buf[0] = '\0';
    std::lock_guard<std::mutex> lock(ctx->mu);
    fs::path cap_dir = ctx->models_dir / "caption";
    fs::path enc_path = fs::is_regular_file(cap_dir / "encoder_model_quantized.onnx")
                            ? (cap_dir / "encoder_model_quantized.onnx")
                            : (cap_dir / "encoder_model.onnx");
    fs::path dec_path = fs::is_regular_file(cap_dir / "decoder_model_quantized.onnx")
                            ? (cap_dir / "decoder_model_quantized.onnx")
                            : (cap_dir / "decoder_model.onnx");
    if (!fs::is_regular_file(enc_path) || !fs::is_regular_file(dec_path)) {
        write_err(err_buf, err_cap, "caption ONNX models not installed in models/caption/");
        return -1;
    }
    std::string err;
    if (!ctx->caption_enc.loaded() && !ctx->load_session(enc_path.string(), ctx->caption_enc, err, true)) {
        write_err(err_buf, err_cap, "caption encoder init: " + err);
        return -1;
    }
    if (!ctx->caption_dec.loaded() && !ctx->load_session(dec_path.string(), ctx->caption_dec, err, true)) {
        write_err(err_buf, err_cap, "caption decoder init: " + err);
        return -1;
    }
    if (ctx->caption_vocab.empty()) {
        std::ifstream vf(cap_dir / "vocab.txt");
        std::string content((std::istreambuf_iterator<char>(vf)), std::istreambuf_iterator<char>());
        size_t first_ws = content.find_first_not_of(" \t\r\n");
        if (first_ws != std::string::npos && content[first_ws] == '{') {
            // GPT-2 JSON vocab map: {"token": id, ...}
            std::vector<std::pair<int, std::string>> entries;
            entries.reserve(50260);
            int max_id = -1;
            size_t pos = first_ws + 1;
            const size_t n = content.size();
            while (pos < n) {
                size_t q1 = content.find('"', pos);
                if (q1 == std::string::npos) break;
                std::string tok;
                size_t p = q1 + 1;
                while (p < n && content[p] != '"') {
                    if (content[p] == '\\' && p + 1 < n) {
                        char esc = content[p + 1];
                        if (esc == 'n') tok.push_back('\n');
                        else if (esc == 't') tok.push_back('\t');
                        else if (esc == 'r') tok.push_back('\r');
                        else if (esc == 'u' && p + 5 < n) {
                            unsigned int cp = 0;
                            for (int k = 0; k < 4; ++k) {
                                char hc = content[p + 2 + k];
                                cp <<= 4;
                                if (hc >= '0' && hc <= '9') cp |= (hc - '0');
                                else if (hc >= 'a' && hc <= 'f') cp |= (hc - 'a' + 10);
                                else if (hc >= 'A' && hc <= 'F') cp |= (hc - 'A' + 10);
                            }
                            if (cp < 0x80) tok.push_back(static_cast<char>(cp));
                            else if (cp < 0x800) {
                                tok.push_back(static_cast<char>(0xC0 | (cp >> 6)));
                                tok.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
                            } else {
                                tok.push_back(static_cast<char>(0xE0 | (cp >> 12)));
                                tok.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
                                tok.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
                            }
                            p += 4;
                        } else tok.push_back(esc);
                        p += 2;
                    } else {
                        tok.push_back(content[p++]);
                    }
                }
                size_t colon = content.find(':', p);
                if (colon == std::string::npos) break;
                size_t d = colon + 1;
                while (d < n && (content[d] == ' ' || content[d] == '\t')) ++d;
                int id = 0;
                bool has_dig = false;
                while (d < n && content[d] >= '0' && content[d] <= '9') {
                    id = id * 10 + (content[d] - '0');
                    has_dig = true;
                    ++d;
                }
                if (has_dig) {
                    if (id > max_id) max_id = id;
                    entries.emplace_back(id, std::move(tok));
                }
                pos = d;
            }
            if (max_id >= 0 && max_id < 200000) {
                ctx->caption_vocab.assign(static_cast<size_t>(max_id) + 1, "");
                for (auto& kv : entries) ctx->caption_vocab[kv.first] = std::move(kv.second);
            }
        } else {
            std::istringstream iss(content);
            std::string line;
            while (std::getline(iss, line)) {
                if (!line.empty() && line.back() == '\r') line.pop_back();
                ctx->caption_vocab.push_back(line);
            }
        }
        if (ctx->caption_vocab.empty()) {
            write_err(err_buf, err_cap, "caption vocab.txt missing or empty");
            return -1;
        }
    }

    int w = 0, h = 0;
    const unsigned char* img = get_cached_image_rgb(ctx, image_path, &w, &h);
    if (!img || w <= 0 || h <= 0) {
        write_err(err_buf, err_cap, "failed to decode image for captioning");
        return -1;
    }
    constexpr int S = 224;
    constexpr float kScale = 2.0f / 255.0f;
    int sx_lut[S];
    for (int x = 0; x < S; ++x) sx_lut[x] = std::clamp((x * w) / S, 0, w - 1) * 3;
    std::vector<float> pix(3 * S * S);
    float* pR = pix.data();
    float* pG = pR + S * S;
    float* pB = pG + S * S;
    for (int y = 0; y < S; ++y) {
        int sy = std::clamp((y * h) / S, 0, h - 1);
        const unsigned char* row = img + static_cast<size_t>(sy) * static_cast<size_t>(w) * 3;
        int dst_row = y * S;
        for (int x = 0; x < S; ++x) {
            const unsigned char* p = row + sx_lut[x];
            pR[dst_row + x] = p[0] * kScale - 1.0f;
            pG[dst_row + x] = p[1] * kScale - 1.0f;
            pB[dst_row + x] = p[2] * kScale - 1.0f;
        }
    }

    int64_t pshape[4] = {1, 3, S, S};
    OrtValue *t_pix = nullptr, *enc_out = nullptr;
    ctx->api->CreateTensorWithDataAsOrtValue(ctx->mem_info, pix.data(), pix.size() * 4, pshape, 4,
                                             ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &t_pix);
    const char* ein = ctx->caption_enc.input_names[0].c_str();
    const char* eout = ctx->caption_enc.output_names[0].c_str();
    OrtStatus* st = ctx->api->Run(ctx->caption_enc.session, nullptr, &ein, &t_pix, 1, &eout, 1, &enc_out);
    ctx->api->ReleaseValue(t_pix);
    if (!ctx->check_status(st, err)) {
        write_err(err_buf, err_cap, "caption encoder run: " + err);
        return -1;
    }

    // Greedy autoregressive decode (supports ViT-GPT2 / GIT / BLIP ONNX decoder with input_ids + encoder_hidden_states).
    int64_t bos_id = ctx->caption_vocab.size() > 50256 ? 50256 : 101;
    int64_t eos_id = ctx->caption_vocab.size() > 50256 ? 50256 : 102;
    std::vector<int64_t> ids = {bos_id};
    std::string caption;
    for (int step = 0; step < 24; ++step) {
        int64_t ishape[2] = {1, static_cast<int64_t>(ids.size())};
        OrtValue *t_ids = nullptr, *dec_out = nullptr;
        ctx->api->CreateTensorWithDataAsOrtValue(ctx->mem_info, ids.data(), ids.size() * 8, ishape, 2,
                                                 ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, &t_ids);
        std::vector<const char*> din;
        std::vector<OrtValue*> dvals;
        for (const auto& nm : ctx->caption_dec.input_names) {
            din.push_back(nm.c_str());
            if (nm.find("encoder") != std::string::npos) dvals.push_back(enc_out);
            else dvals.push_back(t_ids);
        }
        const char* dout = ctx->caption_dec.output_names[0].c_str();
        st = ctx->api->Run(ctx->caption_dec.session, nullptr, din.data(), dvals.data(), din.size(), &dout, 1, &dec_out);
        ctx->api->ReleaseValue(t_ids);
        if (!ctx->check_status(st, err)) break;
        auto dims = ctx->tensor_dims(dec_out);
        float* logits = nullptr;
        ctx->api->GetTensorMutableData(dec_out, reinterpret_cast<void**>(&logits));
        int64_t next_id = eos_id;
        if (dims.size() == 3 && dims[1] > 0 && dims[2] > 0) {
            const float* last = logits + (dims[1] - 1) * dims[2];
            next_id = argmax_f32(last, dims[2]);
        }
        ctx->api->ReleaseValue(dec_out);
        if (next_id == eos_id || (ids.size() > 1 && next_id == ids.back())) break;
        ids.push_back(next_id);
        if (next_id >= 0 && static_cast<size_t>(next_id) < ctx->caption_vocab.size()) {
            std::string tok = ctx->caption_vocab[next_id];
            if (tok.rfind("##", 0) == 0) caption += tok.substr(2);
            else if (tok.rfind("\xC4\xA0", 0) == 0) { if (!caption.empty()) caption += ' '; caption += tok.substr(2); }
            else { if (!caption.empty() && tok[0] != '.' && tok[0] != ',') caption += ' '; caption += tok; }
        }
    }
    ctx->api->ReleaseValue(enc_out);
    int written = std::min(static_cast<int>(caption.size()), out_cap - 1);
    std::memcpy(out_buf, caption.data(), written);
    out_buf[written] = '\0';
    return written;
}

int dsearch_ml_force_unload_all(DsearchMlCtx* ctx) {
    int n = dsearch_ml_force_unload_embeddings(ctx) + dsearch_ml_force_unload_ocr(ctx);
    if (ctx) {
        std::lock_guard<std::mutex> lock(ctx->mu);
        n += ctx->force_unload_slot(ctx->caption_enc) + ctx->force_unload_slot(ctx->caption_dec);
    }
    return n;
}

} // extern "C"
