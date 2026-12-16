module ml

import encoding.binary
import math
import os

// Zero-cost CLIP concept & landmark vocabulary: matched in <0.2ms using the image's existing CLIP vector!
const clip_concept_labels = [
	// Famous landmarks & architecture
	'Leaning Tower of Pisa', 'Eiffel Tower', 'Statue of Liberty', 'Pyramids of Giza',
	'Taj Mahal', 'Colosseum in Rome', 'Golden Gate Bridge', 'Mount Fuji', 'Big Ben London',
	'Sydney Opera House', 'Great Wall of China', 'Machu Picchu', 'Acropolis Parthenon',
	'Sagrada Familia', 'Burj Khalifa', 'Stonehenge', 'Angkor Wat', 'Petra Jordan',
	'cathedral or church', 'castle or fortress', 'skyscraper city skyline', 'suspension bridge',
	// Documents, study & technical
	'computer screenshot', 'terminal or code editor', 'handwritten notes', 'whiteboard diagram',
	'math equations', 'engineering schematic or circuit', 'flowchart or graph chart',
	'receipt or invoice', 'book page or textbook', 'presentation slide', 'map or floor plan',
	'ID card or passport', 'spreadsheet or table', 'calendar schedule',
	// Nature & outdoors
	'mountain landscape', 'beach and ocean', 'forest and trees', 'sunset or sunrise sky',
	'waterfall or river', 'desert dunes', 'snowy winter landscape', 'night sky stars',
	'flowers and garden', 'city street',
	// People, animals & everyday objects
	'portrait of a person', 'group photo of people', 'selfie', 'dog', 'cat', 'bird', 'wildlife',
	'car or automobile', 'motorcycle', 'airplane', 'train', 'bicycle', 'boat or ship',
	'food and meal', 'coffee or drink', 'laptop or computer desk', 'smartphone', 'headphones',
	'camera', 'guitar or musical instrument', 'bookshelf', 'sports or fitness', 'artwork or painting',
	'anime or illustration', 'meme or comic', '3D render or game screenshot',
]

pub struct ClipTagIndex {
pub mut:
	labels []string
	vecs   [][]f32
}

fn clip_tag_cache_path(state_dir string) string {
	return os.join_path(state_dir, 'clip_tags_v1.bin')
}

fn load_clip_tag_cache(cache_path string) ?ClipTagIndex {
	data := os.read_bytes(cache_path) or { return none }
	if data.len < 8 {
		return none
	}
	count := int(binary.little_endian_u32(data[0..4]))
	dims := int(binary.little_endian_u32(data[4..8]))
	if count != clip_concept_labels.len || dims <= 0 || data.len != 8 + count * dims * 4 {
		return none
	}
	mut vecs := [][]f32{cap: count}
	mut off := 8
	for _ in 0 .. count {
		mut v := []f32{len: dims}
		for d in 0 .. dims {
			v[d] = math.f32_from_bits(binary.little_endian_u32(data[off..off + 4]))
			off += 4
		}
		vecs << v
	}
	return ClipTagIndex{
		labels: clip_concept_labels.clone()
		vecs:   vecs
	}
}

fn save_clip_tag_cache(cache_path string, idx &ClipTagIndex) {
	if idx.vecs.len == 0 || idx.vecs[0].len == 0 {
		return
	}
	dims := idx.vecs[0].len
	mut out := []u8{len: 8 + idx.vecs.len * dims * 4}
	binary.little_endian_put_u32(mut out[0..4], u32(idx.vecs.len))
	binary.little_endian_put_u32(mut out[4..8], u32(dims))
	mut off := 8
	for v in idx.vecs {
		for x in v {
			binary.little_endian_put_u32(mut out[off..off + 4], math.f32_bits(x))
			off += 4
		}
	}
	os.write_file_array(cache_path, out) or {}
}

pub fn load_or_build_clip_tags(engine &MlEngine, state_dir string) ?ClipTagIndex {
	cp := clip_tag_cache_path(state_dir)
	if cached := load_clip_tag_cache(cp) {
		return cached
	}
	mut vecs := [][]f32{cap: clip_concept_labels.len}
	for label in clip_concept_labels {
		v := engine.embed_clip_text('a photo of ${label}') or { return none }
		vecs << v
	}
	idx := ClipTagIndex{
		labels: clip_concept_labels.clone()
		vecs:   vecs
	}
	save_clip_tag_cache(cp, &idx)
	return idx
}

struct TagScore {
	label string
	sim   f32
}

// Classify an image using its already-computed L2-normalized CLIP vector (<0.1ms).
pub fn classify_clip_tags(img_vec []f32, idx &ClipTagIndex, max_tags int) []string {
	if img_vec.len == 0 || idx.vecs.len == 0 {
		return []
	}
	mut scores := []TagScore{cap: idx.vecs.len}
	mut sum := f32(0.0)
	for i, tv in idx.vecs {
		if tv.len != img_vec.len {
			continue
		}
		mut dot := f32(0.0)
		for d in 0 .. img_vec.len {
			dot += img_vec[d] * tv[d]
		}
		sum += dot
		scores << TagScore{
			label: idx.labels[i]
			sim:   dot
		}
	}
	if scores.len == 0 {
		return []
	}
	mean := sum / f32(scores.len)
	scores.sort(a.sim > b.sim)
	// Require strong absolute confidence (>=0.26) and clear separation above mean (+0.045).
	thresh := if mean + f32(0.045) > f32(0.26) { mean + f32(0.045) } else { f32(0.26) }
	mut out := []string{}
	lim := if max_tags > 0 { max_tags } else { 3 }
	for s in scores {
		if s.sim < thresh || out.len >= lim {
			break
		}
		out << s.label
	}
	return out
}
