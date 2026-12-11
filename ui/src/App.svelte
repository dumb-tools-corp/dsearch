<script lang="ts">
  import { onMount } from "svelte";
  import {
    autostartStatus,
    describeError,
    formatDate,
    getSettings,
    indexerState,
    openPath,
    preview,
    search,
    setAutostart,
    startIndexer,
    status,
    stopIndexer,
    summarizeStatus,
    updateSetting,
    type EngineStatus,
    type IndexerState,
    type PreviewPayload,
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
  let previewData = $state<PreviewPayload | null>(null);
  let previewToken = 0;

  let showSettings = $state(false);
  let settings = $state<SettingsPayload | null>(null);
  let rootsText = $state("");
  let savedNotice = $state<string | null>(null);
  let autostart = $state<{ supported: boolean; enabled: boolean } | null>(null);
  let autostartBusy = $state(false);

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

  async function loadAutostart() {
    try {
      autostart = await autostartStatus();
    } catch {
      autostart = { supported: false, enabled: false };
    }
  }

  async function toggleAutostart(event: Event) {
    const enabled = (event.currentTarget as HTMLInputElement).checked;
    autostartBusy = true;
    try {
      autostart = await setAutostart(enabled);
      savedNotice = enabled ? "will start at sign-in" : "sign-in launch disabled";
      setTimeout(() => (savedNotice = null), 2000);
    } catch (e) {
      error = describeError(e);
      await loadAutostart();
    } finally {
      autostartBusy = false;
    }
  }

  type SettingType = "bool" | "number" | "list" | "text";

  interface SettingDef {
    key: string;
    label: string;
    group: string;
    type: SettingType;
    min?: number;
    max?: number;
    step?: number;
  }

  const settingDefs: SettingDef[] = [
    { group: "Search", key: "search.default_limit", label: "Default result limit", type: "number", min: 1, max: 100 },
    { group: "Search", key: "search.include_hidden", label: "Include hidden files", type: "bool" },
    { group: "Search", key: "search.scan_max_depth", label: "Maximum scan depth", type: "number", min: 1, max: 32 },
    { group: "Search", key: "search.scan_max_results", label: "Maximum files per scan", type: "number", min: 100 },
    { group: "Search", key: "search.skip_cloud_placeholders", label: "Skip OneDrive/cloud placeholders", type: "bool" },
    { group: "Search", key: "search.excluded_directories", label: "Excluded directories (comma separated)", type: "list" },
    { group: "Search", key: "search.excluded_extensions", label: "Excluded extensions (comma separated)", type: "list" },
    { group: "Indexing", key: "indexing.embeddings_enabled", label: "Semantic embeddings", type: "bool" },
    { group: "Indexing", key: "indexing.pdf.enabled", label: "Index PDFs", type: "bool" },
    { group: "Indexing", key: "indexing.pdf.ocr_scanned_pages", label: "OCR scanned PDF pages", type: "bool" },
    { group: "Indexing", key: "indexing.pdf.page_limit", label: "PDF page limit", type: "number", min: 0 },
    { group: "Indexing", key: "indexing.notes.enabled", label: "Index handwritten notes", type: "bool" },
    { group: "Indexing", key: "indexing.notes.ocr_pages", label: "OCR handwritten note pages", type: "bool" },
    { group: "Indexing", key: "indexing.notes.page_limit", label: "Note page limit", type: "number", min: 0 },
    { group: "Indexing", key: "indexing.notes.binary", label: "scrvn2write binary", type: "text" },
    { group: "Indexing", key: "indexing.notes.extensions", label: "Note extensions (comma separated)", type: "list" },
    { group: "Indexing", key: "indexing.documents.enabled", label: "Index documents and eBooks", type: "bool" },
    { group: "Indexing", key: "indexing.documents.epub", label: "EPUB", type: "bool" },
    { group: "Indexing", key: "indexing.documents.docx", label: "DOCX", type: "bool" },
    { group: "Indexing", key: "indexing.documents.pptx", label: "PPTX", type: "bool" },
    { group: "Indexing", key: "indexing.documents.xlsx", label: "XLSX", type: "bool" },
    { group: "Indexing", key: "indexing.documents.odf", label: "ODF", type: "bool" },
    { group: "Indexing", key: "indexing.images.enabled", label: "Index images", type: "bool" },
    { group: "Indexing", key: "indexing.images.ocr", label: "OCR images", type: "bool" },
    { group: "Indexing", key: "indexing.images.captions", label: "Generate image captions", type: "bool" },
    { group: "Indexing", key: "indexing.images.min_dimension", label: "Minimum image dimension", type: "number", min: 1 },
    { group: "Indexing", key: "indexing.images.min_file_bytes", label: "Minimum image size (bytes)", type: "number", min: 0 },
    { group: "Indexing", key: "indexing.images.max_file_bytes", label: "Maximum image size (bytes)", type: "number", min: 0 },
    { group: "Indexing", key: "indexing.images.batch_size", label: "Image batch size", type: "number", min: 1 },
    { group: "Indexing", key: "indexing.images.excluded_directories", label: "Image excluded directories (comma separated)", type: "list" },
    { group: "Resources", key: "resources.max_workers", label: "Concurrent ML workers", type: "number", min: 1, max: 8 },
    { group: "Resources", key: "resources.max_inference_threads", label: "Maximum inference threads", type: "number", min: 1, max: 32 },
    { group: "Resources", key: "resources.model_idle_timeout_seconds", label: "Unload idle models after (seconds)", type: "number", min: 0 },
    { group: "Resources", key: "resources.nice_level", label: "Background nice level (0-19)", type: "number", min: 0, max: 19 },
    { group: "Resources", key: "resources.ionice_idle", label: "Idle IO priority (Linux only)", type: "bool" },
    { group: "Resources", key: "resources.pause_on_battery", label: "Pause heavy ML on battery", type: "bool" },
    { group: "Resources", key: "resources.max_cpu_load_per_core", label: "Pause above CPU load per core", type: "number", min: 0, max: 1, step: 0.05 },
    { group: "Watch", key: "watch.debounce_ms", label: "Debounce (ms)", type: "number", min: 0 },
    { group: "Watch", key: "watch.reconcile_interval_seconds", label: "Reconcile interval (seconds)", type: "number", min: 5 },
    { group: "Watch", key: "watch.poll_interval_ms", label: "Poll interval (ms)", type: "number", min: 10 },
    { group: "Models", key: "models.inference_threads", label: "Model inference threads", type: "number", min: 1, max: 32 },
    { group: "Models", key: "models.ocr_printed", label: "Printed OCR model path", type: "text" },
    { group: "Models", key: "models.ocr_handwriting", label: "Handwriting OCR model path", type: "text" },
    { group: "Models", key: "models.ocr_formula", label: "Formula OCR model path", type: "text" },
    { group: "Paths", key: "paths.state_dir", label: "State directory (blank = default)", type: "text" },
    { group: "Paths", key: "paths.models_dir", label: "Models directory (blank = default)", type: "text" },
    { group: "Web", key: "web.enabled", label: "Index web pages", type: "bool" },
    { group: "Web", key: "web.auto_index", label: "Auto-index visited pages", type: "bool" },
    { group: "Web", key: "web.track_visits", label: "Track visits", type: "bool" },
    { group: "Web", key: "web.version_pages", label: "Version page snapshots", type: "bool" },
    { group: "Web", key: "web.save_readable_snapshot", label: "Save readable snapshot", type: "bool" },
    { group: "Web", key: "web.minimum_text_length", label: "Minimum text length", type: "number", min: 0 },
    { group: "Web", key: "web.minimum_paragraphs", label: "Minimum paragraphs", type: "number", min: 0 },
    { group: "Web", key: "web.max_page_size_mb", label: "Maximum page size (MB)", type: "number", min: 0 },
    { group: "Web", key: "web.allow_domains", label: "Allowed domains (comma separated)", type: "list" },
    { group: "Web", key: "web.exclude_domains", label: "Excluded domains (comma separated)", type: "list" },
    { group: "Web", key: "web.exclude_patterns", label: "Excluded URL patterns (comma separated)", type: "list" },
    { group: "Conversations", key: "conversations.enabled", label: "Index AI conversations", type: "bool" },
    { group: "Conversations", key: "conversations.index_messages", label: "Index messages", type: "bool" },
    { group: "Conversations", key: "conversations.index_attachments", label: "Index attachments", type: "bool" },
    { group: "Conversations", key: "conversations.deduplicate", label: "Deduplicate", type: "bool" },
    { group: "Conversations", key: "conversations.capture_ai_chats", label: "Capture AI chats", type: "bool" },
  ];

  const settingGroups = [...new Set(settingDefs.map((def) => def.group))];

  function readSetting(key: string): unknown {
    let value: unknown = settings?.settings;
    for (const part of key.split(".")) {
      if (value == null || typeof value !== "object") return undefined;
      value = (value as Record<string, unknown>)[part];
    }
    return value;
  }

  function boolValue(key: string): boolean {
    return readSetting(key) === true;
  }

  function numberValue(key: string): number {
    const value = readSetting(key);
    return typeof value === "number" ? value : 0;
  }

  function textValue(key: string): string {
    const value = readSetting(key);
    if (Array.isArray(value)) return value.join(", ");
    return typeof value === "string" ? value : value == null ? "" : String(value);
  }

  function defsFor(group: string): SettingDef[] {
    return settingDefs.filter((def) => def.group === group);
  }

  function onBoolChange(key: string, event: Event) {
    const checked = (event.currentTarget as HTMLInputElement).checked;
    void saveSetting(key, checked ? "true" : "false");
  }

  function onTextChange(key: string, event: Event) {
    void saveSetting(key, (event.currentTarget as HTMLInputElement).value);
  }

  function onNumberChange(key: string, event: Event) {
    const raw = (event.currentTarget as HTMLInputElement).value.trim();
    if (raw) void saveSetting(key, raw);
  }

  function onListChange(key: string, event: Event) {
    const items = (event.currentTarget as HTMLInputElement).value
      .split(",")
      .map((item) => item.trim())
      .filter(Boolean);
    void saveSetting(key, JSON.stringify(items));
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

  async function loadPreview(hit: SearchHit) {
    const token = ++previewToken;
    previewData = null;
    try {
      const data = await preview(hit.path, hit.preview);
      if (token === previewToken) previewData = data;
    } catch {
      if (token === previewToken) previewData = null;
    }
  }

  $effect(() => {
    const hit = selected;
    if (!hit) {
      previewData = null;
      return;
    }
    void loadPreview(hit);
  });

  const selectedDate = $derived(selected ? formatDate(selected.updated_at) : null);
  const statusText = $derived(summarizeStatus(engineStatus));

  onMount(() => {
    void refreshStatus();
    void startIndexerIfNeeded();
    void loadAutostart();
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

        <fieldset class="settings-group">
          <legend>Startup</legend>
          <label class="field row">
            <span>Start dsearch at sign-in</span>
            <input
              type="checkbox"
              checked={autostart?.enabled ?? false}
              disabled={autostartBusy || autostart?.supported === false}
              onchange={toggleAutostart}
            />
          </label>
          <p class="meta">
            Tray icon and global hotkey: Win+Shift+D shows or hides the window.
            {#if autostart && !autostart.supported}Launch at sign-in is unavailable on this platform.{/if}
          </p>
        </fieldset>

        {#each settingGroups as group}
          <fieldset class="settings-group">
            <legend>{group}</legend>
            {#each defsFor(group) as def (def.key)}
              {#if def.type === "bool"}
                <label class="field row">
                  <span>{def.label}</span>
                  <input
                    type="checkbox"
                    checked={boolValue(def.key)}
                    onchange={(event) => onBoolChange(def.key, event)}
                  />
                </label>
              {:else if def.type === "number"}
                <label class="field row">
                  <span>{def.label}</span>
                  <input
                    type="number"
                    min={def.min}
                    max={def.max}
                    step={def.step}
                    value={numberValue(def.key)}
                    onchange={(event) => onNumberChange(def.key, event)}
                  />
                </label>
              {:else}
                <label class="field">
                  <span>{def.label}</span>
                  <input
                    type="text"
                    value={textValue(def.key)}
                    onchange={(event) =>
                      def.type === "list"
                        ? onListChange(def.key, event)
                        : onTextChange(def.key, event)}
                  />
                </label>
              {/if}
            {/each}
          </fieldset>
        {/each}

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
        {#if previewData?.kind === "image" && previewData.data_url}
          <img
            class="preview-image"
            src={previewData.data_url}
            alt={selected.title || selected.path}
          />
        {:else if previewData?.kind === "text" && previewData.text}
          <pre class="preview-text">{previewData.text}</pre>
        {/if}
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

  .settings-group {
    border: 1px solid var(--border);
    border-radius: 10px;
    padding: 0.45rem 0.8rem 0.7rem;
    margin: 0;
    display: flex;
    flex-direction: column;
    gap: 0.45rem;
  }

  .settings-group legend {
    padding: 0 0.35rem;
    color: var(--muted);
    font-size: 0.78rem;
    text-transform: uppercase;
    letter-spacing: 0.05em;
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

  .preview-image {
    display: block;
    max-width: 100%;
    max-height: 340px;
    object-fit: contain;
    border-radius: 8px;
    margin: 0.25rem 0 0.75rem;
  }

  .preview-text {
    font: inherit;
    font-size: 0.8rem;
    line-height: 1.45;
    white-space: pre-wrap;
    word-break: break-word;
    background: var(--bg);
    border: 1px solid var(--border);
    border-radius: 8px;
    padding: 0.6rem 0.7rem;
    max-height: 340px;
    overflow: auto;
    margin: 0.25rem 0 0.75rem;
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
