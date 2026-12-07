//! Lazy, CPU-bounded local embedding models.
//!
//! Document retrieval uses quantized MiniLM. Cross-modal image retrieval uses
//! the matching CLIP ViT-B/32 text and vision towers, which share one vector
//! space. No model is loaded until an embedding operation is requested.
use crate::application::resources::IdleSlot;
use crate::error::{DsearchError, Result};
use crate::ports::extractor::EmbeddingProvider;
use fastembed::{
    EmbeddingModel, ImageEmbedding, ImageEmbeddingModel, ImageInitOptions, TextEmbedding,
    TextInitOptions,
};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

pub const TEXT_MODEL_ID: &str = "all-minilm-l6-v2-q";
pub const CLIP_MODEL_ID: &str = "clip-vit-b32";
const DOCUMENT_CHUNK_CHARS: usize = 1_200;
const MAX_DOCUMENT_CHUNKS: usize = 8;

pub struct FastEmbedProvider {
    cache_dir: PathBuf,
    threads: usize,
    text: IdleSlot<TextEmbedding>,
    clip_text: IdleSlot<TextEmbedding>,
    clip_image: IdleSlot<ImageEmbedding>,
}

impl FastEmbedProvider {
    #[allow(dead_code)]
    pub fn new(models_dir: PathBuf, threads: usize) -> Self {
        Self::with_idle_timeout(models_dir, threads, Duration::from_secs(300))
    }

    pub fn with_idle_timeout(models_dir: PathBuf, threads: usize, idle_timeout: Duration) -> Self {
        Self {
            cache_dir: models_dir.join("embeddings").join("fastembed"),
            threads,
            text: IdleSlot::new(idle_timeout),
            clip_text: IdleSlot::new(idle_timeout),
            clip_image: IdleSlot::new(idle_timeout),
        }
    }

    pub fn unload_idle_at(&self, now: Instant) -> usize {
        let mut unloaded = 0;
        if self.text.unload_if_idle(now) {
            unloaded += 1;
        }
        if self.clip_text.unload_if_idle(now) {
            unloaded += 1;
        }
        if self.clip_image.unload_if_idle(now) {
            unloaded += 1;
        }
        unloaded
    }

    pub fn force_unload_all(&self) -> usize {
        usize::from(self.text.force_unload())
            + usize::from(self.clip_text.force_unload())
            + usize::from(self.clip_image.force_unload())
    }

    #[allow(dead_code)]
    pub fn loaded_count(&self) -> usize {
        usize::from(self.text.is_loaded())
            + usize::from(self.clip_text.is_loaded())
            + usize::from(self.clip_image.is_loaded())
    }

    fn init_text_model(&self) -> Result<TextEmbedding> {
        TextEmbedding::try_new(
            TextInitOptions::new(EmbeddingModel::AllMiniLML6V2Q)
                .with_cache_dir(self.cache_dir.join("text-minilm"))
                .with_intra_threads(self.threads)
                .with_show_download_progress(true),
        )
        .map_err(|e| DsearchError::ExternalTool(format!("MiniLM embedding model: {e}")))
    }

    fn init_clip_text_model(&self) -> Result<TextEmbedding> {
        TextEmbedding::try_new(
            TextInitOptions::new(EmbeddingModel::ClipVitB32)
                .with_cache_dir(self.cache_dir.join("clip-vit-b32-text"))
                .with_intra_threads(self.threads)
                .with_show_download_progress(true),
        )
        .map_err(|e| DsearchError::ExternalTool(format!("CLIP text model: {e}")))
    }

    fn init_clip_image_model(&self) -> Result<ImageEmbedding> {
        ImageEmbedding::try_new(
            ImageInitOptions::new(ImageEmbeddingModel::ClipVitB32)
                .with_cache_dir(self.cache_dir.join("clip-vit-b32-image"))
                .with_intra_threads(self.threads)
                .with_show_download_progress(true),
        )
        .map_err(|e| DsearchError::ExternalTool(format!("CLIP vision model: {e}")))
    }
}

fn normalise_mean(vectors: Vec<Vec<f32>>) -> Result<Vec<f32>> {
    let first = vectors
        .first()
        .ok_or_else(|| DsearchError::ExternalTool("embedding model returned no vectors".into()))?;
    let dimensions = first.len();
    if dimensions == 0 || vectors.iter().any(|v| v.len() != dimensions) {
        return Err(DsearchError::ExternalTool(
            "embedding model returned inconsistent vector dimensions".into(),
        ));
    }
    let mut mean = vec![0.0f32; dimensions];
    for vector in &vectors {
        for (dst, value) in mean.iter_mut().zip(vector) {
            *dst += *value;
        }
    }
    let count = vectors.len() as f32;
    for value in &mut mean {
        *value /= count;
    }
    let norm = mean.iter().map(|v| v * v).sum::<f32>().sqrt();
    if norm > f32::EPSILON {
        for value in &mut mean {
            *value /= norm;
        }
    }
    Ok(mean)
}

