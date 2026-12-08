use crate::adapters::ml::embeddings::{CLIP_MODEL_ID, TEXT_MODEL_ID};
use crate::application::resources::{
    apply_background_priority, evaluate_heavy_ml_pause, ResourceGuardStatus, WorkerThrottle,
};
use crate::config::AppConfig;
use crate::domain::document::{
    compose_image_body, CachedImage, FileEntry, IndexStats, SyncSummary,
};
use crate::domain::search::tfidf::extract_doc_terms;
use crate::error::Result;
use crate::ports::extractor::{
    CaptionProvider, EmbeddingProvider, FileScanner, OcrProvider, TextExtractor,
};
use crate::ports::repository::IndexRepository;
use serde_json::json;
use std::collections::{HashMap, HashSet};
use std::fs::{self, File};
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

pub struct SyncService<'a> {
    cfg: &'a AppConfig,
    repo: &'a dyn IndexRepository,
    scanner: &'a dyn FileScanner,
    extractor: &'a dyn TextExtractor,
    ocr: &'a dyn OcrProvider,
    captioner: &'a dyn CaptionProvider,
    embeddings: &'a dyn EmbeddingProvider,
    throttle: WorkerThrottle,
}

impl<'a> SyncService<'a> {
    pub fn new(
        cfg: &'a AppConfig,
        repo: &'a dyn IndexRepository,
        scanner: &'a dyn FileScanner,
        extractor: &'a dyn TextExtractor,
        ocr: &'a dyn OcrProvider,
        captioner: &'a dyn CaptionProvider,
        embeddings: &'a dyn EmbeddingProvider,
    ) -> Self {
        let throttle = WorkerThrottle::new(cfg.settings.resources.max_workers);
        Self {
            cfg,
            repo,
            scanner,
            extractor,
            ocr,
            captioner,
            embeddings,
            throttle,
        }
    }

    pub fn unload_idle_models(&self) -> usize {
        let unloaded = self.embeddings.unload_idle_models()
            + self.ocr.unload_idle_models()
            + self.captioner.unload_idle_captioner();
        if unloaded > 0 {
            trim_process_heap();
        }
        unloaded
    }

    pub fn heavy_ml_guard(&self) -> ResourceGuardStatus {
        evaluate_heavy_ml_pause(&self.cfg.settings.resources, &self.cfg.state_dir)
    }

    pub fn active_workers(&self) -> usize {
        self.throttle.active_count()
    }

    pub fn sync(&self, spawn_images: bool) -> Result<SyncSummary> {
        self.sync_with_options(spawn_images, true)
    }

    /// Fast incremental sync for filesystem watcher events. Trusts matching
    /// `(mtime, size)` metadata when a persisted content hash already exists,
    /// leaving full content-digest verification to periodic reconcile runs.
    pub fn sync_fast(&self, spawn_images: bool) -> Result<SyncSummary> {
        self.sync_with_options(spawn_images, false)
    }

