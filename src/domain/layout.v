module domain

import math

struct LayoutItem {
	y_top  f64
	x_left f64
	height f64
	text   string
}

struct LinePiece {
	x_left f64
	text   string
}

pub fn format_markdown(boxes []OcrBox) string {
	if boxes.len == 0 {
		return ''
	}
	mut items := []LayoutItem{}
	for b in boxes {
		trimmed := b.text.trim_space()
		if trimmed.len == 0 || b.box_pts.len == 0 {
			continue
		}
		mut y_top := math.inf(1)
		mut y_bot := math.inf(-1)
		mut x_left := math.inf(1)
		for pt in b.box_pts {
			if pt[1] < y_top {
				y_top = pt[1]
			}
			if pt[1] > y_bot {
				y_bot = pt[1]
			}
			if pt[0] < x_left {
				x_left = pt[0]
			}
		}
		height := if y_bot - y_top > 1.0 { y_bot - y_top } else { 1.0 }
		items << LayoutItem{
			y_top: y_top
			x_left: x_left
			height: height
			text: trimmed
		}
	}

	items.sort_with_compare(fn (a &LayoutItem, b &LayoutItem) int {
		if a.y_top < b.y_top {
			return -1
		}
		if a.y_top > b.y_top {
			return 1
		}
		if a.x_left < b.x_left {
			return -1
		}
		if a.x_left > b.x_left {
			return 1
		}
		return 0
	})

	mut lines := []string{}
	mut current_line := []LinePiece{}
	mut has_y := false
	mut current_y := 0.0
	mut current_h := 1.0

	for item in items {
		max_h := if current_h > item.height { current_h } else { item.height }
		if !has_y {
			has_y = true
			current_y = item.y_top
			current_h = item.height
			current_line << LinePiece{
				x_left: item.x_left
				text: item.text
			}
		} else if math.abs(item.y_top - current_y) <= max_h * 0.55 {
			current_line << LinePiece{
				x_left: item.x_left
				text: item.text
			}
		} else {
			current_line.sort(a.x_left < b.x_left)
			mut words := []string{cap: current_line.len}
			for piece in current_line {
				words << piece.text
			}
			lines << words.join(' ')
			current_line.clear()
			current_y = item.y_top
			current_h = item.height
			current_line << LinePiece{
				x_left: item.x_left
				text: item.text
			}
		}
	}

	if current_line.len > 0 {
		current_line.sort(a.x_left < b.x_left)
		mut words := []string{cap: current_line.len}
		for piece in current_line {
			words << piece.text
		}
		lines << words.join(' ')
	}

	return lines.join('\n\n')
}
