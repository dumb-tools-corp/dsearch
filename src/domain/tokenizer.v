module domain

import encoding.utf8

@[inline]
fn is_stopword(tok string) bool {
	return match tok.len {
		2 {
			tok in ['is', 'of', 'as', 'at', 'in', 'on', 'to', 'by', 'an', 'be', 'or', 'it', 'we',
				'he', 'my', 'so', 'up', 'no', 'if', 'do', 'us', 'am', 'me']
		}
		3 {
			tok in ['the', 'and', 'for', 'are', 'was', 'has', 'had', 'not', 'but', 'you', 'can',
				'use', 'its', 'out', 'all', 'any', 'few', 'how', 'why', 'who', 'did', 'may', 'def',
				'let', 'var', 'int', 'str']
		}
		4 {
			tok in ['with', 'this', 'that', 'from', 'were', 'have', 'your', 'will', 'into', 'also',
				'than', 'then', 'them', 'they', 'here', 'what', 'when', 'each', 'some', 'such',
				'only', 'same', 'very', 'just', 'more', 'most', 'used', 'both', 'whom', 'been',
				'does', 'must', 'over', 'once', 'true', 'null', 'none', 'void', 'self']
		}
		5 {
			tok in ['their', 'there', 'where', 'which', 'while', 'about', 'after', 'other', 'using',
				'being', 'doing', 'would', 'could', 'shall', 'under', 'again', 'above', 'below',
				'const', 'class', 'false', 'endif', 'ifdef']
		}
		6 {
			tok in ['before', 'should', 'during', 'import', 'return', 'public', 'static', 'export']
		}
		7 {
			tok in ['between', 'further', 'through', 'private', 'default', 'include']
		}
		8 {
			tok == 'function'
		}
		else {
			false
		}
	}
}

@[inline]
fn is_math_function_or_greek(tok string) bool {
	return match tok.len {
		2 { tok in ['ln', 'pi', 'mu', 'nu'] }
		3 { tok in ['sin', 'cos', 'tan', 'cot', 'sec', 'csc', 'log', 'exp', 'max', 'min'] }
		else { false }
	}
}

@[inline]
fn is_ascii_math_sym(b u8) bool {
	return b in [`=`, `+`, `-`, `*`, `/`, `^`, `_`]
}

@[inline]
fn is_unicode_math_sym(r rune) bool {
	return r in [`∫`, `∑`, `∏`, `√`, `≤`, `≥`, `≠`, `≈`, `×`, `÷`, `∂`, `∇`, `∞`]
}

fn math_alias(r rune) string {
	return match r {
		`∫` { 'integral' }
		`∑` { 'summation' }
		`∏` { 'product' }
		`√` { 'sqrt' }
		`π` { 'pi' }
		`θ`, `Θ` { 'theta' }
		`λ`, `Λ` { 'lambda' }
		`μ`, `Μ` { 'mu' }
		`σ`, `Σ` { 'sigma' }
		`Δ`, `δ` { 'delta' }
		`∞` { 'infinity' }
		`∂` { 'partial' }
		`∇` { 'nabla' }
		`≤` { 'leq' }
		`≥` { 'geq' }
		`≠` { 'neq' }
		`≈` { 'approx' }
		`×` { 'times' }
		`÷` { 'divide' }
		`α`, `Α` { 'alpha' }
		`β`, `Β` { 'beta' }
		`γ`, `Γ` { 'gamma' }
		`ω`, `Ω` { 'omega' }
		`φ`, `Φ` { 'phi' }
		`ρ`, `Ρ` { 'rho' }
		`ε`, `Ε` { 'epsilon' }
		`η`, `Η` { 'eta' }
		`τ`, `Τ` { 'tau' }
		else { '' }
	}
}

@[inline]
fn utf8_char_len(b u8) int {
	if b < 0x80 {
		return 1
	} else if (b & 0xe0) == 0xc0 {
		return 2
	} else if (b & 0xf0) == 0xe0 {
		return 3
	} else if (b & 0xf8) == 0xf0 {
		return 4
	}
	return 1
}

@[inline]
fn has_math_context(text string) bool {
	if text.contains('\\frac') || text.contains('\\sqrt') || text.contains('\\int') {
		return true
	}
	mut i := 0
	for i < text.len {
		b := text[i]
		if b < 0x80 {
			if is_ascii_math_sym(b) {
				return true
			}
			i++
		} else {
			rlen := utf8_char_len(b)
			step := if i + rlen <= text.len { rlen } else { 1 }
			r := utf8.get_rune(text, i)
			if is_unicode_math_sym(r) {
				return true
			}
			i += step
		}
	}
	return false
}

@[inline]
fn flush_stack_token(buf &u8, mut byte_len &int, mut rune_len &int, mut out []string, math_ctx bool) {
	if *rune_len >= 2 || (math_ctx && *rune_len == 1) {
		out << unsafe { tos(buf, *byte_len).clone() }
	}
	unsafe {
		*byte_len = 0
		*rune_len = 0
	}
}

@[manualfree]
pub fn extract_raw_tokens(text string) []string {
	if text.len == 0 {
		return []string{}
	}
	math_ctx := has_math_context(text)
	init_cap := if text.len / 6 > 8 { text.len / 6 } else { 8 }
	mut out := []string{cap: init_cap}

	mut stack_buf := [128]u8{}
	mut byte_len := 0
	mut rune_len := 0
	mut i := 0

	for i < text.len {
		b := text[i]
		if b < 0x80 {
			if (b >= `a` && b <= `z`) || (b >= `0` && b <= `9`) {
				if byte_len < 128 {
					stack_buf[byte_len] = b
					byte_len++
					rune_len++
				}
			} else if b >= `A` && b <= `Z` {
				if byte_len < 128 {
					stack_buf[byte_len] = b + 32
					byte_len++
					rune_len++
				}
			} else {
				flush_stack_token(&stack_buf[0], mut &byte_len, mut &rune_len, mut out, math_ctx)
			}
			i++
		} else {
			rlen := utf8_char_len(b)
			step := if i + rlen <= text.len { rlen } else { 1 }
			r := utf8.get_rune(text, i)
			alias := math_alias(r)
			if alias.len > 0 {
				flush_stack_token(&stack_buf[0], mut &byte_len, mut &rune_len, mut out, math_ctx)
				out << alias
			} else if !is_unicode_math_sym(r) {
				if byte_len + step <= 128 {
					for k := 0; k < step; k++ {
						stack_buf[byte_len + k] = text[i + k]
					}
					byte_len += step
					rune_len++
				}
			} else {
				flush_stack_token(&stack_buf[0], mut &byte_len, mut &rune_len, mut out, math_ctx)
			}
			i += step
		}
	}
	flush_stack_token(&stack_buf[0], mut &byte_len, mut &rune_len, mut out, math_ctx)

	if math_ctx {
		base_len := out.len
		for idx := 0; idx < base_len; idx++ {
			tok := out[idx]
			if tok.len == 2 && tok[0].is_letter() && tok[1].is_letter()
				&& !is_math_function_or_greek(tok) {
				out << tok[0..1]
				out << tok[1..2]
			}
		}
	}
	return out
}

pub fn tokenize_content(text string) []string {
	raw := extract_raw_tokens(text)
	mut filtered := []string{cap: raw.len}
	for tok in raw {
		if !is_stopword(tok) {
			filtered << tok
		}
	}
	return if filtered.len > 0 { filtered } else { raw }
}