    fn sync_with_options(
        &self,
        spawn_images: bool,
        verify_unchanged_hashes: bool,
    ) -> Result<SyncSummary> {
        let sync_started = Instant::now();
        fs::create_dir_all(&self.cfg.state_dir)?;
        let entries = self.scanner.scan(
            self.cfg.settings.search.scan_max_depth,
            self.cfg.settings.search.scan_max_results,
        );

        let mut existing = self.repo.load_file_records()?;
        let mut content_hashes = self.repo.load_content_hashes()?;
        let mut img_cached = self.repo.load_image_cache()?;
        let doc_has_body = self.repo.load_doc_has_body()?;
        let text_embedded = if self.cfg.embeddings_enabled {
            self.repo.load_embedded_paths(TEXT_MODEL_ID, "text")?
        } else {
            HashSet::new()
        };
        let clip_embedded = if self.cfg.embeddings_enabled {
            self.repo.load_embedded_paths(CLIP_MODEL_ID, "clip")?
        } else {
            HashSet::new()
        };
        let current_paths: HashSet<String> = entries
            .iter()
            .map(|e| e.path.to_string_lossy().to_string())
            .collect();

        // Phase 1: Recover offline renames/moves via (dev, ino) before deleting missing paths
        let mut moved = 0usize;
        for entry in &entries {
            let p_str = entry.path.to_string_lossy().to_string();
            if existing.contains_key(&p_str) || entry.ino == 0 {
                continue;
            }
            match self.repo.find_by_inode(entry.dev, entry.ino)? {
                Some(old_path)
                    if old_path != p_str
                        && !current_paths.contains(&old_path)
                        && self.repo.rename_path(&old_path, &p_str, entry.is_dir)? > 0 =>
                {
                    existing.remove(&old_path);
                    if let Some(mut ic) = img_cached.remove(&old_path) {
                        ic.path = p_str.clone();
                        img_cached.insert(p_str.clone(), ic);
                    }
                    moved += 1;
                }
                _ => {}
            }
        }

        // Phase 2: Purge genuinely deleted paths
        let removed_paths: Vec<String> = existing
            .keys()
            .filter(|p| !current_paths.contains(*p))
            .cloned()
            .collect();
        let removed = removed_paths.len();
        if !removed_paths.is_empty() {
            self.repo.remove_paths(&removed_paths)?;
        }

        // Phase 3: Index new or modified entries
        let mut updated = 0usize;
        let mut pending_images = 0usize;
        let ml_guard = self.heavy_ml_guard();
        let allow_heavy_ml = !ml_guard.paused;

        for entry in &entries {
            let p_str = entry.path.to_string_lossy().to_string();
            let prev = existing.get(&p_str).copied();
            let metadata_changed = prev != Some((entry.mtime, entry.size));
            let is_img =
                !entry.is_dir && self.extractor.is_indexable_image(&entry.path, entry.size);
            let is_pdf = !entry.is_dir
                && entry
                    .path
                    .extension()
                    .and_then(|e| e.to_str())
                    .map(|e| e.eq_ignore_ascii_case("pdf"))
                    .unwrap_or(false);
            let is_note = !entry.is_dir
                && self.cfg.settings.indexing.notes.enabled
                && self.cfg.settings.indexing.notes.matches_path(&entry.path);
            let is_paged_doc = (is_pdf && self.cfg.settings.indexing.pdf.enabled) || is_note;
            let is_indexable_content = is_img
                || is_paged_doc
                || self.extractor.is_extractable_text(&entry.path, entry.size);
            // Metadata is a cheap first signal. Re-hash unchanged files only
            // during full verification and only when their content is actually
            // indexable, avoiding gigabytes of disk I/O on every watcher event.
            let needs_hash = !entry.is_dir
                && (metadata_changed
                    || !content_hashes.contains_key(&p_str)
                    || (verify_unchanged_hashes && is_indexable_content));
            let mut current_hash = if needs_hash {
                hash_file_blake3(&entry.path).ok()
            } else {
                content_hashes.get(&p_str).cloned()
            };
            let hash_changed = if let Some(hash) = current_hash.as_deref() {
                content_hashes.get(&p_str).map(String::as_str) != Some(hash)
            } else {
                false
            };
            let file_changed = metadata_changed || hash_changed;
            let embedding_missing = if self.cfg.embeddings_enabled && !entry.is_dir {
                if is_img {
                    let clip_missing = !clip_embedded.contains(&p_str);
                    let text_available = img_cached
                        .get(&p_str)
                        .map(|cached| {
                            !compose_image_body(&cached.caption_text, &cached.ocr_text)
                                .trim()
                                .is_empty()
                        })
                        .unwrap_or(false);
                    let text_missing = text_available && !text_embedded.contains(&p_str);
                    clip_missing || text_missing
                } else if is_paged_doc {
                    // Existing paged document text is backfilled by dsearch index embed.
                    // Do not mistake a missing vector for a reason to rerun Poppler/scrvn2write/OCR.
                    false
                } else {
                    // Binary or empty files produce no body text and can never
                    // receive a text embedding; only require one when the
                    // indexed document actually has text.
                    doc_has_body.get(&p_str).copied().unwrap_or(false)
                        && !text_embedded.contains(&p_str)
                }
            } else {
                false
            };
            let content_changed = file_changed || embedding_missing;

            if !entry.is_dir && content_changed {
                if file_changed && is_paged_doc && entry.size > 0 {
                    self.repo.enqueue_model_job(&p_str, "pdf_pages")?;
                } else if file_changed && is_img {
                    self.repo.enqueue_model_job(&p_str, "image_ocr")?;
                }
                // For non-empty paged docs (PDFs / notes), only commit the new digest after a
                // successful page pass or after permanent retry exhaustion.
                if !is_paged_doc || entry.size == 0 {
                    if let Some(hash) = current_hash.as_deref() {
                        self.repo
                            .upsert_content_hash(&p_str, hash, entry.size, entry.mtime)?;
                        content_hashes.insert(p_str.clone(), hash.to_string());
                    }
                }
            }
            let title = entry
                .path
                .file_name()
                .and_then(|n| n.to_str())
                .unwrap_or(&p_str);
            if is_img {
                if let Some(ic) = img_cached.get(&p_str) {
                    if ic.mtime == entry.mtime && ic.size == entry.size {
                        if !content_changed {
                            continue;
                        }
                        if !file_changed && spawn_images {
                            // Background image worker handles missing vectors;
                            // avoid rewriting the document and rebuilding the
                            // full sparse index on every sync.
                            pending_images += 1;
                            continue;
                        }
                        let body = compose_image_body(&ic.caption_text, &ic.ocr_text);
                        let has_body = !body.is_empty();
                        let terms = extract_doc_terms(title, &ic.ocr_text, &ic.caption_text);
                        self.repo
                            .upsert_document(entry, title, &body, has_body, &terms)?;
                        if allow_heavy_ml && self.cfg.embeddings_enabled && !spawn_images {
                            let _permit = self.throttle.acquire();
                            if !body.trim().is_empty() {
                                match self.embeddings.embed_document(&body) {
                                    Ok(vector) => {
                                        if let Some(hash) = current_hash.as_deref() {
                                            self.repo.upsert_embedding(
                                                &p_str,
                                                TEXT_MODEL_ID,
                                                "text",
                                                &vector,
                                                hash,
                                            )?;
                                        }
                                    }
                                    Err(error) => eprintln!(
                                        "dsearch: image text embedding failed for {p_str}: {error}"
                                    ),
                                }
                            }
                            match self.embeddings.embed_image(&entry.path) {
                                Ok(vector) => {
                                    if let Some(hash) = current_hash.as_deref() {
                                        self.repo.upsert_embedding(
                                            &p_str,
                                            CLIP_MODEL_ID,
                                            "clip",
                                            &vector,
                                            hash,
                                        )?;
                                    }
                                }
                                Err(error) => eprintln!(
                                    "dsearch: image embedding failed for {p_str}: {error}"
                                ),
                            }
                        }
                        pending_images += 1;
                        updated += 1;
                        continue;
                    }
                }

                pending_images += 1;
                if !content_changed {
                    continue;
                }
                let terms = extract_doc_terms(title, "", "");
                self.repo.upsert_document(entry, title, "", false, &terms)?;
                updated += 1;
            } else {
                if !content_changed {
                    continue;
                }
                let body = if entry.is_dir {
                    String::new()
                } else if is_paged_doc && entry.size > 0 {
                    if !self.repo.claim_model_job(&p_str, "pdf_pages")? {
                        continue;
                    }
                    let pdf_started = Instant::now();
                    let note_bin = self.cfg.settings.indexing.notes.binary.as_str();
                    let pages = if is_note {
                        crate::adapters::fs::text_extract::extract_note_pages_with_bin(
                            &entry.path,
                            note_bin,
                            self.cfg.settings.indexing.notes.page_limit,
                        )
                    } else {
                        crate::adapters::fs::text_extract::extract_pdf_pages(
                            &entry.path,
                            &self.cfg.state_dir,
                            self.cfg.pdf_page_limit,
                        )
                    };
                    let hash = current_hash
                        .clone()
                        .or_else(|| hash_file_blake3(&entry.path).ok())
                        .unwrap_or_default();
                    if !hash.is_empty() && current_hash.is_none() {
                        current_hash = Some(hash.clone());
                    }
                    let is_svgz = entry
                        .path
                        .extension()
                        .and_then(|e| e.to_str())
                        .map(|e| e.eq_ignore_ascii_case("svgz"))
                        .unwrap_or(false);
                    // Non-Write `.svgz` files (e.g. vector icons) return 0 pages; commit filename
                    // cleanly without burning retry attempts.
                    if is_note && is_svgz && pages.is_empty() {
                        self.repo.complete_model_job(&p_str, "pdf_pages")?;
                        if !hash.is_empty() {
                            self.repo.upsert_content_hash(
                                &p_str,
                                &hash,
                                entry.size,
                                entry.mtime,
                            )?;
                            content_hashes.insert(p_str.clone(), hash);
                        }
                        String::new()
                    } else {
                        let mut indexed = Vec::with_capacity(pages.len());
                        let mut extraction_failed = false;
                        for (page_no, mut page_text, preview_path) in pages {
                            let page_allow_ml = allow_heavy_ml && !self.heavy_ml_guard().paused;
                            // For handwritten/canvas notes (.scrvn/.xopp/.rnote/.svgz), temporarily
                            // render high-contrast OCR PNGs via `scrvn2write --ocr`, run OCR, merge
                            // with any native typed TextBox content, and remove the temp PNG.
                            // For PDFs, only OCR image-only pages.
                            let ocr_enabled = if is_note {
                                self.cfg.settings.indexing.notes.ocr_pages
                            } else {
                                self.cfg.settings.indexing.pdf.ocr_scanned_pages
                            };
                            let needs_ocr = (is_note || page_text.trim().is_empty()) && ocr_enabled;
                            let mut temp_ocr_file: Option<std::path::PathBuf> = None;
                            let mut cached_preview = preview_path;
                            let ocr_target: Option<std::path::PathBuf> = if needs_ocr
                                && page_allow_ml
                            {
                                if is_note {
                                    let tmp = crate::adapters::fs::text_extract::render_note_page_for_ocr_temp(
                                    &entry.path,
                                    page_no,
                                    note_bin,
                                );
                                    temp_ocr_file = tmp.clone();
                                    tmp
                                } else {
                                    if let Some(rendered) =
                                        crate::adapters::fs::text_extract::render_pdf_page(
                                            &entry.path,
                                            page_no,
                                            &self.cfg.state_dir,
                                        )
                                    {
                                        cached_preview = rendered;
                                    }
                                    if cached_preview.is_empty() {
                                        None
                                    } else {
                                        Some(std::path::PathBuf::from(&cached_preview))
                                    }
                                }
                            } else {
                                None
                            };
                            if let Some(target_img) = ocr_target.as_deref() {
                                let _permit = self.throttle.acquire();
                                let ocr_res = if is_note {
                                    self.ocr.ocr_handwriting_boxes(target_img)
                                } else {
                                    self.ocr.ocr_boxes(target_img)
                                };
                                match ocr_res {
                                    Ok(boxes) => {
                                        let ocr_joined = boxes
                                            .into_iter()
                                            .map(|b| b.text)
                                            .collect::<Vec<_>>()
                                            .join("\n");
                                        if !ocr_joined.trim().is_empty() {
                                            if page_text.trim().is_empty() {
                                                page_text = ocr_joined;
                                            } else {
                                                page_text.push('\n');
                                                page_text.push_str(&ocr_joined);
                                            }
                                        }
                                    }
                                    Err(error) => {
                                        eprintln!(
                                        "dsearch: page OCR failed for {p_str} page {page_no}: {error}"
                                    );
                                        extraction_failed = true;
                                    }
                                }
                                if let Some(tmp) = temp_ocr_file.take() {
                                    let _ = fs::remove_file(tmp);
                                }
                                std::thread::sleep(Duration::from_millis(100));
                            } else if needs_ocr && page_text.trim().is_empty() {
                                if let Some(tmp) = temp_ocr_file.take() {
                                    let _ = fs::remove_file(tmp);
                                }
                                // Only treat missing OCR as a failure if heavy ML was allowed
                                // (or render failed); when paused on battery/load, defer cleanly.
                                extraction_failed = true;
                            }
                            indexed.push((page_no, page_text, cached_preview));
                        }
                        // Preserve the last known-good page and document index if Poppler/scrvn2write
                        // or OCR fails. The next sync retries up to the attempt cap, after
                        // which we commit filename + digest so corrupt files do not spin forever.
                        if extraction_failed || indexed.is_empty() {
                            self.repo.fail_model_job(&p_str, "pdf_pages")?;
                            self.repo.record_worker_metric(
                                "pdf_index_failed",
                                pdf_started.elapsed().as_millis() as u64,
                                current_rss_bytes(),
                                indexed.len(),
                            )?;
                            if !self.repo.model_job_pending(&p_str, "pdf_pages")? {
                                let terms = extract_doc_terms(title, "", "");
                                self.repo.upsert_document(entry, title, "", false, &terms)?;
                                if !hash.is_empty() {
                                    self.repo.upsert_content_hash(
                                        &p_str,
                                        &hash,
                                        entry.size,
                                        entry.mtime,
                                    )?;
                                    content_hashes.insert(p_str.clone(), hash);
                                }
                            }
                            continue;
                        }
                        self.repo.replace_pdf_pages(&p_str, &indexed, &hash)?;
                        self.repo
                            .upsert_content_hash(&p_str, &hash, entry.size, entry.mtime)?;
                        self.repo.complete_model_job(&p_str, "pdf_pages")?;
                        self.repo.record_worker_metric(
                            if is_note { "note_index" } else { "pdf_index" },
                            pdf_started.elapsed().as_millis() as u64,
                            current_rss_bytes(),
                            indexed.len(),
                        )?;
                        content_hashes.insert(p_str.clone(), hash.clone());
                        indexed
                            .iter()
                            .map(|(n, text, _)| format!("[Page {n}] {text}"))
                            .collect::<Vec<_>>()
                            .join("\n")
                    }
                } else {
                    self.extractor.extract_text(&entry.path, entry.size)
                };
                let has_body = !body.trim().is_empty();
                let terms = extract_doc_terms(title, &body, "");
                self.repo
                    .upsert_document(entry, title, &body, has_body, &terms)?;
                if allow_heavy_ml && self.cfg.embeddings_enabled && has_body {
                    let _permit = self.throttle.acquire();
                    match self.embeddings.embed_document(&body) {
                        Ok(vector) => {
                            let embed_hash = current_hash
                                .clone()
                                .or_else(|| hash_file_blake3(&entry.path).ok());
                            if let Some(hash) = embed_hash.as_deref() {
                                self.repo.upsert_embedding(
                                    &p_str,
                                    TEXT_MODEL_ID,
                                    "text",
                                    &vector,
                                    hash,
                                )?;
                            }
                        }
                        Err(error) => {
                            eprintln!("dsearch: document embedding failed for {p_str}: {error}")
                        }
                    }
                }
                updated += 1;
            }
        }

        self.repo
            .rebuild_sparse_index_if_needed(updated > 0 || moved > 0 || removed > 0)?;
        if updated > 0 || moved > 0 || removed > 0 {
            self.repo.record_worker_metric(
                "document_sync",
                sync_started.elapsed().as_millis() as u64,
                current_rss_bytes(),
                updated,
            )?;
        }

        write_compat_files(&self.cfg.cache_txt, &self.cfg.rev_file, &entries)?;

        let bg_spawned = if spawn_images && pending_images > 0 && allow_heavy_ml {
            self.spawn_background_image_sync()
        } else {
            false
        };
        let _ = self.unload_idle_models();

        Ok(SyncSummary {
            total: entries.len(),
            updated,
            moved,
            removed,
            pending_images,
            image_worker_started: bg_spawned,
        })
    }

