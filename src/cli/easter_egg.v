module cli

import json2
import os
import strings
import time
import app
import domain

const easter_egg_trigger = 'quantum banana flamingo spaceship recipe'

fn is_impossible_recipe_query(raw_query string) bool {
	return raw_query.to_lower().fields().join(' ') == easter_egg_trigger
}

fn rgb(r int, g int, b int) string {
	return '\x1b[38;2;${r};${g};${b}m'
}

fn easter_egg_hit() domain.SearchHit {
	return domain.SearchHit{
		path:     '~/Area51/Galactic-Kitchen/quantum_banana_flamingo_drive.recipe'
		name:     'quantum_banana_flamingo_drive.recipe'
		source:   'multiverse'
		score:    999.9
		vec:      1.0
		fts:      42.0
		coverage: 1.0
		phrase:   true
		page:     42
		line:     137
		size:     42000
		snippet:  'Entangle 2 Cavendish bananas in superposition; mount 1 Mach-4.2 pink flamingo on the warp stabilizer; bake at 4.2×10⁶ K until cosine similarity > 0.38.'
	}
}

fn render_launch_frame(frame int, total_frames int) string {
	pink := rgb(255, 105, 180)
	banana := rgb(255, 225, 65)
	cyan := rgb(75, 235, 255)
	violet := rgb(185, 120, 255)
	flame := if frame % 2 == 0 { rgb(255, 140, 40) } else { rgb(255, 70, 90) }
	dim := rgb(110, 120, 145)
	rst := ansi_reset

	// Rocket rises smoothly across 5 sky rows as frame progresses.
	max_pad := 42
	x := (frame * max_pad) / (if total_frames > 1 { total_frames - 1 } else { 1 })
	pad := strings.repeat(` `, x)

	// Twinkling starfield lines.
	star_a := if frame % 2 == 0 { '·   ✦      .        *     ·      ✦    .       *' } else { '*   .      ✦        ·     *      .    ✦       ·' }
	star_b := if frame % 3 == 0 { '  .    *       ·       ✦      .      *    ·    ' } else { '  ✦    ·       *       .      *      ·    ✦    ' }

	// Quantum wave-function collapse progress bar.
	pct := ((frame + 1) * 100) / total_frames
	filled := (pct * 22) / 100
	bar := cyan + strings.repeat_string('█', filled) + dim + strings.repeat_string('░', 22 - filled) + rst
	phase := match true {
		pct < 35 { 'scanning 384-D latent space...' }
		pct < 70 { 'entangling potassium & pink feathers...' }
		pct < 95 { 'igniting flamingo warp thrusters...' }
		else { 'wave function collapsed! (p = 42%)' }
	}

	exhaust := match frame % 3 {
		0 { '${flame}≈≈≈${banana}══' }
		1 { '${violet}∿∿∿${flame}══' }
		else { '${cyan}~~~${banana}══' }
	}

	mut sb := strings.new_builder(1024)
	sb.write_string('${dim}  ${star_a}${rst}\n')
	sb.write_string('${pad}       ${pink}╭─╮${rst}   ${cyan}╭──────────╮${rst}\n')
	sb.write_string('${pad}      ${pink}(o ╰──╯${banana} 🍌  SS-FLAMINGO ${cyan}╲${rst}\n')
	sb.write_string('${pad}  ${exhaust}${cyan}╠═══════╡ ${violet}|ψ⟩ = α|🍌⟩+β|🦩⟩ ${cyan}►${rst}\n')
	sb.write_string('${pad}        ${pink}╰──┬──╯${cyan}╰──────────╯${rst}\n')
	sb.write_string('${pad}           ${pink}│${rst}  ${dim}(gyroscopic leg)${rst}\n')
	sb.write_string('${dim}  ${star_b}${rst}\n')
	sb.write_string('  [${bar}] ${ansi_bold}${pct:3}%${rst}  ${dim}${phase}${rst}\n')
	return sb.str()
}

