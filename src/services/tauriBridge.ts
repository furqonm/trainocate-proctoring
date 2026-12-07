import { invoke } from "@tauri-apps/api/core";
import { listen, type UnlistenFn } from "@tauri-apps/api/event";
import type { PendingSubmission } from "../types/exam";

function isTauriRuntime(): boolean {
  return typeof window !== "undefined" && "__TAURI_INTERNALS__" in window;
}

export async function startExamLockdown(): Promise<void> {
  if (isTauriRuntime()) {
    await invoke<void>("start_exam_lockdown");
  }
}

export async function getMonitorCount(): Promise<number> {
  if (isTauriRuntime()) {
    return invoke<number>("get_monitor_count");
  }
  if (typeof window !== "undefined" && "screen" in window && "isExtended" in window.screen) {
    return (window.screen as Screen & { isExtended?: boolean }).isExtended ? 2 : 1;
  }
  return 1;
}

/** Cadangan lokal jika submit ke server gagal (soal & penilaian sekarang ada di server). */
export async function saveExamReport(report: PendingSubmission): Promise<string> {
  if (isTauriRuntime()) {
    return invoke<string>("save_exam_report", { report });
  }
  const key = `exam_report_${report.participant_id.toUpperCase()}.json`;
  localStorage.setItem(key, JSON.stringify(report, null, 2));
  return `(Browser Preview) localStorage:${key}`;
}

export async function unlockAndExit(): Promise<void> {
  if (isTauriRuntime()) {
    await invoke<void>("unlock_and_exit");
  } else {
    window.location.reload();
  }
}

export async function listenFocusLost(onFocusLost: () => void): Promise<UnlistenFn> {
  if (isTauriRuntime()) {
    return listen("exam://focus-lost", () => {
      onFocusLost();
    });
  }

  const handleBlur = () => onFocusLost();
  window.addEventListener("blur", handleBlur);
  return () => {
    window.removeEventListener("blur", handleBlur);
  };
}