    pub fn sync_images(&self, retag: bool, limit: usize) -> Result<String> {
        if !self.cfg.settings.indexing.images.enabled {
            return Ok(json!({ "status": "disabled", "processed": 0 }).to_string());
        }
        let guard = self.heavy_ml_guard();
        if guard.paused {
            return Ok(json!({
                "status": "paused",
                "reason": guard.reason,
                "on_battery": guard.on_battery,
                "load_per_core": guard.load_per_core,
                "processed": 0
            })
            .to_string());
        }
        if self.is_image_sync_running() {
            return Ok(json!({ "status": "already_running" }).to_string());
        }

        fs::create_dir_all(&self.cfg.state_dir)?;
        fs::write(&self.cfg.img_lock_path, std::process::id().to_string())?;

        let run_result = (|| -> Result<usize> {
            apply_background_priority(
                self.cfg.settings.resources.nice_level,
                self.cfg.settings.resources.ionice_idle,
            );

            let entries = self.scanner.scan(
                self.cfg.settings.search.scan_max_depth,
                self.cfg.settings.search.scan_max_results,
            );
            let img_cached = self.repo.load_image_cache()?;
            let text_embedded = if self.cfg.embeddings_enabled {
                self.repo.load_embedded_paths(TEXT_MODEL_ID, "text")?
            } else {
                HashSet::new()
            };
            let clip_embedded = if self.cfg.embeddings_enabled {
                self.repo.load_embedded_paths(CLIP_MODEL_ID, "clip")?
            } else {
                HashSet::new()
            };
            let mut queue: Vec<(FileEntry, bool, bool, bool)> = Vec::new();

            for entry in entries {
                if entry.is_dir || !self.extractor.is_indexable_image(&entry.path, entry.size) {
                    continue;
                }
                let p_str = entry.path.to_string_lossy().to_string();
                let clip_missing = self.cfg.embeddings_enabled && !clip_embedded.contains(&p_str);
                let text_missing = if self.cfg.embeddings_enabled {
                    let text_available = img_cached
                        .get(&p_str)
                        .map(|cached| {
                            !compose_image_body(&cached.caption_text, &cached.ocr_text)
                                .trim()
                                .is_empty()
                        })
                        .unwrap_or(false);
                    text_available && !text_embedded.contains(&p_str)
                } else {
                    false
                };
                let ocr_pending = self.repo.model_job_pending(&p_str, "image_ocr")?;
                match img_cached.get(&p_str) {
                    None => queue.push((
                        entry,
                        self.cfg.settings.indexing.images.ocr,
                        self.cfg.settings.indexing.images.captions,
                        self.cfg.embeddings_enabled,
                    )),
                    Some(ic) if ic.mtime != entry.mtime || ic.size != entry.size => {
                        queue.push((
                            entry,
                            self.cfg.settings.indexing.images.ocr,
                            self.cfg.settings.indexing.images.captions,
                            self.cfg.embeddings_enabled,
                        ));
                    }
                    Some(_ic) if ocr_pending && self.cfg.settings.indexing.images.ocr => {
                        queue.push((
                            entry,
                            true,
                            self.cfg.settings.indexing.images.captions,
                            clip_missing,
                        ));
                    }
                    Some(_ic) if clip_missing || text_missing => {
                        queue.push((entry, false, false, clip_missing));
                    }
                    Some(ic) if retag && ic.caption_text.trim().is_empty() => {
                        queue.push((entry, false, true, clip_missing));
                    }
                    _ => {}
                }
            }

            if limit > 0 && queue.len() > limit {
                queue.truncate(limit);
            }

            // Process images in sequential model phases per bounded chunk so only one
            // ML runtime (PP-OCR, captioner, MiniLM, or CLIP vision) is resident in RAM
            // at a time, and rebuild the sparse index only once after all models unload.
            let sub_batch_size = self.cfg.image_batch_size.max(1);
            let phase_chunk_size = (sub_batch_size * 8).max(16);
            let mut processed = 0usize;
            let mut paused = false;

            for chunk in queue.chunks(phase_chunk_size) {
                if self.heavy_ml_guard().paused {
                    break;
                }
                let _permit = self.throttle.acquire();
                let chunk_started = Instant::now();

                // Phase 1: OCR (only PP-OCR loaded). Claim jobs per sub-batch so an
                // early battery/load pause never leaves unattempted jobs stuck in processing.
                let mut claimed = HashSet::new();
                let mut ocr_map: HashMap<String, String> = HashMap::new();
                let ocr_candidates: Vec<String> = chunk
                    .iter()
                    .filter(|(_, need_ocr, _, _)| *need_ocr)
                    .map(|(entry, _, _, _)| entry.path.to_string_lossy().to_string())
                    .collect();

                if !ocr_candidates.is_empty() {
                    for sub in ocr_candidates.chunks(sub_batch_size) {
                        if self.heavy_ml_guard().paused {
                            paused = true;
                            break;
                        }
                        let mut targets = Vec::new();
                        for path in sub {
                            self.repo.enqueue_model_job(path, "image_ocr")?;
                            if self.repo.claim_model_job(path, "image_ocr")? {
                                claimed.insert(path.clone());
                                targets.push(path.clone());
                            }
                        }
                        if !targets.is_empty() {
                            ocr_map.extend(self.ocr.batch_ocr_text(&targets));
                        }
                    }
                    self.ocr.force_unload_models();
                    trim_process_heap();
                }

                // Only advance items whose OCR (when needed) was actually claimed and run.
                let active_items: Vec<&(FileEntry, bool, bool, bool)> = chunk
                    .iter()
                    .filter(|(entry, need_ocr, _, _)| {
                        let p_str = entry.path.to_string_lossy();
                        if *need_ocr {
                            claimed.contains(p_str.as_ref())
                        } else {
                            !paused
                        }
                    })
                    .collect();

                // Phase 2: Captioning (only captioner loaded).
                let mut cap_map: HashMap<String, String> = HashMap::new();
                let cap_candidates: Vec<String> = active_items
                    .iter()
                    .filter(|(_, _, need_cap, _)| *need_cap)
                    .map(|(entry, _, _, _)| entry.path.to_string_lossy().to_string())
                    .collect();
                if !cap_candidates.is_empty() && !paused {
                    for sub in cap_candidates.chunks(sub_batch_size) {
                        if self.heavy_ml_guard().paused {
                            paused = true;
                            break;
                        }
                        cap_map.extend(self.captioner.batch_captions(sub));
                    }
                    self.captioner.force_unload_captioner();
                    trim_process_heap();
                }

                // Persist OCR/caption metadata and queue embedding work for the next phases.
                let mut text_embed_targets: Vec<(String, String, String)> = Vec::new();
                let mut clip_embed_targets: Vec<(PathBuf, String, String)> = Vec::new();
                let mut chunk_processed = 0usize;

                for (entry, need_ocr, need_cap, need_clip) in &active_items {
                    let p_str = entry.path.to_string_lossy().to_string();
                    let prev_ic = img_cached.get(&p_str);
                    // A missing map entry means inference failed. Preserve any
                    // previous OCR text, but still retain an independent CLIP vector
                    // and successful caption so one failed model cannot block retrieval.
                    let ocr_failed = *need_ocr && !ocr_map.contains_key(&p_str);
                    if ocr_failed {
                        eprintln!("dsearch: image OCR failed; leaving {} pending", p_str);
                    }
                    let ocr_txt = if *need_ocr && !ocr_failed {
                        ocr_map.get(&p_str).cloned().unwrap_or_default()
                    } else {
                        prev_ic.map(|c| c.ocr_text.clone()).unwrap_or_default()
                    };
                    let cap_txt = if *need_cap && cap_map.contains_key(&p_str) {
                        cap_map.get(&p_str).cloned().unwrap_or_default()
                    } else {
                        prev_ic.map(|c| c.caption_text.clone()).unwrap_or_default()
                    };

                    let title = entry
                        .path
                        .file_name()
                        .and_then(|n| n.to_str())
                        .unwrap_or(&p_str);
                    let body = compose_image_body(&cap_txt, &ocr_txt);
                    let has_body = !body.is_empty();
                    let terms = extract_doc_terms(title, &ocr_txt, &cap_txt);

                    self.repo.upsert_image_cache(&CachedImage {
                        path: p_str.clone(),
                        mtime: entry.mtime,
                        size: entry.size,
                        ocr_text: ocr_txt,
                        caption_text: cap_txt,
                    })?;
                    self.repo
                        .upsert_document(entry, title, &body, has_body, &terms)?;

                    if self.cfg.embeddings_enabled {
                        let hash = hash_file_blake3(&entry.path).unwrap_or_default();
                        if has_body {
                            text_embed_targets.push((p_str.clone(), body, hash.clone()));
                        }
                        if *need_clip {
                            clip_embed_targets.push((entry.path.clone(), p_str.clone(), hash));
                        }
                    }

                    if *need_ocr {
                        if ocr_failed {
                            self.repo.fail_model_job(&p_str, "image_ocr")?;
                        } else {
                            self.repo.complete_model_job(&p_str, "image_ocr")?;
                        }
                    }
                    chunk_processed += 1;
                }

                // Phase 3: Text embeddings (only MiniLM loaded).
                if self.cfg.embeddings_enabled && !text_embed_targets.is_empty() && !paused {
                    for (p_str, body, hash) in &text_embed_targets {
                        if self.heavy_ml_guard().paused {
                            paused = true;
                            break;
                        }
                        match self.embeddings.embed_document(body) {
                            Ok(vector) => self.repo.upsert_embedding(
                                p_str,
                                TEXT_MODEL_ID,
                                "text",
                                &vector,
                                hash,
                            )?,
                            Err(error) => eprintln!(
                                "dsearch: image text embedding failed for {p_str}: {error}"
                            ),
                        }
                    }
                    self.embeddings.force_unload_models();
                    trim_process_heap();
                }

                // Phase 4: CLIP vision embeddings (only CLIP vision loaded, batched).
                if self.cfg.embeddings_enabled && !clip_embed_targets.is_empty() && !paused {
                    let clip_batch_size = sub_batch_size.max(2);
                    for sub in clip_embed_targets.chunks(clip_batch_size) {
                        if self.heavy_ml_guard().paused {
                            paused = true;
                            break;
                        }
                        let paths: Vec<PathBuf> =
                            sub.iter().map(|(path, _, _)| path.clone()).collect();
                        let results = self.embeddings.embed_images(&paths);
                        for ((_, p_str, hash), result) in sub.iter().zip(results) {
                            match result {
                                Ok(vector) => self.repo.upsert_embedding(
                                    p_str,
                                    CLIP_MODEL_ID,
                                    "clip",
                                    &vector,
                                    hash,
                                )?,
                                Err(error) => {
                                    eprintln!(
                                        "dsearch: image embedding failed for {p_str}: {error}"
                                    )
                                }
                            }
                        }
                    }
                    self.embeddings.force_unload_models();
                    trim_process_heap();
                }

                processed += chunk_processed;
                if chunk_processed > 0 {
                    self.repo.record_worker_metric(
                        "image_sync_batch",
                        chunk_started.elapsed().as_millis() as u64,
                        current_rss_bytes(),
                        chunk_processed,
                    )?;
                    bump_revision(&self.cfg.rev_file);
                }
                if paused {
                    break;
                }
                // Yield briefly between chunks to keep laptop thermals and fans calm.
                std::thread::sleep(Duration::from_millis(200));
            }

            // Phase 5: Rebuild sparse TF-IDF postings once with all ML models unloaded.
            self.ocr.force_unload_models();
            self.captioner.force_unload_captioner();
            self.embeddings.force_unload_models();
            trim_process_heap();
            if processed > 0 {
                self.repo.rebuild_sparse_index_if_needed(true)?;
                bump_revision(&self.cfg.rev_file);
            }

            Ok(processed)
        })();

        let _ = fs::remove_file(&self.cfg.img_lock_path);
        let processed = run_result?;
        Ok(json!({ "status": "done", "processed": processed }).to_string())
    }

