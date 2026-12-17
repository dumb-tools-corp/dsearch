module app

import os
import time
import domain
import ml

fn run_cmd(bin string, args []string) {
	path := os.find_abs_path_of_executable(bin) or { return }
	mut p := os.new_process(path)
	p.set_args(args)
	p.run()
	p.wait()
	p.close()
}

pub fn desktop_notify(title string, body string, urgency string) {
	run_cmd('notify-send', ['-u', urgency, '-a', 'dsearch OCR', '-i', 'accessories-character-map',
		title, body])
}

fn sanitize_id_for_filename(raw string) string {
	mut out := []u8{cap: raw.len}
	for b in raw.bytes() {
		if (b >= `a` && b <= `z`) || (b >= `A` && b <= `Z`) || (b >= `0` && b <= `9`) || b == `-`
			|| b == `_` {
			out << b
		}
	}
	return if out.len > 0 { out.bytestr() } else { 'clip' }
}

fn run_clipboard_tool(bin string, args []string, stdin_file string) bool {
	path := os.find_abs_path_of_executable(bin) or { return false }
	mut p := os.new_process(path)
	p.set_args(args)
	p.set_stdin_path(stdin_file)
	p.run()
	p.wait()
	code := p.code
	p.close()
	return code == 0
}

fn copy_to_clipboard(text string) ! {
	rt := os.getenv_opt('XDG_RUNTIME_DIR') or { os.temp_dir() }
	tmp := os.join_path(rt, 'dsearch_clip_${os.getpid()}_${time.now().unix_milli()}.txt')
	os.write_file(tmp, text)!
	defer {
		os.rm(tmp) or {}
	}
	if run_clipboard_tool('wl-copy', ['--type', 'text/plain;charset=utf-8'], tmp) {
		return
	}
	if run_clipboard_tool('xclip', ['-selection', 'clipboard'], tmp) {
		return
	}
	if run_clipboard_tool('xsel', ['--clipboard', '--input'], tmp) {
		return
	}
	return error('no working clipboard tool found (tried wl-copy, xclip, xsel)')
}

pub fn ocr_file(engine &ml.MlEngine, path string, window_addr string, to_stdout bool) ! {
	if !os.is_file(path) {
		msg := 'File not found: ${path}'
		if !to_stdout {
			desktop_notify('OCR Failed', msg, 'critical')
		}
		return error(msg)
	}
	markdown := domain.format_markdown(engine.ocr_boxes(path, false)!)
	if markdown.trim_space().len == 0 {
		if !to_stdout {
			desktop_notify('OCR Warning', 'No text detected in image.', 'normal')
		}
		return
	}
	if to_stdout {
		println(markdown)
		return
	}
	copy_to_clipboard(markdown)!
	addr := window_addr.trim_space()
	if addr.len > 0 {
		run_cmd('hyprctl', ['dispatch', 'focuswindow', 'address:${addr}'])
		time.sleep(150 * time.millisecond)
		run_cmd('wtype', ['-M', 'ctrl', 'v', '-m', 'ctrl'])
	}
	desktop_notify('OCR Complete', 'Copied OCR result to clipboard.', 'normal')
}

pub fn ocr_clipboard(engine &ml.MlEngine, clip_id string, window_addr string, to_stdout bool) ! {
	if clip_id.trim_space().len == 0 {
		if !to_stdout {
			desktop_notify('OCR Failed', 'No clipboard ID provided.', 'critical')
		}
		return error('empty clip_id')
	}
	rt := os.getenv_opt('XDG_RUNTIME_DIR') or { os.temp_dir() }
	safe_id := sanitize_id_for_filename(clip_id)
	tmp := os.join_path(rt, 'dsearch_ocr_${safe_id}_${os.getpid()}_${time.now().unix_milli()}.png')
	bin := os.find_abs_path_of_executable('cliphist') or {
		if !to_stdout {
			desktop_notify('OCR Failed', 'cliphist not found in PATH', 'critical')
		}
		return error('cliphist not found in PATH')
	}
	mut p := os.new_process(bin)
	p.set_args(['decode', clip_id])
	p.set_redirect_stdio()
	p.run()
	out := p.stdout_slurp()
	p.wait()
	code := p.code
	p.close()
	if code != 0 || out.len == 0 {
		if !to_stdout {
			desktop_notify('OCR Failed', 'cliphist decode failed', 'critical')
		}
		return error('cliphist decode failed')
	}
	os.write_file(tmp, out)!
	defer {
		os.rm(tmp) or {}
	}
	ocr_file(engine, tmp, window_addr, to_stdout)!
}
