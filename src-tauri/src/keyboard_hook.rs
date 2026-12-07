#[cfg(target_os = "windows")]
mod imp {
    use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
    use std::sync::Mutex;
    use std::thread::{self, JoinHandle};

    use windows::Win32::Foundation::{LPARAM, LRESULT, WPARAM};
    use windows::Win32::System::Threading::GetCurrentThreadId;
    use windows::Win32::UI::WindowsAndMessaging::{
        CallNextHookEx, GetMessageW, PostThreadMessageW, SetWindowsHookExW, UnhookWindowsHookEx,
        HHOOK, MSG, WH_KEYBOARD_LL, WM_KEYDOWN, WM_KEYUP, WM_QUIT, WM_SYSKEYDOWN, WM_SYSKEYUP,
    };

    static HOOK_ACTIVE: AtomicBool = AtomicBool::new(false);
    static HOOK_THREAD_ID: AtomicU32 = AtomicU32::new(0);
    static HOOK_THREAD: Mutex<Option<JoinHandle<()>>> = Mutex::new(None);

    /// Low-level Windows keyboard hook procedure.
    /// Blocks ALL keyboard input while HOOK_ACTIVE is true.
    unsafe extern "system" fn low_level_keyboard_proc(
        n_code: i32,
        w_param: WPARAM,
        l_param: LPARAM,
    ) -> LRESULT {
        if n_code >= 0 && HOOK_ACTIVE.load(Ordering::SeqCst) {
            let msg = w_param.0 as u32;
            if msg == WM_KEYDOWN
                || msg == WM_KEYUP
                || msg == WM_SYSKEYDOWN
                || msg == WM_SYSKEYUP
            {
                // Swallow every keystroke while exam lockdown is active.
                return LRESULT(1);
            }
        }

        CallNextHookEx(None, n_code, w_param, l_param)
    }

    pub fn install_hook() -> Result<(), String> {
        let mut guard = HOOK_THREAD
            .lock()
            .map_err(|_| "Failed to acquire keyboard hook lock".to_string())?;

        if guard.is_some() {
            HOOK_ACTIVE.store(true, Ordering::SeqCst);
            return Ok(());
        }

        let (tx, rx) = std::sync::mpsc::channel::<Result<(), String>>();
        HOOK_ACTIVE.store(true, Ordering::SeqCst);

        let handle = thread::spawn(move || unsafe {
            let tid = GetCurrentThreadId();
            HOOK_THREAD_ID.store(tid, Ordering::SeqCst);

            let hook_res = SetWindowsHookExW(WH_KEYBOARD_LL, Some(low_level_keyboard_proc), None, 0);
            let hook: HHOOK = match hook_res {
                Ok(h) => {
                    let _ = tx.send(Ok(()));
                    h
                }
                Err(e) => {
                    HOOK_ACTIVE.store(false, Ordering::SeqCst);
                    HOOK_THREAD_ID.store(0, Ordering::SeqCst);
                    let _ = tx.send(Err(format!("SetWindowsHookExW failed: {e}")));
                    return;
                }
            };

            let mut msg = MSG::default();
            while GetMessageW(&mut msg, None, 0, 0).as_bool() {}

            let _ = UnhookWindowsHookEx(hook);
            HOOK_ACTIVE.store(false, Ordering::SeqCst);
            HOOK_THREAD_ID.store(0, Ordering::SeqCst);
        });

        match rx.recv() {
            Ok(Ok(())) => {
                *guard = Some(handle);
                Ok(())
            }
            Ok(Err(e)) => {
                let _ = handle.join();
                Err(e)
            }
            Err(e) => {
                let _ = handle.join();
                Err(format!("Keyboard hook thread channel error: {e}"))
            }
        }
    }

    pub fn uninstall_hook() {
        HOOK_ACTIVE.store(false, Ordering::SeqCst);
        let tid = HOOK_THREAD_ID.load(Ordering::SeqCst);
        if tid != 0 {
            unsafe {
                let _ = PostThreadMessageW(tid, WM_QUIT, WPARAM(0), LPARAM(0));
            }
        }

        if let Ok(mut guard) = HOOK_THREAD.lock() {
            if let Some(handle) = guard.take() {
                let _ = handle.join();
            }
        }
    }
}

#[cfg(not(target_os = "windows"))]
mod imp {
    pub fn install_hook() -> Result<(), String> {
        Ok(())
    }

    pub fn uninstall_hook() {}
}

pub use imp::{install_hook, uninstall_hook};
