module domain

import math

struct LayoutItem {
	y_top  f64
	x_left f64
	height f64
	text   string
}

pub fn format_markdown(boxes []OcrBox) string {
	mut items := []LayoutItem{cap: boxes.len}
	for b in boxes {
		trimmed := b.text.trim_space()
		if trimmed.len == 0 || b.box_pts.len == 0 {
			continue
		}
		mut y_top, mut y_bot, mut x_left := math.inf(1), math.inf(-1), math.inf(1)
		for pt in b.box_pts {
			y_top = math.min(y_top, pt[1])
			y_bot = math.max(y_bot, pt[1])
			x_left = math.min(x_left, pt[0])
		}
		items << LayoutItem{
			y_top:  y_top
			x_left: x_left
			height: math.max(y_bot - y_top, 1.0)
			text:   trimmed
		}
	}
	if items.len == 0 {
		return ''
	}
	items.sort_with_compare(fn (a &LayoutItem, b &LayoutItem) int {
		if a.y_top != b.y_top {
			return if a.y_top < b.y_top { -1 } else { 1 }
		}
		return if a.x_left < b.x_left { -1 } else if a.x_left > b.x_left { 1 } else { 0 }
	})

	mut lines := []string{}
	mut cur := [items[0]]
	mut cur_y, mut cur_h := items[0].y_top, items[0].height
	for item in items[1..] {
		if math.abs(item.y_top - cur_y) <= math.max(cur_h, item.height) * 0.55 {
			cur << item
		} else {
			cur.sort(a.x_left < b.x_left)
			lines << cur.map(it.text).join(' ')
			cur = [item]
			cur_y, cur_h = item.y_top, item.height
		}
	}
	if cur.len > 0 {
		cur.sort(a.x_left < b.x_left)
		lines << cur.map(it.text).join(' ')
	}
	return lines.join('\n\n')
}
