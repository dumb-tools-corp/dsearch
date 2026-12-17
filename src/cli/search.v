module cli

import json2
import os
import time
import app
import config
import domain
import ml
import store

struct SearchOpts {
mut:
	query_parts []string
	limit       int
	mode        string = 'all'
	semantic    bool
	no_semantic bool
	explain     bool
	plain       bool
	as_json     bool
	no_color    bool
	image_path    string
	type_filter   string
	in_filter     string
	after_filter  string
	before_filter string
}

struct SearchHitJson {
	path     string
	name     string
	source   string
	score    f64
	vec      f64
	fts      f64
	coverage f64
	phrase   bool
	snippet  string
	is_dir   bool                   @[json: 'isDir']
	page     ?int                   @[omitempty]
	line     ?int                   @[omitempty]
	preview  string                 @[omitempty]
	mtime    ?i64                   @[omitempty]
	size     ?u64                   @[omitempty]
	explain  ?domain.ScoreBreakdown @[omitempty]
}

fn to_search_hit_json(h &domain.SearchHit, include_explain bool) SearchHitJson {
	return SearchHitJson{
		path:     h.path
		name:     h.name
		source:   h.source
		score:    h.score
		vec:      h.vec
		fts:      h.fts
		coverage: h.coverage
		phrase:   h.phrase
		snippet:  h.snippet
		is_dir:   h.is_dir
		page:     if h.page > 0 { h.page } else { none }
		line:     if h.line > 0 { h.line } else { none }
		preview:  h.preview
		mtime:    if h.mtime != 0 { h.mtime } else { none }
		size:     if h.size > 0 { h.size } else { none }
		explain:  if include_explain && h.has_explain { h.explain } else { none }
	}
}

fn parse_search_opts(args []string, default_limit int) !SearchOpts {
	mut opts := SearchOpts{
		limit: default_limit
	}
	for i := 0; i < args.len; i++ {
		a := args[i]
		match a {
			'-n', '--limit' {
				i++
				if i >= args.len {
					return error('missing value for ${a}')
				}
				opts.limit = if args[i].int() < 1 { 1 } else { args[i].int() }
			}
			'-m', '--mode' {
				i++
				if i >= args.len {
					return error('missing value for ${a}')
				}
				opts.mode = args[i]
			}
			'-t', '--type' {
				i++
				if i >= args.len {
					return error('missing value for ${a}')
				}
				opts.type_filter = args[i]
			}
			'--in' {
				i++
				if i >= args.len {
					return error('missing value for ${a}')
				}
				opts.in_filter = args[i]
			}
			'--after' {
				i++
				if i >= args.len {
					return error('missing value for ${a}')
				}
				opts.after_filter = args[i]
			}
			'--before' {
				i++
				if i >= args.len {
					return error('missing value for ${a}')
				}
				opts.before_filter = args[i]
			}
			'--semantic' { opts.semantic, opts.no_semantic = true, false }
			'--no-semantic' { opts.no_semantic, opts.semantic = true, false }
			'--explain' { opts.explain = true }
			'--plain' { opts.plain = true }
			'--json' { opts.as_json = true }
			'--no-color' { opts.no_color = true }
			'--image' {
				i++
				if i >= args.len {
					return error('missing value for --image')
				}
				opts.image_path = args[i]
			}
			else {
				if a.starts_with('--limit=') {
					val := a.all_after('--limit=').int()
					opts.limit = if val < 1 { 1 } else { val }
				} else if a.starts_with('--mode=') {
					opts.mode = a.all_after('--mode=')
				} else if a.starts_with('--type=') {
					opts.type_filter = a.all_after('--type=')
				} else if a.starts_with('--in=') {
					opts.in_filter = a.all_after('--in=')
				} else if a.starts_with('--after=') {
					opts.after_filter = a.all_after('--after=')
				} else if a.starts_with('--before=') {
					opts.before_filter = a.all_after('--before=')
				} else if a.starts_with('--image=') {
					opts.image_path = a.all_after('--image=')
				} else if a in ['-h', '--help'] {
					return error('HELP_SEARCH')
				} else {
					opts.query_parts << a
				}
			}
		}
	}
	return opts
}

fn print_human_hits(hits []domain.SearchHit, query_text string, explain bool, use_color bool, elapsed_ms i64) {
	if hits.len == 0 {
		println('No matches found (${elapsed_ms} ms).')
		return
	}
	q_tokens := domain.tokenize_content(query_text)
	for i, hit in hits {
		mut meta_parts := [hit.source]
		if hit.page > 0 {
			meta_parts << 'p.${hit.page}'
		}
		if hit.line > 0 {
			meta_parts << 'L${hit.line}'
		}
		if !hit.is_dir && hit.size > 0 {
			meta_parts << format_bytes(hit.size)
		}
		meta_parts << 'score ${hit.score:.1f}'
		meta := meta_parts.join(' · ')
		if use_color {
			println('${ansi_bold}${ansi_red}${i + 1}.${ansi_reset} ${ansi_bold}${hit.name}${ansi_reset} ${ansi_dim}[${meta}]${ansi_reset}')
			println('   ${ansi_green}${home_short(hit.path)}${ansi_reset}')
		} else {
			println('${i + 1}. ${hit.name} [${meta}]')
			println('   ${home_short(hit.path)}')
		}
		if hit.snippet.len > 0 {
			println('   ${highlight_snippet(hit.snippet, q_tokens, use_color)}')
		}
		if explain {
			exp := if hit.has_explain { domain.format_score_explanation(&hit.explain) } else { 'score=${hit.score:.2f}' }
			println(if use_color { '   ${ansi_dim}${exp}${ansi_reset}' } else { '   ${exp}' })
		}
		println('')
	}
	noun := if hits.len == 1 { 'result' } else { 'results' }
	summary := '${hits.len} ${noun} in ${elapsed_ms} ms'
	println(if use_color { '${ansi_dim}${summary}${ansi_reset}' } else { summary })
}

