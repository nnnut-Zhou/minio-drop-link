//! Single-user, single-session, in-memory delivery of Explorer upload requests.
//! No URL, credentials, metadata or verbs cross this pipe; only native paths.
use std::{
    ffi::{c_void, OsStr, OsString},
    fs,
    io,
    mem::{size_of, zeroed},
    os::windows::{ffi::{OsStrExt, OsStringExt}, fs::MetadataExt},
    path::{Path, PathBuf},
    ptr::{null, null_mut},
    sync::{Arc, Condvar, Mutex},
    thread,
    time::{Duration, Instant},
};
use windows_sys::Win32::{
    Foundation::{
        CloseHandle, GetLastError, LocalFree, ERROR_FILE_NOT_FOUND, ERROR_IO_PENDING,
        ERROR_NO_DATA, ERROR_PIPE_BUSY, ERROR_PIPE_CONNECTED, ERROR_PIPE_NOT_CONNECTED,
        GENERIC_READ, HANDLE, INVALID_HANDLE_VALUE, WAIT_OBJECT_0,
    },
    Security::{
        Authorization::{ConvertSidToStringSidW, ConvertStringSecurityDescriptorToSecurityDescriptorW, SDDL_REVISION_1},
        GetTokenInformation, TokenSessionId, TokenUser, PSECURITY_DESCRIPTOR, SECURITY_ATTRIBUTES, TOKEN_QUERY, TOKEN_USER,
    },
    Storage::FileSystem::{
        CreateFileW, GetDriveTypeW, ReadFile, WriteFile, FILE_ATTRIBUTE_REPARSE_POINT,
        FILE_FLAG_FIRST_PIPE_INSTANCE, FILE_FLAG_OVERLAPPED, FILE_WRITE_DATA, OPEN_EXISTING,
        PIPE_ACCESS_DUPLEX, SECURITY_IDENTIFICATION, SECURITY_SQOS_PRESENT,
    },
    System::{
        IO::{CancelIoEx, GetOverlappedResult, OVERLAPPED},
        Pipes::{
            ConnectNamedPipe, CreateNamedPipeW, DisconnectNamedPipe, GetNamedPipeClientSessionId,
            GetNamedPipeServerProcessId, GetNamedPipeServerSessionId, PIPE_READMODE_BYTE,
            PIPE_REJECT_REMOTE_CLIENTS, PIPE_TYPE_BYTE, PIPE_WAIT,
        },
        Threading::{
            CreateEventW, GetCurrentProcess, GetCurrentProcessId, OpenProcess, OpenProcessToken,
            SetEvent, WaitForMultipleObjects, WaitForSingleObject, INFINITE, PROCESS_QUERY_LIMITED_INFORMATION,
        },
    },
};

const VERB: &str = "--explorer-upload";
const MAX_CALL_PATHS: usize = 15;
const MAX_PENDING_PATHS: usize = 60;
const MAX_PATH_WIDE: usize = 32_767;
const MAX_FRAME: usize = 128 * 1024;
const MAGIC: &[u8; 4] = b"MDL1";
const ACCEPT: u8 = 0x31;
const REJECT: u8 = 0x32;
const RECEIPT: u8 = 0x33;
const CLIENT_IO_TIMEOUT: Duration = Duration::from_millis(850);
const FORWARD_TIMEOUT: Duration = Duration::from_secs(5);
const QUIET: Duration = Duration::from_millis(240);
const MAX_BATCH_DELAY: Duration = Duration::from_millis(800);
const BAD_PATH: &str = "仅支持本地磁盘上可访问的普通文件，不支持目录、网络路径或重解析点。";
const BAD_ARGS: &str = "资源管理器上传参数无效。";
const NO_LINK: &str = "无法连接正在运行的 MinioDropLink。";
const NO_ACK: &str = "未收到 MinioDropLink 确认。请先检查队列，避免重复提交。";
const PIPE_ERROR: &str = "无法启动资源管理器上传接收器。";
const NOT_ACCEPTED: &str = "MinioDropLink 未接收这批文件。请检查文件是否仍存在或队列是否已满。";

