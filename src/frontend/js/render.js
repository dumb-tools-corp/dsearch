// Safe template-based DOM renderer and application controller.
// All indexed content, snippets, paths, OCR excerpts, and model output are
// rendered exclusively via <template> cloning + textContent / createElement.

import {
  abortChannel,
  createConversation,
  deleteConversation,
  fetchConversations,
  fetchHealth,
  fetchHistory,
  fetchMessages,
  fetchModels,
  fetchPreview,
  fetchRules,
  fetchSettings,
  fetchStatus,
  isAbortError,
  pollJob,
  postConversationMessage,
  saveRules,
  saveSetting,
  searchKnowledge,
  streamRagAnswer,
  testRule,
  updateConversation,
} from './api.js';
import { bindKeyboard } from './keyboard.js';
import {
  clearQueryFilters,
  parseQueryFilters,
  setAfterFilter,
  state,
  toggleQueryFilter,
  updateState,
} from './state.js';

const $ = id => document.getElementById(id);

let searchTimer = null;
let toastTimer = null;

function toast(message) {
  const node = $('toast');
  node.textContent = message;
  node.style.display = 'block';
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => {
    node.style.display = 'none';
  }, 2600);
}

function cloneTemplate(id) {
  return $(id).content.firstElementChild.cloneNode(true);
}

function formatBytes(bytes) {
  if (!Number.isFinite(bytes) || bytes <= 0) return '';
  const units = ['B', 'KB', 'MB', 'GB'];
  let n = bytes;
  let i = 0;
  while (n >= 1024 && i < units.length - 1) {
    n /= 1024;
    i++;
  }
  return (i === 0 ? String(n) : n.toFixed(1)) + ' ' + units[i];
}

function formatTimestamp(unixSeconds) {
  if (!unixSeconds || unixSeconds <= 0) return '';
  return new Date(unixSeconds * 1000).toLocaleString();
}

/**
 * Render inline markdown (code spans, bold, and clickable [N] source citations)
 * safely using DOM nodes and textContent only.
 */
function appendInlineSafe(container, text, onCiteClick) {
  const pattern = /(`[^`]+`|\*\*[^*]+\*\*|\[\d+\])/g;
  let lastIndex = 0;
  let match;
  while ((match = pattern.exec(text)) !== null) {
    if (match.index > lastIndex) {
      container.append(document.createTextNode(text.slice(lastIndex, match.index)));
    }
    const token = match[0];
    if (token.startsWith('`') && token.endsWith('`')) {
      const code = document.createElement('code');
      code.textContent = token.slice(1, -1);
      container.append(code);
    } else if (token.startsWith('**') && token.endsWith('**')) {
      const strong = document.createElement('strong');
      strong.textContent = token.slice(2, -2);
      container.append(strong);
    } else if (/^\[\d+\]$/.test(token)) {
      const num = Number(token.slice(1, -1));
      const btn = document.createElement('button');
      btn.type = 'button';
      btn.className = 'cite-btn';
      btn.textContent = token;
      btn.title = 'Jump to source ' + num;
      btn.addEventListener('click', () => onCiteClick(num));
      container.append(btn);
    }
    lastIndex = pattern.lastIndex;
  }
  if (lastIndex < text.length) {
    container.append(document.createTextNode(text.slice(lastIndex)));
  }
}

/**
 * Render block markdown safely into `target` using createElement + textContent.
 */
function renderMarkdownSafe(target, rawText, onCiteClick = () => {}) {
  target.replaceChildren();
  const lines = String(rawText || '').replace(/\r/g, '').split('\n');
  let paragraph = [];
  let listEl = null;
  let inCode = false;
  let codeLines = [];

  const flushParagraph = () => {
    if (!paragraph.length) return;
    const p = document.createElement('p');
    paragraph.forEach((line, idx) => {
      if (idx > 0) p.append(document.createElement('br'));
      appendInlineSafe(p, line, onCiteClick);
    });
    target.append(p);
    paragraph = [];
  };

  const closeList = () => {
    listEl = null;
  };

  for (const line of lines) {
    const trimmed = line.trim();
    if (trimmed.startsWith('```')) {
      flushParagraph();
      closeList();
      if (inCode) {
        const pre = document.createElement('pre');
        const code = document.createElement('code');
        code.textContent = codeLines.join('\n');
        pre.append(code);
        target.append(pre);
        codeLines = [];
        inCode = false;
      } else {
        inCode = true;
      }
      continue;
    }
    if (inCode) {
      codeLines.push(line);
      continue;
    }
    if (!trimmed) {
      flushParagraph();
      closeList();
      continue;
    }
    const heading = /^(#{1,3})\s+(.+)$/.exec(line);
    if (heading) {
      flushParagraph();
      closeList();
      const h = document.createElement('h' + Math.min(3, heading[1].length + 1));
      appendInlineSafe(h, heading[2], onCiteClick);
      target.append(h);
      continue;
    }
    const bullet = /^\s*[-*]\s+(.+)$/.exec(line);
    if (bullet) {
      flushParagraph();
      if (!listEl) {
        listEl = document.createElement('ul');
        target.append(listEl);
      }
      const li = document.createElement('li');
      appendInlineSafe(li, bullet[1], onCiteClick);
      listEl.append(li);
      continue;
    }
    closeList();
    paragraph.push(line);
  }
  flushParagraph();
  if (inCode && codeLines.length) {
    const pre = document.createElement('pre');
    const code = document.createElement('code');
    code.textContent = codeLines.join('\n');
    pre.append(code);
    target.append(pre);
  }
}

