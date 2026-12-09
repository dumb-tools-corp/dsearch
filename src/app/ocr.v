module app

import os
import time
import domain
import ml

pub fn desktop_notify(title string, body string, urgency string) {
	bin := os.find_abs_path_of_executable('notify-send') or { return }
	mut p := os.new_process(bin)
	p.set_args(['-u', urgency, '-a', 'dsearch OCR', '-i', 'accessories-character-map', title, body])
	p.run()
	p.wait()
	p.close()
}

fn copy_to_clipboard(text string) ! {
	bin := os.find_abs_path_of_executable('wl-copy') or { return error('wl-copy not found in PATH') }
	mut p := os.new_process(bin)
	p.set_args(['--type', 'text/plain;charset=utf-8'])
	p.set_redirect_stdio()
	p.run()
	p.stdin_write(text)
	p.wait()
	code := p.code
	p.close()
	if code != 0 {
		return error('wl-copy failed')
	}
}

fn focus_and_paste(window_addr string) {
	if hbin := os.find_abs_path_of_executable('hyprctl') {
		mut p := os.new_process(hbin)
		p.set_args(['dispatch', 'focuswindow', 'address:${window_addr}'])
		p.run()
		p.wait()
		p.close()
	}
	time.sleep(150 * time.millisecond)
	if wbin := os.find_abs_path_of_executable('wtype') {
		mut p := os.new_process(wbin)
		p.set_args(['-M', 'ctrl', 'v', '-m', 'ctrl'])
		p.run()
		p.wait()
		p.close()
	}
}

pub fn ocr_file(engine &ml.MlEngine, path string, window_addr string, math_mode bool) ! {
	if !os.is_file(path) {
		msg := 'File not found: ${path}'
		desktop_notify('OCR Failed', msg, 'critical')
		return error(msg)
	}
	if math_mode {
		return error('Texo GGUF formula OCR is not bundled in the V ONNX bridge yet')
	}
	boxes := engine.ocr_boxes(path, false)!
	markdown := domain.format_markdown(boxes)
	if markdown.trim_space().len == 0 {
		desktop_notify('OCR Warning', 'No text detected in image.', 'normal')
		return
	}
	copy_to_clipboard(markdown)!
	if window_addr.trim_space().len > 0 {
		focus_and_paste(window_addr.trim_space())
	}
	desktop_notify('OCR Complete', 'Copied OCR result to clipboard.', 'normal')
}

pub fn ocr_clipboard(engine &ml.MlEngine, clip_id string, window_addr string, math_mode bool) ! {
	if clip_id.trim_space().len == 0 {
		desktop_notify('OCR Failed', 'No clipboard ID provided.', 'critical')
		return error('empty clip_id')
	}
	rt := os.getenv_opt('XDG_RUNTIME_DIR') or { '/tmp' }
	tmp := os.join_path(rt, 'dsearch_ocr_${clip_id}_${time.now().unix_milli()}.png')
	bin := os.find_abs_path_of_executable('cliphist') or {
		desktop_notify('OCR Failed', 'cliphist not found in PATH', 'critical')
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
		desktop_notify('OCR Failed', 'cliphist decode failed', 'critical')
		return error('cliphist decode failed')
	}
	os.write_file(tmp, out)!
	defer {
		os.rm(tmp) or {}
	}
	ocr_file(engine, tmp, window_addr, math_mode)!
}
