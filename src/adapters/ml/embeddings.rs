//! Lazy, CPU-bounded local embedding models.
//!
//! Document retrieval uses quantized MiniLM. Cross-modal image retrieval uses
//! the matching CLIP ViT-B/32 text and vision towers, which share one vector
//! space. No model is loaded until an embedding operation is requested.
use crate::application::resources::IdleSlot;
use crate::domain::document::EmbeddedChunk;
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
const CHUNK_TARGET_CHARS: usize = 1_200;
const CHUNK_OVERLAP_CHARS: usize = 150;
const MAX_CHUNKS_PER_DOC: usize = 4_096;
const EMBED_BATCH_SIZE: usize = 16;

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

fn normalise_one(mut vector: Vec<f32>) -> Result<Vec<f32>> {
    if vector.is_empty() || vector.iter().any(|v| !v.is_finite()) {
        return Err(DsearchError::ExternalTool(
            "embedding model returned an empty or non-finite vector".into(),
        ));
    }
    let norm = vector.iter().map(|v| v * v).sum::<f32>().sqrt();
    if norm > f32::EPSILON {
        for value in &mut vector {
            *value /= norm;
        }
    }
    Ok(vector)
}

fn find_break_point(chars: &[char], start: usize, hard_end: usize) -> usize {
    let min_break = start + (hard_end - start) * 3 / 4;
    for i in (min_break + 1..hard_end).rev() {
        if chars[i - 1] == '\n' && chars[i] == '\n' {
            return i + 1;
        }
    }
    for i in (min_break..hard_end).rev() {
        if chars[i] == '\n' {
            return i + 1;
        }
    }
    for i in (min_break..hard_end.saturating_sub(1)).rev() {
        if matches!(chars[i], '.' | '?' | '!') && chars[i + 1].is_whitespace() {
            return i + 1;
        }
    }
    for i in (min_break..hard_end).rev() {
        if chars[i].is_whitespace() {
            return i;
        }
    }
    hard_end
}

pub fn split_with_overlap(
    text: &str,
    target_chars: usize,
    overlap_chars: usize,
    max_chunks: usize,
) -> Vec<String> {
    let trimmed = text.trim();
    if trimmed.is_empty() || max_chunks == 0 {
        return Vec::new();
    }
    let chars: Vec<char> = trimmed.chars().collect();
    if chars.len() <= target_chars {
        return vec![trimmed.to_string()];
    }

    let mut out = Vec::new();
    let mut start = 0usize;
    while start < chars.len() && out.len() < max_chunks {
        let hard_end = (start + target_chars).min(chars.len());
        let end = if hard_end == chars.len() {
            hard_end
        } else {
            find_break_point(&chars, start, hard_end)
        };
        let piece: String = chars[start..end].iter().collect();
        let piece_trimmed = piece.trim();
        if !piece_trimmed.is_empty() {
            out.push(piece_trimmed.to_string());
        }
        if end >= chars.len() {
            break;
        }
        let next_start = end.saturating_sub(overlap_chars);
        start = if next_start <= start { end } else { next_start };
        while start < chars.len() && chars[start].is_whitespace() {
            start += 1;
        }
    }
    out
}

pub fn chunk_plain_text(text: &str) -> Vec<(Option<i64>, String)> {
    split_with_overlap(
        text,
        CHUNK_TARGET_CHARS,
        CHUNK_OVERLAP_CHARS,
        MAX_CHUNKS_PER_DOC,
    )
    .into_iter()
    .map(|chunk| (None, chunk))
    .collect()
}

pub fn chunk_paged_text(pages: &[(i64, String)]) -> Vec<(Option<i64>, String)> {
    let mut out = Vec::new();
    for (page_no, page_text) in pages {
        let remaining = MAX_CHUNKS_PER_DOC.saturating_sub(out.len());
        if remaining == 0 {
            break;
        }
        for chunk in split_with_overlap(
            page_text,
            CHUNK_TARGET_CHARS,
            CHUNK_OVERLAP_CHARS,
            remaining,
        ) {
            out.push((Some(*page_no), chunk));
        }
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
        let input: String = text.chars().take(CHUNK_TARGET_CHARS).collect();
        let vectors = self.text.with_mut(
            || self.init_text_model(),
            |model| {
                model
                    .embed(vec![input], Some(1))
                    .map_err(|e| DsearchError::ExternalTool(e.to_string()))
            },
        )?;
        normalise_mean(vectors)
    }

    fn embed_document_chunks(
        &self,
        chunks: &[(Option<i64>, String)],
    ) -> Result<Vec<EmbeddedChunk>> {
        let non_empty: Vec<(Option<i64>, &str)> = chunks
            .iter()
            .filter_map(|(page, text)| {
                let t = text.trim();
                if t.is_empty() {
                    None
                } else {
                    Some((*page, t))
                }
            })
            .collect();
        if non_empty.is_empty() {
            return Err(DsearchError::InvalidInput(
                "cannot embed an empty document".into(),
            ));
        }

        let mut out = Vec::with_capacity(non_empty.len());
        let mut chunk_index = 0i64;
        for batch in non_empty.chunks(EMBED_BATCH_SIZE) {
            let inputs: Vec<String> = batch.iter().map(|(_, t)| (*t).to_string()).collect();
            let vectors = self.text.with_mut(
                || self.init_text_model(),
                |model| {
                    model
                        .embed(inputs, Some(EMBED_BATCH_SIZE))
                        .map_err(|e| DsearchError::ExternalTool(e.to_string()))
                },
            )?;
            for ((page_no, text), vector) in batch.iter().zip(vectors) {
                out.push(EmbeddedChunk {
                    chunk_index,
                    page_no: *page_no,
                    snippet: text.chars().take(240).collect(),
                    vector: normalise_one(vector)?,
                });
                chunk_index += 1;
            }
        }
        Ok(out)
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
    fn document_chunks_are_bounded_and_preserve_tail() {
        let text = "engineering ".repeat(4_000);
        let parts = chunk_plain_text(&text);
        assert!(parts.len() > 8);
        assert!(parts.len() <= MAX_CHUNKS_PER_DOC);
        assert!(parts.last().unwrap().1.ends_with("engineering"));
        assert!(parts
            .iter()
            .all(|(page, part)| page.is_none() && part.chars().count() <= CHUNK_TARGET_CHARS));
    }

    #[test]
    fn paged_chunks_preserve_page_numbers() {
        let pages = vec![
            (1, "Intro paragraph about kinematics.".to_string()),
            (2, "thermodynamics ".repeat(120)),
        ];
        let parts = chunk_paged_text(&pages);
        assert_eq!(parts[0].0, Some(1));
        assert!(parts.iter().filter(|(p, _)| *p == Some(2)).count() >= 2);
    }

    #[test]
    fn mean_vectors_are_normalised() {
        let vector = normalise_mean(vec![vec![3.0, 0.0], vec![0.0, 4.0]]).unwrap();
        let norm = vector.iter().map(|v| v * v).sum::<f32>().sqrt();
        assert!((norm - 1.0).abs() < 1e-5);
    }
}
