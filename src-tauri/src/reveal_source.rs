//! Select one validated local item in Explorer. Never pass a path to a command shell.
use std::{os::windows::ffi::OsStrExt, path::PathBuf, ptr};
use windows_sys::Win32::{
    System::Com::{CoInitializeEx, CoTaskMemFree, CoUninitialize, COINIT_APARTMENTTHREADED},
    UI::Shell::{SHOpenFolderAndSelectItems, SHParseDisplayName},
};

const MISSING: &str = "原文件可能已移动、删除，或当前不可访问。";
const UNAVAILABLE: &str = "无法在文件资源管理器中定位。";

pub(crate) fn open(path: PathBuf) -> Result<(), String> {
    // Check raw path components and drive type without following links into network mounts.
    crate::explorer_ipc::validate_files(std::slice::from_ref(&path))
        .map_err(|_| MISSING.to_owned())?;
    // A dedicated thread keeps the shell call in an STA, independent of the pooled runtime.
    std::thread::Builder::new().name("reveal-local-source".into()).spawn(move || {
        let wide: Vec<u16> = path.as_os_str().encode_wide().chain(Some(0)).collect();
        unsafe {
            if CoInitializeEx(ptr::null(), COINIT_APARTMENTTHREADED as u32) < 0 {
                return Err(UNAVAILABLE.to_owned());
            }
            let mut item = ptr::null_mut();
            let parsed = SHParseDisplayName(wide.as_ptr(), ptr::null_mut(), &mut item, 0, ptr::null_mut());
            let result = if parsed >= 0 && !item.is_null() {
                // cidl=0 with a fully qualified item PIDL selects the item, never launches it.
                if SHOpenFolderAndSelectItems(item, 0, ptr::null(), 0) >= 0 { Ok(()) }
                else { Err(UNAVAILABLE.to_owned()) }
            } else { Err(MISSING.to_owned()) };
            if !item.is_null() { CoTaskMemFree(item.cast()); }
            CoUninitialize();
            result
        }
    }).map_err(|_| UNAVAILABLE.to_owned())?
        .join().map_err(|_| UNAVAILABLE.to_owned())?
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn refuses_network_relative_and_missing_paths_without_opening_explorer() {
        let absent=std::env::temp_dir().join(format!("mdl-unavailable-{}",uuid::Uuid::new_v4()));
        for path in [PathBuf::from(r"relative.txt"),PathBuf::from(r"\\example.invalid\fixture\file.txt"),absent] {
            assert_eq!(open(path),Err(MISSING.to_owned()));
        }
    }
}
