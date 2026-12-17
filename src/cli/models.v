module cli

import net.http
import os
import config

struct ModelAsset {
	pack string
	rel  string
	url  string
}

const hf_base = 'https://huggingface.co'

fn all_model_assets() []ModelAsset {
	return [
		// Core semantic text embeddings (~23 MB INT8)
		ModelAsset{
			pack: 'minilm'
			rel:  'embeddings/fastembed/text-minilm/model_quantized.onnx'
			url:  '${hf_base}/Xenova/all-MiniLM-L6-v2/resolve/main/onnx/model_quantized.onnx'
		},
		ModelAsset{
			pack: 'minilm'
			rel:  'embeddings/fastembed/text-minilm/tokenizer.json'
			url:  '${hf_base}/Xenova/all-MiniLM-L6-v2/resolve/main/tokenizer.json'
		},
		// Multimodal image + text CLIP ViT-B/32
		ModelAsset{
			pack: 'clip'
			rel:  'embeddings/fastembed/clip-vit-b32-text/model.onnx'
			url:  '${hf_base}/Qdrant/clip-ViT-B-32-text/resolve/main/model.onnx'
		},
		ModelAsset{
			pack: 'clip'
			rel:  'embeddings/fastembed/clip-vit-b32-text/tokenizer.json'
			url:  '${hf_base}/Qdrant/clip-ViT-B-32-text/resolve/main/tokenizer.json'
		},
		ModelAsset{
			pack: 'clip'
			rel:  'embeddings/fastembed/clip-vit-b32-image/model.onnx'
			url:  '${hf_base}/Qdrant/clip-ViT-B-32-vision/resolve/main/model.onnx'
		},
		// Printed OCR (PP-OCRv6 Tiny, ~6 MB)
		ModelAsset{
			pack: 'ocr'
			rel:  'ppocr/det/inference.onnx'
			url:  '${hf_base}/PaddlePaddle/PP-OCRv6_tiny_det_onnx/resolve/main/inference.onnx'
		},
		ModelAsset{
			pack: 'ocr'
			rel:  'ppocr/det/inference.yml'
			url:  '${hf_base}/PaddlePaddle/PP-OCRv6_tiny_det_onnx/resolve/main/inference.yml'
		},
		ModelAsset{
			pack: 'ocr'
			rel:  'ppocr/rec/inference.onnx'
			url:  '${hf_base}/PaddlePaddle/PP-OCRv6_tiny_rec_onnx/resolve/main/inference.onnx'
		},
		ModelAsset{
			pack: 'ocr'
			rel:  'ppocr/rec/inference.yml'
			url:  '${hf_base}/PaddlePaddle/PP-OCRv6_tiny_rec_onnx/resolve/main/inference.yml'
		},
		// Handwritten notes OCR (PP-OCRv5 Mobile, ~20 MB)
		ModelAsset{
			pack: 'ocr-handwriting'
			rel:  'ppocr-handwriting/det/inference.onnx'
			url:  '${hf_base}/PaddlePaddle/PP-OCRv5_mobile_det_onnx/resolve/main/inference.onnx'
		},
		ModelAsset{
			pack: 'ocr-handwriting'
			rel:  'ppocr-handwriting/det/inference.yml'
			url:  '${hf_base}/PaddlePaddle/PP-OCRv5_mobile_det_onnx/resolve/main/inference.yml'
		},
		ModelAsset{
			pack: 'ocr-handwriting'
			rel:  'ppocr-handwriting/rec/inference.onnx'
			url:  '${hf_base}/PaddlePaddle/PP-OCRv5_mobile_rec_onnx/resolve/main/inference.onnx'
		},
		ModelAsset{
			pack: 'ocr-handwriting'
			rel:  'ppocr-handwriting/rec/inference.yml'
			url:  '${hf_base}/PaddlePaddle/PP-OCRv5_mobile_rec_onnx/resolve/main/inference.yml'
		},
		// Optional lightweight image captioner (ViT-GPT2 INT8 ONNX)
		ModelAsset{
			pack: 'caption'
			rel:  'caption/encoder_model_quantized.onnx'
			url:  '${hf_base}/Xenova/vit-gpt2-image-captioning/resolve/main/onnx/encoder_model_quantized.onnx'
		},
		ModelAsset{
			pack: 'caption'
			rel:  'caption/decoder_model_quantized.onnx'
			url:  '${hf_base}/Xenova/vit-gpt2-image-captioning/resolve/main/onnx/decoder_model_quantized.onnx'
		},
		ModelAsset{
			pack: 'caption'
			rel:  'caption/vocab.txt'
			url:  '${hf_base}/Xenova/vit-gpt2-image-captioning/resolve/main/vocab.json'
		},
	]
}

