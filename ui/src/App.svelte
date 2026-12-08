<script lang="ts">
  import { onMount } from "svelte";
  import {
    describeError,
    openPath,
    search,
    status,
    type EngineStatus,
    type SearchHit,
  } from "./lib/api";

  let query = $state("");
  let hits: SearchHit[] = $state([]);
  let selected: SearchHit | null = $state(null);
  let engineStatus: EngineStatus | null = $state(null);
  let error: string | null = $state(null);
  let busy = $state(false);
  let semantic = $state(false);

  let searchTimer: ReturnType<typeof setTimeout> | undefined;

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

  async function openSelected() {
    if (selected?.path) {
      try {
        await openPath(selected.path);
      } catch (e) {
        error = describeError(e);
      }
    }
  }

  function onKeydown(event: KeyboardEvent) {
    if (event.key === "Enter") {
      clearTimeout(searchTimer);
      void runSearch();
    }
    if (event.key === "Escape") {
      query = "";
      hits = [];
      selected = null;
    }
  }

  onMount(refreshStatus);
</script>

<main>
  <header>
    <h1>dsearch</h1>
    <label class="semantic">
      <input type="checkbox" bind:checked={semantic} onchange={runSearch} />
      semantic
    </label>
  </header>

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

  {#if error}
    <p class="error">{error}</p>
  {/if}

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
          {#if selected.updated_at} · updated {new Date(selected.updated_at * 1000).toLocaleDateString()}{/if}
        </p>
        {#if selected.snippet}<p class="snippet">{selected.snippet}</p>{/if}
        <button onclick={openSelected}>Open</button>
      {:else}
        <p class="muted">Select a result to preview it.</p>
      {/if}
    </section>
  </div>

  <footer>
    {#if engineStatus}
      <span class="muted">status: {JSON.stringify(engineStatus).slice(0, 120)}</span>
    {/if}
    <button onclick={refreshStatus}>Refresh status</button>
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

  .semantic {
    display: flex;
    align-items: center;
    gap: 0.4rem;
    color: var(--muted);
    font-size: 0.85rem;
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
</style>