fn chunks(text: &str) -> Vec<String> {
    let chars: Vec<char> = text.chars().collect();
    if chars.len() <= DOCUMENT_CHUNK_CHARS {
        return vec![text.to_string()];
    }
    let total_chunks = chars
        .len()
        .div_ceil(DOCUMENT_CHUNK_CHARS)
        .min(MAX_DOCUMENT_CHUNKS);
    let mut out = Vec::with_capacity(total_chunks);
    for index in 0..total_chunks {
        let start = if total_chunks == MAX_DOCUMENT_CHUNKS {
            index * (chars.len() - DOCUMENT_CHUNK_CHARS) / (MAX_DOCUMENT_CHUNKS - 1)
        } else {
            index * DOCUMENT_CHUNK_CHARS
        };
        let end = (start + DOCUMENT_CHUNK_CHARS).min(chars.len());
        out.push(chars[start..end].iter().collect());
    }
    out
}

impl EmbeddingProvider for FastEmbedProvider {
    fn embed_document(&self, text: &str) -> Result<Vec<f32>> {
        let text = text.trim();
        if text.is_empty() {
            return Err(DsearchError::InvalidInput(
                "cannot embed an empty document".into(),
            ));
        }
        let inputs = chunks(text);
        let vectors = self.text.with_mut(
            || self.init_text_model(),
            |model| {
                model
                    .embed(inputs, None)
                    .map_err(|e| DsearchError::ExternalTool(e.to_string()))
            },
        )?;
        normalise_mean(vectors)
    }

    fn embed_clip_text(&self, text: &str) -> Result<Vec<f32>> {
        let text = text.trim();
        if text.is_empty() {
            return Err(DsearchError::InvalidInput(
                "cannot embed an empty CLIP query".into(),
            ));
        }
        let input = text.chars().take(400).collect::<String>();
        let vectors = self.clip_text.with_mut(
            || self.init_clip_text_model(),
            |model| {
                model
                    .embed(vec![input], Some(1))
                    .map_err(|e| DsearchError::ExternalTool(e.to_string()))
            },
        )?;
        normalise_mean(vectors)
    }

    fn embed_image(&self, path: &Path) -> Result<Vec<f32>> {
        if !path.is_file() {
            return Err(DsearchError::InvalidInput(format!(
                "image does not exist: {}",
                path.display()
            )));
        }
        let vectors = self.clip_image.with_mut(
            || self.init_clip_image_model(),
            |model| {
                model
                    .embed(vec![path.to_path_buf()], Some(1))
                    .map_err(|e| DsearchError::ExternalTool(e.to_string()))
            },
        )?;
        normalise_mean(vectors)
    }

    fn embed_images(&self, paths: &[PathBuf]) -> Vec<Result<Vec<f32>>> {
        if paths.is_empty() {
            return Vec::new();
        }
        if paths.len() == 1 {
            return vec![self.embed_image(&paths[0])];
        }
        if paths.iter().all(|path| path.is_file()) {
            let batch_result = self.clip_image.with_mut(
                || self.init_clip_image_model(),
                |model| {
                    model
                        .embed(paths, Some(paths.len()))
                        .map_err(|e| DsearchError::ExternalTool(e.to_string()))
                },
            );
            if let Ok(vectors) = batch_result {
                if vectors.len() == paths.len() {
                    return vectors
                        .into_iter()
                        .map(|vector| normalise_mean(vec![vector]))
                        .collect();
                }
            }
        }
        // Fallback per-image so one unreadable/corrupt file does not fail the whole batch.
        paths.iter().map(|path| self.embed_image(path)).collect()
    }

    fn unload_idle_models(&self) -> usize {
        self.unload_idle_at(Instant::now())
    }

    fn force_unload_models(&self) -> usize {
        self.force_unload_all()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn provider_is_lazy() {
        let provider = FastEmbedProvider::new(PathBuf::from("/tmp/dsearch-models"), 2);
        assert!(!provider.text.is_loaded());
        assert!(!provider.clip_text.is_loaded());
        assert!(!provider.clip_image.is_loaded());
        assert_eq!(provider.loaded_count(), 0);
        assert_eq!(provider.unload_idle_models(), 0);
    }

    #[test]
    fn document_chunks_are_bounded() {
        let text = "engineering ".repeat(4_000);
        let parts = chunks(&text);
        assert!(parts.len() <= MAX_DOCUMENT_CHUNKS);
        assert!(parts.last().unwrap().ends_with("engineering "));
        assert!(parts
            .iter()
            .all(|part| part.chars().count() <= DOCUMENT_CHUNK_CHARS));
    }

    #[test]
    fn mean_vectors_are_normalised() {
        let vector = normalise_mean(vec![vec![3.0, 0.0], vec![0.0, 4.0]]).unwrap();
        let norm = vector.iter().map(|v| v * v).sum::<f32>().sqrt();
        assert!((norm - 1.0).abs() < 1e-5);
    }
}
