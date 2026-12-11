import { invoke } from "@tauri-apps/api/core";

export interface SearchHit {
  kind: string;
  id: string;
  title: string;
  path: string;
  source: string;
  snippet: string;
  score: number;
  url?: string;
  page?: number;
  line?: number;
  updated_at?: number;
  size?: number;
  isDir: boolean;
  preview?: string;
}

export interface EngineStatus {
  daemon?: {
    running?: boolean;
    healthy?: boolean;
    pid?: number | null;
    uptime_seconds?: number | null;
  };
  queues?: {
    indexed_files?: number;
    ocr_queued?: number;
    ocr_processing?: number;
    ocr_failed?: number;
    pdf_queued?: number;
    pdf_processing?: number;
    embedding_pending?: number;
    image_sync_running?: boolean;
    active_workers?: number;
    max_workers?: number;
  };
  pause?: {
    paused?: boolean;
    reason?: string | null;
    on_battery?: boolean;
  };
}

/** Human-readable one-line summary of the engine status. */
export function summarizeStatus(status: EngineStatus | null): string {
  if (!status) return "";
  const daemon = status.daemon ?? {};
  const queues = status.queues ?? {};
  const pause = status.pause ?? {};
  const parts: string[] = [`${queues.indexed_files ?? 0} indexed`];
  parts.push(
    daemon.running
      ? `daemon running${daemon.healthy === false ? " (unhealthy)" : ""}`
      : "daemon stopped",
  );
  if (pause.paused) {
    parts.push(`paused: ${pause.reason ?? "yes"}`);
  }
  if (queues.ocr_queued || queues.ocr_processing) {
    parts.push(`ocr ${queues.ocr_processing ?? 0}/${queues.ocr_queued ?? 0}`);
  }
  if (queues.embedding_pending) {
    parts.push(`${queues.embedding_pending} embeddings pending`);
  }
  return parts.join(" · ");
}

/**
 * Timestamps from the engine are whole seconds. Tolerate milliseconds and
 * nanoseconds too, and return null rather than "Invalid Date".
 */
export function formatDate(value?: number | null): string | null {
  if (!value) return null;
  const ms = value >= 1e15 ? value / 1e6 : value >= 1e11 ? value : value * 1000;
  const date = new Date(ms);
  if (Number.isNaN(date.getTime())) return null;
  return date.toLocaleDateString();
}

export async function search(
  query: string,
  limit = 20,
  semantic = false,
): Promise<SearchHit[]> {
  return invoke<SearchHit[]>("search", { query, limit, semantic });
}

export async function status(): Promise<EngineStatus> {
  return invoke<EngineStatus>("status");
}

export interface PreviewPayload {
  kind: "text" | "image" | "none";
  text?: string;
  data_url?: string;
}

export async function preview(
  path: string,
  previewPath?: string,
): Promise<PreviewPayload> {
  return invoke<PreviewPayload>("preview", {
    path,
    previewPath: previewPath || null,
  });
}

export async function openPath(path: string): Promise<void> {
  return invoke<void>("open_path", { path });
}

export interface SettingsPayload {
  config_file: string;
  settings: {
    paths: { roots: string[]; state_dir?: string | null; models_dir?: string | null };
    search: { default_limit: number; include_hidden: boolean };
    indexing: { embeddings_enabled: boolean };
    resources: { pause_on_battery: boolean; max_workers: number };
    [key: string]: unknown;
  };
  effective_paths: { state_dir: string; models_dir: string; roots: string[] };
}

export interface IndexerState {
  running: boolean;
  pid: number | null;
  log_path: string;
}

export interface IndexerResult {
  status: string;
  pid?: number;
  log_path?: string;
  signal_sent?: boolean;
}

export async function indexerState(): Promise<IndexerState> {
  return invoke<IndexerState>("indexer_state");
}

export async function startIndexer(): Promise<IndexerResult> {
  return invoke<IndexerResult>("start_indexer");
}

export async function stopIndexer(): Promise<IndexerResult> {
  return invoke<IndexerResult>("stop_indexer");
}

export interface AutostartStatus {
  supported: boolean;
  enabled: boolean;
}

export async function autostartStatus(): Promise<AutostartStatus> {
  return invoke<AutostartStatus>("autostart_status");
}

export async function setAutostart(enabled: boolean): Promise<AutostartStatus> {
  return invoke<AutostartStatus>("set_autostart", { enabled });
}

export async function getSettings(): Promise<SettingsPayload> {
  return invoke<SettingsPayload>("get_settings");
}

export async function updateSetting(key: string, value: string): Promise<unknown> {
  return invoke("update_setting", { key, value });
}

export function describeError(error: unknown): string {
  return typeof error === "string" ? error : String(error);
}
