#include "ml_ffi.h"
#include "ort_min_api.h"

#define STB_IMAGE_IMPLEMENTATION
#define STBI_NO_SIMD
#include <stb_image.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstring>
#include <dlfcn.h>
#include <filesystem>
#include <fstream>
#include <mutex>
#include <queue>
#include <sstream>
#include <string>
#include <unordered_map>
#include <vector>

namespace fs = std::filesystem;
using Clock = std::chrono::steady_clock;

namespace {

void write_err(char* buf, int cap, const std::string& msg) {
    if (!buf || cap <= 0) return;
    size_t n = std::min<size_t>(msg.size(), static_cast<size_t>(cap - 1));
    std::memcpy(buf, msg.data(), n);
    buf[n] = '\0';
}

char* dup_cstr(const std::string& s) {
    char* p = static_cast<char*>(std::malloc(s.size() + 1));
    if (p) {
        std::memcpy(p, s.data(), s.size() + 1);
    }
    return p;
}

std::string find_file_recursive(const fs::path& root, const std::string& filename) {
    std::error_code ec;
    if (!fs::exists(root, ec)) return {};
    for (auto it = fs::recursive_directory_iterator(root, fs::directory_options::follow_directory_symlink, ec);
         !ec && it != fs::recursive_directory_iterator(); ++it) {
        if (it->is_regular_file(ec) && it->path().filename() == filename) {
            return it->path().string();
        }
    }
    return {};
}

// Parse JSON string literal starting at pos (which points to '"'), advancing pos past closing '"'.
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
                case '"': out.push_back('"'); break;
                case '\\': out.push_back('\\'); break;
                case '/': out.push_back('/'); break;
                case 'n': out.push_back('\n'); break;
                case 'r': out.push_back('\r'); break;
                case 't': out.push_back('\t'); break;
                case 'u': {
                    if (pos + 4 <= s.size()) {
                        unsigned int cp = std::strtoul(s.substr(pos, 4).c_str(), nullptr, 16);
                        pos += 4;
                        if (cp < 0x80) {
                            out.push_back(static_cast<char>(cp));
                        } else if (cp < 0x800) {
                            out.push_back(static_cast<char>(0xC0 | (cp >> 6)));
                            out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
                        } else {
                            out.push_back(static_cast<char>(0xE0 | (cp >> 12)));
                            out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
                            out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
                        }
                    }
                    break;
                }
                default: out.push_back(esc); break;
            }
        } else {
            out.push_back(c);
        }
    }
    return false;
}

// Extract `"vocab": { "token": id, ... }` from HuggingFace tokenizer.json.
bool load_vocab_from_tokenizer_json(const std::string& path, std::unordered_map<std::string, int64_t>& vocab) {
    std::ifstream f(path);
    if (!f) return false;
    std::ostringstream ss;
    ss << f.rdbuf();
    std::string data = ss.str();

    size_t vpos = data.find("\"vocab\"");
    if (vpos == std::string::npos) return false;
    size_t brace = data.find('{', vpos);
    if (brace == std::string::npos) return false;
    size_t pos = brace + 1;
    vocab.clear();
    vocab.reserve(50000);

    while (pos < data.size()) {
        while (pos < data.size() && (data[pos] == ' ' || data[pos] == '\n' || data[pos] == '\r' ||
                                     data[pos] == '\t' || data[pos] == ',')) {
            ++pos;
        }
        if (pos >= data.size() || data[pos] == '}') break;
        std::string tok;
        if (!parse_json_string(data, pos, tok)) break;
        while (pos < data.size() && data[pos] != ':') ++pos;
        if (pos < data.size()) ++pos;
        while (pos < data.size() && (data[pos] == ' ' || data[pos] == '\t')) ++pos;
        char* endp = nullptr;
        long long id = std::strtoll(data.c_str() + pos, &endp, 10);
        if (endp == data.c_str() + pos) break;
        pos = static_cast<size_t>(endp - data.c_str());
        vocab.emplace(std::move(tok), static_cast<int64_t>(id));
    }
    return !vocab.empty();
}

// WordPiece tokenizer for all-MiniLM-L6-v2.
std::vector<int64_t> tokenize_wordpiece(const std::string& text,
                                        const std::unordered_map<std::string, int64_t>& vocab,
                                        size_t max_len) {
    int64_t cls_id = vocab.count("[CLS]") ? vocab.at("[CLS]") : 101;
    int64_t sep_id = vocab.count("[SEP]") ? vocab.at("[SEP]") : 102;
    int64_t unk_id = vocab.count("[UNK]") ? vocab.at("[UNK]") : 100;

    std::vector<std::string> basic;
    std::string cur;
    for (unsigned char ch : text) {
        if (std::isspace(ch)) {
            if (!cur.empty()) {
                basic.push_back(cur);
                cur.clear();
            }
        } else if (std::ispunct(ch)) {
            if (!cur.empty()) {
                basic.push_back(cur);
                cur.clear();
            }
            basic.emplace_back(1, static_cast<char>(ch));
        } else {
            cur.push_back(static_cast<char>(std::tolower(ch)));
        }
    }
    if (!cur.empty()) basic.push_back(cur);

    std::vector<int64_t> ids;
    ids.reserve(std::min<size_t>(max_len, basic.size() * 2 + 2));
    ids.push_back(cls_id);

    for (const auto& word : basic) {
        if (ids.size() + 1 >= max_len) break;
        if (word.size() > 100) {
            ids.push_back(unk_id);
            continue;
        }
        size_t start = 0;
        std::vector<int64_t> sub_ids;
        bool bad = false;
        while (start < word.size()) {
            size_t end = word.size();
            int64_t found = -1;
            while (start < end) {
                std::string piece = (start > 0 ? "##" : "") + word.substr(start, end - start);
                auto it = vocab.find(piece);
                if (it != vocab.end()) {
                    found = it->second;
                    break;
                }
                --end;
            }
            if (found < 0) {
                bad = true;
                break;
            }
            sub_ids.push_back(found);
            start = end;
        }
        if (bad) {
            ids.push_back(unk_id);
        } else {
            for (int64_t sid : sub_ids) {
                if (ids.size() + 1 >= max_len) break;
                ids.push_back(sid);
            }
        }
    }
    ids.push_back(sep_id);
    return ids;
}