    pub fn stats(&self) -> Result<IndexStats> {
        self.repo.stats(self.is_image_sync_running())
    }

    pub fn is_image_sync_running(&self) -> bool {
        let Ok(raw) = fs::read_to_string(&self.cfg.img_lock_path) else {
            return false;
        };
        let Ok(pid) = raw.trim().parse::<i32>() else {
            let _ = fs::remove_file(&self.cfg.img_lock_path);
            return false;
        };
        if crate::platform::process_alive(pid) {
            return true;
        }
        let _ = fs::remove_file(&self.cfg.img_lock_path);
        false
    }

    fn spawn_background_image_sync(&self) -> bool {
        if self.is_image_sync_running() {
            return false;
        }
        let Ok(exe) = std::env::current_exe() else {
            return false;
        };
        let mut command = Command::new(exe);
        command
            .args(["index", "sync-images"])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        crate::platform::detach(&mut command);
        match command.spawn() {
            Ok(mut child) => {
                // Reap the short-lived worker so completed runs do not accumulate zombies.
                std::thread::spawn(move || {
                    let _ = child.wait();
                });
                true
            }
            Err(_) => false,
        }
    }
}

pub fn trim_process_heap() {
    #[cfg(target_os = "linux")]
    unsafe {
        libc::malloc_trim(0);
    }
}

