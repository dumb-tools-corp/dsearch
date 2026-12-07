//! On-device OCR engines and optional SmolVLM-256M captioner. All inference
//! stays in the dsearch process and models unload from RAM after an idle timeout.
//!
//! PP-OCR is loaded lazily from models/ppocr/{det,rec}; Texo is loaded lazily
//! from models/texo-distill-f16.gguf. No Python, subprocess, or network access
//! is used at inference time.
use crate::application::resources::IdleSlot;
use crate::domain::ocr::layout::OcrBox;
use crate::error::{DsearchError, Result};
use crate::ports::extractor::{CaptionProvider, OcrProvider};
#[cfg(feature = "image-captioning")]
use ffai_argus::SmolVlm;
#[cfg(feature = "image-captioning")]
use ffai_core::engine::{VlmEngine, VlmOptions, VlmPrompt};
use pure_onnx_ocr::OcrEngine;
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

pub struct RustOcrProvider {
    models_dir: PathBuf,
    printed_model_dir: PathBuf,
    handwriting_model_dir: PathBuf,
    formula_model_file: PathBuf,
    inference_threads: usize,
    printed: IdleSlot<Arc<OcrEngine>>,
    handwriting: IdleSlot<Arc<OcrEngine>>,
    formula: IdleSlot<Arc<texo_ocr::Ocr>>,
    #[cfg(feature = "image-captioning")]
    captioner: IdleSlot<SmolVlm>,
    #[cfg(feature = "image-captioning")]
    captions_enabled: bool,
}

impl RustOcrProvider {
    pub fn new(
        models_dir: PathBuf,
        inference_threads: usize,
        captions_enabled: bool,
        printed_model_dir: PathBuf,
        formula_model_file: PathBuf,
    ) -> Self {
        Self::with_idle_timeout(
            models_dir,
            inference_threads,
            captions_enabled,
            printed_model_dir,
            formula_model_file,
            Duration::from_secs(300),
        )
    }

    pub fn with_idle_timeout(
        models_dir: PathBuf,
        inference_threads: usize,
        captions_enabled: bool,
        printed_model_dir: PathBuf,
        formula_model_file: PathBuf,
        idle_timeout: Duration,
    ) -> Self {
        #[cfg(not(feature = "image-captioning"))]
        let _ = captions_enabled;
        Self {
            models_dir,
            printed_model_dir,
            handwriting_model_dir: PathBuf::from("ppocr-handwriting"),
            formula_model_file,
            inference_threads,
            printed: IdleSlot::new(idle_timeout),
            handwriting: IdleSlot::new(idle_timeout),
            formula: IdleSlot::new(idle_timeout),
            #[cfg(feature = "image-captioning")]
            captioner: IdleSlot::new(idle_timeout),
            #[cfg(feature = "image-captioning")]
            captions_enabled,
        }
    }

    pub fn with_handwriting_model_dir(mut self, dir: PathBuf) -> Self {
        self.handwriting_model_dir = dir;
        self
    }

    pub fn unload_idle_at(&self, now: Instant) -> usize {
        let mut unloaded = 0;
        if self.printed.unload_if_idle(now) {
            unloaded += 1;
        }
        if self.handwriting.unload_if_idle(now) {
            unloaded += 1;
        }
        if self.formula.unload_if_idle(now) {
            unloaded += 1;
        }
        #[cfg(feature = "image-captioning")]
        if self.captioner.unload_if_idle(now) {
            unloaded += 1;
        }
        unloaded
    }

    #[allow(dead_code)]
    pub fn force_unload_all(&self) -> usize {
        #[cfg(feature = "image-captioning")]
        {
            usize::from(self.printed.force_unload())
                + usize::from(self.handwriting.force_unload())
                + usize::from(self.formula.force_unload())
                + usize::from(self.captioner.force_unload())
        }
        #[cfg(not(feature = "image-captioning"))]
        {
            usize::from(self.printed.force_unload())
                + usize::from(self.handwriting.force_unload())
                + usize::from(self.formula.force_unload())
        }
    }

    fn resolve_model_base(&self, dir: &Path) -> PathBuf {
        if dir.is_absolute() {
            dir.to_path_buf()
        } else {
            self.models_dir.join(dir)
        }
    }