/* ---------- Views & Sidebar ---------- */

function showView(name) {
  updateState({ view: name });
  document.querySelectorAll('.view').forEach(v => v.classList.remove('active'));
  $(name + 'View').classList.add('active');
  document
    .querySelectorAll('[data-view]')
    .forEach(btn => btn.classList.toggle('active', btn.dataset.view === name));
  $('app').classList.remove('open');

  const titles = {
    search: 'Search knowledge',
    chat: 'Conversations',
    history: 'Reading history',
    settings: 'Settings',
  };
  if (titles[name]) $('topTitle').textContent = titles[name];
}

function toggleSidebar() {
  const app = $('app');
  if (window.matchMedia('(max-width: 768px)').matches) {
    app.classList.toggle('open');
  } else {
    app.classList.toggle('collapsed');
    try {
      localStorage.setItem(
        'dsearch.sidebar',
        app.classList.contains('collapsed') ? 'collapsed' : 'open'
      );
    } catch (_) {}
  }
}

/* ---------- Bidirectional Filter Pills <-> Query Input ---------- */

function syncPillsFromQuery(rawQuery) {
  const parsed = parseQueryFilters(rawQuery);
  const pills = $('filterPills').querySelectorAll('.filter-pill');
  pills.forEach(btn => {
    const key = btn.dataset.filterKey;
    const val = btn.dataset.filterVal;
    let active = false;
    if (key === 'type') active = parsed.types.has(val);
    else if (key === 'source') active = parsed.sources.has(val);
    else if (key === 'in' && val === 'calendar') active = parsed.inCalendar;
    btn.classList.toggle('active', active);
    btn.setAttribute('aria-pressed', String(active));
  });

  const afterInput = $('afterMonthInput');
  if (afterInput.value !== parsed.after) {
    afterInput.value = parsed.after;
  }
  $('afterPillWrap').classList.toggle('active', Boolean(parsed.after));

  const hasAny =
    parsed.types.size > 0 ||
    parsed.sources.size > 0 ||
    parsed.inCalendar ||
    Boolean(parsed.after);
  $('clearFiltersBtn').hidden = !hasAny;
}

function setQueryAndSearch(nextQuery, immediate = false) {
  $('searchInput').value = nextQuery;
  updateState({ query: nextQuery });
  syncPillsFromQuery(nextQuery);
  scheduleSearch(nextQuery, immediate);
}

/* ---------- Live Search & Split-Pane Preview ---------- */

function scheduleSearch(query, immediate = false) {
  clearTimeout(searchTimer);
  const trimmed = query.trim();
  if (!trimmed) {
    abortChannel('search');
    abortChannel('preview');
    updateState({ results: [], selectedIndex: -1, preview: null });
    renderSearchResults();
    renderPreview();
    $('resultsCount').textContent = 'Type to search your local index';
    $('searchLatency').textContent = '';
    return;
  }
  if (immediate) {
    runSearch(trimmed);
  } else {
    searchTimer = setTimeout(() => runSearch(trimmed), 140);
  }
}

async function runSearch(query) {
  const started = performance.now();
  $('resultsCount').textContent = 'Searching…';
  try {
    const data = await searchKnowledge(query, 40);
    const elapsed = Math.round(performance.now() - started);
    const results = data.results || [];
    updateState({
      results,
      selectedIndex: results.length ? 0 : -1,
      preview: null,
    });
    $('resultsCount').textContent =
      results.length + (results.length === 1 ? ' result' : ' results');
    $('searchLatency').textContent = elapsed + ' ms';
    renderSearchResults();
    if (results.length) {
      loadPreviewForIndex(0);
    } else {
      renderPreview();
    }
  } catch (error) {
    if (isAbortError(error)) return;
    $('resultsCount').textContent = 'Search error';
    toast(error.message);
  }
}

