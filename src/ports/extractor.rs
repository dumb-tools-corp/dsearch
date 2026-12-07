use crate::domain::document::FileEntry;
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

pub trait CaptionProvider {
    fn batch_captions(&self, paths: &[String]) -> HashMap<String, String>;
    /// Unload any captioning models (e.g., SmolVLM-256M) that have exceeded their idle timeout.
    fn unload_idle_captioner(&self) -> usize {
        0
    }
    /// Immediately unload any loaded captioning model.
    fn force_unload_captioner(&self) -> usize {
        0
    }
}

/// Local dense-vector inference. Implementations must be lazy and CPU-bounded.
pub trait EmbeddingProvider {
    fn embed_document(&self, text: &str) -> Result<Vec<f32>>;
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
