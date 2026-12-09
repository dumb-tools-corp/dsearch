module domain

import math

pub const max_doc_terms = 4_000

pub struct TermWeight {
pub mut:
	term   string
	weight f64
}

pub fn extract_doc_terms(title string, body string, caption_text string) []TermWeight {
	title_toks := tokenize_content(title)
	body_toks := tokenize_content(body)
	cap_toks := if caption_text.len == 0 { []string{} } else { tokenize_content(caption_text) }

	mut tf := map[string]f64{}

	for tok in title_toks {
		tf['w:${tok}'] += 3.5
	}
	for i := 0; i + 1 < title_toks.len; i++ {
		tf['b:${title_toks[i]}_${title_toks[i + 1]}'] += 3.0
	}

	for tok in cap_toks {
		tf['w:${tok}'] += 2.2
	}
	for i := 0; i + 1 < cap_toks.len; i++ {
		tf['b:${cap_toks[i]}_${cap_toks[i + 1]}'] += 2.0
	}

	for tok in body_toks {
		tf['w:${tok}'] += 1.0
	}
	for i := 0; i + 1 < body_toks.len; i++ {
		tf['b:${body_toks[i]}_${body_toks[i + 1]}'] += 1.6
	}

	mut weighted := []TermWeight{cap: tf.len}
	for term, val in tf {
		if val > 0.0 {
			w := math.round((1.0 + math.log(val)) * 10_000.0) / 10_000.0
			weighted << TermWeight{
				term: term
				weight: w
			}
		}
	}

	if weighted.len > max_doc_terms {
		weighted.sort(a.weight > b.weight)
		weighted = weighted[..max_doc_terms].clone()
	}
	return weighted
}

pub fn compute_idf(total_docs int, df int) f64 {
	raw := 1.0 + math.log((f64(total_docs) + 1.0) / (f64(df) + 1.0))
	return math.round(raw * 10_000.0) / 10_000.0
}

pub fn normalize_doc_weights(items []TermWeight, has_body bool) []TermWeight {
	if items.len == 0 {
		return []TermWeight{}
	}
	mut sq_sum := 0.0
	for item in items {
		sq_sum += item.weight * item.weight
	}
	raw_norm := math.sqrt(sq_sum)
	min_norm := if has_body { 2.5 } else { 7.0 }
	norm := if raw_norm > min_norm { raw_norm } else { min_norm }
	inv := 1.0 / norm

	mut out := []TermWeight{cap: items.len}
	for item in items {
		out << TermWeight{
			term: item.term
			weight: math.round((item.weight * inv) * 100_000.0) / 100_000.0
		}
	}
	return out
}