function renderSearchResults() {
  const root = $('searchResults');
  root.replaceChildren();
  if (!state.results.length) {
    if (state.query.trim()) {
      const empty = document.createElement('div');
      empty.className = 'empty-note';
      empty.textContent = 'No matching results for "' + state.query.trim() + '".';
      root.append(empty);
    }
    return;
  }

  const fragment = document.createDocumentFragment();
  state.results.forEach((item, index) => {
    const row = cloneTemplate('tpl-result-row');
    row.dataset.index = String(index);
    const isSelected = index === state.selectedIndex;
    row.classList.toggle('selected', isSelected);
    row.setAttribute('aria-selected', String(isSelected));

    row.querySelector('.result-title').textContent =
      item.title || item.path || item.id || 'Untitled';
    row.querySelector('.kind-badge').textContent = item.kind || item.source || 'file';
    row.querySelector('.result-path').textContent = item.path || item.url || '';
    row.querySelector('.result-snippet').textContent = item.snippet || '';

    const footParts = [];
    if (Number.isFinite(item.score) && item.score > 0) {
      footParts.push('score ' + Number(item.score).toFixed(1));
    }
    if (item.page) footParts.push('p.' + item.page);
    if (item.line) footParts.push('L' + item.line);
    if (item.updated_at) footParts.push(new Date(item.updated_at * 1000).toLocaleDateString());
    row.querySelector('.result-foot').textContent = footParts.join(' · ');

    row.addEventListener('click', () => selectResult(index));
    row.addEventListener('dblclick', () => openResultItem(item));
    fragment.append(row);
  });
  root.append(fragment);
}

function selectResult(index) {
  if (!state.results.length) return;
  const clamped = Math.max(0, Math.min(state.results.length - 1, index));
  updateState({ selectedIndex: clamped });
  const rows = $('searchResults').querySelectorAll('.result-row');
  rows.forEach((row, idx) => {
    const selected = idx === clamped;
    row.classList.toggle('selected', selected);
    row.setAttribute('aria-selected', String(selected));
    if (selected) row.scrollIntoView({ block: 'nearest' });
  });
  loadPreviewForIndex(clamped);
}

async function loadPreviewForIndex(index) {
  const item = state.results[index];
  if (!item) {
    renderPreview();
    return;
  }
  updateState({ previewLoading: true, preview: null });
  renderPreview();
  if (item.kind === 'calendar') {
    updateState({
      previewLoading: false,
      preview: {
        kind: 'calendar',
        title: item.title,
        path: item.path,
        excerpt: item.snippet,
      },
    });
    renderPreview();
    return;
  }
  try {
    const data = await fetchPreview(item);
    updateState({ previewLoading: false, preview: data });
    renderPreview();
  } catch (error) {
    if (isAbortError(error)) return;
    updateState({ previewLoading: false, preview: null });
    renderPreview();
  }
}

function renderPreview() {
  const item = state.results[state.selectedIndex];
  if (!item) {
    $('previewEmpty').hidden = false;
    $('previewContent').hidden = true;
    return;
  }
  $('previewEmpty').hidden = true;
  $('previewContent').hidden = false;

  const preview = state.preview || {};
  $('previewTitle').textContent = preview.title || item.title || item.path || 'Result';
  $('previewPath').textContent = preview.path || item.path || item.url || item.id || '';

  const metaRoot = $('previewMeta');
  metaRoot.replaceChildren();
  const chips = [
    ['kind', preview.kind || item.kind || item.source],
    ['score', Number.isFinite(item.score) ? Number(item.score).toFixed(2) : ''],
    ['page', item.page ? String(item.page) : ''],
    ['line', item.line ? String(item.line) : ''],
    ['size', formatBytes(preview.size ?? item.size)],
    ['updated', formatTimestamp(preview.mtime || preview.updated_at || item.updated_at)],
    ['site', preview.site_name || ''],
    ['author', preview.author || ''],
  ];
  for (const [k, v] of chips) {
    if (!v) continue;
    const chip = cloneTemplate('tpl-preview-meta');
    chip.querySelector('.meta-k').textContent = k + ':';
    chip.querySelector('.meta-v').textContent = v;
    metaRoot.append(chip);
  }

  $('previewSnippet').textContent = item.snippet || '(No matched snippet)';

  const ocrParts = [];
  if (preview.caption_text) ocrParts.push('[Caption] ' + preview.caption_text);
  if (preview.ocr_text) ocrParts.push('[OCR]\n' + preview.ocr_text);
  if (ocrParts.length) {
    $('previewOcrWrap').hidden = false;
    $('previewOcr').textContent = ocrParts.join('\n\n');
  } else {
    $('previewOcrWrap').hidden = true;
    $('previewOcr').textContent = '';
  }

  $('previewExcerptLabel').textContent =
    (preview.kind || item.kind) === 'web_page' ? 'Saved web text excerpt' : 'Indexed text excerpt';
  if (state.previewLoading) {
    $('previewExcerpt').textContent = 'Loading excerpt…';
  } else {
    $('previewExcerpt').textContent =
      preview.excerpt || item.snippet || '(No indexed text excerpt available)';
  }
}