pub fn run_search(cfg &config.AppConfig, args []string, is_query_cmd bool) ! {
	opts := parse_search_opts(args, cfg.settings.search.default_limit) or {
		if err.msg() == 'HELP_SEARCH' {
			println('Usage: dsearch search [OPTIONS] <QUERY...>')
			println('  -n, --limit <N>       Maximum results (default: ${cfg.settings.search.default_limit})')
			println('  -m, --mode <MODE>     all | files | content (default: all)')
			println('  -t, --type <TYPE>     Filter entry type (event, contact, note, doc, image, pdf, ...)')
			println('      --in <DIR>        Restrict to path/source substring (or inline `in:DIR`, `-in:DIR`)')
			println('      --after <DATE>    Modified on/after YYYY[-MM[-DD]] (or inline `after:DATE`)')
			println('      --before <DATE>   Modified before YYYY[-MM[-DD]] (or inline `before:DATE`)')
			println('      --semantic        Force hybrid dense vector + lexical RRF')
			println('      --no-semantic     Disable dense vector channel (pure lexical)')
			println('      --explain         Show per-channel score breakdown')
			println('      --plain           Tab-separated output (path, source, name, snippet)')
			println('      --json            JSON array output')
			println('      --no-color        Disable ANSI colors')
			println('      --image <PATH>    Reverse image search via CLIP ViT-B/32')
			return
		}
		return err
	}

	if opts.mode !in ['all', 'files', 'content'] {
		return error('invalid --mode: ${opts.mode} (expected: all, files, content)')
	}
	if opts.image_path.len > 0 {
		resolved_img := config.expand_home(opts.image_path, os.getenv_opt('HOME') or { '' })
		if !os.is_file(resolved_img) {
			return error('image file not found: ${opts.image_path}')
		}
	}

	started := time.now()
	mut q_parts := opts.query_parts.clone()
	if opts.type_filter.len > 0 {
		q_parts << 'type:${opts.type_filter}'
	}
	if opts.in_filter.len > 0 {
		q_parts << 'in:${opts.in_filter}'
	}
	if opts.after_filter.len > 0 {
		q_parts << 'after:${opts.after_filter}'
	}
	if opts.before_filter.len > 0 {
		q_parts << 'before:${opts.before_filter}'
	}
	raw_query := q_parts.join(' ').trim_space()
	want_previews := is_query_cmd || opts.as_json
	if opts.image_path.len == 0 && is_impossible_recipe_query(raw_query) {
		run_impossible_recipe_easter_egg(&opts, want_previews)
		return
	}
	parsed := domain.parse_query(raw_query)
	use_semantic := if opts.no_semantic {
		false
	} else if opts.semantic {
		true
	} else {
		cfg.settings.indexing.embeddings_enabled
	}

	// Fast path: query warm daemon over Unix socket (~10-18ms full hybrid semantic!).
	mut hits := app.query_via_daemon(cfg.query_sock_path, &app.QueryRequest{
		raw_query:     raw_query
		limit:         opts.limit
		mode:          opts.mode
		semantic:      use_semantic
		image_path:    opts.image_path
		with_previews: want_previews
	}) or {
		// Fallback: in-process execution when daemon isn't running.
		mut repo := store.open_repo_readonly(cfg.db_path)!
		defer {
			repo.close()
		}
		mut engine := if use_semantic || opts.image_path.len > 0 {
			ml.new_ml_engine(cfg.models_dir, cfg.settings.models.ocr_printed, cfg.settings.models.ocr_handwriting,
				1)
		} else {
			ml.MlEngine{}
		}
		defer {
			engine.free()
		}
		qsvc := app.QueryService{
			repo: &repo
			ml:   &engine
		}
		mut local := if opts.image_path.len > 0 {
			qsvc.search_image(opts.image_path, opts.limit)!
		} else {
			qsvc.search_parsed(&parsed, opts.limit, opts.mode, use_semantic)!
		}
		if want_previews {
			app.populate_hit_previews(mut local, cfg)
		}
		local
	}

	elapsed_ms := (time.now() - started).milliseconds()
	if opts.plain {
		for h in hits {
			println(app.format_hit_plain(&h, opts.explain))
		}
		return
	}
	if want_previews {
		println(json2.encode(hits.map(to_search_hit_json(&it, opts.explain))))
		return
	}
	use_color := !opts.no_color && os.is_atty(1) > 0 && os.getenv_opt('NO_COLOR') == none
	print_human_hits(hits, parsed.text, opts.explain, use_color, elapsed_ms)
}
