module domain

import strings

const stopwords = [
	'is', 'of', 'as', 'at', 'in', 'on', 'to', 'by', 'an', 'be', 'or', 'it', 'we', 'he', 'my', 'so',
	'up', 'no', 'if', 'do', 'us', 'am', 'me', 'the', 'and', 'for', 'with', 'this', 'that', 'from',
	'are', 'was', 'were', 'have', 'has', 'had', 'not', 'but', 'you', 'your', 'can', 'will', 'into',
	'also', 'than', 'then', 'them', 'they', 'their', 'there', 'here', 'what', 'when', 'where',
	'which', 'while', 'about', 'after', 'before', 'between', 'each', 'other', 'some', 'such',
	'only', 'same', 'very', 'just', 'more', 'most', 'use', 'used', 'using', 'its', 'out', 'all',
	'any', 'both', 'few', 'how', 'why', 'who', 'whom', 'been', 'being', 'does', 'did', 'doing',
	'would', 'could', 'should', 'may', 'might', 'must', 'shall', 'over', 'under', 'again',
	'further', 'once', 'during', 'through', 'above', 'below', 'import', 'def', 'return', 'const',
	'let', 'var', 'function', 'class', 'true', 'false', 'null', 'none', 'void', 'int', 'str',
	'self', 'public', 'private', 'static', 'export', 'default', 'include', 'endif', 'ifdef',
]

const math_functions = ['sin', 'cos', 'tan', 'cot', 'sec', 'csc', 'log', 'ln', 'exp', 'max', 'min']
const math_symbols = [`=`, `+`, `-`, `*`, `/`, `^`, `_`, `∫`, `∑`, `∏`, `√`, `≤`, `≥`, `≠`, `≈`,
	`×`, `÷`, `∂`, `∇`, `∞`]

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

fn is_rune_alnum(r rune) bool {
	return (r >= `a` && r <= `z`) || (r >= `A` && r <= `Z`) || (r >= `0` && r <= `9`)
		|| (r > 127 && r !in math_symbols)
}

fn flush_token(mut buf strings.Builder, mut buf_len &int, mut out []string, math_ctx bool) {
	if *buf_len >= 2 || (math_ctx && *buf_len == 1) {
		out << buf.str()
	} else {
		buf.clear()
	}
	unsafe {
		*buf_len = 0
	}
}

pub fn extract_raw_tokens(text string) []string {
	runes := text.runes()
	math_ctx := text.contains('\\frac') || text.contains('\\sqrt') || text.contains('\\int')
		|| runes.any(it in math_symbols)

	mut out := []string{}
	mut buf := strings.new_builder(32)
	mut buf_len := 0

	for r in runes {
		alias := math_alias(r)
		if alias.len > 0 {
			flush_token(mut buf, mut &buf_len, mut out, math_ctx)
			out << alias
		} else if is_rune_alnum(r) {
			buf.write_rune(if r >= `A` && r <= `Z` { r + 32 } else { r })
			buf_len++
		} else {
			flush_token(mut buf, mut &buf_len, mut out, math_ctx)
		}
	}
	flush_token(mut buf, mut &buf_len, mut out, math_ctx)

	if math_ctx {
		mut vars := []string{}
		for tok in out {
			if tok.len == 2 && tok[0].is_letter() && tok[1].is_letter()
				&& tok !in math_functions && tok !in ['pi', 'mu', 'nu'] {
				vars << tok[0..1]
				vars << tok[1..2]
			}
		}
		out << vars
	}
	return out
}

pub fn tokenize_content(text string) []string {
	raw := extract_raw_tokens(text)
	filtered := raw.filter(it !in stopwords)
	return if filtered.len > 0 { filtered } else { raw }
}