    fn build_ppocr_engine(&self, det: PathBuf, rec: PathBuf) -> Result<Arc<OcrEngine>> {
        if !det.is_dir() || !rec.is_dir() {
            return Err(DsearchError::ExternalTool(format!(
                "PP-OCR models missing. Expected {} and {}",
                det.display(),
                rec.display()
            )));
        }
        pure_onnx_ocr::OcrEngineBuilder::new()
            .det_model_dir(det)
            .rec_model_dir(rec)
            .inference_threads(self.inference_threads)
            .rec_batch_size(1)
            .plan_cache_capacity(1, 2)
            .build()
            .map(Arc::new)
            .map_err(|e| DsearchError::ExternalTool(e.to_string()))
    }

    fn init_printed_engine(&self) -> Result<Arc<OcrEngine>> {
        let base = self.resolve_model_base(&self.printed_model_dir);
        self.build_ppocr_engine(base.join("det"), base.join("rec"))
    }

    fn handwriting_rec_dir(&self) -> PathBuf {
        self.resolve_model_base(&self.handwriting_model_dir)
            .join("rec")
    }

    fn init_handwriting_engine(&self) -> Result<Arc<OcrEngine>> {
        let hw_base = self.resolve_model_base(&self.handwriting_model_dir);
        let hw_det = hw_base.join("det");
        let det = if hw_det.join("inference.onnx").is_file() {
            hw_det
        } else {
            self.resolve_model_base(&self.printed_model_dir).join("det")
        };
        let rec = hw_base.join("rec");
        self.build_ppocr_engine(det, rec)
    }

    fn init_formula_engine(&self) -> Result<Arc<texo_ocr::Ocr>> {
        let path = if self.formula_model_file.is_absolute() {
            self.formula_model_file.clone()
        } else {
            self.models_dir.join(&self.formula_model_file)
        };
        if !path.is_file() {
            return Err(DsearchError::ExternalTool(format!(
                "Texo formula model missing: {}",
                path.display()
            )));
        }
        texo_ocr::Ocr::from_path(&path)
            .map(Arc::new)
            .map_err(|e| DsearchError::ExternalTool(e.to_string()))
    }

    /// Recognise a cropped mathematical expression and return LaTeX.
    pub fn recognize_formula(&self, image_path: &Path) -> Result<String> {
        let engine = self.formula.with_mut(
            || self.init_formula_engine(),
            |engine| Ok(Arc::clone(engine)),
        )?;
        engine
            .recognize_file(image_path)
            .map_err(|e| DsearchError::ExternalTool(e.to_string()))
    }

    fn run_engine(engine: &OcrEngine, path: &Path) -> Result<Vec<OcrBox>> {
        let results = engine
            .run_from_path(path)
            .map_err(|e| DsearchError::ExternalTool(e.to_string()))?;
        Ok(results
            .into_iter()
            .filter_map(|item| {
                let points = item
                    .bounding_box
                    .exterior()
                    .0
                    .iter()
                    .map(|p| [p.x, p.y])
                    .collect::<Vec<_>>();
                if item.text.trim().is_empty() || points.is_empty() {
                    return None;
                }
                Some(OcrBox {
                    box_pts: points,
                    text: item.text,
                    score: f64::from(item.confidence),
                })
            })
            .collect())
    }

    fn run_printed(&self, path: &Path) -> Result<Vec<OcrBox>> {
        let engine = self.printed.with_mut(
            || self.init_printed_engine(),
            |engine| Ok(Arc::clone(engine)),
        )?;
        Self::run_engine(&engine, path)
    }

    fn run_handwriting(&self, path: &Path) -> Result<Vec<OcrBox>> {
        if !self.handwriting_rec_dir().join("inference.onnx").is_file() {
            return self.run_printed(path);
        }
        let engine = self.handwriting.with_mut(
            || self.init_handwriting_engine(),
            |engine| Ok(Arc::clone(engine)),
        )?;
        Self::run_engine(&engine, path)
    }
}

impl OcrProvider for RustOcrProvider {
    fn batch_ocr_text(&self, paths: &[String]) -> HashMap<String, String> {
        let mut out = HashMap::new();
        for path in paths {
            let p = Path::new(path);
            match self.run_printed(p) {
                Ok(boxes) => {
                    // A successful empty result is distinct from inference failure.
                    let text = boxes
                        .into_iter()
                        .map(|b| b.text)
                        .collect::<Vec<_>>()
                        .join("\n");
                    out.insert(path.clone(), text);
                }
                Err(error) => {
                    eprintln!("dsearch: printed OCR failed for {}: {error}", p.display());
                }
            }
        }
        out
    }