function openResultItem(item) {
  if (!item) return;
  if (item.kind === 'conversation' || item.kind === 'answer') {
    openConversation(item.id);
  } else if (item.kind === 'web_page') {
    if (item.url) {
      window.open(item.url, '_blank', 'noopener,noreferrer');
    } else {
      toast('Saved web page: ' + (item.title || item.id));
    }
  } else if (item.kind === 'calendar') {
    toast('Calendar event: ' + item.title + ' (' + item.snippet + ')');
  } else if (item.path) {
    window.location.href =
      'file://' + encodeURI(item.path) + (item.page ? '#page=' + item.page : '');
  }
}

async function copySelectedPath() {
  const item = state.results[state.selectedIndex];
  if (!item) return;
  const text = item.path || item.url || item.id || '';
  if (!text) return;
  try {
    await navigator.clipboard.writeText(text);
    toast('Copied: ' + text);
  } catch (error) {
    toast('Copy failed: ' + error.message);
  }
}

/* ---------- Streaming RAG Answer Drawer (SSE + Early Citations) ---------- */

function openRagDrawer(initialQuery = '') {
  updateState({ ragOpen: true });
  $('ragDrawer').classList.add('open');
  if (initialQuery) {
    $('ragInput').value = initialQuery;
    startRagStream(initialQuery);
  } else {
    $('ragInput').focus();
  }
}

function closeRagDrawer() {
  abortChannel('rag');
  updateState({ ragOpen: false, ragStreaming: false });
  $('ragDrawer').classList.remove('open');
  $('ragStopBtn').hidden = true;
}

function highlightRagSource(sourceId) {
  updateState({ highlightedSourceId: sourceId });
  const cards = $('ragSources').querySelectorAll('.source-card');
  cards.forEach(card => {
    const match = Number(card.dataset.sourceId) === sourceId;
    card.classList.toggle('highlighted', match);
    if (match) card.scrollIntoView({ behavior: 'smooth', block: 'nearest' });
  });
  const source = state.ragSources.find(s => Number(s.id) === sourceId);
  if (source && (source.path || source.url)) {
    const previewItem = {
      kind: source.kind || 'file',
      id: source.path || source.url || '',
      path: source.path || '',
      url: source.url || null,
      title: source.name || source.path || 'Source',
      snippet: source.snippet || '',
      page: source.page || null,
      line: source.line || null,
      score: 0,
    };
    state.results = [previewItem, ...state.results.filter(r => r.path !== previewItem.path)];
    state.selectedIndex = 0;
    renderSearchResults();
    loadPreviewForIndex(0);
  }
}

function renderRagSources() {
  const root = $('ragSources');
  root.replaceChildren();
  const sources = state.ragSources || [];
  $('ragSourcesHeading').hidden = sources.length === 0;
  sources.forEach(source => {
    const card = cloneTemplate('tpl-source-card');
    card.dataset.sourceId = String(source.id || '');
    card.classList.toggle(
      'highlighted',
      Number(source.id) === Number(state.highlightedSourceId)
    );
    card.querySelector('.source-id').textContent = '[' + (source.id || '?') + ']';
    const loc = source.page
      ? ' · p.' + source.page
      : source.line
        ? ' · L' + source.line
        : '';
    card.querySelector('.source-name').textContent =
      (source.name || source.path || 'Source') + loc;
    card.querySelector('.source-card-path').textContent = source.path || source.url || '';
    card.querySelector('.source-card-snippet').textContent = source.snippet || '';
    card.addEventListener('click', () => highlightRagSource(Number(source.id)));
    root.append(card);
  });
}

function renderRagStatus(text, streaming = false) {
  const node = $('ragStatus');
  node.replaceChildren();
  if (streaming) {
    const pulse = document.createElement('span');
    pulse.className = 'rag-pulse';
    node.append(pulse);
  }
  const label = document.createElement('span');
  label.textContent = text;
  node.append(label);
}