/// Receives args_os().skip(1). The exact private verb may only occur as argv[1],
/// followed by the literal delimiter. Other normal launch modes do not use IPC.
pub fn parse_launch(args: impl IntoIterator<Item = OsString>) -> Result<Option<Vec<PathBuf>>, String> {
    let mut args = args.into_iter();
    match args.next() {
        None => Ok(None),
        Some(mode) if mode == VERB => {
            if args.next().filter(|arg| arg == "--").is_none() { return Err(BAD_ARGS.into()); }
            let paths = args.take(MAX_CALL_PATHS + 1).map(PathBuf::from).collect::<Vec<_>>();
            if paths.is_empty() || paths.len() > MAX_CALL_PATHS { return Err(BAD_ARGS.into()); }
            validate_files(&paths)?;
            if encode_frame(&paths).is_none() { return Err(BAD_ARGS.into()); }
            Ok(Some(paths))
        }
        Some(_) if args.any(|arg| arg == VERB) => Err(BAD_ARGS.into()),
        Some(_) => Ok(None),
    }
}

/// Use again immediately before submitting received files if appreciable time
/// may have elapsed. The user can always move/change a path after validation;
/// this doesn't claim to pin the file contents.
pub fn validate_files(paths: &[PathBuf]) -> Result<(), String> {
    if paths.is_empty()
        || paths.len() > MAX_PENDING_PATHS
        || !paths.iter().all(|path| regular_local_file(path))
    {
        return Err(BAD_PATH.into());
    }
    Ok(())
}

struct Identity { sid: String, session: u32 }
impl Identity {
    fn current() -> io::Result<Self> {
        // GetCurrentProcess is a borrowed pseudo-handle; never close it.
        Self::read(unsafe { GetCurrentProcess() })
    }

    fn read(process: HANDLE) -> io::Result<Self> {
        let mut token = null_mut();
        if unsafe { OpenProcessToken(process, TOKEN_QUERY, &mut token) } == 0 {
            return Err(io::Error::last_os_error());
        }
        let token = Handle::new(token)?;
        let mut info_len = 0u32;
        unsafe { GetTokenInformation(token.0, TokenUser, null_mut(), 0, &mut info_len) };
        if !(size_of::<TOKEN_USER>() as u32..=4096).contains(&info_len) {
            return Err(io::Error::other("invalid token info size"));
        }
        // The token payload must be aligned for TOKEN_USER, not just a Vec<u8>.
        let mut info = vec![0usize; (info_len as usize).div_ceil(size_of::<usize>())];
        if unsafe { GetTokenInformation(token.0, TokenUser, info.as_mut_ptr().cast(), info_len, &mut info_len) } == 0 {
            return Err(io::Error::last_os_error());
        }
        let mut sid = null_mut();
        if unsafe { ConvertSidToStringSidW((*info.as_ptr().cast::<TOKEN_USER>()).User.Sid, &mut sid) } == 0 || sid.is_null() {
            return Err(io::Error::last_os_error());
        }
        let memory = Local(sid.cast());
        let sid_len = (0..185).find(|&i| unsafe { *sid.add(i) == 0 })
            .ok_or_else(|| io::Error::other("invalid SID length"))?;
        let sid_text = String::from_utf16(unsafe { std::slice::from_raw_parts(sid, sid_len) })
            .map_err(|_| io::Error::other("invalid SID"))?;
        drop(memory);
        if !sid_text.starts_with("S-") || !sid_text[2..].bytes().all(|b| b.is_ascii_digit() || b == b'-') {
            return Err(io::Error::other("invalid SID format"));
        }
        let mut session = 0u32;
        if unsafe { GetTokenInformation(token.0, TokenSessionId, (&mut session as *mut u32).cast(), size_of::<u32>() as u32, &mut info_len) } == 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(Self { sid: sid_text, session })
    }

