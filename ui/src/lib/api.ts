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
  [key: string]: unknown;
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

export async function openPath(path: string): Promise<void> {
  return invoke<void>("open_path", { path });
}

export function describeError(error: unknown): string {
  return typeof error === "string" ? error : String(error);
}
