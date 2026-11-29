// Centralized HTTP + SSE client with per-channel AbortController cancellation.

const TOKEN =
  document.querySelector('meta[name="dsearch-api-token"]')?.content || '';

const controllers = new Map();

function beginChannel(channel) {
  const previous = controllers.get(channel);
  if (previous) previous.abort();
  const next = new AbortController();
  controllers.set(channel, next);
  return next;
}

export function abortChannel(channel) {
  const previous = controllers.get(channel);
  if (previous) {
    previous.abort();
    controllers.delete(channel);
  }
}

export function isAbortError(error) {
  return error && error.name === 'AbortError';
}

export async function requestJson(path, options = {}, channel = null) {
  let signal = options.signal;
  if (channel) {
    signal = beginChannel(channel).signal;
  }
  const headers = {
    Authorization: 'Bearer ' + TOKEN,
    ...(options.body !== undefined ? { 'Content-Type': 'application/json' } : {}),
    ...(options.headers || {}),
  };
  const response = await fetch(path, { ...options, headers, signal });
  const data = await response.json();
  if (!response.ok) {
    throw new Error(data.error || response.statusText || 'Request failed');
  }
  return data;
}

export function fetchHealth() {
  return requestJson('/api/health');
}

export function fetchStatus() {
  return requestJson('/api/status');
}

export function fetchModels() {
  return requestJson('/api/models');
}

export function searchKnowledge(query, limit = 30) {
  const qs = new URLSearchParams({ q: query, limit: String(limit) });
  return requestJson('/api/search?' + qs.toString(), {}, 'search');
}

export function fetchPreview(item) {
  const qs = new URLSearchParams({
    kind: item.kind || 'file',
    id: item.id || '',
    path: item.path || '',
  });
  return requestJson('/api/preview?' + qs.toString(), {}, 'preview');
}

export function fetchConversations(limit = 200) {
  return requestJson('/api/conversations?limit=' + encodeURIComponent(limit));
}

export function createConversation(title = 'New conversation') {
  return requestJson('/api/conversations', {
    method: 'POST',
    body: JSON.stringify({ title }),
  });
}

export function fetchMessages(conversationId) {
  return requestJson('/api/conversations/' + encodeURIComponent(conversationId));
}

export function updateConversation(conversationId, patch) {
  return requestJson('/api/conversations/' + encodeURIComponent(conversationId), {
    method: 'PATCH',
    body: JSON.stringify(patch),
  });
}

export function deleteConversation(conversationId) {
  return requestJson('/api/conversations/' + encodeURIComponent(conversationId), {
    method: 'DELETE',
  });
}

export function postConversationMessage(conversationId, content, model, grounding) {
  return requestJson(
    '/api/conversations/' + encodeURIComponent(conversationId) + '/messages',
    {
      method: 'POST',
      body: JSON.stringify({ content, model: model || undefined, grounding }),
    }
  );
}

export function pollJob(jobId, after = 0) {
  return requestJson(
    '/api/jobs/' + encodeURIComponent(jobId) + '?after=' + encodeURIComponent(after)
  );
}

export function fetchHistory(limit = 200) {
  return requestJson('/api/history?limit=' + encodeURIComponent(limit));
}

export function fetchSettings() {
  return requestJson('/api/settings');
}

export function saveSetting(key, value) {
  return requestJson('/api/settings', {
    method: 'POST',
    body: JSON.stringify({ key, value }),
  });
}

export function fetchRules() {
  return requestJson('/api/rules');
}

export function saveRules(payload) {
  return requestJson('/api/rules', {
    method: 'PUT',
    body: JSON.stringify(payload),
  });
}

export function testRule(url) {
  return requestJson('/api/rules/test', {
    method: 'POST',
    body: JSON.stringify({ url }),
  });
}

/**
 * Consume the Server-Sent Events RAG endpoint (`GET /api/answer/stream`) using
 * fetch + ReadableStream so Authorization headers stay out of URLs and stale
 * generations abort immediately via AbortController.
 */
export async function streamRagAnswer(query, options = {}, callbacks = {}) {
  const controller = beginChannel('rag');
  const qs = new URLSearchParams({ q: query });
  if (options.model) qs.set('model', options.model);
  if (options.limit) qs.set('limit', String(options.limit));
  if (options.grounding === false) qs.set('grounding', 'false');

  const response = await fetch('/api/answer/stream?' + qs.toString(), {
    method: 'GET',
    headers: {
      Authorization: 'Bearer ' + TOKEN,
      Accept: 'text/event-stream',
    },
    signal: controller.signal,
  });

  if (!response.ok) {
    let message = response.statusText;
    try {
      const err = await response.json();
      message = err.error || message;
    } catch (_) {}
    throw new Error(message || 'RAG stream failed');
  }

  const reader = response.body.getReader();
  const decoder = new TextDecoder();
  let buffer = '';

  const dispatchFrame = frame => {
    if (!frame.trim()) return;
    let eventName = 'message';
    const dataLines = [];
    for (const line of frame.split('\n')) {
      if (line.startsWith('event:')) {
        eventName = line.slice(6).trim();
      } else if (line.startsWith('data:')) {
        dataLines.push(line.slice(5).trim());
      }
    }
    if (!dataLines.length) return;
    let payload;
    try {
      payload = JSON.parse(dataLines.join('\n'));
    } catch (_) {
      return;
    }
    if (eventName === 'sources' && callbacks.onSources) {
      callbacks.onSources(payload.sources || []);
    } else if (eventName === 'thinking' && callbacks.onThinking) {
      callbacks.onThinking(payload.chars || 0);
    } else if (eventName === 'delta' && callbacks.onDelta) {
      callbacks.onDelta(payload.text || '');
    } else if (eventName === 'done' && callbacks.onDone) {
      callbacks.onDone(payload);
    } else if (eventName === 'error' && callbacks.onError) {
      callbacks.onError(payload.error || 'RAG generation failed');
    }
  };

  while (true) {
    const { done, value } = await reader.read();
    if (done) break;
    buffer += decoder.decode(value, { stream: true }).replace(/\r\n/g, '\n');
    let idx;
    while ((idx = buffer.indexOf('\n\n')) !== -1) {
      const frame = buffer.slice(0, idx);
      buffer = buffer.slice(idx + 2);
      dispatchFrame(frame);
    }
  }
  if (buffer.trim()) dispatchFrame(buffer);
}