// Simplified CLIP tokenizer using tokenizer.json vocab with `</w>` word boundaries.
std::vector<int64_t> tokenize_clip(const std::string& text,
                                   const std::unordered_map<std::string, int64_t>& vocab) {
    int64_t sot = vocab.count("<|startoftext|>") ? vocab.at("<|startoftext|>") : 49406;
    int64_t eot = vocab.count("<|endoftext|>") ? vocab.at("<|endoftext|>") : 49407;
    std::vector<int64_t> ids;
    ids.reserve(77);
    ids.push_back(sot);

    std::string cur;
    auto flush_word = [&]() {
        if (cur.empty() || ids.size() >= 76) {
            cur.clear();
            return;
        }
        std::string w_end = cur + "</w>";
        auto it = vocab.find(w_end);
        if (it != vocab.end()) {
            ids.push_back(it->second);
            cur.clear();
            return;
        }
        size_t pos = 0;
        while (pos < cur.size() && ids.size() < 76) {
            size_t end = cur.size();
            int64_t found = -1;
            while (pos < end) {
                std::string sub = cur.substr(pos, end - pos);
                if (end == cur.size()) sub += "</w>";
                auto vit = vocab.find(sub);
                if (vit != vocab.end()) {
                    found = vit->second;
                    break;
                }
                --end;
            }
            if (found >= 0) {
                ids.push_back(found);
                pos = end;
            } else {
                ++pos;
            }
        }
        cur.clear();
    };

    for (unsigned char ch : text) {
        if (std::isspace(ch) || std::ispunct(ch)) {
            flush_word();
        } else {
            cur.push_back(static_cast<char>(std::tolower(ch)));
        }
    }
    flush_word();
    ids.push_back(eot);
    return ids;
}

void l2_normalize(std::vector<float>& v) {
    double sq = 0.0;
    for (float x : v) sq += static_cast<double>(x) * x;
    double n = std::sqrt(sq);
    if (n > 1e-12) {
        for (float& x : v) x = static_cast<float>(x / n);
    }
}

struct OrtSessionSlot {
    OrtSession* session = nullptr;
    std::vector<std::string> input_names;
    std::vector<std::string> output_names;
    std::unordered_map<std::string, int64_t> vocab;
    std::vector<std::string> ocr_dict;
    Clock::time_point last_used{};

    bool loaded() const { return session != nullptr; }
    void release(const OrtApi* api) {
        if (session && api) {
            api->ReleaseSession(session);
        }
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
        if (line.find("character_dict:") != std::string::npos) {
            in_dict = true;
            continue;
        }
        if (in_dict) {
            size_t first = line.find_first_not_of(" \t");
            if (first == std::string::npos) continue;
            if (line[first] != '-') {
                if (first == 0) break;
                continue;
            }
            std::string val = line.substr(first + 1);
            size_t vs = val.find_first_not_of(" \t");
            if (vs == std::string::npos) {
                dict.push_back(" ");
                continue;
            }
            val = val.substr(vs);
            while (!val.empty() && (val.back() == '\r' || val.back() == '\n')) val.pop_back();
            if (val.size() >= 2 && ((val.front() == '\'' && val.back() == '\'') ||
                                    (val.front() == '"' && val.back() == '"'))) {
                val = val.substr(1, val.size() - 2);
            }
            dict.push_back(val);
        }
    }
    dict.push_back(" ");
    return dict.size() > 2;
}

} // namespace

struct DsearchMlCtx {
    std::mutex mu;
    fs::path models_dir;
    fs::path ocr_printed_dir;
    fs::path ocr_handwriting_dir;
    int threads = 2;
    uint64_t idle_timeout_secs = 300;

    void* dl_handle = nullptr;
    const OrtApi* api = nullptr;
    OrtEnv* env = nullptr;
    OrtMemoryInfo* mem_info = nullptr;
    OrtAllocator* allocator = nullptr;

    OrtSessionSlot minilm;
    OrtSessionSlot clip_text;
    OrtSessionSlot clip_image;
    OrtSessionSlot ocr_printed_det;
    OrtSessionSlot ocr_printed_rec;
    OrtSessionSlot ocr_hw_det;
    OrtSessionSlot ocr_hw_rec;