    fn name(&self, suffix: &str) -> Vec<u16> {
        wide(format!(r"\\.\pipe\MinioDropLink.Explorer.v1.{}.{}{}", self.sid, self.session, suffix))
    }

    fn verify_server(&self, pipe: &Handle) -> bool {
        let mut pid = 0;
        let mut session = 0;
        if unsafe { GetNamedPipeServerSessionId(pipe.0, &mut session) } == 0
            || session != self.session
            || unsafe { GetNamedPipeServerProcessId(pipe.0, &mut pid) } == 0
            || pid == 0
        {
            return false;
        }
        let Ok(process) = Handle::new(unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) }) else {
            return false;
        };
        Self::read(process.0).is_ok_and(|owner| owner.sid == self.sid && owner.session == self.session)
    }
}

struct Handle(HANDLE);
impl Handle {
    fn new(raw: HANDLE) -> io::Result<Self> {
        if raw.is_null() || raw == INVALID_HANDLE_VALUE { Err(io::Error::last_os_error()) } else { Ok(Self(raw)) }
    }
}
impl Drop for Handle { fn drop(&mut self) { unsafe { CloseHandle(self.0) }; } }
// The overlapped pipe is exclusively owned by one worker after handoff. Win32
// permits handle use/close in a different thread of the same process.
unsafe impl Send for Handle {}

// This handle is shared only for kernel event semantics: one thread waits,
// the other signals. Arc keeps it alive until both have finished.
struct StopEvent(Handle);
unsafe impl Sync for StopEvent {}

struct Local(*mut c_void);
impl Drop for Local { fn drop(&mut self) { unsafe { LocalFree(self.0) }; } }

fn wide(text: impl AsRef<OsStr>) -> Vec<u16> {
    text.as_ref().encode_wide().chain(Some(0)).collect()
}

#[derive(Default)]
struct Batch { paths: Vec<PathBuf>, first: Option<Instant>, last: Option<Instant> }
impl Batch {
    fn push(&mut self, incoming: Vec<PathBuf>, now: Instant) -> bool {
        let mut added = Vec::new();
        for path in incoming {
            if !self.paths.contains(&path) && !added.contains(&path) {
                added.push(path);
            }
        }
        if self.paths.len() + added.len() > MAX_PENDING_PATHS { return false; }
        if !added.is_empty() {
            self.first.get_or_insert(now);
            self.last = Some(now);
            self.paths.append(&mut added);
        }
        true
    }

    fn take(&mut self, at: Instant) -> Option<Vec<PathBuf>> {
        let (first, last) = (self.first?, self.last?);
        if at.saturating_duration_since(last) < QUIET
            && at.saturating_duration_since(first) < MAX_BATCH_DELAY
            && self.paths.len() < MAX_PENDING_PATHS
        {
            return None;
        }
        Some(std::mem::take(self).paths)
    }
}

#[derive(Default)]
struct Pending {
    batch: Mutex<Batch>,
    arrival: Condvar,
}

/// Keep this handle alive in main until shutdown. Read from an app-owned
/// worker or Tauri timer; it does not make an upload or a UI decision.
pub struct Listener {
    queue: Arc<Pending>,
    stop: Arc<StopEvent>,
}
impl Listener {
    pub fn try_take_batch(&self) -> Option<Vec<PathBuf>> {
        self.queue.batch.lock().ok()?.take(Instant::now())
    }