pub fn write_compat_files(cache_txt: &Path, rev_file: &Path, entries: &[FileEntry]) -> Result<()> {
    let mut out = String::with_capacity(entries.len() * 48);
    for e in entries {
        out.push_str(&e.path.to_string_lossy());
        if e.is_dir {
            out.push('/');
        }
        out.push('\n');
    }
    let tmp = cache_txt.with_extension("txt.tmp");
    fs::write(&tmp, out)?;
    fs::rename(&tmp, cache_txt)?;
    bump_revision(rev_file);
    Ok(())
}

pub fn rewrite_compat_from_db(
    cache_txt: &Path,
    rev_file: &Path,
    repo: &dyn IndexRepository,
) -> Result<()> {
    let rows = repo.all_indexed_paths()?;
    let mut out = String::with_capacity(rows.len() * 48);
    for (path, is_dir) in rows {
        out.push_str(&path);
        if is_dir {
            out.push('/');
        }
        out.push('\n');
    }
    let tmp = cache_txt.with_extension("txt.tmp");
    fs::write(&tmp, out)?;
    fs::rename(&tmp, cache_txt)?;
    bump_revision(rev_file);
    Ok(())
}

pub fn bump_revision(rev_file: &Path) {
    let ts = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis();
    let tmp = rev_file.with_extension("rev.tmp");
    if fs::write(&tmp, format!("{ts}\n")).is_ok() {
        let _ = fs::rename(&tmp, rev_file);
    }
}