    bool ensure_ort(std::string& err) {
        if (api && env) return true;
        const OrtApiBase* base = nullptr;
#ifdef DSEARCH_HAVE_ORT_STATIC
        base = OrtGetApiBase();
#else
        const char* candidates[] = {
            "libonnxruntime.so",
            "/usr/lib/libonnxruntime.so",
            "/usr/local/lib/libonnxruntime.so",
        };
        for (const char* lib : candidates) {
            dl_handle = dlopen(lib, RTLD_LAZY | RTLD_LOCAL);
            if (dl_handle) break;
        }
        if (!dl_handle) {
            err = "libonnxruntime.so not found";
            return false;
        }
        using GetBaseFn = const OrtApiBase* (*)();
        auto fn = reinterpret_cast<GetBaseFn>(dlsym(dl_handle, "OrtGetApiBase"));
        if (!fn) {
            err = "OrtGetApiBase symbol missing";
            return false;
        }
        base = fn();
#endif
        if (!base) {
            err = "OrtGetApiBase returned null";
            return false;
        }
        api = base->GetApi(17);
        if (!api) {
            err = "ONNX Runtime API v17 unavailable";
            return false;
        }
        OrtStatus* st = api->CreateEnv(ORT_LOGGING_LEVEL_ERROR, "dsearch", &env);
        if (st) {
            err = api->GetErrorMessage(st);
            api->ReleaseStatus(st);
            return false;
        }
        st = api->CreateCpuMemoryInfo(OrtDeviceAllocator, OrtMemTypeDefault, &mem_info);
        if (st) {
            err = api->GetErrorMessage(st);
            api->ReleaseStatus(st);
            return false;
        }
        st = api->GetAllocatorWithDefaultOptions(&allocator);
        if (st) {
            err = api->GetErrorMessage(st);
            api->ReleaseStatus(st);
            return false;
        }
        return true;
    }

    bool load_session(const std::string& onnx_path, OrtSessionSlot& slot, std::string& err) {
        if (slot.loaded()) {
            slot.last_used = Clock::now();
            return true;
        }
        if (!ensure_ort(err)) return false;
        OrtSessionOptions* opts = nullptr;
        OrtStatus* st = api->CreateSessionOptions(&opts);
        if (st) {
            err = api->GetErrorMessage(st);
            api->ReleaseStatus(st);
            return false;
        }
        api->SetIntraOpNumThreads(opts, threads);
        api->SetInterOpNumThreads(opts, 1);
        if (OrtStatus* s1 = api->DisableCpuMemArena(opts)) api->ReleaseStatus(s1);
        if (OrtStatus* s2 = api->DisableMemPattern(opts)) api->ReleaseStatus(s2);

        OrtSession* sess = nullptr;
        st = api->CreateSession(env, onnx_path.c_str(), opts, &sess);
        api->ReleaseSessionOptions(opts);
        if (st) {
            err = api->GetErrorMessage(st);
            api->ReleaseStatus(st);
            return false;
        }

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
        slot.last_used = Clock::now();
        return true;
    }

    fs::path resolve_dir(const fs::path& p) const {
        return p.is_absolute() ? p : (models_dir / p);
    }

    int unload_slot_if_idle(OrtSessionSlot& slot, Clock::time_point now) {
        if (!slot.loaded() || idle_timeout_secs == 0) return 0;
        auto elapsed = std::chrono::duration_cast<std::chrono::seconds>(now - slot.last_used).count();
        if (elapsed >= static_cast<long long>(idle_timeout_secs)) {
            slot.release(api);
            return 1;
        }
        return 0;
    }

    int force_unload_slot(OrtSessionSlot& slot) {
        if (!slot.loaded()) return 0;
        slot.release(api);
        return 1;
    }
};

