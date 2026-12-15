//! Keep one window controller or standalone recovery operation per Windows session.

use std::io;
use std::ptr::null;

use windows_sys::core::w;
use windows_sys::Win32::Foundation::{
    CloseHandle, GetLastError, SetLastError, ERROR_ALREADY_EXISTS, HANDLE,
};
use windows_sys::Win32::System::Threading::{CreateMutexExW, SYNCHRONIZATION_SYNCHRONIZE};
use windows_sys::Win32::UI::WindowsAndMessaging::{
    FindWindowW, IsIconic, IsWindowVisible, SetForegroundWindow, ShowWindowAsync, SW_RESTORE,
};

/// The first process keeps the named object alive until it completes or exits.
pub struct SessionInstance(HANDLE);

impl SessionInstance {
    pub fn try_acquire() -> io::Result<Option<Self>> {
        unsafe {
            // Only the presence of the named object matters. No thread owns the mutex.
            SetLastError(0);
            let handle = CreateMutexExW(
                null(),
                w!(r"Local\Stage.MacStage.WindowController"),
                0,
                SYNCHRONIZATION_SYNCHRONIZE,
            );
            let error = GetLastError();
            if handle.is_null() {
                return Err(io::Error::from_raw_os_error(error as i32));
            }
            if error == ERROR_ALREADY_EXISTS {
                CloseHandle(handle);
                return Ok(None);
            }
            Ok(Some(Self(handle)))
        }
    }
}

impl Drop for SessionInstance {
    fn drop(&mut self) {
        unsafe { CloseHandle(self.0) };
    }
}

/// Restore the visible space wall if minimized. A tiled instance keeps its mode.
pub fn show_existing_space_wall() {
    let name: Vec<u16> = crate::ui::chrome::ChromePanelKind::SpatialWall
        .window_class()
        .encode_utf16()
        .chain([0])
        .collect();
    unsafe {
        let hwnd = FindWindowW(name.as_ptr(), null());
        if !hwnd.is_null() && IsWindowVisible(hwnd) != 0 {
            if IsIconic(hwnd) != 0 {
                ShowWindowAsync(hwnd, SW_RESTORE);
            }
            SetForegroundWindow(hwnd);
        }
    }
}
