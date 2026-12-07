use std::fs;

use tauri::Manager;

/// Cadangan lokal: menyimpan jawaban + log pelanggaran jika submit ke server proctoring gagal.
/// Soal dan kunci jawaban sekarang hanya ada di server (server/data/questions.json),
/// jadi tidak lagi ikut terbundel di dalam .exe.
/// Output: `<app_local_data_dir>/exam_report_<PARTICIPANT_ID>.json`.
#[tauri::command]
pub fn save_exam_report(app: tauri::AppHandle, report: serde_json::Value) -> Result<String, String> {
    let data_dir = app
        .path()
        .app_local_data_dir()
        .map_err(|e| format!("Failed to resolve app local data dir: {e}"))?;

    fs::create_dir_all(&data_dir)
        .map_err(|e| format!("Failed to create local data dir {}: {e}", data_dir.display()))?;

    let participant_id = report
        .get("participant_id")
        .and_then(|v| v.as_str())
        .unwrap_or("UNKNOWN");
    let sanitized_id: String = participant_id
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || *c == '_' || *c == '-')
        .collect();
    let file_id = if sanitized_id.is_empty() {
        "UNKNOWN".to_string()
    } else {
        sanitized_id.to_uppercase()
    };

    let output_path = data_dir.join(format!("exam_report_{file_id}.json"));
    let json = serde_json::to_string_pretty(&report)
        .map_err(|e| format!("Failed to serialize exam report: {e}"))?;

    fs::write(&output_path, json)
        .map_err(|e| format!("Failed to write {}: {e}", output_path.display()))?;

    Ok(output_path.to_string_lossy().into_owned())
}