/// Stream files through BLAKE3 so large PDFs and images do not need to be
/// loaded into RAM. The digest is stored separately from mtime/size metadata.
fn hash_file_blake3(path: &Path) -> std::io::Result<String> {
    let mut file = File::open(path)?;
    let mut hasher = blake3::Hasher::new();
    let mut buffer = [0u8; 64 * 1024];
    loop {
        let read = file.read(&mut buffer)?;
        if read == 0 {
            break;
        }
        hasher.update(&buffer[..read]);
    }
    Ok(hasher.finalize().to_hex().to_string())
}

#[cfg(test)]
mod integration_tests {
    use super::*;
    use crate::adapters::ml::embeddings::{CLIP_MODEL_ID, TEXT_MODEL_ID};
    use crate::adapters::sqlite::repo::SqliteIndexRepository;
    use crate::application::query_service::QueryService;
    use crate::domain::document::FileEntry;
    use crate::ports::extractor::{EmbeddingProvider, OcrProvider};
    use crate::ports::repository::IndexRepository;
    use std::collections::HashMap;
    use std::path::PathBuf;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::time::{SystemTime, UNIX_EPOCH};

    struct FixtureScanner(Vec<FileEntry>);
    impl FileScanner for FixtureScanner {
        fn scan(&self, _max_depth: usize, _max_results: usize) -> Vec<FileEntry> {
            self.0.clone()
        }
    }

    struct FixtureExtractor;
    impl TextExtractor for FixtureExtractor {
        fn extract_text(&self, path: &Path, _size: u64) -> String {
            std::fs::read_to_string(path).unwrap_or_default()
        }
        fn is_indexable_image(&self, path: &Path, size: u64) -> bool {
            path.extension().and_then(|e| e.to_str()) == Some("png") && size >= 10_000
        }
    }