async function startRagStream(query) {
  const trimmed = query.trim();
  if (!trimmed) return;
  updateState({
    ragQuery: trimmed,
    ragStreaming: true,
    ragAnswer: '',
    ragSources: [],
    highlightedSourceId: null,
  });
  $('ragStopBtn').hidden = false;
  $('ragAnswer').replaceChildren();
  renderRagSources();
  renderRagStatus('Retrieving local sources…', true);

  try {
    await streamRagAnswer(
      trimmed,
      {
        model: $('modelPicker')?.value || '',
        grounding: $('groundingToggle')?.checked ?? true,
      },
      {
        onSources(sources) {
          updateState({ ragSources: sources });
          renderRagSources();
          renderRagStatus(
            sources.length
              ? 'Retrieved ' + sources.length + ' sources · streaming answer…'
              : 'Generating answer…',
            true
          );
        },
        onThinking(chars) {
          renderRagStatus('Reasoning (' + chars.toLocaleString() + ' chars)…', true);
        },
        onDelta(chunk) {
          state.ragAnswer += chunk;
          renderMarkdownSafe($('ragAnswer'), state.ragAnswer, highlightRagSource);
          renderRagStatus('Streaming grounded answer…', true);
        },
        onDone(payload) {
          if (payload.sources && payload.sources.length) {
            updateState({ ragSources: payload.sources });
            renderRagSources();
          }
          if (payload.status === 'ready') {
            state.ragAnswer = payload.answer || state.ragAnswer;
            renderMarkdownSafe($('ragAnswer'), state.ragAnswer, highlightRagSource);
            renderRagStatus(
              'Done · ' + (payload.model || 'local model'),
              false
            );
          } else if (payload.status === 'no_context') {
            renderRagStatus('No matching local context found for this question.', false);
          } else {
            renderRagStatus(payload.error || 'Model unavailable.', false);
          }
        },
        onError(message) {
          renderRagStatus('Error: ' + message, false);
        },
      }
    );
  } catch (error) {
    if (isAbortError(error)) {
      renderRagStatus('Generation cancelled.', false);
    } else {
      renderRagStatus('Error: ' + error.message, false);
    }
  } finally {
    updateState({ ragStreaming: false });
    $('ragStopBtn').hidden = true;
  }
}

/* ---------- Conversations / Chat ---------- */

function renderConversationList() {
  const q = $('chatFilter').value.trim().toLowerCase();
  const root = $('history');
  root.replaceChildren();
  const list = state.conversations.filter(c =>
    (c.title || '').toLowerCase().includes(q)
  );
  if (!list.length) {
    const empty = document.createElement('div');
    empty.className = 'empty-note';
    empty.textContent = state.conversations.length ? 'No matching chats.' : 'No saved chats yet.';
    root.append(empty);
    return;
  }
  const sections = [
    ['Pinned', list.filter(c => c.pinned)],
    ['Chats', list.filter(c => !c.pinned)],
  ];
  for (const [heading, items] of sections) {
    if (!items.length) continue;
    const label = document.createElement('div');
    label.className = 'section-label';
    label.textContent = heading;
    root.append(label);
    for (const c of items) {
      const row = cloneTemplate('tpl-conversation-row');
      row.classList.toggle('active', c.id === state.activeConversation);
      const btn = row.querySelector('.conversation-btn');
      btn.textContent = c.title;
      btn.title = c.title;
      btn.addEventListener('click', () => openConversation(c.id));

      const pinBtn = row.querySelector('.pin-btn');
      pinBtn.textContent = c.pinned ? 'Unpin' : 'Pin';
      pinBtn.addEventListener('click', async ev => {
        ev.stopPropagation();
        try {
          await updateConversation(c.id, { pinned: !c.pinned });
          await loadConversations();
        } catch (err) {
          toast(err.message);
        }
      });

      const delBtn = row.querySelector('.del-btn');
      delBtn.addEventListener('click', async ev => {
        ev.stopPropagation();
        try {
          await deleteConversation(c.id);
          if (state.activeConversation === c.id) {
            updateState({ activeConversation: null });
            $('messages').replaceChildren();
          }
          await loadConversations();
        } catch (err) {
          toast(err.message);
        }
      });
      root.append(row);
    }
  }
}

async function loadConversations() {
  const data = await fetchConversations(200);
  updateState({ conversations: data.conversations || [] });
  renderConversationList();
}

function appendChatMessage(role, content, sources = [], model = null) {
  const node = cloneTemplate('tpl-message');
  node.classList.add(role);
  node.querySelector('.avatar').textContent = role === 'user' ? 'U' : 'D';
  node.querySelector('.message-role').textContent =
    role === 'user' ? 'You' : 'dsearch' + (model ? ' · ' + model : '');
  const contentEl = node.querySelector('.message-content');
  renderMarkdownSafe(contentEl, content, id => {
    const card = node.querySelector('[data-source-id="' + id + '"]');
    if (card) {
      card.classList.add('highlighted');
      card.scrollIntoView({ behavior: 'smooth', block: 'nearest' });
    }
  });
  const srcRoot = node.querySelector('.sources-list');
  (sources || []).forEach(source => {
    const card = cloneTemplate('tpl-source-card');
    card.dataset.sourceId = String(source.id || '');
    card.querySelector('.source-id').textContent = '[' + (source.id || '') + ']';
    card.querySelector('.source-name').textContent = source.name || source.path || 'Source';
    card.querySelector('.source-card-path').textContent = source.path || source.url || '';
    card.querySelector('.source-card-snippet').textContent = source.snippet || '';
    card.addEventListener('click', () => {
      if (source.url) window.open(source.url, '_blank', 'noopener,noreferrer');
      else if (source.path) window.location.href = 'file://' + encodeURI(source.path);
    });
    srcRoot.append(card);
  });
  $('messages').append(node);
  $('chatScroll').scrollTop = $('chatScroll').scrollHeight;
  return { node, contentEl, srcRoot };
}

