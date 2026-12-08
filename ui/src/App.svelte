<script lang="ts">
  import { onMount } from "svelte";
  import {
    describeError,
    formatDate,
    getSettings,
    indexerState,
    openPath,
    search,
    startIndexer,
    status,
    stopIndexer,
    summarizeStatus,
    updateSetting,
    type EngineStatus,
    type IndexerState,
    type SearchHit,
    type SettingsPayload,
  } from "./lib/api";

  let query = $state("");
  let hits: SearchHit[] = $state([]);
  let selected: SearchHit | null = $state(null);
  let engineStatus: EngineStatus | null = $state(null);
  let error: string | null = $state(null);
  let busy = $state(false);
  let semantic = $state(false);

  let searchTimer: ReturnType<typeof setTimeout> | undefined;

  let indexer = $state<IndexerState | null>(null);
  let indexerBusy = $state(false);

  let showSettings = $state(false);
  let settings = $state<SettingsPayload | null>(null);
  let rootsText = $state("");
  let savedNotice = $state<string | null>(null);

  async function loadSettings() {
    try {
      settings = await getSettings();
      rootsText = settings.settings.paths.roots.join("\n");
      error = null;
    } catch (e) {
      error = describeError(e);
    }
  }

  async function toggleSettings() {
    showSettings = !showSettings;
    if (showSettings && !settings) {
      await loadSettings();
    }
  }

  async function saveSetting(key: string, value: string) {
    try {
      await updateSetting(key, value);
      savedNotice = `saved ${key}`;
      await loadSettings();
      setTimeout(() => (savedNotice = null), 2000);
    } catch (e) {
      error = describeError(e);
    }
  }

  async function saveRoots() {
    const roots = rootsText
      .split("\n")
      .map((line) => line.trim())
      .filter(Boolean);
    await saveSetting("paths.roots", JSON.stringify(roots));
  }

  async function runSearch() {
    if (query.trim().length < 2) {
      hits = [];
      selected = null;
      return;
    }
    busy = true;
    error = null;
    try {
      hits = await search(query.trim(), 25, semantic);
      selected = hits[0] ?? null;
    } catch (e) {
      error = describeError(e);
      hits = [];
      selected = null;
    } finally {
      busy = false;
    }
  }

  function onInput() {
    clearTimeout(searchTimer);
    searchTimer = setTimeout(runSearch, 150);
  }

  async function refreshStatus() {
    try {
      engineStatus = await status();
      error = null;
    } catch (e) {
      error = describeError(e);
    }
  }

  async function refreshIndexer() {
    try {
      indexer = await indexerState();
    } catch (e) {
      error = describeError(e);
    }
  }

  async function startIndexerIfNeeded() {
    await refreshIndexer();
    if (indexer?.running) return;
    try {
      await startIndexer();
    } catch (e) {
      error = describeError(e);
    }
    await refreshIndexer();
    await refreshStatus();
  }

  async function toggleIndexer() {
    indexerBusy = true;
    try {
      if (indexer?.running) {
        await stopIndexer();
      } else {
        await startIndexer();
      }
      await refreshIndexer();
      await refreshStatus();
    } catch (e) {
      error = describeError(e);
    } finally {
      indexerBusy = false;
    }
  }

  async function openSelected() {
    if (selected?.path) {
      try {
        await openPath(selected.path);
      } catch (e) {
        error = describeError(e);
      }
    }
  }

  function moveSelection(delta: number) {
    if (!hits.length) return;
    const current = selected
      ? hits.findIndex((h) => h.id === selected!.id && h.path === selected!.path)
      : -1;
    const next = Math.min(Math.max(current + delta, 0), hits.length - 1);
    selected = hits[next];
  }

  function onKeydown(event: KeyboardEvent) {
    if (event.key === "ArrowDown") {
      event.preventDefault();
      moveSelection(1);
      return;
    }
    if (event.key === "ArrowUp") {
      event.preventDefault();
      moveSelection(-1);
      return;
    }
    if (event.key === "Enter") {
      event.preventDefault();
      clearTimeout(searchTimer);
      if (selected) {
        void openSelected();
      } else {
        void runSearch();
      }
    }
    if (event.key === "Escape" && query) {
      query = "";
      hits = [];
      selected = null;
      void runSearch();
    }
  }

  const selectedDate = $derived(selected ? formatDate(selected.updated_at) : null);
  const statusText = $derived(summarizeStatus(engineStatus));

  onMount(() => {
    void refreshStatus();
    void startIndexerIfNeeded();
  });
