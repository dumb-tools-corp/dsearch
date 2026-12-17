module app

import json2
import net.unix
import os
import strings
import time
import config
import domain
import fs
import ml
import store

pub struct QueryRequest {
pub:
	raw_query     string
	limit         int
	mode          string
	semantic      bool
	image_path    string
	with_previews bool
}

@[manualfree]
fn read_line_conn(mut conn unix.StreamConn) !string {
	mut sb := strings.new_builder(512)
	mut buf := [4096]u8{}
	mut view := unsafe { (&u8(&buf[0])).vbytes(4096) }
	for {
		n := conn.read(mut view) or { break }
		if n <= 0 {
			break
		}
		mut nl := -1
		for i := 0; i < n; i++ {
			if buf[i] == `\n` {
				nl = i
				break
			}
		}
		if nl >= 0 {
			if nl > 0 {
				sb.write(view[..nl]) or {}
			}
			break
		}
		sb.write(view[..n]) or {}
	}
	return sb.str()
}

// Fast client call to the warm daemon Unix socket (~10-18ms for full hybrid semantic search!).
pub fn query_via_daemon(sock_path string, req &QueryRequest) ?[]domain.SearchHit {
	if !os.exists(sock_path) {
		return none
	}
	mut conn := unix.connect_stream(sock_path) or { return none }
	defer {
		conn.close() or {}
	}
	conn.set_read_timeout(3 * time.second)
	conn.set_write_timeout(1 * time.second)
	conn.write_string(json2.encode(req) + '\n') or { return none }
	line := read_line_conn(mut conn) or { return none }
	if line.len == 0 {
		return none
	}
	mut hits := json2.decode[[]domain.SearchHit](line) or { return none }
	for mut h in hits {
		if h.explain.channels.len > 0 || h.explain.final_score > 0.0 {
			h.has_explain = true
		}
	}
	return hits
}

fn needs_preview_render(hits []domain.SearchHit) bool {
	for hit in hits {
		if hit.preview.len == 0 && !hit.is_dir && (hit.page > 0
			|| fs.is_note_document_path(hit.path) || fs.is_office_document_path(hit.path)) {
			return true
		}
	}
	return false
}

// Background Unix-socket server inside `dsearch daemon`: keeps MiniLM warm in RAM
// while actively queried (~4ms inference) and auto-unloads after 30s idle (~10MB RSS).
pub fn serve_query_socket(cfg &config.AppConfig) {
	os.rm(cfg.query_sock_path) or {}
	mut listener := unix.listen_stream(cfg.query_sock_path) or {
		eprintln('dsearch: query socket listen failed: ${err}')
		return
	}
	defer {
		listener.close() or {}
		os.rm(cfg.query_sock_path) or {}
	}
	listener.set_accept_timeout(2 * time.second)

	mut repo_open := false
	mut repo := store.SqliteIndexRepository{}
	threads := if cfg.settings.models.inference_threads > 0 {
		cfg.settings.models.inference_threads
	} else {
		2
	}
	mut engine := ml.new_ml_engine(cfg.models_dir, cfg.settings.models.ocr_printed, cfg.settings.models.ocr_handwriting,
		threads)
	defer {
		engine.free()
		if repo_open {
			repo.close()
		}
	}

	mut last_query_sec := unix_now()
	mut models_loaded := false
	idle_unload_secs := u64(30)

	for daemon_is_running() {
		mut conn := listener.accept() or {
			if (models_loaded || repo_open) && unix_now() - last_query_sec >= idle_unload_secs {
				if models_loaded {
					engine.force_unload_all()
					models_loaded = false
				}
				if repo_open {
					repo.close()
					repo_open = false
				}
				trim_process_heap()
			}
			continue
		}
		if !repo_open && os.is_file(cfg.db_path) {
			if r := store.open_repo_readonly(cfg.db_path) {
				repo = r
				repo_open = true
			}
		}
		if repo_open {
			handle_query_conn(mut conn, cfg, &repo, &engine)
			last_query_sec = unix_now()
			models_loaded = true
		} else {
			conn.close() or {}
		}
	}
}

fn finish_conn_with_previews(mut conn unix.StreamConn, mut hits []domain.SearchHit, state_dir string, note_bin string) {
	for mut hit in hits {
		if hit.preview.len == 0 && !hit.is_dir && (hit.page > 0
			|| fs.is_note_document_path(hit.path) || fs.is_office_document_path(hit.path)) {
			if prev := fs.render_document_preview(hit.path, hit.page, state_dir, note_bin) {
				hit.preview = prev
			}
		}
	}
	conn.write_string(json2.encode(hits) + '\n') or {}
	conn.close() or {}
}

fn handle_query_conn(mut conn unix.StreamConn, cfg &config.AppConfig, repo &store.SqliteIndexRepository, engine &ml.MlEngine) {
	conn.set_read_timeout(2 * time.second)
	line := read_line_conn(mut conn) or {
		conn.close() or {}
		return
	}
	req := json2.decode[QueryRequest](line) or {
		conn.close() or {}
		return
	}
	qsvc := QueryService{
		repo: repo
		ml:   engine
	}
	mut hits := if req.image_path.len > 0 {
		qsvc.search_image(req.image_path, req.limit) or { []domain.SearchHit{} }
	} else {
		parsed := domain.parse_query(req.raw_query)
		qsvc.search_parsed(&parsed, req.limit, req.mode, req.semantic) or { []domain.SearchHit{} }
	}
	// Render uncached document/note previews off the accept loop so fast queries never stall!
	if req.with_previews && needs_preview_render(hits) {
		state_dir := cfg.state_dir
		note_bin := cfg.settings.indexing.notes.binary
		spawn finish_conn_with_previews(mut conn, mut hits, state_dir, note_bin)
		return
	}
	conn.write_string(json2.encode(hits) + '\n') or {}
	conn.close() or {}
}