    fn ocr_boxes(&self, image_path: &Path) -> Result<Vec<OcrBox>> {
        self.run_printed(image_path)
    }

    fn ocr_handwriting_boxes(&self, image_path: &Path) -> Result<Vec<OcrBox>> {
        self.run_handwriting(image_path)
    }

    fn ocr_math_latex(&self, image_path: &Path) -> Result<String> {
        self.recognize_formula(image_path)
    }

    fn unload_idle_models(&self) -> usize {
        self.unload_idle_at(Instant::now())
    }

    fn force_unload_models(&self) -> usize {
        usize::from(self.printed.force_unload())
            + usize::from(self.handwriting.force_unload())
            + usize::from(self.formula.force_unload())
    }
}

// SmolVLM-256M-Instruct is opt-in because even the 256M checkpoint has a much
// larger working set than OCR. It loads lazily and unloads after the configured
// idle timeout.
impl CaptionProvider for RustOcrProvider {
    fn batch_captions(&self, paths: &[String]) -> HashMap<String, String> {
        #[cfg(feature = "image-captioning")]
        let mut out = HashMap::new();
        #[cfg(not(feature = "image-captioning"))]
        let out = HashMap::new();
        #[cfg(feature = "image-captioning")]
        {
            if !self.captions_enabled || paths.is_empty() {
                return out;
            }
            let init = || -> std::result::Result<SmolVlm, String> {
                let manifest_dir = self.models_dir.join("argus");
                std::fs::create_dir_all(&manifest_dir).map_err(|e| e.to_string())?;
                let manifest_path = manifest_dir.join("smolvlm-256m-instruct.toml");
                if !manifest_path.is_file() {
                    std::fs::write(
                        &manifest_path,
                        include_str!("../../../models/smolvlm-256m-instruct.toml"),
                    )
                    .map_err(|e| e.to_string())?;
                }
                Ok(SmolVlm::with_manifest_dir(manifest_dir))
            };
            let run = self.captioner.with_mut(init, |engine| {
                for path in paths {
                    let image = match ffai_media::load_image(Path::new(path)) {
                        Ok(image) => image,
                        Err(error) => {
                            eprintln!("dsearch: image decode failed for {path}: {error}");
                            continue;
                        }
                    };
                    let instruction = "Describe this image in one concise factual sentence. Mention visible objects, document structure, diagrams, and readable text when relevant.";
                    let prompt = VlmPrompt::single(&image, Some(instruction));
                    let options = VlmOptions {
                        max_new_tokens: Some(48),
                        ..VlmOptions::default()
                    };
                    match engine.describe(&prompt, &options) {
                        Ok(caption) if !caption.trim().is_empty() => {
                            out.insert(path.clone(), caption.trim().to_string());
                        }
                        Ok(_) => {}
                        Err(error) => eprintln!("dsearch: image caption failed for {path}: {error}"),
                    }
                }
                Ok(())
            });
            if let Err(error) = run {
                eprintln!("dsearch: SmolVLM initialisation failed: {error}");
            }
        }
        #[cfg(not(feature = "image-captioning"))]
        let _ = paths;
        out
    }

    fn unload_idle_captioner(&self) -> usize {
        #[cfg(feature = "image-captioning")]
        {
            usize::from(self.captioner.unload_if_idle(Instant::now()))
        }
        #[cfg(not(feature = "image-captioning"))]
        {
            0
        }
    }

    fn force_unload_captioner(&self) -> usize {
        #[cfg(feature = "image-captioning")]
        {
            usize::from(self.captioner.force_unload())
        }
        #[cfg(not(feature = "image-captioning"))]
        {
            0
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn model_paths_are_not_loaded_during_construction() {
        let provider = RustOcrProvider::new(
            PathBuf::from("/nonexistent/dsearch-models"),
            2,
            false,
            PathBuf::from("ppocr"),
            PathBuf::from("texo-distill-f16.gguf"),
        );
        assert!(!provider.printed.is_loaded());
        assert!(!provider.formula.is_loaded());
        assert_eq!(provider.unload_idle_models(), 0);
    }
}
