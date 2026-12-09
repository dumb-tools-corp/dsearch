use crate::domain::document::{EmbeddedChunk, FileEntry};
use crate::domain::ocr::layout::OcrBox;
use crate::error::{DsearchError, Result};
use std::collections::HashMap;
use std::path::{Path, PathBuf};

pub trait FileScanner {
    fn scan(&self, max_depth: usize, max_results: usize) -> Vec<FileEntry>;
}

pub trait TextExtractor {
    fn extract_text(&self, path: &Path, size: u64) -> String;
    fn is_indexable_image(&self, path: &Path, size: u64) -> bool;
    /// True when `extract_text` may produce non-empty content for this path/size.
    fn is_extractable_text(&self, _path: &Path, size: u64) -> bool {
        size > 0
    }
}

pub trait OcrProvider {
    fn batch_ocr_text(&self, paths: &[String]) -> HashMap<String, String>;
    fn ocr_boxes(&self, image_path: &Path) -> Result<Vec<OcrBox>>;
    /// OCR tuned for handwritten/canvas notes (defaults to `ocr_boxes`).
    fn ocr_handwriting_boxes(&self, image_path: &Path) -> Result<Vec<OcrBox>> {
        self.ocr_boxes(image_path)
    }
    fn ocr_math_latex(&self, _image_path: &Path) -> Result<String> {
        Err(DsearchError::ExternalTool(
            "Mathematical OCR model is not configured".into(),
        ))
    }
    /// Unload any OCR models that have exceeded their idle timeout.
    fn unload_idle_models(&self) -> usize {
        0
    }
    /// Immediately unload all loaded OCR models to reclaim RAM between pipeline phases.
    fn force_unload_models(&self) -> usize {
        0
    }
}

/// Local dense-vector inference. Implementations must be lazy and CPU-bounded.
pub trait EmbeddingProvider {
    fn embed_document(&self, text: &str) -> Result<Vec<f32>>;
    /// Embed pre-split document chunks `(page_no, text)` into individual normalized vectors.
    fn embed_document_chunks(
        &self,
        chunks: &[(Option<i64>, String)],
    ) -> Result<Vec<EmbeddedChunk>> {
        let mut out = Vec::with_capacity(chunks.len());
        for (idx, (page_no, text)) in chunks.iter().enumerate() {
            let trimmed = text.trim();
            if trimmed.is_empty() {
                continue;
            }
            let vector = self.embed_document(trimmed)?;
            out.push(EmbeddedChunk {
                chunk_index: idx as i64,
                page_no: *page_no,
                snippet: trimmed.chars().take(240).collect(),
                vector,
            });
        }
        Ok(out)
    }
    fn embed_clip_text(&self, text: &str) -> Result<Vec<f32>>;
    fn embed_image(&self, path: &Path) -> Result<Vec<f32>>;
    /// Embed a batch of images. Implementations may override this to batch ONNX inference.
    fn embed_images(&self, paths: &[PathBuf]) -> Vec<Result<Vec<f32>>> {
        paths.iter().map(|path| self.embed_image(path)).collect()
    }
    /// Unload any embedding models that have exceeded their idle timeout.
    fn unload_idle_models(&self) -> usize {
        0
    }
    /// Immediately unload all loaded embedding models to reclaim RAM between pipeline phases.
    fn force_unload_models(&self) -> usize {
        0
    }
}
