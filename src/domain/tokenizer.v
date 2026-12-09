module domain

import strings

const stopwords = [
	'is',
	'of',
	'as',
	'at',
	'in',
	'on',
	'to',
	'by',
	'an',
	'be',
	'or',
	'it',
	'we',
	'he',
	'my',
	'so',
	'up',
	'no',
	'if',
	'do',
	'us',
	'am',
	'me',
	'the',
	'and',
	'for',
	'with',
	'this',
	'that',
	'from',
	'are',
	'was',
	'were',
	'have',
	'has',
	'had',
	'not',
	'but',
	'you',
	'your',
	'can',
	'will',
	'into',
	'also',
	'than',
	'then',
	'them',
	'they',
	'their',
	'there',
	'here',
	'what',
	'when',
	'where',
	'which',
	'while',
	'about',
	'after',
	'before',
	'between',
	'each',
	'other',
	'some',
	'such',
	'only',
	'same',
	'very',
	'just',
	'more',
	'most',
	'use',
	'used',
	'using',
	'its',
	'out',
	'all',
	'any',
	'both',
	'few',
	'how',
	'why',
	'who',
	'whom',
	'been',
	'being',
	'does',
	'did',
	'doing',
	'would',
	'could',
	'should',
	'may',
	'might',
	'must',
	'shall',
	'over',
	'under',
	'again',
	'further',
	'once',
	'during',
	'through',
	'above',
	'below',
	'import',
	'def',
	'return',
	'const',
	'let',
	'var',
	'function',
	'class',
	'true',
	'false',
	'null',
	'none',
	'void',
	'int',
	'str',
	'self',
	'public',
	'private',
	'static',
	'export',
	'default',
	'include',
	'endif',
	'ifdef',
]

const math_functions = ['sin', 'cos', 'tan', 'cot', 'sec', 'csc', 'log', 'ln', 'exp', 'max', 'min']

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
	if (r >= `a` && r <= `z`) || (r >= `A` && r <= `Z`) || (r >= `0` && r <= `9`) {
		return true
	}
	return r > 127 && !is_math_symbol(r)
}

fn is_math_symbol(r rune) bool {
	return r in [`=`, `+`, `-`, `*`, `/`, `^`, `_`, `∫`, `∑`, `∏`, `√`, `≤`, `≥`, `≠`, `≈`, `×`, `÷`,
		`∂`, `∇`, `∞`]
}

fn lower_rune(r rune) rune {
	if r >= `A` && r <= `Z` {
		return r + 32
	}
	return r
}

pub fn extract_raw_tokens(text string) []string {
	runes := text.runes()
	mut math_context := text.contains('\\frac') || text.contains('\\sqrt') || text.contains('\\int')
	if !math_context {
		for r in runes {
			if r in [`=`, `+`, `-`, `*`, `/`, `^`, `_`, `∫`, `∑`, `√`, `≤`, `≥`, `≠`] {
				math_context = true
				break
			}
		}
	}

	mut out := []string{}
	mut buf := strings.new_builder(32)
	mut buf_runes := 0

	for r in runes {
		alias := math_alias(r)
		if alias.len > 0 {
			if buf_runes >= 2 || (math_context && buf_runes == 1) {
				out << buf.str()
			} else {
				buf.clear()
			}
			buf_runes = 0
			out << alias
		} else if is_rune_alnum(r) {
			buf.write_rune(lower_rune(r))
			buf_runes++
		} else {
			if buf_runes >= 2 || (math_context && buf_runes == 1) {
				out << buf.str()
			} else {
				buf.clear()
			}
			buf_runes = 0
		}
	}
	if buf_runes >= 2 || (math_context && buf_runes == 1) {
		out << buf.str()
	}

	if math_context {
		mut vars := []string{}
		for tok in out {
			if tok.len == 2 && tok[0].is_letter() && tok[1].is_letter()
				&& tok !in math_functions && tok !in ['pi', 'mu', 'nu'] {
				vars << tok[0..1]
				vars << tok[1..2]
			}
		}
		for v in vars {
			out << v
		}
	}
	return out
}

pub fn is_stopword(tok string) bool {
	return tok in stopwords
}

pub fn tokenize_content(text string) []string {
	raw := extract_raw_tokens(text)
	mut filtered := []string{cap: raw.len}
	for t in raw {
		if !is_stopword(t) {
			filtered << t
		}
	}
	if filtered.len == 0 {
		return raw
	}
	return filtered
}
