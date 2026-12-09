//! On-device OCR engines. All inference stays in the dsearch process and models
//! unload from RAM after an idle timeout.
//!
//! PP-OCR is loaded lazily from models/ppocr/{det,rec}; Texo is loaded lazily
//! from models/texo-distill-f16.gguf. No Python, subprocess, or network access
//! is used at inference time.
use crate::application::resources::IdleSlot;
use crate::domain::ocr::layout::OcrBox;
use crate::error::{DsearchError, Result};
use crate::ports::extractor::OcrProvider;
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
}

impl RustOcrProvider {
    pub fn new(
        models_dir: PathBuf,
        inference_threads: usize,
        printed_model_dir: PathBuf,
        formula_model_file: PathBuf,
    ) -> Self {
        Self::with_idle_timeout(
            models_dir,
            inference_threads,
            printed_model_dir,
            formula_model_file,
            Duration::from_secs(300),
        )
    }

    pub fn with_idle_timeout(
        models_dir: PathBuf,
        inference_threads: usize,
        printed_model_dir: PathBuf,
        formula_model_file: PathBuf,
        idle_timeout: Duration,
    ) -> Self {
        Self {
            models_dir,
            printed_model_dir,
            handwriting_model_dir: PathBuf::from("ppocr-handwriting"),
            formula_model_file,
            inference_threads,
            printed: IdleSlot::new(idle_timeout),
            handwriting: IdleSlot::new(idle_timeout),
            formula: IdleSlot::new(idle_timeout),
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
        unloaded
    }

    #[allow(dead_code)]
    pub fn force_unload_all(&self) -> usize {
        usize::from(self.printed.force_unload())
            + usize::from(self.handwriting.force_unload())
            + usize::from(self.formula.force_unload())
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn model_paths_are_not_loaded_during_construction() {
        let provider = RustOcrProvider::new(
            PathBuf::from("/nonexistent/dsearch-models"),
            2,
            PathBuf::from("ppocr"),
            PathBuf::from("texo-distill-f16.gguf"),
        );
        assert!(!provider.printed.is_loaded());
        assert!(!provider.formula.is_loaded());
        assert_eq!(provider.unload_idle_models(), 0);
    }
}