    /// A bounded wait for a coalesced batch. Don't call on the UI thread.
    pub fn wait_take_batch(&self, timeout: Duration) -> Option<Vec<PathBuf>> {
        let until = Instant::now().checked_add(timeout)?;
        let mut guard = self.queue.batch.lock().ok()?;
        loop {
            let now = Instant::now();
            if let Some(paths) = guard.take(now) {
                return Some(paths);
            }
            if now >= until { return None; }
            let wake_at = match (guard.first, guard.last) {
                (Some(first), Some(last)) => until.min(first + MAX_BATCH_DELAY).min(last + QUIET),
                _ => until,
            };
            guard = self.queue.arrival.wait_timeout(guard, wake_at.saturating_duration_since(now)).ok()?.0;
        }
    }
}
impl Drop for Listener {
    fn drop(&mut self) { unsafe { SetEvent(self.stop.0.0) }; }
}

/// Called by the mutex winner before Tauri/WebView2 initialization.
pub fn start() -> Result<Listener, String> {
    let identity = Identity::current().map_err(|_| PIPE_ERROR.to_owned())?;
    let name = identity.name("");
    start_named(&identity, &name)
}

fn start_named(identity: &Identity, name: &[u16]) -> Result<Listener, String> {
    let mut sd: PSECURITY_DESCRIPTOR = null_mut();
    // Protected DACL: only the current SID, no inherited or Everyone ACEs.
    let sddl = wide(format!("D:P(A;;GA;;;{})", identity.sid));
    if unsafe { ConvertStringSecurityDescriptorToSecurityDescriptorW(sddl.as_ptr(), SDDL_REVISION_1, &mut sd, null_mut()) } == 0 || sd.is_null() {
        return Err(PIPE_ERROR.into());
    }
    let security = Local(sd.cast());
    let attributes = SECURITY_ATTRIBUTES {
        nLength: size_of::<SECURITY_ATTRIBUTES>() as u32,
        lpSecurityDescriptor: security.0,
        bInheritHandle: 0,
    };
    let pipe = Handle::new(unsafe {
        CreateNamedPipeW(name.as_ptr(), PIPE_ACCESS_DUPLEX | FILE_FLAG_FIRST_PIPE_INSTANCE | FILE_FLAG_OVERLAPPED,
            PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS,
            1, 4 * 1024, 16 * 1024, 300, &attributes)
    }).map_err(|_| PIPE_ERROR.to_owned())?;
    let queue = Arc::new(Pending::default());
    let stop = Arc::new(StopEvent(Handle::new(unsafe { CreateEventW(null(), 1, 0, null()) })
        .map_err(|_| PIPE_ERROR.to_owned())?));
    let (receiver, shutdown) = (queue.clone(), stop.clone());
    let session = identity.session;
    thread::Builder::new().name("mdl-explorer-ipc".into()).spawn(move || {
        while connect(&pipe, &shutdown.0) {
            if unsafe { WaitForSingleObject(shutdown.0.0, 0) } == WAIT_OBJECT_0 { break; }
            server_request(&pipe, session, &receiver);
            unsafe { DisconnectNamedPipe(pipe.0) };
        }
    }).map_err(|_| PIPE_ERROR.to_owned())?;
    Ok(Listener { queue, stop })
}

fn server_request(pipe: &Handle, session: u32, pending: &Pending) {
    let mut actual = 0u32;
    if unsafe { GetNamedPipeClientSessionId(pipe.0, &mut actual) } == 0 || actual != session {
        return;
    }
    let until = Instant::now() + CLIENT_IO_TIMEOUT;
    let mut header = [0u8; 8];
    if !read_exact(pipe, &mut header, until) || &header[..4] != MAGIC { return; }
    let size = u32::from_le_bytes(header[4..].try_into().expect("length fixed")) as usize;
    if !(6..=MAX_FRAME).contains(&size) { return; }
    let mut data = vec![0; size];
    if !read_exact(pipe, &mut data, until) { return; }
    let accepted = decode_payload(&data).is_some_and(|paths| {
        validate_files(&paths).is_ok() && Instant::now() < until
            && pending.batch.lock().is_ok_and(|mut ready| ready.push(paths, Instant::now()))
    });
    if accepted { pending.arrival.notify_one(); }
    let mut receipt = [0u8];
    if write_exact(pipe, &[if accepted { ACCEPT } else { REJECT }], until) {
        // DisconnectNamedPipe discards unread bytes. Bound the receipt wait
        // instead of using FlushFileBuffers (which a dead client can block).
        let _ = read_exact(pipe, &mut receipt, until);
    }
}