async function openConversation(id) {
  try {
    const data = await fetchMessages(id);
    updateState({ activeConversation: id });
    $('messages').replaceChildren();
    (data.messages || []).forEach(m =>
      appendChatMessage(m.role, m.content, m.sources || [], m.model)
    );
    showView('chat');
    const match = state.conversations.find(c => c.id === id);
    if (match) $('topTitle').textContent = match.title;
    renderConversationList();
  } catch (error) {
    toast(error.message);
  }
}

async function sendChatMessage(content) {
  if (state.busyChat || !content.trim()) return;
  if (!state.activeConversation) {
    const created = await createConversation(content.trim().slice(0, 64));
    updateState({ activeConversation: created.id });
    await loadConversations();
  }
  updateState({ busyChat: true });
  $('send').disabled = true;
  appendChatMessage('user', content);
  $('prompt').value = '';
  const live = appendChatMessage('assistant', 'Retrieving local sources…', [], $('modelPicker').value || null);
  try {
    const queued = await postConversationMessage(
      state.activeConversation,
      content,
      $('modelPicker').value,
      $('groundingToggle').checked
    );
    let cursor = 0;
    let acc = '';
    for (let i = 0; i < 1800; i++) {
      await new Promise(r => setTimeout(r, 200));
      const job = await pollJob(queued.job_id, cursor);
      if (job.reset) acc = job.answer || '';
      else acc += job.delta || '';
      cursor = Number.isFinite(job.seq) ? job.seq : cursor;
      if (acc) renderMarkdownSafe(live.contentEl, acc);
      if (['ready', 'unavailable', 'failed', 'cancelled'].includes(job.status)) {
        live.node.remove();
        const res = job.result || {};
        appendChatMessage(
          'assistant',
          res.answer || job.error || res.error || 'No answer returned.',
          res.sources || job.sources || [],
          res.model || null
        );
        break;
      }
    }
    await loadConversations();
  } catch (error) {
    live.node.remove();
    appendChatMessage('assistant', 'Error: ' + error.message);
    toast(error.message);
  } finally {
    updateState({ busyChat: false });
    $('send').disabled = false;
  }
}

/* ---------- History & Settings ---------- */

function renderVisits() {
  const q = $('visitFilter').value.trim().toLowerCase();
  const root = $('visitResults');
  root.replaceChildren();
  const list = state.visits.filter(v =>
    ((v.title || '') + ' ' + (v.url || '')).toLowerCase().includes(q)
  );
  if (!list.length) {
    const empty = document.createElement('div');
    empty.className = 'empty-note';
    empty.textContent = 'No saved web visits yet.';
    root.append(empty);
    return;
  }
  for (const v of list) {
    const row = cloneTemplate('tpl-visit-row');
    row.href = v.url;
    row.querySelector('.visit-title').textContent = v.title || v.url;
    row.querySelector('.visit-url').textContent = v.url;
    row.querySelector('.visit-time').textContent = formatTimestamp(v.visited_at);
    root.append(row);
  }
}

async function loadVisits() {
  try {
    const data = await fetchHistory(200);
    updateState({ visits: data.visits || [] });
    renderVisits();
  } catch (error) {
    toast(error.message);
  }
}

