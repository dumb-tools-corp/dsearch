#include "pdf_ffi.h"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <dlfcn.h>
#include <filesystem>
#include <mutex>
#include <string>
#include <unistd.h>
#include <vector>

#define STB_IMAGE_WRITE_IMPLEMENTATION
#include "stb_image_write.h"

namespace fs = std::filesystem;

namespace {

// Minimal ABI-stable PDFium C function table (no compile-time PDFium headers required).
using FPDF_DOCUMENT = void*;
using FPDF_PAGE = void*;
using FPDF_TEXTPAGE = void*;
using FPDF_BITMAP = void*;
using FPDF_PAGEOBJECT = void*;

struct PdfiumApi {
    void* handle = nullptr;
    bool initialized = false;
    bool tried = false;

    void (*InitLibrary)() = nullptr;
    FPDF_DOCUMENT (*LoadDocument)(const char*, const char*) = nullptr;
    void (*CloseDocument)(FPDF_DOCUMENT) = nullptr;
    int (*GetPageCount)(FPDF_DOCUMENT) = nullptr;
    FPDF_PAGE (*LoadPage)(FPDF_DOCUMENT, int) = nullptr;
    void (*ClosePage)(FPDF_PAGE) = nullptr;
    double (*GetPageWidth)(FPDF_PAGE) = nullptr;
    double (*GetPageHeight)(FPDF_PAGE) = nullptr;
    FPDF_TEXTPAGE (*Text_LoadPage)(FPDF_PAGE) = nullptr;
    void (*Text_ClosePage)(FPDF_TEXTPAGE) = nullptr;
    int (*Text_CountChars)(FPDF_TEXTPAGE) = nullptr;
    int (*Text_GetText)(FPDF_TEXTPAGE, int, int, unsigned short*) = nullptr;
    FPDF_BITMAP (*Bitmap_Create)(int, int, int) = nullptr;
    void (*Bitmap_FillRect)(FPDF_BITMAP, int, int, int, int, unsigned long) = nullptr;
    void* (*Bitmap_GetBuffer)(FPDF_BITMAP) = nullptr;
    int (*Bitmap_GetStride)(FPDF_BITMAP) = nullptr;
    int (*Bitmap_GetWidth)(FPDF_BITMAP) = nullptr;
    int (*Bitmap_GetHeight)(FPDF_BITMAP) = nullptr;
    int (*Bitmap_GetFormat)(FPDF_BITMAP) = nullptr;
    void (*Bitmap_Destroy)(FPDF_BITMAP) = nullptr;
    void (*RenderPageBitmap)(FPDF_BITMAP, FPDF_PAGE, int, int, int, int, int, int) = nullptr;
    int (*Page_CountObjects)(FPDF_PAGE) = nullptr;
    FPDF_PAGEOBJECT (*Page_GetObject)(FPDF_PAGE, int) = nullptr;
    int (*PageObj_GetType)(FPDF_PAGEOBJECT) = nullptr;
    FPDF_BITMAP (*ImageObj_GetRenderedBitmap)(FPDF_DOCUMENT, FPDF_PAGE, FPDF_PAGEOBJECT) = nullptr;
};

std::mutex g_pdf_mu;
PdfiumApi g_pdf;

std::string exe_dir() {
    char buf[4096];
    ssize_t n = readlink("/proc/self/exe", buf, sizeof(buf) - 1);
    if (n <= 0) return "";
    buf[n] = '\0';
    return fs::path(buf).parent_path().string();
}

bool ensure_pdfium() {
    if (g_pdf.tried) return g_pdf.initialized;
    g_pdf.tried = true;
    std::vector<std::string> candidates;
    if (const char* env_p = std::getenv("DSEARCH_PDFIUM_LIB")) {
        if (*env_p) candidates.emplace_back(env_p);
    }
    std::string ed = exe_dir();
    if (!ed.empty()) {
        candidates.push_back(ed + "/libpdfium.so");
        candidates.push_back(ed + "/lib/libpdfium.so");
        candidates.push_back(ed + "/third_party/pdfium/lib/libpdfium.so");
    }
    if (const char* home = std::getenv("HOME")) {
        candidates.push_back(std::string(home) + "/.local/lib/libpdfium.so");
        candidates.push_back(std::string(home) + "/.local/share/dsearch/lib/libpdfium.so");
    }
    candidates.emplace_back("third_party/pdfium/lib/libpdfium.so");
    candidates.emplace_back("libpdfium.so");
    candidates.emplace_back("/usr/lib/libpdfium.so");
    candidates.emplace_back("/usr/local/lib/libpdfium.so");

    for (const auto& path : candidates) {
        g_pdf.handle = dlopen(path.c_str(), RTLD_LAZY | RTLD_LOCAL);
        if (g_pdf.handle) break;
    }
    if (!g_pdf.handle) return false;

    auto sym = [&](const char* name) -> void* { return dlsym(g_pdf.handle, name); };
    g_pdf.InitLibrary = reinterpret_cast<decltype(g_pdf.InitLibrary)>(sym("FPDF_InitLibrary"));
    g_pdf.LoadDocument = reinterpret_cast<decltype(g_pdf.LoadDocument)>(sym("FPDF_LoadDocument"));
    g_pdf.CloseDocument = reinterpret_cast<decltype(g_pdf.CloseDocument)>(sym("FPDF_CloseDocument"));
    g_pdf.GetPageCount = reinterpret_cast<decltype(g_pdf.GetPageCount)>(sym("FPDF_GetPageCount"));
    g_pdf.LoadPage = reinterpret_cast<decltype(g_pdf.LoadPage)>(sym("FPDF_LoadPage"));
    g_pdf.ClosePage = reinterpret_cast<decltype(g_pdf.ClosePage)>(sym("FPDF_ClosePage"));
    g_pdf.GetPageWidth = reinterpret_cast<decltype(g_pdf.GetPageWidth)>(sym("FPDF_GetPageWidth"));
    g_pdf.GetPageHeight = reinterpret_cast<decltype(g_pdf.GetPageHeight)>(sym("FPDF_GetPageHeight"));
    g_pdf.Text_LoadPage = reinterpret_cast<decltype(g_pdf.Text_LoadPage)>(sym("FPDFText_LoadPage"));
    g_pdf.Text_ClosePage = reinterpret_cast<decltype(g_pdf.Text_ClosePage)>(sym("FPDFText_ClosePage"));
    g_pdf.Text_CountChars = reinterpret_cast<decltype(g_pdf.Text_CountChars)>(sym("FPDFText_CountChars"));
    g_pdf.Text_GetText = reinterpret_cast<decltype(g_pdf.Text_GetText)>(sym("FPDFText_GetText"));
    g_pdf.Bitmap_Create = reinterpret_cast<decltype(g_pdf.Bitmap_Create)>(sym("FPDFBitmap_Create"));
    g_pdf.Bitmap_FillRect = reinterpret_cast<decltype(g_pdf.Bitmap_FillRect)>(sym("FPDFBitmap_FillRect"));
    g_pdf.Bitmap_GetBuffer = reinterpret_cast<decltype(g_pdf.Bitmap_GetBuffer)>(sym("FPDFBitmap_GetBuffer"));
    g_pdf.Bitmap_GetStride = reinterpret_cast<decltype(g_pdf.Bitmap_GetStride)>(sym("FPDFBitmap_GetStride"));
    g_pdf.Bitmap_GetWidth = reinterpret_cast<decltype(g_pdf.Bitmap_GetWidth)>(sym("FPDFBitmap_GetWidth"));
    g_pdf.Bitmap_GetHeight = reinterpret_cast<decltype(g_pdf.Bitmap_GetHeight)>(sym("FPDFBitmap_GetHeight"));
    g_pdf.Bitmap_GetFormat = reinterpret_cast<decltype(g_pdf.Bitmap_GetFormat)>(sym("FPDFBitmap_GetFormat"));
    g_pdf.Bitmap_Destroy = reinterpret_cast<decltype(g_pdf.Bitmap_Destroy)>(sym("FPDFBitmap_Destroy"));
    g_pdf.RenderPageBitmap = reinterpret_cast<decltype(g_pdf.RenderPageBitmap)>(sym("FPDF_RenderPageBitmap"));
    g_pdf.Page_CountObjects = reinterpret_cast<decltype(g_pdf.Page_CountObjects)>(sym("FPDFPage_CountObjects"));
    g_pdf.Page_GetObject = reinterpret_cast<decltype(g_pdf.Page_GetObject)>(sym("FPDFPage_GetObject"));
    g_pdf.PageObj_GetType = reinterpret_cast<decltype(g_pdf.PageObj_GetType)>(sym("FPDFPageObj_GetType"));
    g_pdf.ImageObj_GetRenderedBitmap =
        reinterpret_cast<decltype(g_pdf.ImageObj_GetRenderedBitmap)>(sym("FPDFImageObj_GetRenderedBitmap"));

    if (!g_pdf.InitLibrary || !g_pdf.LoadDocument || !g_pdf.GetPageCount || !g_pdf.Text_LoadPage) {
        dlclose(g_pdf.handle);
        g_pdf.handle = nullptr;
        return false;
    }
    g_pdf.InitLibrary();
    g_pdf.initialized = true;
    return true;
}

void append_utf16_as_utf8(const unsigned short* src, int len, std::string& out) {
    for (int i = 0; i < len; ++i) {
        uint32_t cp = src[i];
        if (cp == 0) break;
        if (cp >= 0xD800 && cp <= 0xDBFF && i + 1 < len) {
            uint32_t lo = src[i + 1];
            if (lo >= 0xDC00 && lo <= 0xDFFF) {
                cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
                ++i;
            }
        }
        if (cp < 0x80) {
            out.push_back(static_cast<char>(cp));
        } else if (cp < 0x800) {
            out.push_back(static_cast<char>(0xC0 | (cp >> 6)));
            out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
        } else if (cp < 0x10000) {
            out.push_back(static_cast<char>(0xE0 | (cp >> 12)));
            out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
            out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
        } else {
            out.push_back(static_cast<char>(0xF0 | (cp >> 18)));
            out.push_back(static_cast<char>(0x80 | ((cp >> 12) & 0x3F)));
            out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
            out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
        }
    }
}

bool write_bitmap_png_atomic(FPDF_BITMAP bmp, const char* out_png) {
    if (!bmp || !out_png) return false;
    int w = g_pdf.Bitmap_GetWidth(bmp);
    int h = g_pdf.Bitmap_GetHeight(bmp);
    int stride = g_pdf.Bitmap_GetStride(bmp);
    const uint8_t* buf = static_cast<const uint8_t*>(g_pdf.Bitmap_GetBuffer(bmp));
    if (!buf || w <= 0 || h <= 0 || stride <= 0) return false;

    // PDFium formats: 1=Gray, 2=BGR, 3=BGRx, 4=BGRA. Default to 4 if FPDFBitmap_GetFormat is absent.
    int fmt = g_pdf.Bitmap_GetFormat ? g_pdf.Bitmap_GetFormat(bmp) : 4;
    if (fmt <= 0) {
        if (stride >= w * 4) fmt = 4;
        else if (stride >= w * 3) fmt = 2;
        else if (stride >= w) fmt = 1;
        else return false;
    }

    std::vector<uint8_t> rgb(static_cast<size_t>(w) * static_cast<size_t>(h) * 3);
    if (fmt == 1 && stride >= w) {
        for (int y = 0; y < h; ++y) {
            const uint8_t* row = buf + static_cast<size_t>(y) * stride;
            uint8_t* dst = rgb.data() + static_cast<size_t>(y) * w * 3;
            for (int x = 0; x < w; ++x) {
                uint8_t g = row[x];
                dst[x * 3 + 0] = g;
                dst[x * 3 + 1] = g;
                dst[x * 3 + 2] = g;
            }
        }
    } else if (fmt == 2 && stride >= w * 3) {
        for (int y = 0; y < h; ++y) {
            const uint8_t* row = buf + static_cast<size_t>(y) * stride;
            uint8_t* dst = rgb.data() + static_cast<size_t>(y) * w * 3;
            for (int x = 0; x < w; ++x) {
                dst[x * 3 + 0] = row[x * 3 + 2];
                dst[x * 3 + 1] = row[x * 3 + 1];
                dst[x * 3 + 2] = row[x * 3 + 0];
            }
        }
    } else if (stride >= w * 4) {
        for (int y = 0; y < h; ++y) {
            const uint8_t* row = buf + static_cast<size_t>(y) * stride;
            uint8_t* dst = rgb.data() + static_cast<size_t>(y) * w * 3;
            for (int x = 0; x < w; ++x) {
                dst[x * 3 + 0] = row[x * 4 + 2];
                dst[x * 3 + 1] = row[x * 4 + 1];
                dst[x * 3 + 2] = row[x * 4 + 0];
            }
        }
    } else {
        return false;
    }

    std::string tmp_path = std::string(out_png) + ".tmp." + std::to_string(getpid());
    if (stbi_write_png(tmp_path.c_str(), w, h, 3, rgb.data(), w * 3) == 0) {
        std::remove(tmp_path.c_str());
        return false;
    }
    if (std::rename(tmp_path.c_str(), out_png) != 0) {
        std::remove(tmp_path.c_str());
        return false;
    }
    return true;
}

} // namespace