    struct FixtureModels {
        ocr_attempts: AtomicUsize,
    }
    impl OcrProvider for FixtureModels {
        fn batch_ocr_text(&self, paths: &[String]) -> HashMap<String, String> {
            if self.ocr_attempts.fetch_add(1, Ordering::SeqCst) == 0 {
                return HashMap::new();
            }
            paths
                .iter()
                .map(|p| (p.clone(), "thermal chart".into()))
                .collect()
        }
        fn ocr_boxes(&self, _image_path: &Path) -> Result<Vec<crate::domain::ocr::layout::OcrBox>> {
            Ok(Vec::new())
        }
    }
    impl CaptionProvider for FixtureModels {
        fn batch_captions(&self, paths: &[String]) -> HashMap<String, String> {
            paths
                .iter()
                .map(|p| (p.clone(), "engineering diagram".into()))
                .collect()
        }
    }
    impl EmbeddingProvider for FixtureModels {
        fn embed_document(&self, text: &str) -> Result<Vec<f32>> {
            if text.trim().is_empty() {
                return Err(crate::error::DsearchError::InvalidInput("empty".into()));
            }
            Ok(vec![1.0, 0.0, 0.0])
        }
        fn embed_clip_text(&self, _text: &str) -> Result<Vec<f32>> {
            Ok(vec![1.0, 0.0, 0.0])
        }
        fn embed_image(&self, _path: &Path) -> Result<Vec<f32>> {
            Ok(vec![1.0, 0.0, 0.0])
        }
    }

    struct UnavailableEmbeddings;
    impl EmbeddingProvider for UnavailableEmbeddings {
        fn embed_document(&self, _text: &str) -> Result<Vec<f32>> {
            Err(crate::error::DsearchError::ExternalTool(
                "embedding model unavailable".into(),
            ))
        }
        fn embed_clip_text(&self, _text: &str) -> Result<Vec<f32>> {
            Err(crate::error::DsearchError::ExternalTool(
                "CLIP model unavailable".into(),
            ))
        }
        fn embed_image(&self, _path: &Path) -> Result<Vec<f32>> {
            Err(crate::error::DsearchError::ExternalTool(
                "image model unavailable".into(),
            ))
        }
    }

    fn entry(path: PathBuf) -> FileEntry {
        let metadata = path.metadata().unwrap();
        let (dev, ino) = crate::platform::file_identity(&path, &metadata);
        FileEntry {
            path,
            mtime: metadata
                .modified()
                .unwrap()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_secs() as i64,
            size: metadata.len(),
            is_dir: false,
            dev,
            ino,
        }
    }