pub fn forward(paths: &[PathBuf]) -> Result<(), String> {
    validate_files(paths)?;
    let identity = Identity::current().map_err(|_| NO_LINK.to_owned())?;
    let name = identity.name("");
    forward_named(&identity, &name, paths)
}

fn open_client(name: &[u16], until: Instant) -> Result<Handle, String> {
    let stagger = u64::from(unsafe { GetCurrentProcessId() } % 17);
    loop {
        let raw = unsafe { CreateFileW(name.as_ptr(), GENERIC_READ | FILE_WRITE_DATA, 0, null(), OPEN_EXISTING,
            FILE_FLAG_OVERLAPPED | SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION, null_mut()) };
        if raw != INVALID_HANDLE_VALUE && !raw.is_null() { return Ok(Handle(raw)); }
        let e = unsafe { GetLastError() };
        if !matches!(e, ERROR_FILE_NOT_FOUND | ERROR_PIPE_BUSY | ERROR_PIPE_NOT_CONNECTED | ERROR_NO_DATA)
            || Instant::now() >= until
        {
            return Err(NO_LINK.into());
        }
        thread::sleep(Duration::from_millis(20 + stagger));
    }
}

fn forward_named(identity: &Identity, name: &[u16], paths: &[PathBuf]) -> Result<(), String> {
    let frame = encode_frame(paths).ok_or(BAD_ARGS)?;
    let until = Instant::now() + FORWARD_TIMEOUT;
    let pipe = open_client(name, until)?;
    if !identity.verify_server(&pipe) { return Err(NO_LINK.into()); }
    // After sending, do not automatically retry: the winner may already have
    // accepted the batch even if this process lost the acknowledgment.
    let mut ack = [0u8];
    if !write_exact(&pipe, &frame, until) || !read_exact(&pipe, &mut ack, until) {
        return Err(NO_ACK.into());
    }
    let _ = write_exact(&pipe, &[RECEIPT], until);
    match ack[0] {
        ACCEPT => Ok(()),
        REJECT => Err(NOT_ACCEPTED.into()),
        _ => Err(NO_ACK.into()),
    }
}

fn overlapped(
    pipe: &Handle, until: Instant,
    begin: impl FnOnce(*mut OVERLAPPED) -> i32,
) -> Option<u32> {
    let wait = until.checked_duration_since(Instant::now())?;
    let event = Handle::new(unsafe { CreateEventW(null(), 1, 0, null()) }).ok()?;
    let mut operation: OVERLAPPED = unsafe { zeroed() };
    operation.hEvent = event.0;
    let result = begin(&mut operation);
    if result == 0 {
        match unsafe { GetLastError() } {
            ERROR_IO_PENDING => {
                let elapsed = until.checked_duration_since(Instant::now()).unwrap_or_default().min(wait);
                let millis = elapsed.as_nanos().div_ceil(1_000_000).min(u128::from(u32::MAX - 1)) as u32;
                if unsafe { WaitForSingleObject(event.0, millis) } != WAIT_OBJECT_0 {
                    // CancelIoEx only asks for cancellation. Win32 still owns the
                    // OVERLAPPED and buffer until GetOverlappedResult waits out
                    // completion; never return while either can still be touched.
                    let mut ignored = 0u32;
                    unsafe {
                        CancelIoEx(pipe.0, &operation);
                        GetOverlappedResult(pipe.0, &operation, &mut ignored, 1);
                    }
                    return None;
                }
            }
            _ => return None,
        }
    }
    let mut transferred = 0;
    (unsafe { GetOverlappedResult(pipe.0, &operation, &mut transferred, 0) } != 0).then_some(transferred)
}