fn print_classified_dossier(use_color bool) {
	pink := if use_color { rgb(255, 105, 180) } else { '' }
	banana := if use_color { rgb(255, 225, 65) } else { '' }
	cyan := if use_color { rgb(75, 235, 255) } else { '' }
	violet := if use_color { rgb(185, 120, 255) } else { '' }
	green := if use_color { rgb(95, 235, 155) } else { '' }
	dim := if use_color { ansi_dim } else { '' }
	bold := if use_color { ansi_bold } else { '' }
	rst := if use_color { ansi_reset } else { '' }

	println('')
	println('${bold}${pink}1.${rst} ${bold}quantum_banana_flamingo_drive.recipe${rst} ${dim}[multiverse · p.42 · ∞ B · score 999.9]${rst}')
	println('   ${green}~/Area51/Galactic-Kitchen/quantum_banana_flamingo_drive.recipe${rst}')
	println('')
	println('   ${cyan}╭──────────────────────────────────────────────────────────────────╮${rst}')
	println('   ${cyan}│${rst}  ${bold}${violet}★ CLASSIFIED INTERDIMENSIONAL RECIPE · CLEARANCE: OMEGA-🍌 ★${rst}   ${cyan}│${rst}')
	println('   ${cyan}├──────────────────────────────────────────────────────────────────┤${rst}')
	println('   ${cyan}│${rst}  ${bold}${banana}INGREDIENTS${rst}                                                     ${cyan}│${rst}')
	println('   ${cyan}│${rst}   • 2 Cavendish bananas in quantum superposition                 ${cyan}│${rst}')
	println('   ${cyan}│${rst}   • 1 aerodynamic ${pink}pink flamingo${rst} (calibrated to Mach 4.2)         ${cyan}│${rst}')
	println('   ${cyan}│${rst}   • 300g dark-matter cinnamon & 1 pinch Hawking radiation        ${cyan}│${rst}')
	println('   ${cyan}│${rst}   • 384 dimensions of freshly ground cosine similarity           ${cyan}│${rst}')
	println('   ${cyan}│${rst}                                                                  ${cyan}│${rst}')
	println('   ${cyan}│${rst}  ${bold}${pink}FLIGHT & BAKING PROCEDURE${rst}                                       ${cyan}│${rst}')
	println('   ${cyan}│${rst}   1. Entangle bananas until simultaneously peeled & unpeeled.    ${cyan}│${rst}')
	println('   ${cyan}│${rst}   2. Balance flamingo on one leg for gyroscopic warp stability.  ${cyan}│${rst}')
	println('   ${cyan}│${rst}   3. Fold into hull at ${banana}4.2 × 10⁶ K${rst} until score breaks ${green}0.38${rst}.      ${cyan}│${rst}')
	println('   ${cyan}│${rst}   4. Do ${bold}NOT${rst} observe the oven or the souffle collapses.           ${cyan}│${rst}')
	println('   ${cyan}╰──────────────────────────────────────────────────────────────────╯${rst}')
	println('')
	println('${dim}1 impossible result in -0.00 ms · relevance floor bypassed by sheer absurdity${rst}')
}

fn run_impossible_recipe_easter_egg(opts &SearchOpts, want_previews bool) {
	hit := easter_egg_hit()
	if opts.plain {
		println(app.format_hit_plain(&hit, opts.explain))
		return
	}
	if want_previews {
		println(json2.encode([to_search_hit_json(&hit, opts.explain)]))
		return
	}
	is_tty := os.is_atty(1) > 0
	use_color := !opts.no_color && is_tty && os.getenv_opt('NO_COLOR') == none

	if use_color {
		print('\x1b[?25l') // hide cursor during launch animation
		flush_stdout()
		defer {
			print('\x1b[?25h') // always restore cursor
			flush_stdout()
		}
		frames := 18
		for f := 0; f < frames; f++ {
			if f > 0 {
				print('\x1b[8A') // rewind 8 lines in-place
			}
			// Clear each line as we redraw
			frame_txt := render_launch_frame(f, frames)
			for line in frame_txt.split_into_lines() {
				print('\x1b[2K${line}\n')
			}
			flush_stdout()
			time.sleep(65 * time.millisecond)
		}
	}
	print_classified_dossier(use_color)
}
