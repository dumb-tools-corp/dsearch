module domain

// Irregular English lemmatizer paired with SQLite FTS5's built-in Porter stemmer.
const irregular_lemmas = {
	'ran': 'run', 'went': 'go', 'gone': 'go', 'better': 'good', 'best': 'good', 'worse': 'bad',
	'worst': 'bad', 'children': 'child', 'men': 'man', 'women': 'woman', 'mice': 'mouse',
	'teeth': 'tooth', 'feet': 'foot', 'geese': 'goose', 'people': 'person', 'indices': 'index',
	'matrices': 'matrix', 'vertices': 'vertex', 'axes': 'axis', 'analyses': 'analysis',
	'bases': 'basis', 'crises': 'crisis', 'diagnoses': 'diagnosis', 'hypotheses': 'hypothesis',
	'theses': 'thesis', 'criteria': 'criterion', 'phenomena': 'phenomenon', 'data': 'datum',
	'radii': 'radius', 'foci': 'focus', 'stimuli': 'stimulus', 'nuclei': 'nucleus',
	'formulae': 'formula', 'wrote': 'write', 'written': 'write', 'taught': 'teach',
	'thought': 'think', 'brought': 'bring', 'bought': 'buy', 'caught': 'catch', 'fought': 'fight',
	'found': 'find', 'built': 'build', 'held': 'hold', 'kept': 'keep', 'knew': 'know',
	'known': 'know', 'saw': 'see', 'seen': 'see', 'took': 'take', 'taken': 'take', 'gave': 'give',
	'given': 'give', 'made': 'make', 'said': 'say', 'told': 'tell', 'understood': 'understand',
	'grew': 'grow', 'grown': 'grow', 'drew': 'draw', 'drawn': 'draw', 'drove': 'drive',
	'driven': 'drive', 'spoke': 'speak', 'spoken': 'speak', 'broke': 'break', 'broken': 'break',
	'chose': 'choose', 'chosen': 'choose', 'fell': 'fall', 'fallen': 'fall', 'forgot': 'forget',
	'forgotten': 'forget', 'hid': 'hide', 'hidden': 'hide', 'rose': 'rise', 'risen': 'rise',
	'shook': 'shake', 'shaken': 'shake', 'threw': 'throw', 'thrown': 'throw', 'wore': 'wear',
	'worn': 'wear', 'began': 'begin', 'begun': 'begin', 'sang': 'sing', 'sung': 'sing',
	'swam': 'swim', 'swum': 'swim', 'drank': 'drink', 'drunk': 'drink', 'sank': 'sink',
	'sunk': 'sink', 'paid': 'pay', 'laid': 'lay', 'sold': 'sell', 'sent': 'send', 'spent': 'spend',
	'lost': 'lose', 'met': 'meet', 'sat': 'sit', 'stood': 'stand', 'left': 'leave', 'felt': 'feel',
	'meant': 'mean', 'led': 'lead', 'fed': 'feed', 'fled': 'flee', 'slept': 'sleep', 'wept': 'weep',
	'swept': 'sweep', 'crept': 'creep', 'bent': 'bend', 'lent': 'lend', 'dealt': 'deal',
	'learnt': 'learn', 'burnt': 'burn', 'fathers': 'father', 'fatherhood': 'father',
	'mothers': 'mother', 'motherhood': 'mother', 'parenting': 'parent', 'parenthood': 'parent',
}

pub fn lemmatize_token(tok string) string {
	low := tok.to_lower()
	if lemma := irregular_lemmas[low] {
		return lemma
	}
	return low
}

// Append searchable ASCII math aliases + irregular lemmas to indexed text.
pub fn enrich_index_text(text string) string {
	mut extra := []string{}
	mut seen := map[string]bool{}
	mut has_non_ascii := false
	for b in text.bytes() {
		if b >= 128 {
			has_non_ascii = true
			break
		}
	}
	if has_non_ascii {
		for r in text.runes() {
			a := math_alias(r)
			if a.len > 0 && !seen[a] {
				seen[a] = true
				extra << a
			}
		}
	}
	// Scan tokens (capped at 64KB) for irregular lemmas that Porter stemming won't bridge.
	scan := if text.len > 65_536 { text[..65_536] } else { text }
	for tok in extract_raw_tokens(scan) {
		if lemma := irregular_lemmas[tok] {
			if !seen[lemma] {
				seen[lemma] = true
				extra << lemma
			}
		}
	}
	return if extra.len == 0 { text } else { '${text}\n${extra.join(' ')}' }
}