fn connect(pipe: &Handle, stop: &Handle) -> bool {
    let Ok(event) = Handle::new(unsafe { CreateEventW(null(), 1, 0, null()) }) else { return false; };
    let mut operation: OVERLAPPED = unsafe { zeroed() };
    operation.hEvent = event.0;
    if unsafe { ConnectNamedPipe(pipe.0, &mut operation) } != 0 { return true; }
    match unsafe { GetLastError() } {
        // A client may connect (or close again) before ConnectNamedPipe.
        // In either case the caller services/clears this instance and accepts
        // again, rather than losing the listener on the early close.
        ERROR_PIPE_CONNECTED | ERROR_NO_DATA => true,
        ERROR_IO_PENDING => {
            let handles = [event.0, stop.0];
            let mut n = 0;
            if unsafe { WaitForMultipleObjects(handles.len() as u32, handles.as_ptr(), 0, INFINITE) } == WAIT_OBJECT_0 {
                unsafe {
                    GetOverlappedResult(pipe.0, &operation, &mut n, 0) != 0
                        || GetLastError() == ERROR_NO_DATA
                }
            } else {
                // Drain cancellation before releasing the stack OVERLAPPED.
                unsafe {
                    CancelIoEx(pipe.0, &operation);
                    GetOverlappedResult(pipe.0, &operation, &mut n, 1);
                }
                false
            }
        }
        _ => false,
    }
}

fn read_exact(pipe: &Handle, buffer: &mut [u8], until: Instant) -> bool {
    let mut at = 0;
    while at < buffer.len() {
        let portion = &mut buffer[at..];
        let Some(size) = overlapped(pipe, until, |op| unsafe {
            ReadFile(pipe.0, portion.as_mut_ptr(), portion.len() as u32, null_mut(), op)
        }) else { return false; };
        if size == 0 || size as usize > portion.len() { return false; }
        at += size as usize;
    }
    true
}

fn write_exact(pipe: &Handle, data: &[u8], until: Instant) -> bool {
    let mut at = 0;
    while at < data.len() {
        let portion = &data[at..];
        let Some(size) = overlapped(pipe, until, |op| unsafe {
            WriteFile(pipe.0, portion.as_ptr(), portion.len() as u32, null_mut(), op)
        }) else { return false; };
        if size == 0 || size as usize > portion.len() { return false; }
        at += size as usize;
    }
    true
}

fn encode_frame(paths: &[PathBuf]) -> Option<Vec<u8>> {
    if !(1..=MAX_CALL_PATHS).contains(&paths.len()) { return None; }
    let mut output = MAGIC.to_vec();
    output.extend_from_slice(&[0, 0, 0, 0]);
    output.extend_from_slice(&(paths.len() as u16).to_le_bytes());
    for path in paths {
        let wide: Vec<_> = path.as_os_str().encode_wide().take(MAX_PATH_WIDE + 1).collect();
        if !(1..=MAX_PATH_WIDE).contains(&wide.len()) || wide.contains(&0) { return None; }
        output.extend_from_slice(&(wide.len() as u16).to_le_bytes());
        output.extend(wide.into_iter().flat_map(u16::to_le_bytes));
        if output.len() > MAX_FRAME + 8 { return None; }
    }
    let payload = (output.len() - 8) as u32;
    output[4..8].copy_from_slice(&payload.to_le_bytes());
    Some(output)
}

fn take_length(input: &mut &[u8]) -> Option<usize> {
    let prefix: [u8; 2] = input.get(..2)?.try_into().ok()?;
    *input = &input[2..];
    Some(u16::from_le_bytes(prefix) as usize)
}