fn find_installed_in_dir(root string, target_name string) bool {
	if !os.is_dir(root) {
		return false
	}
	for name in os.ls(root) or { return false } {
		p := os.join_path(root, name)
		if os.is_dir(p) {
			if find_installed_in_dir(p, target_name) {
				return true
			}
		} else if name == target_name && os.file_size(p) > 0 {
			return true
		}
	}
	return false
}

fn asset_present(models_dir string, a &ModelAsset) bool {
	full := os.join_path(models_dir, a.rel)
	if os.is_file(full) && os.file_size(full) > 0 {
		return true
	}
	// Also recognize HuggingFace snapshot cache layout under embeddings/fastembed/<sub_dir>
	if a.rel.starts_with('embeddings/fastembed/') {
		sub := a.rel.all_after('embeddings/fastembed/').all_before('/')
		return find_installed_in_dir(os.join_path(models_dir, 'embeddings', 'fastembed', sub),
			os.base(a.rel))
	}
	return false
}

fn download_asset(url string, dest string) ! {
	os.mkdir_all(os.dir(dest))!
	tmp := '${dest}.part'
	if curl := os.find_abs_path_of_executable('curl') {
		mut p := os.new_process(curl)
		p.set_args(['--fail', '--location', '--retry', '3', '--progress-bar', url, '-o', tmp])
		p.run()
		p.wait()
		code := p.code
		p.close()
		if code == 0 && os.is_file(tmp) && os.file_size(tmp) > 0 {
			os.mv(tmp, dest)!
			return
		}
		os.rm(tmp) or {}
	}
	http.download_file(url, tmp)!
	os.mv(tmp, dest)!
}

pub fn run_models(cfg &config.AppConfig, args []string) ! {
	sub := if args.len == 0 { 'status' } else { args[0] }
	if sub in ['-h', '--help'] {
		println('Usage: dsearch models <status|list|download> [PACK]')
		println('  Packs: core (minilm+ocr), all, minilm, clip, ocr, ocr-handwriting, caption')
		return
	}
	assets := all_model_assets()
	if sub in ['status', 'list'] {
		println('Models directory: ${home_short(cfg.models_dir)}\n')
		for pack in ['minilm', 'clip', 'ocr', 'ocr-handwriting', 'caption'] {
			pack_assets := assets.filter(it.pack == pack)
			mut ok_cnt := 0
			for a in pack_assets {
				if asset_present(cfg.models_dir, &a) {
					ok_cnt++
				}
			}
			state := if ok_cnt == pack_assets.len {
				'${ansi_green}installed${ansi_reset}'
			} else if ok_cnt > 0 {
				'${ansi_yellow}partial (${ok_cnt}/${pack_assets.len})${ansi_reset}'
			} else {
				'${ansi_dim}not installed${ansi_reset}'
			}
			println('  ${pack:-16} ${state}')
		}
		return
	}
	if sub != 'download' {
		return error('unknown models subcommand: ${sub} (expected status, list, or download)')
	}
	target := if args.len > 1 { args[1] } else { 'core' }
	valid_packs := ['minilm', 'clip', 'ocr', 'ocr-handwriting', 'caption']
	selected := match target {
		'all' { valid_packs.clone() }
		'core' { ['minilm', 'ocr', 'ocr-handwriting'] }
		else {
			if target !in valid_packs {
				return error('unknown model pack: ${target} (valid packs: core, all, ${valid_packs.join(', ')})')
			}
			[target]
		}
	}
	mut downloaded, mut skipped := 0, 0
	for a in assets {
		if a.pack !in selected {
			continue
		}
		if asset_present(cfg.models_dir, &a) {
			println('  ${ansi_dim}✓ already installed:${ansi_reset} ${a.rel}')
			skipped++
			continue
		}
		dest := os.join_path(cfg.models_dir, a.rel)
		println('${ansi_bold}Downloading [${a.pack}]:${ansi_reset} ${a.rel}')
		download_asset(a.url, dest)!
		downloaded++
	}
	println('${ansi_green}✓ Models ready${ansi_reset} (downloaded: ${downloaded}, already present: ${skipped})')
}