async function loadSettingsView() {
  try {
    const [cfgData, rulesData] = await Promise.all([fetchSettings(), fetchRules()]);
    const settings = cfgData.settings || {};
    const resources = settings.resources || {};
    const answer = settings.answer || {};
    const indexing = settings.indexing || {};
    const search = settings.search || {};

    const fields = [
      ['search.default_limit', 'Default search results', search.default_limit],
      ['indexing.embeddings_enabled', 'Enable semantic embeddings', indexing.embeddings_enabled],
      ['resources.model_idle_timeout_seconds', 'Model idle unload timeout (seconds)', resources.model_idle_timeout_seconds],
      ['resources.max_workers', 'Max concurrent OCR/embedding workers', resources.max_workers],
      ['resources.nice_level', 'Background nice priority (0-19)', resources.nice_level],
      ['resources.ionice_idle', 'Background IDLE IO priority (ionice)', resources.ionice_idle],
      ['resources.pause_on_battery', 'Pause heavy ML on battery', resources.pause_on_battery],
      ['resources.max_cpu_load_per_core', 'Pause heavy ML above CPU load/core', resources.max_cpu_load_per_core],
      ['answer.model', 'Answer model', answer.model],
      ['answer.endpoint', 'Ollama endpoint', answer.endpoint],
      ['answer.retrieval_limit', 'RAG retrieved passages', answer.retrieval_limit],
    ];

    const root = $('settingsFields');
    root.replaceChildren();
    for (const [key, label, value] of fields) {
      const row = cloneTemplate('tpl-setting-row');
      row.querySelector('.setting-label').textContent = label;
      row.querySelector('.setting-key').textContent = key;
      const input = row.querySelector('.setting-input');
      const isBool = typeof value === 'boolean';
      input.type = isBool ? 'checkbox' : 'text';
      if (isBool) input.checked = value;
      else input.value = value ?? '';
      row.querySelector('.setting-save').addEventListener('click', async () => {
        try {
          await saveSetting(key, isBool ? input.checked : input.value);
          toast(label + ' updated');
        } catch (err) {
          toast(err.message);
        }
      });
      root.append(row);
    }

    const r = rulesData.rules || {};
    $('ruleAllowDomains').value = (r.allow_domains || []).join(', ');
    $('ruleExcludeDomains').value = (r.exclude_domains || []).join(', ');
    $('ruleExcludePatterns').value = (r.exclude_patterns || []).join('\n');
    $('ruleMinText').value = r.minimum_text_length ?? 800;
    $('ruleMinParagraphs').value = r.minimum_paragraphs ?? 4;
    $('ruleMaxSize').value = r.max_page_size_mb ?? 10;
  } catch (error) {
    $('settingsFields').textContent = error.message;
  }
}

/* ---------- Wiring & Boot ---------- */

function wireEvents() {
  document.querySelectorAll('[data-view]').forEach(btn => {
    btn.addEventListener('click', () => {
      const view = btn.dataset.view;
      showView(view);
      if (view === 'history') loadVisits();
      if (view === 'settings') loadSettingsView();
      if (view === 'search') $('searchInput').focus();
    });
  });

  $('newChat').addEventListener('click', () => {
    updateState({ activeConversation: null });
    $('messages').replaceChildren();
    showView('chat');
    $('prompt').focus();
  });

  $('sideToggle').addEventListener('click', toggleSidebar);
  $('menuBtn').addEventListener('click', () => $('app').classList.toggle('open'));
  $('scrim').addEventListener('click', () => $('app').classList.remove('open'));
  $('brandBtn').addEventListener('click', () => {
    if ($('app').classList.contains('collapsed')) toggleSidebar();
  });

  // Search form & live input with AbortController cancellation
  $('searchForm').addEventListener('submit', ev => {
    ev.preventDefault();
    setQueryAndSearch($('searchInput').value, true);
  });

  $('searchInput').addEventListener('input', ev => {
    const val = ev.target.value;
    updateState({ query: val });
    syncPillsFromQuery(val);
    scheduleSearch(val, false);
  });

  // Interactive filter pills synced bidirectionally with #searchInput
  $('filterPills').querySelectorAll('.filter-pill').forEach(btn => {
    btn.addEventListener('click', () => {
      const next = toggleQueryFilter(
        $('searchInput').value,
        btn.dataset.filterKey,
        btn.dataset.filterVal
      );
      setQueryAndSearch(next, true);
    });
  });

  $('afterMonthInput').addEventListener('change', ev => {
    const next = setAfterFilter($('searchInput').value, ev.target.value);
    setQueryAndSearch(next, true);
  });

  $('clearFiltersBtn').addEventListener('click', () => {
    const next = clearQueryFilters($('searchInput').value);
    setQueryAndSearch(next, true);
  });

  // Preview actions
  $('previewCopyBtn').addEventListener('click', copySelectedPath);
  $('previewOpenBtn').addEventListener('click', () => {
    openResultItem(state.results[state.selectedIndex]);
  });

  // Streaming RAG drawer controls
  $('toggleRagBtn').addEventListener('click', () => {
    if (state.ragOpen) closeRagDrawer();
    else openRagDrawer(parseQueryFilters($('searchInput').value).freeText);
  });
  $('askFromSearch').addEventListener('click', () => {
    const q = parseQueryFilters($('searchInput').value).freeText || $('searchInput').value.trim();
    openRagDrawer(q);
  });
  $('ragCloseBtn').addEventListener('click', closeRagDrawer);
  $('ragStopBtn').addEventListener('click', () => abortChannel('rag'));
  $('ragForm').addEventListener('submit', ev => {
    ev.preventDefault();
    startRagStream($('ragInput').value);
  });

  // Chat composer
  $('composer').addEventListener('submit', ev => {
    ev.preventDefault();
    sendChatMessage($('prompt').value);
  });
  $('prompt').addEventListener('keydown', ev => {
    if (ev.key === 'Enter' && !ev.shiftKey) {
      ev.preventDefault();
      $('composer').requestSubmit();
    }
  });
  $('chatFilter').addEventListener('input', renderConversationList);
  $('visitFilter').addEventListener('input', renderVisits);

  // Settings web rules
  $('saveWebRules').addEventListener('click', async () => {
    const splitList = id =>
      $(id)
        .value.split(/[\n,]/)
        .map(v => v.trim())
        .filter(Boolean);
    try {
      await saveRules({
        allow_domains: splitList('ruleAllowDomains'),
        exclude_domains: splitList('ruleExcludeDomains'),
        exclude_patterns: splitList('ruleExcludePatterns'),
        minimum_text_length: Number($('ruleMinText').value),
        minimum_paragraphs: Number($('ruleMinParagraphs').value),
        max_page_size_mb: Number($('ruleMaxSize').value),
      });
      toast('Website capture rules saved');
    } catch (error) {
      toast(error.message);
    }
  });

  $('testWebRule').addEventListener('click', async () => {
    const url = $('ruleTestUrl').value.trim();
    if (!url) return;
    try {
      const res = await testRule(url);
      $('ruleTestResult').textContent = res.allowed
        ? 'Allowed · ' + res.normalized_url
        : 'Blocked · ' + res.reason;
    } catch (error) {
      $('ruleTestResult').textContent = error.message;
    }
  });

  $('shortcutSheet').addEventListener('click', ev => {
    if (ev.target === $('shortcutSheet')) $('shortcutSheet').classList.remove('open');
  });

  // Keyboard-first navigation
  bindKeyboard({
    isSearchView: () => state.view === 'search',
    isRagOpen: () => state.ragOpen,
    closeRag: closeRagDrawer,
    isShortcutSheetOpen: () => $('shortcutSheet').classList.contains('open'),
    closeShortcutSheet: () => $('shortcutSheet').classList.remove('open'),
    toggleShortcutSheet: () => $('shortcutSheet').classList.toggle('open'),
    isMobileSidebarOpen: () => $('app').classList.contains('open'),
    closeMobileSidebar: () => $('app').classList.remove('open'),
    toggleSidebar,
    focusSearch: () => {
      showView('search');
      $('searchInput').focus();
      $('searchInput').select();
    },
    hasSearchQuery: () => Boolean($('searchInput').value.trim()),
    clearSearch: () => setQueryAndSearch('', true),
    moveSelection: delta => {
      if (!state.results.length) return;
      const next =
        state.selectedIndex < 0
          ? 0
          : (state.selectedIndex + delta + state.results.length) % state.results.length;
      selectResult(next);
    },
    openSelected: () => openResultItem(state.results[state.selectedIndex]),
    copySelectedPath,
    openRagFromCurrentQuery: () => {
      const q = parseQueryFilters($('searchInput').value).freeText || $('searchInput').value.trim();
      openRagDrawer(q);
    },
  });
}