fn decode_payload(mut input: &[u8]) -> Option<Vec<PathBuf>> {
    let count = take_length(&mut input)?;
    if !(1..=MAX_CALL_PATHS).contains(&count) { return None; }
    let mut paths = Vec::with_capacity(count);
    for _ in 0..count {
        let len = take_length(&mut input)?;
        if !(1..=MAX_PATH_WIDE).contains(&len) { return None; }
        let raw = input.get(..len * 2)?;
        input = &input[len * 2..];
        let wide = raw.chunks_exact(2).map(|x| u16::from_le_bytes([x[0], x[1]])).collect::<Vec<_>>();
        if wide.contains(&0) || std::char::decode_utf16(wide.iter().copied()).any(|c| c.is_err()) { return None; }
        paths.push(PathBuf::from(OsString::from_wide(&wide)));
    }
    input.is_empty().then_some(paths)
}

fn local_drive_letter(path: &Path) -> Option<u16> {
    let wide: Vec<_> = path.as_os_str().encode_wide().take(MAX_PATH_WIDE + 1).collect();
    if !(4..=MAX_PATH_WIDE).contains(&wide.len()) { return None; }
    let string = String::from_utf16(&wide).ok()?;
    let disk = string.strip_prefix(r"\\?\").unwrap_or(&string);
    let bytes = disk.as_bytes();
    if bytes.len() < 4 || !bytes[0].is_ascii_alphabetic() || bytes[1] != b':' || bytes[2] != b'\\' { return None; }
    let comps = disk[3..].split('\\');
    let mut count = 0;
    for part in comps {
        count += 1;
        // Keep adversarial requests bounded and reject paths Win32 might
        // reinterpret, including ADS and reserved DOS device names.
        if count > 128 || part.is_empty() || part.ends_with([' ', '.'])
            || part.chars().any(|c| c.is_control() || matches!(c, '/' | ':' | '<' | '>' | '"' | '|' | '?' | '*'))
            || reserved_dos(part)
        {
            return None;
        }
    }
    Some(u16::from(bytes[0]))
}

fn reserved_dos(part: &str) -> bool {
    let stem = part.split('.').next().unwrap_or(part).trim_end_matches(' ').to_ascii_uppercase();
    if matches!(stem.as_str(), "CON" | "CONIN$" | "CONOUT$" | "PRN" | "AUX" | "NUL") { return true; }
    stem.strip_prefix("COM").or_else(|| stem.strip_prefix("LPT"))
        .is_some_and(|suffix| matches!(suffix, "0" | "1" | "2" | "3" | "4" | "5" | "6" | "7" | "8" | "9" | "¹" | "²" | "³"))
}

fn regular_local_file(path: &Path) -> bool {
    let Some(drive) = local_drive_letter(path) else { return false; };
    let volume = [drive, b':' as u16, b'\\' as u16, 0];
    // GetDriveType values: removable 2, fixed 3, CD-ROM 5, RAM disk 6.
    // Refuse mapped/UNC network paths without opening them for metadata.
    if !matches!(unsafe { GetDriveTypeW(volume.as_ptr()) }, 2 | 3 | 5 | 6) { return false; }
    // Start with root, then walk raw, already-validated components so a local
    // shortcut/reparse ancestor cannot redirect a metadata call to a UNC path.
    let mut ancestors = path.ancestors().filter(|p| p.has_root()).collect::<Vec<_>>();
    if ancestors.len() < 2 { return false; }
    while let Some(parent) = ancestors.pop() {
        let Ok(meta) = fs::symlink_metadata(parent) else { return false; };
        if meta.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT != 0 { return false; }
        if ancestors.is_empty() { return meta.is_file(); }
        if !meta.is_dir() { return false; }
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicU32, Ordering};

    static SEQ: AtomicU32 = AtomicU32::new(1);
    fn case() -> (Identity, Vec<u16>) {
        let who = Identity::current().unwrap();
        let name = who.name(&format!(".test.{}.{}", unsafe { GetCurrentProcessId() }, SEQ.fetch_add(1, Ordering::Relaxed)));
        (who, name)
    }
    fn files() -> (PathBuf, Vec<PathBuf>) {
        let dir = std::env::temp_dir().join(format!("mdl-ipc-{}-{}", unsafe { GetCurrentProcessId() }, SEQ.fetch_add(1, Ordering::Relaxed)));
        fs::create_dir(&dir).unwrap();
        let paths = (0..3).map(|n| {
            let p = dir.join(format!("演示 空格😀 {n}.txt"));
            fs::write(&p, [1u8, 2, 3]).unwrap();
            p
        }).collect::<Vec<_>>();
        (dir, paths)
    }
    fn args(parts: &[&str]) -> Vec<OsString> {
        parts.iter().map(OsString::from).collect()
    }

    #[test]
    fn exact_argv_and_utf16_frames() {
        let (dir, paths) = files();
        assert!(parse_launch(args(&["--startup"])).unwrap().is_none());
        assert!(parse_launch(args(&["--startup", VERB, "--"])).is_err());
        assert!(parse_launch(args(&[VERB, "C:\\a.txt"])).is_err());
        assert!(parse_launch(args(&[VERB, "--", "https://example.invalid"])).is_err());
        assert!(parse_launch(args(&[VERB, "--", "C:\\..\\b.txt"])).is_err());
        assert!(parse_launch(args(&[VERB, "--", "\\\\server\\share\\p.txt"])).is_err());
        assert!(parse_launch(args(&[VERB, "--", "C:\\a.txt:alternate"])).is_err());
        assert!(parse_launch(args(&[VERB, "--", "C:\\NUL.txt"])).is_err());
        assert!(parse_launch(args(&[VERB, "--", dir.to_str().unwrap()])).is_err());
        let accepted = parse_launch(args(&[VERB, "--", paths[0].to_str().unwrap()])).unwrap().unwrap();
        assert_eq!(accepted, &paths[..1]);
        let data = encode_frame(&paths).unwrap();
        assert_eq!(decode_payload(&data[8..]).unwrap(), paths);
        assert!(decode_payload(&data[8..data.len()-1]).is_none());
        assert!(decode_payload(&[1, 0, 1, 0, 0, 0xd8]).is_none());
        assert!(decode_payload(&[1, 0, 1, 0, 0, 0]).is_none());
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn listens_and_delivers_parallel_valid_only() {
        let (identity, name) = case();
        let listener = start_named(&identity, &name).unwrap();
        assert!(start_named(&identity, &name).is_err(), "first instance exclusively owns the pipe");
        let (dir, paths) = files();
        thread::scope(|s| {
            let mut senders = Vec::new();
            for path in &paths {
                let (who, dest) = (&identity, &name);
                senders.push(s.spawn(move || forward_named(who, dest, std::slice::from_ref(path))));
            }
            for sender in senders { sender.join().unwrap().unwrap(); }
        });
        let mut received = listener.wait_take_batch(Duration::from_secs(2)).unwrap();
        received.sort();
        assert_eq!(received, paths);
        assert!(listener.try_take_batch().is_none());

        let stray = open_client(&name, Instant::now() + FORWARD_TIMEOUT).unwrap();
        // A rejected header is dropped and must not poison the next client.
        assert!(write_exact(&stray, b"NOPE\x08\x00\x00\x00", Instant::now() + Duration::from_secs(1)));
        drop(stray);

        let idle = open_client(&name, Instant::now() + FORWARD_TIMEOUT).unwrap();
        let elapsed = Instant::now();
        forward_named(&identity, &name, &paths[..1]).unwrap();
        assert!(elapsed.elapsed() < FORWARD_TIMEOUT);
        drop(idle);
        assert_eq!(listener.wait_take_batch(Duration::from_secs(2)).unwrap(), &paths[..1]);
        assert!(listener.wait_take_batch(Duration::from_millis(20)).is_none());
        fs::remove_dir_all(&dir).unwrap();
    }
}