</script>

<main>
  <header>
    <h1>dsearch</h1>
    <div class="header-actions">
      {#if !showSettings}
        <label class="semantic">
          <input type="checkbox" bind:checked={semantic} onchange={runSearch} />
          semantic
        </label>
      {/if}
      <button onclick={toggleSettings}>
        {showSettings ? "Close settings" : "Settings"}
      </button>
    </div>
  </header>

  {#if error}
    <p class="error">{error}</p>
  {/if}

  {#if showSettings}
    <section class="settings">
      {#if settings}
        <p class="meta">config: {settings.config_file}</p>

        <label class="field">
          <span>Indexed roots (one per line)</span>
          <textarea bind:value={rootsText} rows="4"></textarea>
        </label>
        <button onclick={saveRoots}>Save roots</button>

        <label class="field row">
          <span>Default result limit</span>
          <input
            type="number"
            min="1"
            max="100"
            value={settings.settings.search.default_limit}
            onchange={(e) =>
              saveSetting("search.default_limit", (e.currentTarget as HTMLInputElement).value)}
          />
        </label>

        <label class="field row">
          <span>Semantic embeddings</span>
          <input
            type="checkbox"
            checked={settings.settings.indexing.embeddings_enabled}
            onchange={(e) =>
              saveSetting(
                "indexing.embeddings_enabled",
                (e.currentTarget as HTMLInputElement).checked ? "true" : "false",
              )}
          />
        </label>

        <label class="field row">
          <span>Pause heavy ML on battery</span>
          <input
            type="checkbox"
            checked={settings.settings.resources.pause_on_battery}
            onchange={(e) =>
              saveSetting(
                "resources.pause_on_battery",
                (e.currentTarget as HTMLInputElement).checked ? "true" : "false",
              )}
          />
        </label>

        <p class="meta">state: {settings.effective_paths.state_dir}</p>
        <p class="meta">models: {settings.effective_paths.models_dir}</p>
        {#if savedNotice}<p class="ok">{savedNotice}</p>{/if}
      {:else}
        <p class="muted">Loading settings…</p>
      {/if}
    </section>
  {:else}
  <div class="searchbar">
    <!-- svelte-ignore a11y_autofocus -->
    <input
      type="search"
      placeholder="Search files, notes, PDFs… (type:pdf, after:2026-01)"
      bind:value={query}
      oninput={onInput}
      onkeydown={onKeydown}
      autofocus
    />
    {#if busy}<span class="hint">searching…</span>{/if}
  </div>

  <div class="panes">
    <ul class="results">
      {#each hits as hit (hit.id + hit.path)}
        <li>
          <button
            class:active={selected?.id === hit.id && selected?.path === hit.path}
            onclick={() => (selected = hit)}
            ondblclick={() => {
              selected = hit;
              void openSelected();
            }}
          >
            <span class="title">{hit.title || hit.path}</span>
            <span class="meta">{hit.kind}{hit.page ? ` · p.${hit.page}` : ""}</span>
            {#if hit.snippet}<span class="snippet">{hit.snippet}</span>{/if}
          </button>
        </li>
      {:else}
        <li class="empty">
          {query.trim().length < 2 ? "Type at least two characters." : "No matches."}
        </li>
      {/each}
    </ul>

    <section class="preview">
      {#if selected}
        <h2>{selected.title || selected.path}</h2>
        <p class="path">{selected.path}</p>
        <p class="meta">
          {selected.kind}
          {#if selected.page} · page {selected.page}{/if}
          {#if selectedDate} · updated {selectedDate}{/if}
        </p>
        {#if selected.snippet}<p class="snippet">{selected.snippet}</p>{/if}
        <button onclick={openSelected}>Open</button>
      {:else}
        <p class="muted">Select a result to preview it.</p>
      {/if}
    </section>
  </div>
  {/if}

  <footer>
    <span class="muted">
      {#if hits.length}{hits.length} result{hits.length === 1 ? "" : "s"} · {/if}{statusText}
      {#if indexer?.running && indexer.pid} · indexer pid {indexer.pid}{/if}
    </span>
    <div class="footer-actions">
      <button onclick={toggleIndexer} disabled={indexerBusy}>
        {indexer?.running ? "Stop indexer" : "Start indexer"}
      </button>
      <button onclick={refreshStatus}>Refresh status</button>
    </div>
  </footer>
</main>

<style>
  main {
    display: flex;
    flex-direction: column;
    height: 100%;
    padding: 1rem 1.25rem;
    gap: 0.75rem;
  }

  header {
    display: flex;
    align-items: center;
    justify-content: space-between;
  }

  h1 {
    font-size: 1.1rem;
    margin: 0;
    letter-spacing: 0.02em;
  }

  .header-actions {
    display: flex;
    align-items: center;
    gap: 0.75rem;
  }

  .semantic {
    display: flex;
    align-items: center;
    gap: 0.4rem;
    color: var(--muted);
    font-size: 0.85rem;
  }

  .settings {
    background: var(--panel);
    border: 1px solid var(--border);
    border-radius: 12px;
    padding: 0.9rem 1rem;
    display: flex;
    flex-direction: column;
    gap: 0.6rem;
    flex: 1;
    min-height: 0;
    overflow-y: auto;
  }

  .field {
    display: flex;
    flex-direction: column;
    gap: 0.3rem;
    font-size: 0.85rem;
  }

  .field.row {
    flex-direction: row;
    align-items: center;
    justify-content: space-between;
  }

  .field.row input[type="number"] {
    width: 6rem;
  }

  textarea {
    font: inherit;
    color: inherit;
    background: var(--bg);
    border: 1px solid var(--border);
    border-radius: 8px;
    padding: 0.5rem 0.6rem;
    resize: vertical;
  }

  .ok {
    color: #7ed6a5;
    font-size: 0.85rem;
    margin: 0;
  }

  .searchbar {
    display: flex;
    align-items: center;
    gap: 0.75rem;
  }

  .hint {
    color: var(--muted);
    font-size: 0.85rem;
    white-space: nowrap;
  }

  .error {
    margin: 0;
    color: #ff8080;
    font-size: 0.9rem;
  }

  .panes {
    display: grid;
    grid-template-columns: minmax(0, 1fr) minmax(0, 1fr);
    gap: 1rem;
    flex: 1;
    min-height: 0;
  }

  .results {
    list-style: none;
    margin: 0;
    padding: 0;
    overflow-y: auto;
    display: flex;
    flex-direction: column;
    gap: 0.35rem;
  }

  .results button {
    width: 100%;
    text-align: left;
    display: flex;
    flex-direction: column;
    gap: 0.15rem;
    padding: 0.55rem 0.7rem;
  }

  .results button.active {
    border-color: var(--accent);
  }

  .title {
    font-weight: 600;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }

  .meta {
    color: var(--muted);
    font-size: 0.78rem;
  }

  .snippet {
    color: var(--muted);
    font-size: 0.82rem;
    overflow: hidden;
    display: -webkit-box;
    -webkit-line-clamp: 2;
    -webkit-box-orient: vertical;
  }

  .empty {
    color: var(--muted);
    font-size: 0.9rem;
    padding: 0.5rem 0.2rem;
  }

  .preview {
    background: var(--panel);
    border: 1px solid var(--border);
    border-radius: 12px;
    padding: 1rem;
    overflow-y: auto;
  }

  .preview h2 {
    font-size: 1rem;
    margin: 0 0 0.4rem;
  }

  .path {
    color: var(--muted);
    font-size: 0.8rem;
    word-break: break-all;
    margin: 0 0 0.5rem;
  }

  .muted {
    color: var(--muted);
    font-size: 0.85rem;
  }

  footer {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 1rem;
  }

  .footer-actions {
    display: flex;
    gap: 0.5rem;
  }
</style>