async function boot() {
  try {
    if (localStorage.getItem('dsearch.sidebar') === 'collapsed') {
      $('app').classList.add('collapsed');
    }
  } catch (_) {}

  wireEvents();

  try {
    const health = await fetchHealth();
    $('modelLabel').textContent = (health.model || 'local') + ' · local';
    $('status').dataset.state = 'ok';
    $('statusText').textContent = 'Connected';

    try {
      const status = await fetchStatus();
      if (status?.pause?.paused) {
        $('statusText').textContent = 'Connected · ML paused (' + status.pause.reason + ')';
      }
    } catch (_) {}

    try {
      const modelData = await fetchModels();
      const picker = $('modelPicker');
      picker.replaceChildren();
      (modelData.models || []).forEach(m => {
        const opt = document.createElement('option');
        opt.value = m.name;
        opt.textContent = m.name;
        picker.append(opt);
      });
      picker.value = modelData.selected || '';
      if (!picker.options.length) {
        const opt = document.createElement('option');
        opt.value = '';
        opt.textContent = 'Configured model';
        picker.append(opt);
      }
    } catch (_) {}

    await loadConversations();

    const params = new URLSearchParams(window.location.search);
    const convId = params.get('conversation');
    const ask = params.get('ask');
    const q = params.get('q');
    if (convId) {
      await openConversation(convId);
    } else if (ask) {
      showView('search');
      setQueryAndSearch(ask, true);
      openRagDrawer(ask);
    } else if (q) {
      showView('search');
      setQueryAndSearch(q, true);
    } else {
      showView('search');
      $('searchInput').focus();
    }
  } catch (error) {
    $('status').dataset.state = 'bad';
    $('statusText').textContent = 'Service unavailable';
    toast(error.message);
  }
}

boot();
