module main

import os
import cli
import config

fn print_help() {
	println('dsearch ${config.app_version} — local hybrid semantic + lexical desktop search engine on V.\n')
	println('Usage: dsearch <COMMAND> [OPTIONS]\n')
	println('Commands:')
	println('  search, find    Search indexed files, PDFs, notes, documents, and images')
	println('  query           Machine-readable JSON search output (with preview rendering)')
	println('  serve           Start a web server')
	println('  index           Manage index (sync, sync-images, embed, stats)')
	println('  daemon          Run the background inotify file watcher and incremental indexer')
	println('  ocr             Run PP-OCR on a clipboard entry or image file')
	println('  status          Show daemon health, index statistics, and embedding progress')
	println('  doctor          Diagnose dependencies, models, watches, and database integrity')
	println('  config          Inspect or update ~/.config/dsearch/config.toml')
	println('')
	println('Options:')
	println('  -V, --version   Print version information')
	println('  -h, --help      Print help')
}

fn run_main() ! {
	args := os.args[1..]
	if args.len == 0 || args[0] == '-h' || args[0] == '--help' {
		print_help()
		return
	}
	if args[0] == '-V' || args[0] == '--version' {
		println('dsearch ${config.app_version}')
		return
	}

	cfg := config.load_config()!
	cmd := args[0]
	rest := args[1..]

	if cmd !in ['config', 'doctor', 'status', 'search', 'find', 'query', 'serve'] {
		cfg.ensure_required_dependencies()!
	}

	match cmd {
		'search', 'find' {
			cli.run_search(&cfg, rest, false)!
		}
		'query' {
			cli.run_search(&cfg, rest, true)!
		}
		'serve' {
			cli.serve()!
		}
		'index' {
			cli.run_index(&cfg, rest)!
		}
		'daemon' {
			cli.run_daemon(&cfg, rest)!
		}
		'ocr' {
			cli.run_ocr(&cfg, rest)!
		}
		'status' {
			cli.run_status(&cfg, rest)!
		}
		'doctor' {
			cli.run_doctor(&cfg, rest)!
		}
		'config' {
			cli.run_config(&cfg, rest)!
		}
		else {
			return error('unknown command: ${cmd} (run `dsearch --help`)')
		}
	}
}

fn main() {
	run_main() or {
		eprintln('error: ${err.msg()}')
		exit(1)
	}
}