    #[test]
    fn sync_indexes_documents_images_vectors_and_fuses_search() {
        let nonce = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let root = std::env::temp_dir().join(format!("dsearch-e2e-{}-{nonce}", std::process::id()));
        let state = root.join("state");
        std::fs::create_dir_all(&root).unwrap();
        std::fs::write(
            root.join("lecture.txt"),
            "Heat transfer and thermal resistance",
        )
        .unwrap();
        std::fs::write(root.join("diagram.png"), vec![7u8; 20_000]).unwrap();

        let entries = vec![
            entry(root.join("lecture.txt")),
            entry(root.join("diagram.png")),
        ];
        let scanner = FixtureScanner(entries);
        let extractor = FixtureExtractor;
        let models = FixtureModels {
            ocr_attempts: AtomicUsize::new(0),
        };
        let mut settings = crate::config::DsearchSettings::default();
        settings.resources.pause_on_battery = false;
        settings.resources.max_cpu_load_per_core = 0.0;
        let cfg = AppConfig {
            config_path: state.join("config.toml"),
            state_dir: state.clone(),
            db_path: state.join("index.db"),
            cache_txt: state.join("files.txt"),
            rev_file: state.join("index.rev"),
            img_lock_path: state.join("images.pid"),
            daemon_pid_path: state.join("daemon.pid"),
            daemon_state_path: state.join("daemon-state.json"),
            models_dir: root.join("models"),
            search_roots: vec![root.clone()],
            embeddings_enabled: true,
            inference_threads: 2,
            image_batch_size: 2,
            pdf_page_limit: 50,
            settings,
        };
        let repo = SqliteIndexRepository::open(&cfg.db_path).unwrap();
        let service =
            SyncService::new(&cfg, &repo, &scanner, &extractor, &models, &models, &models);

        let first = service.sync(false).unwrap();
        assert_eq!(first.updated, 2);
        assert_eq!(first.pending_images, 1);
        let image_sync = service.sync_images(false, 0).unwrap();
        assert!(image_sync.contains("\"processed\":1"));
        assert!(repo
            .model_job_pending(&root.join("diagram.png").to_string_lossy(), "image_ocr")
            .unwrap());
        let retry_sync = service.sync_images(false, 0).unwrap();
        assert!(retry_sync.contains("\"processed\":1"));
        assert!(!repo
            .model_job_pending(&root.join("diagram.png").to_string_lossy(), "image_ocr")
            .unwrap());

        let text_vectors = repo
            .semantic_search(&[1.0, 0.0, 0.0], TEXT_MODEL_ID, "text", 10)
            .unwrap();
        assert!(text_vectors
            .iter()
            .any(|hit| hit.path.ends_with("lecture.txt")));
        let image_vectors = repo
            .semantic_search(&[1.0, 0.0, 0.0], CLIP_MODEL_ID, "clip", 10)
            .unwrap();
        assert!(image_vectors
            .iter()
            .any(|hit| hit.path.ends_with("diagram.png")));

        let query = QueryService::new(&repo, &models);
        let hits = query.search("thermal resistance", 10, "all", true).unwrap();
        assert!(hits.iter().any(|hit| hit.path.ends_with("lecture.txt")));
        let image_hits = query.search_image(&root.join("diagram.png"), 10).unwrap();
        assert!(image_hits
            .iter()
            .any(|hit| hit.path.ends_with("diagram.png")));

        // A missing optional model must degrade to lexical retrieval, not an error.
        let unavailable = UnavailableEmbeddings;
        let lexical_fallback = QueryService::new(&repo, &unavailable);
        let fallback_hits = lexical_fallback
            .search("thermal resistance", 10, "all", true)
            .unwrap();
        assert!(fallback_hits
            .iter()
            .any(|hit| hit.path.ends_with("lecture.txt")));

        // Preserve the scanner's original size/mtime metadata while changing
        // the bytes. The BLAKE3 digest must still trigger re-indexing.
        std::fs::write(
            root.join("lecture.txt"),
            "Mass transfer and thermal resistance",
        )
        .unwrap();
        let changed = service.sync(false).unwrap();
        assert_eq!(changed.updated, 1);
        let mass_hits = repo.search("mass transfer", 10, "all").unwrap();
        assert!(mass_hits
            .iter()
            .any(|hit| hit.path.ends_with("lecture.txt")));

        let unchanged = service.sync(false).unwrap();
        assert_eq!(
            unchanged.updated, 0,
            "unchanged files should not be re-embedded"
        );

        // Binary/empty-body files and 0-byte PDFs must not trigger infinite
        // re-indexing or PDF retry loops when embeddings are enabled.
        std::fs::write(root.join("notes.scrvn"), b"").unwrap();
        std::fs::write(root.join("empty.pdf"), b"").unwrap();
        let entries_with_empty = vec![
            entry(root.join("lecture.txt")),
            entry(root.join("diagram.png")),
            entry(root.join("notes.scrvn")),
            entry(root.join("empty.pdf")),
        ];
        let scanner2 = FixtureScanner(entries_with_empty);
        let service2 = SyncService::new(
            &cfg, &repo, &scanner2, &extractor, &models, &models, &models,
        );
        let added = service2.sync(false).unwrap();
        assert!(added.updated >= 2);
        let steady = service2.sync(false).unwrap();
        assert_eq!(
            steady.updated, 0,
            "empty-body files and 0-byte PDFs must stay quiescent on subsequent syncs"
        );
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn sync_images_unloads_models_between_phases_and_batches_clip() {
        use std::sync::Mutex;

        struct PhaseTracker {
            events: Mutex<Vec<&'static str>>,
        }
        impl PhaseTracker {
            fn push(&self, event: &'static str) {
                self.events.lock().unwrap().push(event);
            }
        }
        impl OcrProvider for PhaseTracker {
            fn batch_ocr_text(&self, paths: &[String]) -> HashMap<String, String> {
                self.push("ocr");
                paths
                    .iter()
                    .map(|p| (p.clone(), "detected text".into()))
                    .collect()
            }
            fn ocr_boxes(
                &self,
                _image_path: &Path,
            ) -> Result<Vec<crate::domain::ocr::layout::OcrBox>> {
                Ok(Vec::new())
            }
            fn force_unload_models(&self) -> usize {
                self.push("unload_ocr");
                1
            }
        }
        impl CaptionProvider for PhaseTracker {
            fn batch_captions(&self, paths: &[String]) -> HashMap<String, String> {
                self.push("caption");
                paths
                    .iter()
                    .map(|p| (p.clone(), "caption".into()))
                    .collect()
            }
            fn force_unload_captioner(&self) -> usize {
                self.push("unload_caption");
                1
            }
        }
        impl EmbeddingProvider for PhaseTracker {
            fn embed_document(&self, _text: &str) -> Result<Vec<f32>> {
                self.push("embed_text");
                Ok(vec![1.0, 0.0, 0.0])
            }
            fn embed_clip_text(&self, _text: &str) -> Result<Vec<f32>> {
                Ok(vec![1.0, 0.0, 0.0])
            }
            fn embed_image(&self, _path: &Path) -> Result<Vec<f32>> {
                self.push("embed_image_single");
                Ok(vec![0.0, 1.0, 0.0])
            }
            fn embed_images(&self, paths: &[PathBuf]) -> Vec<Result<Vec<f32>>> {
                self.push("embed_images_batch");
                paths.iter().map(|_| Ok(vec![0.0, 1.0, 0.0])).collect()
            }
            fn force_unload_models(&self) -> usize {
                self.push("unload_embed");
                1
            }
        }

        let nonce = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let root =
            std::env::temp_dir().join(format!("dsearch-phases-{}-{nonce}", std::process::id()));
        let state = root.join("state");
        std::fs::create_dir_all(&root).unwrap();
        let img1 = root.join("one.png");
        let img2 = root.join("two.png");
        let img3 = root.join("three.png");
        std::fs::write(&img1, vec![1u8; 20_000]).unwrap();
        std::fs::write(&img2, vec![2u8; 20_000]).unwrap();
        std::fs::write(&img3, vec![3u8; 20_000]).unwrap();

        let scanner = FixtureScanner(vec![entry(img1), entry(img2), entry(img3)]);
        let extractor = FixtureExtractor;
        let tracker = PhaseTracker {
            events: Mutex::new(Vec::new()),
        };
        let mut settings = crate::config::DsearchSettings::default();
        settings.indexing.images.captions = true;
        settings.resources.pause_on_battery = false;
        settings.resources.max_cpu_load_per_core = 0.0;
        let cfg = AppConfig {
            config_path: state.join("config.toml"),
            state_dir: state.clone(),
            db_path: state.join("index.db"),
            cache_txt: state.join("files.txt"),
            rev_file: state.join("index.rev"),
            img_lock_path: state.join("images.pid"),
            daemon_pid_path: state.join("daemon.pid"),
            daemon_state_path: state.join("daemon-state.json"),
            models_dir: root.join("models"),
            search_roots: vec![root.clone()],
            embeddings_enabled: true,
            inference_threads: 2,
            image_batch_size: 2,
            pdf_page_limit: 50,
            settings,
        };
        let repo = SqliteIndexRepository::open(&cfg.db_path).unwrap();
        let service = SyncService::new(
            &cfg, &repo, &scanner, &extractor, &tracker, &tracker, &tracker,
        );

        let res = service.sync_images(false, 0).unwrap();
        assert!(res.contains("\"processed\":3"));

        let events = tracker.events.lock().unwrap().clone();
        let first_unload_ocr = events.iter().position(|e| *e == "unload_ocr").unwrap();
        let first_caption = events.iter().position(|e| *e == "caption").unwrap();
        let first_unload_caption = events.iter().position(|e| *e == "unload_caption").unwrap();
        let first_embed_text = events.iter().position(|e| *e == "embed_text").unwrap();
        let unload_embed_after_text = events
            .iter()
            .skip(first_embed_text)
            .position(|e| *e == "unload_embed")
            .unwrap()
            + first_embed_text;
        let first_embed_clip = events
            .iter()
            .position(|e| *e == "embed_images_batch")
            .unwrap();

        assert!(first_unload_ocr < first_caption);
        assert!(first_unload_caption < first_embed_text);
        assert!(unload_embed_after_text < first_embed_clip);
        assert!(!events.contains(&"embed_image_single"));

        std::fs::remove_dir_all(root).unwrap();
    }
}

fn current_rss_bytes() -> u64 {
    crate::platform::current_rss_bytes()
}
