module cli

import os

#include <termios.h>
#include <unistd.h>

struct C.termios {
mut:
	c_iflag u32
	c_oflag u32
	c_cflag u32
	c_lflag u32
	c_line  u8
	c_cc    [32]u8
	c_ispeed u32
	c_ospeed u32
}

fn C.isatty(fd int) int
fn C.tcgetattr(fd int, termios_p &C.termios) int
fn C.tcsetattr(fd int, optional_actions int, termios_p &C.termios) int
fn C.read(fd int, buf voidptr, count u64) i64

fn read_raw_byte() int {
	mut b := u8(0)
	n := C.read(0, &b, 1)
	return if n <= 0 { -1 } else { int(b) }
}

fn render_folder_menu(title string, items []string, selected int, first bool) {
	if !first {
		// Move cursor back up to overwrite the menu cleanly.
		print('\x1b[${items.len + 2}A')
	}
	println('\x1b[2K${ansi_bold}${title}${ansi_reset} ${ansi_dim}(↑/↓ or j/k, Enter to select, q to cancel)${ansi_reset}')
	for i, item in items {
		disp := home_short(item)
		if i == selected {
			println('\x1b[2K  ${ansi_bold}${ansi_green}▸ ${disp}${ansi_reset}')
		} else {
			println('\x1b[2K    ${disp}')
		}
	}
	println('\x1b[2K')
	flush_stdout()
}

pub fn select_folder_tui(title string, items []string) !string {
	if items.len == 0 {
		return error('no folders configured in paths.roots')
	}
	if C.isatty(0) == 0 || C.isatty(1) == 0 {
		println(title)
		for i, item in items {
			println('  ${i + 1}. ${home_short(item)}')
		}
		raw := os.input('Select folder [1-${items.len}]: ').trim_space()
		idx := raw.int() - 1
		if idx < 0 || idx >= items.len {
			return error('cancelled')
		}
		return items[idx]
	}

	mut orig := C.termios{}
	if C.tcgetattr(0, &orig) != 0 {
		return error('failed to read terminal attributes')
	}
	mut raw := orig
	// Disable ICANON (2) and ECHO (8)
	raw.c_lflag &= ~u32(0x0002 | 0x0008)
	raw.c_cc[6] = 1 // VMIN
	raw.c_cc[5] = 0 // VTIME
	C.tcsetattr(0, 0, &raw)
	print('\x1b[?25l') // hide cursor
	defer {
		print('\x1b[?25h') // restore cursor
		flush_stdout()
		C.tcsetattr(0, 0, &orig)
	}

	mut selected := 0
	render_folder_menu(title, items, selected, true)
	for {
		b := read_raw_byte()
		if b < 0 || b == 3 || b == int(`q`) || b == int(`Q`) {
			return error('cancelled')
		}
		if b == 10 || b == 13 {
			return items[selected]
		}
		if b == int(`j`) {
			selected = (selected + 1) % items.len
			render_folder_menu(title, items, selected, false)
		} else if b == int(`k`) {
			selected = (selected + items.len - 1) % items.len
			render_folder_menu(title, items, selected, false)
		} else if b == 27 {
			b2 := read_raw_byte()
			if b2 == int(`[`) {
				b3 := read_raw_byte()
				if b3 == int(`A`) {
					selected = (selected + items.len - 1) % items.len
					render_folder_menu(title, items, selected, false)
				} else if b3 == int(`B`) {
					selected = (selected + 1) % items.len
					render_folder_menu(title, items, selected, false)
				}
			} else {
				return error('cancelled')
			}
		}
	}
	return error('cancelled')
}