extern "C" {

DsearchMlCtx* dsearch_ml_new(const char* models_dir,
                             const char* ocr_printed_dir,
                             const char* ocr_handwriting_dir,
                             int threads,
                             uint64_t idle_timeout_secs) {
    auto* ctx = new DsearchMlCtx();
    ctx->models_dir = models_dir ? models_dir : "";
    ctx->ocr_printed_dir = ocr_printed_dir ? ocr_printed_dir : "ppocr";
    ctx->ocr_handwriting_dir = ocr_handwriting_dir ? ocr_handwriting_dir : "ppocr-handwriting";
    ctx->threads = std::max(1, threads);
    ctx->idle_timeout_secs = idle_timeout_secs;
    return ctx;
}

void dsearch_ml_free(DsearchMlCtx* ctx) {
    if (!ctx) return;
    {
        std::lock_guard<std::mutex> lock(ctx->mu);
        ctx->minilm.release(ctx->api);
        ctx->clip_text.release(ctx->api);
        ctx->clip_image.release(ctx->api);
        ctx->ocr_printed_det.release(ctx->api);
        ctx->ocr_printed_rec.release(ctx->api);
        ctx->ocr_hw_det.release(ctx->api);
        ctx->ocr_hw_rec.release(ctx->api);
        if (ctx->mem_info && ctx->api) ctx->api->ReleaseMemoryInfo(ctx->mem_info);
        if (ctx->env && ctx->api) ctx->api->ReleaseEnv(ctx->env);
        if (ctx->dl_handle) dlclose(ctx->dl_handle);
    }
    delete ctx;
}

int dsearch_ml_embed_text(DsearchMlCtx* ctx, const char* text, float* out_vec, int max_dims,
                          char* err_buf, int err_cap) {
    if (!ctx || !text || !out_vec || max_dims <= 0) {
        write_err(err_buf, err_cap, "invalid arguments");
        return -1;
    }
    std::lock_guard<std::mutex> lock(ctx->mu);
    std::string err;
    if (!ctx->minilm.loaded()) {
        fs::path root = ctx->models_dir / "embeddings" / "fastembed" / "text-minilm";
        std::string model = find_file_recursive(root, "model_quantized.onnx");
        if (model.empty()) model = find_file_recursive(root, "model.onnx");
        std::string tok = find_file_recursive(root, "tokenizer.json");
        if (model.empty() || tok.empty()) {
            write_err(err_buf, err_cap, "MiniLM model or tokenizer.json not found in " + root.string());
            return -1;
        }
        if (!ctx->load_session(model, ctx->minilm, err)) {
            write_err(err_buf, err_cap, "MiniLM init: " + err);
            return -1;
        }
        if (!load_vocab_from_tokenizer_json(tok, ctx->minilm.vocab)) {
            ctx->minilm.release(ctx->api);
            write_err(err_buf, err_cap, "failed to parse MiniLM tokenizer.json");
            return -1;
        }
    }
    ctx->minilm.last_used = Clock::now();

    std::vector<int64_t> ids = tokenize_wordpiece(text, ctx->minilm.vocab, 256);
    int64_t seq_len = static_cast<int64_t>(ids.size());
    std::vector<int64_t> mask(ids.size(), 1);
    std::vector<int64_t> ttype(ids.size(), 0);
    int64_t shape[2] = {1, seq_len};

    OrtValue *t_ids = nullptr, *t_mask = nullptr, *t_type = nullptr;
    ctx->api->CreateTensorWithDataAsOrtValue(ctx->mem_info, ids.data(), ids.size() * sizeof(int64_t),
                                             shape, 2, ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, &t_ids);
    ctx->api->CreateTensorWithDataAsOrtValue(ctx->mem_info, mask.data(), mask.size() * sizeof(int64_t),
                                             shape, 2, ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, &t_mask);
    ctx->api->CreateTensorWithDataAsOrtValue(ctx->mem_info, ttype.data(), ttype.size() * sizeof(int64_t),
                                             shape, 2, ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, &t_type);

    std::vector<const char*> in_names;
    std::vector<const OrtValue*> in_vals;
    for (const auto& name : ctx->minilm.input_names) {
        in_names.push_back(name.c_str());
        if (name == "input_ids") in_vals.push_back(t_ids);
        else if (name == "attention_mask") in_vals.push_back(t_mask);
        else in_vals.push_back(t_type);
    }
    const char* out_name = ctx->minilm.output_names.empty() ? "last_hidden_state"
                                                            : ctx->minilm.output_names[0].c_str();
    OrtValue* out_val = nullptr;
    OrtStatus* st = ctx->api->Run(ctx->minilm.session, nullptr, in_names.data(), in_vals.data(),
                                  in_vals.size(), &out_name, 1, &out_val);
    ctx->api->ReleaseValue(t_ids);
    ctx->api->ReleaseValue(t_mask);
    ctx->api->ReleaseValue(t_type);
    if (st) {
        write_err(err_buf, err_cap, ctx->api->GetErrorMessage(st));
        ctx->api->ReleaseStatus(st);
        return -1;
    }

    OrtTensorTypeAndShapeInfo* info = nullptr;
    ctx->api->GetTensorTypeAndShape(out_val, &info);
    size_t ndims = 0;
    ctx->api->GetDimensionsCount(info, &ndims);
    std::vector<int64_t> dims(ndims, 0);
    ctx->api->GetDimensions(info, dims.data(), ndims);
    ctx->api->ReleaseTensorTypeAndShapeInfo(info);

    float* raw = nullptr;
    ctx->api->GetTensorMutableData(out_val, reinterpret_cast<void**>(&raw));

    int hidden = (ndims >= 1) ? static_cast<int>(dims.back()) : 0;
    if (hidden <= 0 || hidden > max_dims) {
        ctx->api->ReleaseValue(out_val);
        write_err(err_buf, err_cap, "unexpected MiniLM output dimensions");
        return -1;
    }

    std::vector<float> pooled(hidden, 0.0f);
    if (ndims == 3) {
        int64_t tokens = dims[1];
        for (int64_t t = 0; t < tokens; ++t) {
            const float* row = raw + t * hidden;
            for (int d = 0; d < hidden; ++d) pooled[d] += row[d];
        }
        float inv = 1.0f / static_cast<float>(std::max<int64_t>(1, tokens));
        for (float& v : pooled) v *= inv;
    } else {
        std::memcpy(pooled.data(), raw, static_cast<size_t>(hidden) * sizeof(float));
    }
    ctx->api->ReleaseValue(out_val);
    l2_normalize(pooled);
    std::memcpy(out_vec, pooled.data(), static_cast<size_t>(hidden) * sizeof(float));
    return hidden;
}

int dsearch_ml_embed_clip_text(DsearchMlCtx* ctx, const char* text, float* out_vec, int max_dims,
                               char* err_buf, int err_cap) {
    if (!ctx || !text || !out_vec || max_dims <= 0) {
        write_err(err_buf, err_cap, "invalid arguments");
        return -1;
    }
    std::lock_guard<std::mutex> lock(ctx->mu);
    std::string err;
    if (!ctx->clip_text.loaded()) {
        fs::path root = ctx->models_dir / "embeddings" / "fastembed" / "clip-vit-b32-text";
        std::string model = find_file_recursive(root, "model.onnx");
        std::string tok = find_file_recursive(root, "tokenizer.json");
        if (model.empty() || tok.empty()) {
            write_err(err_buf, err_cap, "CLIP text model not found in " + root.string());
            return -1;
        }
        if (!ctx->load_session(model, ctx->clip_text, err)) {
            write_err(err_buf, err_cap, "CLIP text init: " + err);
            return -1;
        }
        if (!load_vocab_from_tokenizer_json(tok, ctx->clip_text.vocab)) {
            ctx->clip_text.release(ctx->api);
            write_err(err_buf, err_cap, "failed to parse CLIP tokenizer.json");
            return -1;
        }
    }
    ctx->clip_text.last_used = Clock::now();

    std::vector<int64_t> ids = tokenize_clip(text, ctx->clip_text.vocab);
    std::vector<int64_t> mask(ids.size(), 1);
    int64_t shape[2] = {1, static_cast<int64_t>(ids.size())};

    OrtValue *t_ids = nullptr, *t_mask = nullptr;
    ctx->api->CreateTensorWithDataAsOrtValue(ctx->mem_info, ids.data(), ids.size() * sizeof(int64_t),
                                             shape, 2, ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, &t_ids);
    ctx->api->CreateTensorWithDataAsOrtValue(ctx->mem_info, mask.data(), mask.size() * sizeof(int64_t),
                                             shape, 2, ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, &t_mask);

    std::vector<const char*> in_names;
    std::vector<const OrtValue*> in_vals;
    for (const auto& name : ctx->clip_text.input_names) {
        in_names.push_back(name.c_str());
        if (name == "attention_mask") in_vals.push_back(t_mask);
        else in_vals.push_back(t_ids);
    }
    const char* out_name = ctx->clip_text.output_names.empty() ? "text_embeds"
                                                               : ctx->clip_text.output_names[0].c_str();
    OrtValue* out_val = nullptr;
    OrtStatus* st = ctx->api->Run(ctx->clip_text.session, nullptr, in_names.data(), in_vals.data(),
                                  in_vals.size(), &out_name, 1, &out_val);
    ctx->api->ReleaseValue(t_ids);
    ctx->api->ReleaseValue(t_mask);
    if (st) {
        write_err(err_buf, err_cap, ctx->api->GetErrorMessage(st));
        ctx->api->ReleaseStatus(st);
        return -1;
    }

    OrtTensorTypeAndShapeInfo* info = nullptr;
    ctx->api->GetTensorTypeAndShape(out_val, &info);
    size_t ndims = 0;
    ctx->api->GetDimensionsCount(info, &ndims);
    std::vector<int64_t> dims(ndims, 0);
    ctx->api->GetDimensions(info, dims.data(), ndims);
    ctx->api->ReleaseTensorTypeAndShapeInfo(info);

    int hidden = (ndims >= 1) ? static_cast<int>(dims.back()) : 0;
    if (hidden <= 0 || hidden > max_dims) {
        ctx->api->ReleaseValue(out_val);
        write_err(err_buf, err_cap, "unexpected CLIP text output dimensions");
        return -1;
    }
    float* raw = nullptr;
    ctx->api->GetTensorMutableData(out_val, reinterpret_cast<void**>(&raw));
    std::vector<float> vec(raw, raw + hidden);
    ctx->api->ReleaseValue(out_val);
    l2_normalize(vec);
    std::memcpy(out_vec, vec.data(), static_cast<size_t>(hidden) * sizeof(float));
    return hidden;
}

int dsearch_ml_embed_clip_image(DsearchMlCtx* ctx, const char* image_path, float* out_vec, int max_dims,
                                char* err_buf, int err_cap) {
    if (!ctx || !image_path || !out_vec || max_dims <= 0) {
        write_err(err_buf, err_cap, "invalid arguments");
        return -1;
    }
    std::lock_guard<std::mutex> lock(ctx->mu);
    std::string err;
    if (!ctx->clip_image.loaded()) {
        fs::path root = ctx->models_dir / "embeddings" / "fastembed" / "clip-vit-b32-image";
        std::string model = find_file_recursive(root, "model.onnx");
        if (model.empty()) {
            write_err(err_buf, err_cap, "CLIP vision model not found in " + root.string());
            return -1;
        }
        if (!ctx->load_session(model, ctx->clip_image, err)) {
            write_err(err_buf, err_cap, "CLIP vision init: " + err);
            return -1;
        }
    }
    ctx->clip_image.last_used = Clock::now();

    int w = 0, h = 0, ch = 0;
    unsigned char* img = stbi_load(image_path, &w, &h, &ch, 3);
    if (!img || w <= 0 || h <= 0) {
        write_err(err_buf, err_cap, "failed to decode image");
        return -1;
    }

    constexpr int S = 224;
    constexpr float mean[3] = {0.48145466f, 0.4578275f, 0.40821073f};
    constexpr float stdv[3] = {0.26862954f, 0.26130258f, 0.27577711f};

    // Center-crop square then bilinear resize to 224x224 NCHW.
    int side = std::min(w, h);
    int ox = (w - side) / 2;
    int oy = (h - side) / 2;
    std::vector<float> tensor(3 * S * S, 0.0f);
    for (int y = 0; y < S; ++y) {
        float sy = oy + (y + 0.5f) * side / S - 0.5f;
        int y0 = std::clamp(static_cast<int>(std::floor(sy)), 0, h - 1);
        int y1 = std::clamp(y0 + 1, 0, h - 1);
        float wy = sy - y0;
        for (int x = 0; x < S; ++x) {
            float sx = ox + (x + 0.5f) * side / S - 0.5f;
            int x0 = std::clamp(static_cast<int>(std::floor(sx)), 0, w - 1);
            int x1 = std::clamp(x0 + 1, 0, w - 1);
            float wx = sx - x0;
            for (int c = 0; c < 3; ++c) {
                float p00 = img[(y0 * w + x0) * 3 + c];
                float p01 = img[(y0 * w + x1) * 3 + c];
                float p10 = img[(y1 * w + x0) * 3 + c];
                float p11 = img[(y1 * w + x1) * 3 + c];
                float v = ((1 - wy) * ((1 - wx) * p00 + wx * p01) +
                           wy * ((1 - wx) * p10 + wx * p11)) / 255.0f;
                tensor[c * S * S + y * S + x] = (v - mean[c]) / stdv[c];
            }
        }
    }
    stbi_image_free(img);

    int64_t shape[4] = {1, 3, S, S};
    OrtValue* t_px = nullptr;
    ctx->api->CreateTensorWithDataAsOrtValue(ctx->mem_info, tensor.data(), tensor.size() * sizeof(float),
                                             shape, 4, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &t_px);
    const char* in_name = ctx->clip_image.input_names.empty() ? "pixel_values"
                                                              : ctx->clip_image.input_names[0].c_str();
    const char* out_name = ctx->clip_image.output_names.empty() ? "image_embeds"
                                                                : ctx->clip_image.output_names[0].c_str();
    OrtValue* out_val = nullptr;
    OrtStatus* st = ctx->api->Run(ctx->clip_image.session, nullptr, &in_name, &t_px, 1,
                                  &out_name, 1, &out_val);
    ctx->api->ReleaseValue(t_px);
    if (st) {
        write_err(err_buf, err_cap, ctx->api->GetErrorMessage(st));
        ctx->api->ReleaseStatus(st);
        return -1;
    }

    OrtTensorTypeAndShapeInfo* info = nullptr;
    ctx->api->GetTensorTypeAndShape(out_val, &info);
    size_t ndims = 0;
    ctx->api->GetDimensionsCount(info, &ndims);
    std::vector<int64_t> dims(ndims, 0);
    ctx->api->GetDimensions(info, dims.data(), ndims);
    ctx->api->ReleaseTensorTypeAndShapeInfo(info);

    int hidden = (ndims >= 1) ? static_cast<int>(dims.back()) : 0;
    if (hidden <= 0 || hidden > max_dims) {
        ctx->api->ReleaseValue(out_val);
        write_err(err_buf, err_cap, "unexpected CLIP vision output dimensions");
        return -1;
    }
    float* raw = nullptr;
    ctx->api->GetTensorMutableData(out_val, reinterpret_cast<void**>(&raw));
    std::vector<float> vec(raw, raw + hidden);
    ctx->api->ReleaseValue(out_val);
    l2_normalize(vec);
    std::memcpy(out_vec, vec.data(), static_cast<size_t>(hidden) * sizeof(float));
    return hidden;
}

DsearchOcrResultC dsearch_ml_ocr_boxes(DsearchMlCtx* ctx, const char* image_path, int handwriting) {
    DsearchOcrResultC res{nullptr, 0, nullptr};
    if (!ctx || !image_path) {
        res.error = dup_cstr("invalid OCR arguments");
        return res;
    }
    std::lock_guard<std::mutex> lock(ctx->mu);

    bool use_hw = handwriting != 0;
    fs::path hw_base = ctx->resolve_dir(ctx->ocr_handwriting_dir);
    fs::path pr_base = ctx->resolve_dir(ctx->ocr_printed_dir);
    if (use_hw && !fs::is_regular_file(hw_base / "rec" / "inference.onnx")) {
        use_hw = false;
    }
    fs::path det_dir = (use_hw && fs::is_regular_file(hw_base / "det" / "inference.onnx"))
                           ? (hw_base / "det")
                           : (pr_base / "det");
    fs::path rec_dir = use_hw ? (hw_base / "rec") : (pr_base / "rec");

    OrtSessionSlot& det_slot = use_hw ? ctx->ocr_hw_det : ctx->ocr_printed_det;
    OrtSessionSlot& rec_slot = use_hw ? ctx->ocr_hw_rec : ctx->ocr_printed_rec;

    std::string err;
    if (!det_slot.loaded()) {
        if (!ctx->load_session((det_dir / "inference.onnx").string(), det_slot, err)) {
            res.error = dup_cstr("PP-OCR det init: " + err);
            return res;
        }
    }
    if (!rec_slot.loaded()) {
        if (!ctx->load_session((rec_dir / "inference.onnx").string(), rec_slot, err)) {
            res.error = dup_cstr("PP-OCR rec init: " + err);
            return res;
        }
        if (!load_ppocr_dict(rec_dir / "inference.yml", rec_slot.ocr_dict)) {
            rec_slot.release(ctx->api);
            res.error = dup_cstr("failed to parse PP-OCR rec/inference.yml dictionary");
            return res;
        }
    }
    det_slot.last_used = Clock::now();
    rec_slot.last_used = Clock::now();

    int orig_w = 0, orig_h = 0, ch = 0;
    unsigned char* img = stbi_load(image_path, &orig_w, &orig_h, &ch, 3);
    if (!img || orig_w <= 0 || orig_h <= 0) {
        res.error = dup_cstr("failed to decode image for OCR");
        return res;
    }

    // Resize so max side <= 960 and both dims are multiples of 32.
    float ratio = 1.0f;
    if (std::max(orig_w, orig_h) > 960) {
        ratio = 960.0f / static_cast<float>(std::max(orig_w, orig_h));
    }
    int rw = std::max(32, (static_cast<int>(orig_w * ratio) + 16) / 32 * 32);
    int rh = std::max(32, (static_cast<int>(orig_h * ratio) + 16) / 32 * 32);

    constexpr float mean[3] = {0.485f, 0.456f, 0.406f};
    constexpr float stdv[3] = {0.229f, 0.224f, 0.225f};
    std::vector<float> det_in(3 * rh * rw, 0.0f);
    for (int y = 0; y < rh; ++y) {
        int sy = std::min(orig_h - 1, y * orig_h / rh);
        for (int x = 0; x < rw; ++x) {
            int sx = std::min(orig_w - 1, x * orig_w / rw);
            for (int c = 0; c < 3; ++c) {
                float v = img[(sy * orig_w + sx) * 3 + c] / 255.0f;
                det_in[c * rh * rw + y * rw + x] = (v - mean[c]) / stdv[c];
            }
        }
    }

    int64_t det_shape[4] = {1, 3, rh, rw};
    OrtValue* t_det = nullptr;
    ctx->api->CreateTensorWithDataAsOrtValue(ctx->mem_info, det_in.data(), det_in.size() * sizeof(float),
                                             det_shape, 4, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &t_det);
    const char* det_in_name = det_slot.input_names[0].c_str();
    const char* det_out_name = det_slot.output_names[0].c_str();
    OrtValue* det_out = nullptr;
    OrtStatus* st = ctx->api->Run(det_slot.session, nullptr, &det_in_name, &t_det, 1,
                                  &det_out_name, 1, &det_out);
    ctx->api->ReleaseValue(t_det);
    if (st) {
        stbi_image_free(img);
        res.error = dup_cstr(ctx->api->GetErrorMessage(st));
        ctx->api->ReleaseStatus(st);
        return res;
    }

    float* prob = nullptr;
    ctx->api->GetTensorMutableData(det_out, reinterpret_cast<void**>(&prob));

    // Connected-component text region extraction from DBNet prob map.
    std::vector<uint8_t> visited(rh * rw, 0);
    struct BBox { int x0, y0, x1, y1; };
    std::vector<BBox> boxes;
    const int dx[4] = {1, -1, 0, 0};
    const int dy[4] = {0, 0, 1, -1};
    for (int y = 0; y < rh; ++y) {
        for (int x = 0; x < rw; ++x) {
            if (visited[y * rw + x] || prob[y * rw + x] < 0.3f) continue;
            std::queue<std::pair<int, int>> q;
            q.push({x, y});
            visited[y * rw + x] = 1;
            int bx0 = x, by0 = y, bx1 = x, by1 = y, area = 0;
            while (!q.empty()) {
                auto [cx, cy] = q.front();
                q.pop();
                ++area;
                bx0 = std::min(bx0, cx);
                by0 = std::min(by0, cy);
                bx1 = std::max(bx1, cx);
                by1 = std::max(by1, cy);
                for (int k = 0; k < 4; ++k) {
                    int nx = cx + dx[k], ny = cy + dy[k];
                    if (nx >= 0 && nx < rw && ny >= 0 && ny < rh &&
                        !visited[ny * rw + nx] && prob[ny * rw + nx] >= 0.3f) {
                        visited[ny * rw + nx] = 1;
                        q.push({nx, ny});
                    }
                }
            }
            if (area >= 12 && (bx1 - bx0) >= 6 && (by1 - by0) >= 4) {
                int pad_x = std::max(2, (by1 - by0) / 3);
                int pad_y = std::max(2, (by1 - by0) / 3);
                int ox0 = std::clamp((bx0 - pad_x) * orig_w / rw, 0, orig_w - 1);
                int oy0 = std::clamp((by0 - pad_y) * orig_h / rh, 0, orig_h - 1);
                int ox1 = std::clamp((bx1 + pad_x) * orig_w / rw, 0, orig_w);
                int oy1 = std::clamp((by1 + pad_y) * orig_h / rh, 0, orig_h);
                if (ox1 > ox0 + 4 && oy1 > oy0 + 4) {
                    boxes.push_back({ox0, oy0, ox1, oy1});
                }
            }
        }
    }
    ctx->api->ReleaseValue(det_out);

    std::vector<DsearchOcrBoxC> out_boxes;
    const char* rec_in_name = rec_slot.input_names[0].c_str();
    const char* rec_out_name = rec_slot.output_names[0].c_str();

    for (const auto& b : boxes) {
        int bw = b.x1 - b.x0;
        int bh = b.y1 - b.y0;
        constexpr int rec_h = 48;
        int rec_w = std::clamp(static_cast<int>(std::ceil(rec_h * (static_cast<float>(bw) / bh))), 16, 1024);
        std::vector<float> rec_in(3 * rec_h * rec_w, 0.0f);
        for (int y = 0; y < rec_h; ++y) {
            int sy = b.y0 + std::min(bh - 1, y * bh / rec_h);
            for (int x = 0; x < rec_w; ++x) {
                int sx = b.x0 + std::min(bw - 1, x * bw / rec_w);
                for (int c = 0; c < 3; ++c) {
                    float v = img[(sy * orig_w + sx) * 3 + c] / 255.0f;
                    rec_in[c * rec_h * rec_w + y * rec_w + x] = (v - 0.5f) / 0.5f;
                }
            }
        }
        int64_t rshape[4] = {1, 3, rec_h, rec_w};
        OrtValue* t_rec = nullptr;
        ctx->api->CreateTensorWithDataAsOrtValue(ctx->mem_info, rec_in.data(), rec_in.size() * sizeof(float),
                                                 rshape, 4, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &t_rec);
        OrtValue* rec_out = nullptr;
        st = ctx->api->Run(rec_slot.session, nullptr, &rec_in_name, &t_rec, 1, &rec_out_name, 1, &rec_out);
        ctx->api->ReleaseValue(t_rec);
        if (st) {
            ctx->api->ReleaseStatus(st);
            continue;
        }
        OrtTensorTypeAndShapeInfo* rinfo = nullptr;
        ctx->api->GetTensorTypeAndShape(rec_out, &rinfo);
        size_t rnd = 0;
        ctx->api->GetDimensionsCount(rinfo, &rnd);
        std::vector<int64_t> rdims(rnd, 0);
        ctx->api->GetDimensions(rinfo, rdims.data(), rnd);
        ctx->api->ReleaseTensorTypeAndShapeInfo(rinfo);

        float* logits = nullptr;
        ctx->api->GetTensorMutableData(rec_out, reinterpret_cast<void**>(&logits));
        if (rnd == 3 && rdims[1] > 0 && rdims[2] > 1) {
            int64_t steps = rdims[1];
            int64_t classes = rdims[2];
            std::string decoded;
            int64_t prev_idx = 0;
            double conf_sum = 0.0;
            int conf_cnt = 0;
            for (int64_t t = 0; t < steps; ++t) {
                const float* row = logits + t * classes;
                int64_t best = 0;
                float best_v = row[0];
                for (int64_t c = 1; c < classes; ++c) {
                    if (row[c] > best_v) {
                        best_v = row[c];
                        best = c;
                    }
                }
                if (best != 0 && best != prev_idx && static_cast<size_t>(best) < rec_slot.ocr_dict.size()) {
                    decoded += rec_slot.ocr_dict[best];
                    conf_sum += best_v;
                    ++conf_cnt;
                }
                prev_idx = best;
            }
            if (!decoded.empty()) {
                DsearchOcrBoxC ob{};
                ob.x0 = b.x0; ob.y0 = b.y0;
                ob.x1 = b.x1; ob.y1 = b.y0;
                ob.x2 = b.x1; ob.y2 = b.y1;
                ob.x3 = b.x0; ob.y3 = b.y1;
                ob.score = conf_cnt > 0 ? (conf_sum / conf_cnt) : 0.0;
                ob.text = dup_cstr(decoded);
                out_boxes.push_back(ob);
            }
        }
        ctx->api->ReleaseValue(rec_out);
    }

    stbi_image_free(img);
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
        for (size_t i = 0; i < res->count; ++i) {
            std::free(res->boxes[i].text);
        }
        std::free(res->boxes);
        res->boxes = nullptr;
    }
    std::free(res->error);
    res->error = nullptr;
    res->count = 0;
}

