#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod keyboard_hook;
mod storage;

use std::sync::atomic::{AtomicBool, Ordering};
use tauri::{Emitter, Manager, RunEvent, State, WindowEvent};

pub struct ExamLockState {
    pub is_locked: AtomicBool,
}

impl Default for ExamLockState {
    fn default() -> Self {
        Self {
            is_locked: AtomicBool::new(false),
        }
    }
}

#[cfg(target_os = "windows")]
fn set_disable_task_mgr(disable: bool) -> Result<(), String> {
    use windows::core::w;
    use windows::Win32::Foundation::ERROR_SUCCESS;
    use windows::Win32::System::Registry::{
        RegCloseKey, RegCreateKeyExW, RegSetValueExW, HKEY, HKEY_CURRENT_USER, KEY_SET_VALUE,
        KEY_WRITE, REG_DWORD, REG_OPTION_NON_VOLATILE,
    };

    unsafe {
        let mut hkey = HKEY::default();
        let status = RegCreateKeyExW(
            HKEY_CURRENT_USER,
            w!("Software\\Microsoft\\Windows\\CurrentVersion\\Policies\\System"),
            0,
            None,
            REG_OPTION_NON_VOLATILE,
            KEY_SET_VALUE | KEY_WRITE,
            None,
            &mut hkey,
            None,
        );

        if status != ERROR_SUCCESS {
            return Err(format!(
                "RegCreateKeyExW failed with Win32 error {} (policy may require elevated privileges)",
                status.0
            ));
        }

        let value: u32 = if disable { 1 } else { 0 };
        let set_status = RegSetValueExW(
            hkey,
            w!("DisableTaskMgr"),
            0,
            REG_DWORD,
            Some(&value.to_le_bytes()),
        );
        let _ = RegCloseKey(hkey);

        if set_status != ERROR_SUCCESS {
            return Err(format!(
                "RegSetValueExW(DisableTaskMgr) failed with Win32 error {}",
                set_status.0
            ));
        }
    }

    Ok(())
}

#[cfg(not(target_os = "windows"))]
fn set_disable_task_mgr(_disable: bool) -> Result<(), String> {
    Ok(())
}

/// Idempotent OS recovery: unhooks low-level keyboard hook, restores Task Manager registry key,
/// and resets window state back to normal.
pub fn perform_full_unlock(app: &tauri::AppHandle) {
    if let Some(state) = app.try_state::<ExamLockState>() {
        state.is_locked.store(false, Ordering::SeqCst);
    }

    keyboard_hook::uninstall_hook();

    if let Err(err) = set_disable_task_mgr(false) {
        eprintln!("[SecureExam] Warning while restoring DisableTaskMgr: {err}");
    }

    if let Some(window) = app.get_webview_window("main") {
        let _ = window.set_always_on_top(false);
        let _ = window.set_fullscreen(false);
        let _ = window.set_decorations(true);
    }
}

/// Returns the number of connected display monitors.
#[tauri::command]
fn get_monitor_count(app: tauri::AppHandle) -> Result<usize, String> {
    let window = app
        .get_webview_window("main")
        .ok_or_else(|| "Main window not found".to_string())?;
    let monitors = window
        .available_monitors()
        .map_err(|e| format!("Failed to enumerate monitors: {e}"))?;
    Ok(monitors.len())
}

/// Activates kiosk lockdown: fullscreen, always-on-top, borderless window,
/// full Windows low-level keyboard block, and DisableTaskMgr=1.
#[tauri::command]
fn start_exam_lockdown(
    app: tauri::AppHandle,
    state: State<ExamLockState>,
) -> Result<(), String> {
    let window = app
        .get_webview_window("main")
        .ok_or_else(|| "Main window not found".to_string())?;

    window
        .set_decorations(false)
        .map_err(|e| format!("Failed to disable window decorations: {e}"))?;
    window
        .set_fullscreen(true)
        .map_err(|e| format!("Failed to enter fullscreen: {e}"))?;
    window
        .set_always_on_top(true)
        .map_err(|e| format!("Failed to enable always_on_top: {e}"))?;
    let _ = window.set_focus();

    keyboard_hook::install_hook()?;

    if let Err(err) = set_disable_task_mgr(true) {
        eprintln!("[SecureExam] Non-fatal DisableTaskMgr warning: {err}");
    }

    state.is_locked.store(true, Ordering::SeqCst);
    Ok(())
}

/// Releases all OS-level locks (keyboard hook, Task Manager registry, window state)
/// and exits the application cleanly.
#[tauri::command]
fn unlock_and_exit(app: tauri::AppHandle) {
    perform_full_unlock(&app);
    std::process::exit(0);
}

#[tauri::command]
fn is_lockdown_active(state: State<ExamLockState>) -> bool {
    state.is_locked.load(Ordering::SeqCst)
}

fn main() {
    let app = tauri::Builder::default()
        .manage(ExamLockState::default())
        .invoke_handler(tauri::generate_handler![
            start_exam_lockdown,
            unlock_and_exit,
            is_lockdown_active,
            get_monitor_count,
            storage::save_exam_report,
        ])
        .on_window_event(|window, event| {
            if let WindowEvent::Focused(false) = event {
                let app = window.app_handle();
                if let Some(state) = app.try_state::<ExamLockState>() {
                    if state.is_locked.load(Ordering::SeqCst) {
                        let _ = window.emit("exam://focus-lost", ());
                    }
                }
            }
        })
        .build(tauri::generate_context!())
        .expect("Error while building SecureExam Proctor");

    app.run(|app_handle, event| {
        if let RunEvent::Exit = event {
            perform_full_unlock(app_handle);
        }
    });
}