extern "C" {

int dsearch_pdf_available(void) {
    std::lock_guard<std::mutex> lock(g_pdf_mu);
    return ensure_pdfium() ? 1 : 0;
}

char* dsearch_pdf_extract_all_pages(const char* path, int max_pages, int max_chars, int* out_page_count) {
    if (out_page_count) *out_page_count = 0;
    if (!path) return nullptr;
    std::lock_guard<std::mutex> lock(g_pdf_mu);
    if (!ensure_pdfium()) return nullptr;
    FPDF_DOCUMENT doc = g_pdf.LoadDocument(path, nullptr);
    if (!doc) return nullptr;
    int total = g_pdf.GetPageCount(doc);
    if (total <= 0) {
        g_pdf.CloseDocument(doc);
        return nullptr;
    }
    int char_budget = (max_chars > 0) ? std::clamp(max_chars, 10000, 50000000) : 2500000;
    int n = std::min(total, std::clamp(max_pages, 1, 5000));
    int remaining_chars = char_budget;
    std::string out;
    out.reserve(static_cast<size_t>(std::min(n * 1024, std::min(char_budget, 2500000))));
    std::vector<unsigned short> u16;
    for (int i = 0; i < n; ++i) {
        if (i > 0) out.push_back('\x0c');
        if (remaining_chars <= 0) continue;
        FPDF_PAGE pg = g_pdf.LoadPage(doc, i);
        if (!pg) continue;
        FPDF_TEXTPAGE tp = g_pdf.Text_LoadPage(pg);
        if (tp) {
            int cnt = g_pdf.Text_CountChars(tp);
            if (cnt > 0) {
                int capped = std::min(cnt, remaining_chars);
                u16.resize(static_cast<size_t>(capped) + 2);
                int got = g_pdf.Text_GetText(tp, 0, capped, u16.data());
                if (got > 1) {
                    append_utf16_as_utf8(u16.data(), got - 1, out);
                    remaining_chars -= (got - 1);
                }
            }
            g_pdf.Text_ClosePage(tp);
        }
        g_pdf.ClosePage(pg);
    }
    g_pdf.CloseDocument(doc);
    if (out_page_count) *out_page_count = n;
    char* res = static_cast<char*>(std::malloc(out.size() + 1));
    if (res) {
        std::memcpy(res, out.data(), out.size());
        res[out.size()] = '\0';
    }
    return res;
}

int dsearch_pdf_render_page_png(const char* path, int page_no, int max_dim, const char* out_png) {
    if (!path || !out_png || page_no < 1) return 0;
    std::lock_guard<std::mutex> lock(g_pdf_mu);
    if (!ensure_pdfium() || !g_pdf.Bitmap_Create || !g_pdf.RenderPageBitmap) return 0;
    FPDF_DOCUMENT doc = g_pdf.LoadDocument(path, nullptr);
    if (!doc) return 0;
    if (page_no > g_pdf.GetPageCount(doc)) {
        g_pdf.CloseDocument(doc);
        return 0;
    }
    FPDF_PAGE pg = g_pdf.LoadPage(doc, page_no - 1);
    if (!pg) {
        g_pdf.CloseDocument(doc);
        return 0;
    }
    double pw = std::max(1.0, g_pdf.GetPageWidth(pg));
    double ph = std::max(1.0, g_pdf.GetPageHeight(pg));
    double scale = static_cast<double>(std::clamp(max_dim, 64, 2400)) / std::max(pw, ph);
    int w = std::max(1, static_cast<int>(std::round(pw * scale)));
    int h = std::max(1, static_cast<int>(std::round(ph * scale)));
    FPDF_BITMAP bmp = g_pdf.Bitmap_Create(w, h, 0);
    bool ok = false;
    if (bmp) {
        g_pdf.Bitmap_FillRect(bmp, 0, 0, w, h, 0xFFFFFFFFUL);
        g_pdf.RenderPageBitmap(bmp, pg, 0, 0, w, h, 0, 0);
        ok = write_bitmap_png_atomic(bmp, out_png);
        g_pdf.Bitmap_Destroy(bmp);
    }
    g_pdf.ClosePage(pg);
    g_pdf.CloseDocument(doc);
    return ok ? 1 : 0;
}

int dsearch_pdf_extract_page_images(const char* path, int page_no, const char* out_dir,
                                    int min_dim, int max_images) {
    if (!path || !out_dir || page_no < 1) return -1;
    std::lock_guard<std::mutex> lock(g_pdf_mu);
    if (!ensure_pdfium() || !g_pdf.Page_CountObjects || !g_pdf.ImageObj_GetRenderedBitmap) return -1;
    FPDF_DOCUMENT doc = g_pdf.LoadDocument(path, nullptr);
    if (!doc) return 0;
    if (page_no > g_pdf.GetPageCount(doc)) {
        g_pdf.CloseDocument(doc);
        return 0;
    }
    FPDF_PAGE pg = g_pdf.LoadPage(doc, page_no - 1);
    if (!pg) {
        g_pdf.CloseDocument(doc);
        return 0;
    }
    int n_obj = g_pdf.Page_CountObjects(pg);
    int saved = 0;
    for (int i = 0; i < n_obj && saved < max_images; ++i) {
        FPDF_PAGEOBJECT obj = g_pdf.Page_GetObject(pg, i);
        // FPDF_PAGEOBJ_IMAGE == 3
        if (!obj || g_pdf.PageObj_GetType(obj) != 3) continue;
        FPDF_BITMAP bmp = g_pdf.ImageObj_GetRenderedBitmap(doc, pg, obj);
        if (!bmp) continue;
        int w = g_pdf.Bitmap_GetWidth(bmp);
        int h = g_pdf.Bitmap_GetHeight(bmp);
        if (w >= min_dim && h >= min_dim) {
            std::string out_p = std::string(out_dir) + "/img-" + std::to_string(saved) + ".png";
            if (write_bitmap_png_atomic(bmp, out_p.c_str())) ++saved;
        }
        g_pdf.Bitmap_Destroy(bmp);
    }
    g_pdf.ClosePage(pg);
    g_pdf.CloseDocument(doc);
    return saved;
}

void dsearch_pdf_free(void* p) { std::free(p); }

} // extern "C"
