module cli

import os
import strings
import config
import fs
import ml

const ansi_reset = '\x1b[0m'
const ansi_bold = '\x1b[1m'
const ansi_dim = '\x1b[2m'
const ansi_green = '\x1b[32m'
const ansi_yellow = '\x1b[33m'
const ansi_red = '\x1b[31m'

fn home_short(p string) string {
	home := os.getenv_opt('HOME') or { '' }
	return if home.len > 0 && p.starts_with(home) { '~' + p[home.len..] } else { p }
}

fn format_bytes(b u64) string {
	return if b >= 1_073_741_824 {
		'${f64(b) / 1_073_741_824.0:.1f} GB'
	} else if b >= 1_048_576 {
		'${f64(b) / 1_048_576.0:.1f} MB'
	} else if b >= 1024 {
		'${f64(b) / 1024.0:.1f} KB'
	} else {
		'${b} B'
	}
}

fn make_engine(cfg &config.AppConfig) ml.MlEngine {
	return ml.new_ml_engine(cfg.models_dir, cfg.settings.models.ocr_printed, cfg.settings.models.ocr_handwriting,
		cfg.settings.models.inference_threads)
}

fn make_extractor(cfg &config.AppConfig) fs.CompositeTextExtractor {
	return fs.CompositeTextExtractor{
		pdf:            cfg.settings.indexing.pdf
		images:         cfg.settings.indexing.images
		notes:          cfg.settings.indexing.notes
		documents:      cfg.settings.indexing.documents
		max_text_chars: cfg.settings.indexing.max_text_chars
	}
}

fn make_scanner(cfg &config.AppConfig) fs.WalkDirScanner {
	return fs.new_scanner(cfg.search_roots, cfg.settings.search.excluded_directories,
		cfg.settings.search.excluded_extensions, cfg.settings.search.include_hidden)
}

fn parse_limit_flag(args []string) int {
	for i := 0; i + 1 < args.len; i++ {
		if args[i] in ['--limit', '-n'] {
			return args[i + 1].int()
		}
	}
	return 0
}

fn flush_highlight(mut out strings.Builder, mut cur []rune, tok_set map[string]bool) {
	if cur.len == 0 {
		return
	}
	word := cur.string()
	lower := word.to_lower()
	mut matched := tok_set[lower]
	if !matched && lower.runes().len >= 4 {
		for k, _ in tok_set {
			if k.runes().len >= 4 && lower.starts_with(k) {
				matched = true
				break
			}
		}
	}
	out.write_string(if matched { '${ansi_bold}${ansi_yellow}${word}${ansi_reset}' } else { word })
	cur.clear()
}

fn highlight_snippet(snip string, query_tokens []string, use_color bool) string {
	if !use_color || query_tokens.len == 0 || snip.len == 0 {
		return snip
	}
	mut tok_set := map[string]bool{}
	for t in query_tokens {
		if t.runes().len >= 2 {
			tok_set[t] = true
		}
	}
	if tok_set.len == 0 {
		return snip
	}
	mut out := strings.new_builder(snip.len + 64)
	mut cur := []rune{}
	for r in snip.runes() {
		if (r >= `a` && r <= `z`) || (r >= `A` && r <= `Z`) || (r >= `0` && r <= `9`) || r == `_` {
			cur << r
		} else {
			flush_highlight(mut out, mut cur, tok_set)
			out.write_rune(r)
		}
	}
	flush_highlight(mut out, mut cur, tok_set)
	return out.str()
}