int dsearch_ml_unload_idle(DsearchMlCtx* ctx) {
    if (!ctx) return 0;
    std::lock_guard<std::mutex> lock(ctx->mu);
    auto now = Clock::now();
    return ctx->unload_slot_if_idle(ctx->minilm, now) +
           ctx->unload_slot_if_idle(ctx->clip_text, now) +
           ctx->unload_slot_if_idle(ctx->clip_image, now) +
           ctx->unload_slot_if_idle(ctx->ocr_printed_det, now) +
           ctx->unload_slot_if_idle(ctx->ocr_printed_rec, now) +
           ctx->unload_slot_if_idle(ctx->ocr_hw_det, now) +
           ctx->unload_slot_if_idle(ctx->ocr_hw_rec, now);
}

int dsearch_ml_force_unload_embeddings(DsearchMlCtx* ctx) {
    if (!ctx) return 0;
    std::lock_guard<std::mutex> lock(ctx->mu);
    return ctx->force_unload_slot(ctx->minilm) +
           ctx->force_unload_slot(ctx->clip_text) +
           ctx->force_unload_slot(ctx->clip_image);
}

int dsearch_ml_force_unload_ocr(DsearchMlCtx* ctx) {
    if (!ctx) return 0;
    std::lock_guard<std::mutex> lock(ctx->mu);
    return ctx->force_unload_slot(ctx->ocr_printed_det) +
           ctx->force_unload_slot(ctx->ocr_printed_rec) +
           ctx->force_unload_slot(ctx->ocr_hw_det) +
           ctx->force_unload_slot(ctx->ocr_hw_rec);
}

int dsearch_ml_force_unload_all(DsearchMlCtx* ctx) {
    return dsearch_ml_force_unload_embeddings(ctx) + dsearch_ml_force_unload_ocr(ctx);
}

} // extern "C"
