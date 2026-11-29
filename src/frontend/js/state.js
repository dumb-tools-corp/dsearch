// Application state store + bidirectional query <-> filter pills synchronization.

export const state = {
  view: 'search',
  query: '',
  results: [],
  selectedIndex: -1,
  preview: null,
  previewLoading: false,
  ragOpen: false,
  ragStreaming: false,
  ragQuery: '',
  ragStatus: '',
  ragAnswer: '',
  ragSources: [],
  highlightedSourceId: null,
  conversations: [],
  activeConversation: null,
  visits: [],
  busyChat: false,
};

const listeners = new Set();

export function subscribe(fn) {
  listeners.add(fn);
  return () => listeners.delete(fn);
}

export function updateState(patch) {
  Object.assign(state, patch);
  listeners.forEach(fn => fn(state));
}

/**
 * Parse inline filter tokens (`type:`, `source:`, `in:calendar`, `after:YYYY-MM`)
 * out of a query string so interactive pills stay bidirectionally synced.
 */
export function parseQueryFilters(raw) {
  const types = new Set();
  const sources = new Set();
  let inCalendar = false;
  let after = '';
  const free = [];

  for (const token of String(raw || '').trim().split(/\s+/).filter(Boolean)) {
    const lower = token.toLowerCase();
    if (lower.startsWith('type:')) {
      const val = lower.slice(5).trim();
      if (val) types.add(val);
    } else if (lower.startsWith('source:')) {
      const val = lower.slice(7).trim();
      if (val) sources.add(val);
    } else if (lower === 'in:calendar') {
      inCalendar = true;
    } else if (lower.startsWith('after:')) {
      const val = lower.slice(6).trim();
      if (/^\d{4}-\d{2}/.test(val)) after = val.slice(0, 7);
    } else {
      free.push(token);
    }
  }

  return {
    types,
    sources,
    inCalendar,
    after,
    freeText: free.join(' '),
  };
}

/**
 * Toggle a `key:value` inline filter token inside a query string while keeping
 * the user's free text and other active filters intact.
 */
export function toggleQueryFilter(raw, key, val) {
  const target = (key + ':' + val).toLowerCase();
  const tokens = String(raw || '').trim().split(/\s+/).filter(Boolean);
  const exists = tokens.some(t => t.toLowerCase() === target);
  const next = exists
    ? tokens.filter(t => t.toLowerCase() !== target)
    : [...tokens, `${key}:${val}`];
  return next.join(' ');
}

/**
 * Set or clear the `after:YYYY-MM` inline filter token inside a query string.
 */
export function setAfterFilter(raw, monthValue) {
  const tokens = String(raw || '')
    .trim()
    .split(/\s+/)
    .filter(Boolean)
    .filter(t => !t.toLowerCase().startsWith('after:'));
  if (monthValue && /^\d{4}-\d{2}$/.test(monthValue)) {
    tokens.push(`after:${monthValue}`);
  }
  return tokens.join(' ');
}

/**
 * Strip all inline filter tokens, preserving free-text search terms.
 */
export function clearQueryFilters(raw) {
  return parseQueryFilters(raw).freeText;
}
