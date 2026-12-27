//! Local completed-link history. A record is written only after a successful signature;
//! this module never reads job state, probes storage, or exports a presigned URL to the UI.
use std::{collections::{BTreeMap, BTreeSet}, fs, io, path::{Path, PathBuf}, sync::{Mutex, atomic::{AtomicU64, Ordering}}};
use serde::{Deserialize, Serialize};
use url::Url;
use zeroize::{Zeroize, Zeroizing};

const DIRECTORY: &str = "history-v1";
const PAGE_SIZE: usize = 50;
const RECENT_SIZE: usize = 5;
const MAX_RECORD: usize = 128 * 1024;
const HOME_MARK: &str = "home-cleared.dat";
const HOME_DOCUMENT: &str = "MinioDropLinkHomeVisibility";
const HOME_LOAD_ERROR: &str = "无法读取首页显示状态。完整历史记录未更改。";
const HOME_SAVE_ERROR: &str = "无法清空首页显示。完整历史记录未更改。";
const DOCUMENT: &str = "MinioDropLinkCompletedLink";
const LOAD_ERROR: &str = "历史记录无法读取或不属于当前 Windows 用户。原文件未更改。";
const SAVE_ERROR: &str = "无法保存到本地历史记录，已有记录未更改。";
const INVALID: &str = "历史记录字段不正确。";
const NOT_FOUND: &str = "找不到这条历史记录。";
const EXPIRED: &str = "这个下载链接已过期。";

/// Credential-free target snapshot. Never return this through a webview command.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct Target {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub upload: Option<String>,
    pub download: String,
    pub bucket: String,
    pub prefix: String,
    pub object_key: String,
}

/// Accepted from the native signing-success path only. Times are Unix seconds.
/// The raw URL is sensitive: this type deliberately has no `Debug` implementation.
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct CompletedLink {
    pub id: String,
    pub file_name: String,
    pub template_name: String,
    /// Optional for pre-existing records. Stored only inside the encrypted record.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_path: Option<PathBuf>,
    pub url: String,
    pub completed_at: i64,
    pub expires_at: Option<i64>,
    pub target: Target,
}
impl Drop for CompletedLink { fn drop(&mut self) { self.url.zeroize(); } }

#[derive(Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum CheckStatus { Available, Missing, Unknown }

#[derive(Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct Check { pub status: CheckStatus, pub checked_at: i64 }

#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RecordView {
    pub id: String,
    pub file_name: String,
    pub template_name: String,
    pub completed_at: i64,
    pub expires_at: Option<i64>,
    pub expired: bool,
    pub check: Option<Check>,
    #[serde(skip)]
    sequence: u64,
}

#[derive(Default, Deserialize)]
#[serde(default, deny_unknown_fields, rename_all = "camelCase")]
pub struct HistoryQuery {
    /// Inclusive beginning and exclusive end, derived by the UI from the user's local dates.
    pub from: Option<i64>,
    pub to: Option<i64>,
    pub template_name: Option<String>,
    /// Zero-based.
    pub page: usize,
}

/// Explicit local-day UTC boundaries supplied by the UI. Never infer the
/// time zone from UTC seconds or assume every calendar day is 86,400 seconds.
#[derive(Clone,Copy,Deserialize)]
#[serde(deny_unknown_fields)]
pub struct HistoryDay { pub from:i64, pub to:i64 }
#[derive(Deserialize)]
#[serde(deny_unknown_fields,rename_all="camelCase")]
pub struct HistoryDaysQuery { pub days:Vec<HistoryDay>, pub template_name:Option<String> }

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct HistoryPage {
    pub records: Vec<RecordView>,
    pub total: usize,
    pub page: usize,
    pub page_size: usize,
    pub templates: Vec<String>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct HomePage {
    pub records: Vec<RecordView>,
    pub next_cursor: Option<String>,
    pub cleared_through: String,
}
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct HomeClear { pub cleared_through: String }
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
struct HomeMarker { document: String, version: u8, cleared_through: u64 }

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
struct Stored {
    document: String,
    version: u8,
    sequence: u64,
    link: CompletedLink,
    check: Option<Check>,
}
impl Stored {
    fn index_entry(&self) -> RecordView {
        RecordView { id: self.link.id.clone(), file_name: self.link.file_name.clone(),
            template_name: self.link.template_name.clone(), completed_at: self.link.completed_at,
            expires_at: self.link.expires_at, expired: false, check: self.check, sequence: self.sequence }
    }
    fn validate(&self, id: &str) -> bool {
        self.document == DOCUMENT && self.version == 1 && self.sequence > 0 && self.link.id == id &&
            self.link.validate() && self.check.is_none_or(|c| valid_time(c.checked_at))
    }
}

/// One user-scoped encrypted file per completed link. Per-record writes avoid rewriting
/// prior credentials or enlarging a shared index; only sanitized view data stays cached.
struct HistoryIndex {
    rows: BTreeMap<String, RecordView>,
    // Native success sequence; ID breaks ties for legacy records without dropping either.
    home_order: BTreeSet<(u64,String)>,
    home_mark: Result<u64,String>,
}
pub struct History {
    root: PathBuf,
    index: Mutex<HistoryIndex>,
    last_sequence: AtomicU64,
}
impl History {
    pub fn open(root: &Path) -> Result<Self, String> {
        let mut index = BTreeMap::new();
        let mut last_sequence = 0;
        let dir = root.join(DIRECTORY);
        let load = || LOAD_ERROR.to_owned();
        if !root.is_absolute() { return Err(load()); }
        if real_dir(root).map_err(|_| load())? && real_dir(&dir).map_err(|_| load())? {
            let mut backup_ids = BTreeSet::new();
            for item in fs::read_dir(&dir).map_err(|_| load())? {
                let item = item.map_err(|_| load())?;
                let name = item.file_name();
                let Some(name) = name.to_str() else { continue; };
                if let Some(id) = name.strip_suffix(".dat").filter(|s| valid_id(s)) {
                    let entry = read(&dir,id)?.ok_or_else(load)?;
                    last_sequence = last_sequence.max(entry.sequence);
                    index.insert(id.to_owned(),entry.index_entry());
                } else if let Some((id, suffix)) = name.split_once(".dat.") {
                    if valid_id(id) && suffix.strip_suffix(".backup").is_some_and(valid_id) {
                        backup_ids.insert(id.to_owned());
                    }
                }
            }
            // An interrupted ReplaceFileW can leave the previous encrypted record under
            // a backup name. Never hide it and start writing replacements as if it were lost.
            if backup_ids.iter().any(|id| !index.contains_key(id)) { return Err(load()); }
        }
        // A damaged home visibility file must not prevent access to full history.
        let home_mark=read_home_mark(&dir);
        if let Ok(mark)=&home_mark { last_sequence=last_sequence.max(*mark); }
        let home_order=index.values().map(|r| (r.sequence,r.id.clone())).collect();
        Ok(Self { root: root.to_owned(), index: Mutex::new(HistoryIndex{rows:index,home_order,home_mark}),
            last_sequence: AtomicU64::new(last_sequence) })
    }
    fn dir(&self) -> PathBuf { self.root.join(DIRECTORY) }

    pub fn record_success(&self, mut link: CompletedLink) -> Result<(), String> {
        // An unsupported source shape must not discard a valid signed link.
        // Drive and current file state are rechecked only for explicit Reveal.
        if link.source_path.as_deref().is_some_and(|p| !valid_source_path(p, &link.file_name)) {
            link.source_path = None;
        }
        if !link.validate() { return Err(INVALID.into()); }
        let mut index = self.index.lock().map_err(|_| SAVE_ERROR.to_owned())?;
        if index.rows.contains_key(&link.id) {
            // Stable job ID makes duplicate success notifications harmless. Never let a
            // new claim with the same ID silently replace a different signed object.
            let existing = self.read_known(&link.id)?;
            if existing.link.target==link.target && existing.link.url==link.url &&
                existing.link.file_name==link.file_name && existing.link.template_name==link.template_name &&
                (existing.link.source_path.is_none() || link.source_path.is_none() || existing.link.source_path==link.source_path)
            { return Ok(()); }
            return Err(INVALID.into());
        }
        let dir = self.dir();
        for path in [&self.root,&dir] {
            crate::settings::private_directory(path).map_err(|_| SAVE_ERROR.to_owned())?;
        }
        // Resolve same-second finishes by actual insertion order (not random UUID order).
        // Rank loads/stores are serialized by the index mutex.
        let sequence=self.last_sequence.load(Ordering::Relaxed).checked_add(1).ok_or_else(|| SAVE_ERROR.to_owned())?;
        let stored = Stored { document: DOCUMENT.into(), version: 1, sequence, link, check: None };
        // Reject an unexpected existing record instead of editing history outside the index.
        if read(&dir,&stored.link.id)?.is_some() { return Err(SAVE_ERROR.into()); }
        write(&dir,&stored)?;
        index.home_order.insert((sequence,stored.link.id.clone()));
        index.rows.insert(stored.link.id.clone(),stored.index_entry());
        self.last_sequence.store(sequence,Ordering::Relaxed);
        Ok(())
    }

    pub fn recent(&self, now: i64) -> Result<Vec<RecordView>, String> {
        let index = self.index.lock().map_err(|_| LOAD_ERROR.to_owned())?;
        let mut latest: Vec<&RecordView> = Vec::with_capacity(RECENT_SIZE+1);
        for row in index.rows.values() {
            let i = latest.partition_point(|other| newest(other,row).is_le());
            if i < RECENT_SIZE {
                latest.insert(i,row);
                latest.truncate(RECENT_SIZE);
            }
        }
        Ok(latest.into_iter().map(|r| at_time(r,now)).collect())
    }

    /// Cursor paging is stable across new successes, including clock changes.
    /// The watermark is returned on every page so stale browser reads can be discarded.
    pub fn home_page(&self, cursor: Option<&str>, now: i64) -> Result<HomePage,String> {
        use std::ops::Bound::{Excluded,Unbounded};
        let index=self.index.lock().map_err(|_|HOME_LOAD_ERROR.to_owned())?;
        let mark=*index.home_mark.as_ref().map_err(Clone::clone)?;
        let lower=(mark,"~".to_owned()); // valid IDs contain only lowercase hex
        let upper=cursor.map(home_cursor).transpose()?;
        if upper.as_ref().is_some_and(|key| key<=&lower) {
            return Ok(HomePage{records:Vec::new(),next_cursor:None,cleared_through:mark.to_string()});
        }
        let mut ranks=index.home_order.range((Excluded(lower),upper.map(Excluded).unwrap_or(Unbounded)))
            .rev().take(PAGE_SIZE+1).collect::<Vec<_>>();
        let next_cursor=if ranks.len()>PAGE_SIZE {
            ranks.pop();
            ranks.last().map(|key|format!("{}:{}",key.0,key.1))
        } else {None};
        let records=ranks.into_iter().map(|key|
            index.rows.get(&key.1).map(|row|at_time(row,now)).ok_or_else(||HOME_LOAD_ERROR.to_owned()))
            .collect::<Result<Vec<_>,_>>()?;
        Ok(HomePage{records,next_cursor,cleared_through:mark.to_string()})
    }
    /// Serialize with native success writes, advance a durable visibility watermark,
    /// keep all history files, paths and links untouched.
    pub fn clear_home(&self) -> Result<HomeClear,String> {
        let mut index=self.index.lock().map_err(|_|HOME_SAVE_ERROR.to_owned())?;
        let previous=*index.home_mark.as_ref().map_err(Clone::clone)?;
        let mark=self.last_sequence.load(Ordering::Relaxed);
        if mark==previous {return Ok(HomeClear{cleared_through:mark.to_string()});}
        let dir=self.dir();
        for path in [&self.root,&dir] {
            crate::settings::private_directory(path).map_err(|_|HOME_SAVE_ERROR.to_owned())?;
        }
        // Detect unexpected external changes rather than overwriting them.
        if read_home_mark(&dir).ok()!=Some(previous) { index.home_mark=Err(HOME_LOAD_ERROR.into()); return Err(HOME_SAVE_ERROR.into()); }
        if let Err(error)=write_home_mark(&dir,mark) {
            // A failed replacement can have moved the marker. Re-read the final
            // state (or fail closed on an orphan backup) before the next home view.
            index.home_mark=read_home_mark(&dir).and_then(|value| if (previous..=mark).contains(&value) {Ok(value)} else {Err(HOME_LOAD_ERROR.into())});
            return Err(error);
        }
        index.home_mark=Ok(mark);
        Ok(HomeClear{cleared_through:mark.to_string()})
    }

    /// Count all completed links in the full archive (not just home-visible
    /// rows). Use the already-loaded sanitized index: no per-day scan, no
    /// opening/decrypting link files, and no URL or filename returned by IPC.
    pub fn day_counts(&self,query:HistoryDaysQuery)->Result<Vec<usize>,String> {
        if !valid_day_query(&query) {return Err(INVALID.into());}
        let days=&query.days;
        let from=days[0].from;
        let to=days[days.len()-1].to;
        let index=self.index.lock().map_err(|_|LOAD_ERROR.to_owned())?;
        let mut counts=vec![0usize;days.len()];
        for row in index.rows.values() {
            if row.completed_at<from||row.completed_at>=to||
                query.template_name.as_ref().is_some_and(|name|&row.template_name!=name) {continue;}
            let i=days.partition_point(|day|day.to<=row.completed_at);
            counts[i]+=1; // valid complete contiguous bounds, end is exclusive
        }
        Ok(counts)
    }

    pub fn list(&self, query: HistoryQuery, now: i64) -> Result<HistoryPage, String> {
        if query.from.is_some_and(|v| !valid_time(v)) || query.to.is_some_and(|v| !valid_time(v)) ||
            matches!((query.from,query.to),(Some(a),Some(b)) if a>=b) ||
            query.template_name.as_deref().is_some_and(|v| !valid_template(v))
        { return Err(INVALID.into()); }
        let index=self.index.lock().map_err(|_| LOAD_ERROR.to_owned())?;
        let templates=index.rows.values().map(|r| r.template_name.as_str()).collect::<BTreeSet<_>>()
            .into_iter().map(str::to_owned).collect();
        let mut matching=index.rows.values().filter(|r|
            query.from.is_none_or(|from| r.completed_at>=from) && query.to.is_none_or(|to| r.completed_at<to) &&
            query.template_name.as_ref().is_none_or(|name| &r.template_name==name)).collect::<Vec<_>>();
        matching.sort_unstable_by(|a,b| newest(a,b));
        let total=matching.len();
        let page=query.page.min(total.saturating_sub(1)/PAGE_SIZE);
        let records=matching.into_iter().skip(page*PAGE_SIZE).take(PAGE_SIZE).map(|r| at_time(r,now)).collect();
        Ok(HistoryPage { records,total,page,page_size:PAGE_SIZE,templates })
    }

    /// Native clipboard use only. Unknown expiry is not represented as known/not expired in UI.
    pub fn copyable_url(&self, id: &str, now: i64) -> Result<String, String> {
        let index = self.index.lock().map_err(|_| LOAD_ERROR.to_owned())?;
        if !valid_id(id) || !index.rows.contains_key(id) { return Err(NOT_FOUND.into()); }
        let mut entry=self.read_known(id)?;
        if entry.link.expires_at.is_some_and(|expires| expires<=now) { return Err(EXPIRED.into()); }
        // No extra in-memory clone. The caller should send straight to the clipboard.
        Ok(std::mem::take(&mut entry.link.url))
    }
    /// Explicit native health verification only; never bind this as an IPC command.
    /// Unlike clipboard lookup, a known local expiry does not hide the original URL
    /// from the native verifier, which can classify expiry without sending a request.
    pub fn inspect_url(&self, id: &str) -> Result<String, String> {
        let index=self.index.lock().map_err(|_| LOAD_ERROR.to_owned())?;
        if !valid_id(id) || !index.rows.contains_key(id) { return Err(NOT_FOUND.into()); }
        let mut entry=self.read_known(id)?;
        Ok(std::mem::take(&mut entry.link.url))
    }
    /// Explicit detail/reveal only; recent/list never exposes the local path.
    /// Keep the original value (do not canonicalize to an alias or guess a moved
    /// file). Reveal must re-check actual drive/file/reparse state and fail closed.
    pub fn source_path(&self, id: &str) -> Result<Option<PathBuf>, String> {
        let index=self.index.lock().map_err(|_| LOAD_ERROR.to_owned())?;
        if !valid_id(id) || !index.rows.contains_key(id) { return Err(NOT_FOUND.into()); }
        let mut entry=self.read_known(id)?;
        Ok(entry.link.source_path.take())
    }
    pub fn target(&self, id: &str) -> Result<Target, String> {
        let index=self.index.lock().map_err(|_| LOAD_ERROR.to_owned())?;
        if !valid_id(id) || !index.rows.contains_key(id) { return Err(NOT_FOUND.into()); }
        Ok(self.read_known(id)?.link.target.clone())
    }
    pub fn record_check(&self, id: &str, check: Check) -> Result<(), String> {
        if !valid_time(check.checked_at) { return Err(INVALID.into()); }
        let mut index=self.index.lock().map_err(|_| SAVE_ERROR.to_owned())?;
        if !valid_id(id) || !index.rows.contains_key(id) { return Err(NOT_FOUND.into()); }
        let mut entry=self.read_known(id)?;
        if entry.check.is_some_and(|prior| prior.checked_at>check.checked_at) || entry.check==Some(check) { return Ok(()); }
        entry.check=Some(check);
        write(&self.dir(),&entry)?;
        index.rows.insert(id.to_owned(),entry.index_entry());
        Ok(())
    }
    fn read_known(&self,id: &str) -> Result<Stored,String> {
        let dir=self.dir();
        if !real_dir(&self.root).unwrap_or(false) || !real_dir(&dir).unwrap_or(false) { return Err(LOAD_ERROR.into()); }
        read(&dir,id)?.ok_or_else(|| LOAD_ERROR.to_owned())
    }
}

fn real_dir(path:&Path) -> io::Result<bool> {
    match fs::symlink_metadata(path) {
        Ok(m) if m.is_dir() && !reparse(&m) => Ok(true),
        Err(e) if e.kind()==io::ErrorKind::NotFound => Ok(false),
        Ok(_) => Err(io::ErrorKind::InvalidData.into()),
        Err(e) => Err(e),
    }
}
fn reparse(m:&fs::Metadata) -> bool {
    #[cfg(windows)] { use std::os::windows::fs::MetadataExt; m.file_attributes() & 0x400!=0 }
    #[cfg(not(windows))] { m.file_type().is_symlink() }
}
fn read(dir:&Path,id:&str) -> Result<Option<Stored>,String> {
    if !valid_id(id) { return Err(LOAD_ERROR.into()); }
    let load=|| LOAD_ERROR.to_owned();
    let Some(cipher)=crate::settings::read_optional(&dir.join(format!("{id}.dat")),MAX_RECORD).map_err(|_|load())?
        else { return Ok(None) };
    let plain=Zeroizing::new(crate::settings::dpapi(&cipher,false).map_err(|_|load())?);
    if plain.len()>MAX_RECORD { return Err(load()); }
    let value: Stored=serde_json::from_slice(&plain).map_err(|_|load())?;
    if !value.validate(id) { return Err(load()); }
    Ok(Some(value))
}
fn write(dir:&Path,value:&Stored) -> Result<(),String> {
    let save=|| SAVE_ERROR.to_owned();
    let plain=Zeroizing::new(serde_json::to_vec(value).map_err(|_| save())?);
    if plain.len()>MAX_RECORD { return Err(save()); }
    let cipher=crate::settings::dpapi(&plain,true).map_err(|_| save())?;
    if cipher.len()>MAX_RECORD { return Err(save()); }
    crate::settings::replace_file(dir,&format!("{}.dat",value.link.id),&cipher).map_err(|_| save())
}
fn home_cursor(value:&str) -> Result<(u64,String),String> {
    let (seq,id)=value.split_once(':').ok_or_else(||INVALID.to_owned())?;
    if seq.is_empty() || seq.len()>20 || !seq.bytes().all(|c|c.is_ascii_digit()) || !valid_id(id) {
        return Err(INVALID.into());
    }
    let seq=seq.parse::<u64>().ok().filter(|v|*v>0).ok_or_else(||INVALID.to_owned())?;
    Ok((seq,id.to_owned()))
}
fn read_home_mark(dir:&Path) -> Result<u64,String> {
    let load=||HOME_LOAD_ERROR.to_owned();
    if !real_dir(dir).map_err(|_|load())? {return Ok(0);}
    let Some(cipher)=crate::settings::read_optional(&dir.join(HOME_MARK),MAX_RECORD).map_err(|_|load())? else {
        // If a failed/interrupted replacement left only a backup, do not silently
        // treat it as a never-cleared home page.
        for entry in fs::read_dir(dir).map_err(|_|load())? {
            let name=entry.map_err(|_|load())?.file_name();
            if name.to_str().and_then(|s|s.strip_prefix("home-cleared.dat."))
                .and_then(|s|s.strip_suffix(".backup")).is_some_and(valid_id) {
                return Err(load());
            }
        }
        return Ok(0);
    };
    let plain=Zeroizing::new(crate::settings::dpapi(&cipher,false).map_err(|_|load())?);
    if plain.len()>MAX_RECORD {return Err(load());}
    let value:HomeMarker=serde_json::from_slice(&plain).map_err(|_|load())?;
    if value.document!=HOME_DOCUMENT || value.version!=1 {return Err(load());}
    Ok(value.cleared_through)
}
fn write_home_mark(dir:&Path,mark:u64) -> Result<(),String> {
    let save=||HOME_SAVE_ERROR.to_owned();
    let value=HomeMarker{document:HOME_DOCUMENT.into(),version:1,cleared_through:mark};
    let plain=Zeroizing::new(serde_json::to_vec(&value).map_err(|_|save())?);
    let cipher=crate::settings::dpapi(&plain,true).map_err(|_|save())?;
    crate::settings::replace_file(dir,HOME_MARK,&cipher).map_err(|_|save())
}
fn newest(a:&RecordView,b:&RecordView) -> std::cmp::Ordering {
    b.completed_at.cmp(&a.completed_at).then_with(|| b.sequence.cmp(&a.sequence)).then_with(|| b.id.cmp(&a.id))
}
fn at_time(r:&RecordView,now:i64) -> RecordView {
    let mut row=r.clone();
    row.expired=row.expires_at.is_some_and(|expires| expires<=now);
    row
}
fn valid_id(id:&str) -> bool {
    id.len()==32 && id.bytes().all(|c| c.is_ascii_digit() || (b'a'..=b'f').contains(&c))
}
fn valid_template(name:&str) -> bool {
    !name.is_empty() && name.trim()==name && name.encode_utf16().count()<=40 && !name.chars().any(char::is_control)
}
fn valid_time(t:i64) -> bool { (0..253_402_300_800).contains(&t) }
fn valid_day_query(query:&HistoryDaysQuery)->bool {
    let days=&query.days;
    // Up to two visible month grids; allow daylight/seasonal offset changes,
    // including half-hour shifts. UI sends calendar-midnight boundaries.
    !days.is_empty()&&days.len()<=62&&
        query.template_name.as_deref().is_none_or(valid_template)&&
        days.iter().all(|d|valid_time(d.from)&&valid_time(d.to)&&
            (20*3600..=28*3600).contains(&(d.to-d.from)))&&
        days.windows(2).all(|pair|pair[0].to==pair[1].from)
}
/// Cheap lexical gate used both on new and decrypted records. No filesystem
/// activity when opening the index or reading details (old paths can be gone).
/// Explicit Reveal uses explorer_ipc::validate_files for the stronger live gate.
fn valid_source_path(path:&Path, name:&str) -> bool {
    let Some(raw)=path.to_str() else { return false; };
    if raw.encode_utf16().count()>32_767 { return false; }
    let disk=raw.strip_prefix(r"\\?\").unwrap_or(raw);
    let bytes=disk.as_bytes();
    if bytes.len()<4 || !bytes[0].is_ascii_alphabetic() || bytes[1]!=b':' || bytes[2]!=b'\\' { return false; }
    let mut last=None;
    for (i,part) in disk[3..].split('\\').enumerate() {
        if i>=128 || part.is_empty() || part.ends_with([' ', '.']) ||
            part.chars().any(|c| c.is_control() || matches!(c,'/'|':'|'<'|'>'|'"'|'|'|'?'|'*')) ||
            reserved_dos_part(part)
        { return false; }
        last=Some(part);
    }
    last==Some(name)
}
fn reserved_dos_part(part:&str) -> bool {
    let Some(stem)=part.split('.').next() else { return false; };
    let stem=stem.trim_end_matches(' ').to_ascii_uppercase();
    matches!(stem.as_str(),"CON"|"CONIN$"|"CONOUT$"|"PRN"|"AUX"|"NUL") ||
        stem.strip_prefix("COM").or_else(|| stem.strip_prefix("LPT")).is_some_and(|tail|
            matches!(tail,"0"|"1"|"2"|"3"|"4"|"5"|"6"|"7"|"8"|"9"|"¹"|"²"|"³"))
}

fn endpoint(s:&str) -> Option<Url> {
    if s.len()>2048 || s.contains('\\') || s.chars().any(|c| c.is_control() || c.is_whitespace()) { return None; }
    let (_,tail)=s.split_once("://")?;
    let authority=tail.strip_suffix('/').unwrap_or(tail);
    if authority.contains(['/', '@', '?', '#']) { return None; }
    let u=Url::parse(s).ok()?;
    (u.host().is_some() && u.path()=="/" && u.query().is_none() && u.fragment().is_none() &&
        matches!(u.scheme(),"http"|"https")).then_some(u)
}
fn decoded_path(s:&str) -> Option<String> {
    let mut raw=s.bytes();
    let mut decoded=Vec::with_capacity(s.len());
    while let Some(b)=raw.next() {
        decoded.push(if b==b'%' { ((raw.next()? as char).to_digit(16)? as u8)<<4 |
                (raw.next()? as char).to_digit(16)? as u8 } else { b });
    }
    String::from_utf8(decoded).ok()
}
impl CompletedLink {
    fn validate(&self) -> bool {
        let Target { upload,download,bucket,prefix,object_key }=&self.target;
        let Some(expected)=endpoint(download) else { return false };
        let alnum=|b:u8| b.is_ascii_lowercase() || b.is_ascii_digit();
        let Some(first)=bucket.bytes().next() else { return false };
        let name=&self.file_name;
        if !valid_id(&self.id) || !valid_template(&self.template_name) || !valid_time(self.completed_at) ||
            self.expires_at.is_some_and(|t| !valid_time(t)) || upload.as_deref().is_some_and(|endpoint_value| endpoint(endpoint_value).is_none()) ||
            !(3..=63).contains(&bucket.len()) || !alnum(first) || !bucket.bytes().last().is_some_and(alnum) ||
            bucket.contains("..") || !bucket.bytes().all(|b| alnum(b) || matches!(b,b'-'|b'.')) ||
            prefix.len()>700 || (!prefix.is_empty() && prefix.split('/').any(|p| p.is_empty() || p=="." || p==".." ||
                p.chars().any(|c| c.is_control() || "\\:?#".contains(c)))) ||
            name.trim().is_empty() || name=="." || name==".." || name.chars().any(|c| c.is_control() || matches!(c,'/'|'\\')) ||
            self.source_path.as_deref().is_some_and(|p| !valid_source_path(p, name)) ||
            object_key.len()>1024 || object_key.contains('\\') || object_key.split('/').any(|p| p.is_empty() || p=="." || p=="..") ||
            object_key.rsplit('/').next()!=Some(name.as_str()) ||
            (!prefix.is_empty() && !object_key.strip_prefix(prefix).is_some_and(|rest| rest.starts_with('/'))) ||
            self.url.len()>16_000 || self.url.contains('\\') || self.url.chars().any(|c| c.is_control() || c.is_whitespace())
        { return false; }
        let Ok(u)=Url::parse(&self.url) else { return false };
        let path=format!("/{bucket}/{object_key}");
        let raw_authority=self.url.split_once("://").map(|(_,rest)| rest.split('/').next().unwrap_or(""));
        // Success is validated by the signing engine. Here repeat identity and destination
        // checks on decrypted storage instead of recomputing the signature or its expiry.
        u.origin()==expected.origin() && u.username().is_empty() && u.password().is_none() &&
            raw_authority.is_some_and(|s| !s.contains('@')) && u.fragment().is_none() &&
            u.query().is_some_and(|q| !q.is_empty()) && decoded_path(u.path()).as_deref()==Some(path.as_str())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    struct Temp(PathBuf);
    impl Temp { fn new() -> Self { Self(std::env::temp_dir().join(format!("mdl-history-{}",uuid::Uuid::new_v4().simple()))) } }
    impl Drop for Temp { fn drop(&mut self) { let _=fs::remove_dir_all(&self.0); } }
    fn sample(n:usize,time:i64,template:&str) -> CompletedLink {
        CompletedLink { id:format!("{n:032x}"), file_name:"中文 #1.jpg".into(), template_name:template.into(), source_path:None,
            url:"https://download.example.invalid:9443/test-bucket/jobs/unique/%E4%B8%AD%E6%96%87%20%231.jpg?X-Amz-Signature=fixture-only".into(),
            completed_at:time, expires_at:Some(time+100),
            target:Target { upload:None, download:"https://download.example.invalid:9443/".into(),
                bucket:"test-bucket".into(),prefix:"jobs".into(),object_key:"jobs/unique/中文 #1.jpg".into() } }
    }
    /// QA-only fixture for launching the real portable UI with a disposable LOCALAPPDATA.
    #[cfg(windows)]
    #[test]
    #[ignore = "creates synthetic DPAPI-protected history for the Windows UI runner"]
    fn seed_windows_ui_fixture() {
        use std::time::{SystemTime,UNIX_EPOCH};
        assert_eq!(std::env::var("GITHUB_ACTIONS").ok().as_deref(),Some("true"),
            "fixture seeding is allowed only on the disposable GitHub Windows runner");
        let runner=std::env::var_os("RUNNER_TEMP").map(PathBuf::from).expect("RUNNER_TEMP must be set");
        assert!(runner.is_absolute() && !runner.components().any(|c| matches!(c,std::path::Component::ParentDir)) &&
            real_dir(&runner).unwrap_or(false),"RUNNER_TEMP must be a real absolute directory");
        let fixture=runner.join("mdl-history-appdata-v1");
        // A retry may reuse a runner. Never append to, replace, or remove an existing fixture.
        fs::create_dir(&fixture).expect("refusing to seed into a pre-existing fixture directory");
        let root=fixture.join("MinioDropLink");
        let sources=fixture.join("示例 源文件");
        fs::create_dir(&sources).expect("could not make synthetic source directory");
        let book=History::open(&root).expect("could not initialize isolated fixture history");
        let now=i64::try_from(SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_secs()).unwrap();
        for i in 1..=9 {
            let template=if i<=4 {"旧模板"} else {"当前模板"};
            let offset=if i<=4 { 86_400+(5-i)*60 } else { (10-i)*60 };
            let mut row=sample(i,now-offset as i64,template);
            row.file_name=format!("QA-link-{i}.txt");
            row.target.object_key=format!("jobs/synthetic-{i}/{}",row.file_name);
            row.url=format!("https://download.example.invalid:9443/test-bucket/{}?X-Amz-Signature=fixture-only",row.target.object_key);
            row.expires_at=(i!=1 && i!=9).then_some(now+3600);
            let path=sources.join(&row.file_name);
            if i==8 || i==9 {
                fs::write(&path,b"synthetic QA source only").expect("could not write synthetic source");
                row.source_path=Some(path.clone());
            }
            book.record_success(row).expect("could not protect synthetic checkpoint");
            if i==8 { fs::remove_file(&path).expect("could not simulate missing original source"); }
        }
        let recent=book.recent(now).unwrap();
        assert_eq!(recent.len(),5);
        assert_eq!(recent[0].file_name,"QA-link-9.txt");
        assert_eq!(book.list(HistoryQuery::default(),now).unwrap().total,9);
    }
    /// Dedicated disposable fixture for the unbounded homepage. Do not reuse
    /// the nine-record history fixture or write to a real user profile.
    #[cfg(windows)]
    #[test]
    #[ignore = "creates synthetic DPAPI-protected homepage history for Windows UI runner"]
    fn seed_windows_home_fixture() {
        use std::time::{SystemTime,UNIX_EPOCH};
        assert_eq!(std::env::var("GITHUB_ACTIONS").ok().as_deref(),Some("true"));
        let runner=std::env::var_os("RUNNER_TEMP").map(PathBuf::from).expect("RUNNER_TEMP must be set");
        assert!(runner.is_absolute() && !runner.components().any(|c| matches!(c,std::path::Component::ParentDir)) &&
            real_dir(&runner).unwrap_or(false));
        let fixture=runner.join("mdl-home-appdata-v1");
        fs::create_dir(&fixture).expect("refusing to seed into a pre-existing fixture directory");
        let book=History::open(&fixture.join("MinioDropLink")).unwrap();
        let now=i64::try_from(SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_secs()).unwrap();
        for i in 1..=56 {
            let mut row=sample(i,now,"首页合成模板");
            row.file_name=format!("QA-home-{i}.txt");
            row.target.object_key=format!("jobs/synthetic-{i}/{}",row.file_name);
            row.url=format!("https://download.example.invalid:9443/test-bucket/{}?X-Amz-Signature=fixture-only",row.target.object_key);
            row.expires_at=Some(now+3600);
            book.record_success(row).unwrap();
        }
        let page=book.home_page(None,now).unwrap();
        assert_eq!(page.records.len(),50);
        assert_eq!(page.records[0].file_name,"QA-home-56.txt");
        assert_eq!(book.home_page(page.next_cursor.as_deref(),now).unwrap().records.len(),6);
    }
    #[test]
    fn day_counts_respect_local_boundaries_template_and_full_history() {
        let temp=Temp::new();let book=History::open(&temp.0).unwrap();
        // Consecutive 23h / 25h / 24h local-day lengths model seasonal offset
        // changes. A fixed 86,400-second binning would misclassify these rows.
        let a=172800;let b=a+23*3600;let c=b+25*3600;let d=c+24*3600;
        let days=vec![HistoryDay{from:a,to:b},HistoryDay{from:b,to:c},HistoryDay{from:c,to:d}];
        let query=|template:Option<&str>| HistoryDaysQuery{days:days.clone(),template_name:template.map(str::to_owned)};
        assert_eq!(book.day_counts(query(None)).unwrap(),vec![0,0,0]);
        for (i,(t,name)) in [(a-1,"A"),(a,"A"),(b-1,"B"),(b,"A"),
            (c-1,"A"),(c,"B"),(d,"A")].into_iter().enumerate() {
            book.record_success(sample(i+1,t,name)).unwrap();
        }
        assert_eq!(book.day_counts(query(None)).unwrap(),vec![2,2,1]);
        assert_eq!(book.day_counts(query(Some("A"))).unwrap(),vec![1,2,0]);
        assert_eq!(book.day_counts(query(Some("B"))).unwrap(),vec![1,0,1]);
        assert_eq!(book.day_counts(query(Some("a"))).unwrap(),vec![0,0,0]);
        assert_eq!(book.list(HistoryQuery{from:Some(a),to:Some(c),..Default::default()},d).unwrap().total,4);
        book.clear_home().unwrap();
        assert!(book.home_page(None,d).unwrap().records.is_empty());
        assert_eq!(book.day_counts(query(None)).unwrap(),vec![2,2,1]);
        drop(book);let book=History::open(&temp.0).unwrap();
        assert_eq!(book.day_counts(query(Some("A"))).unwrap(),vec![1,2,0]);
        assert_eq!(book.list(HistoryQuery{from:Some(a),to:Some(d),..Default::default()},d).unwrap().total,5);
    }
    #[test]
    fn malformed_day_count_queries_are_rejected(){
        let temp=Temp::new();let book=History::open(&temp.0).unwrap();
        let a=86400;let b=a+86400;let c=b+86400;
        let valid=HistoryDay{from:a,to:b};
        for days in [vec![],vec![valid;63],vec![valid,HistoryDay{from:b+1,to:c+1}],
           vec![valid,HistoryDay{from:b-1,to:c-1}],vec![HistoryDay{from:b,to:a}],
           vec![HistoryDay{from:a,to:a+19*3600}],vec![HistoryDay{from:a,to:a+29*3600}],
           vec![HistoryDay{from:-1,to:86400-1}],vec![HistoryDay{from:i64::MIN,to:i64::MAX}]] {
            assert!(book.day_counts(HistoryDaysQuery{days,template_name:None}).is_err());
        }
        assert!(book.day_counts(HistoryDaysQuery{days:vec![valid],template_name:Some("bad\nname".into())}).is_err());
        assert_eq!(book.day_counts(HistoryDaysQuery{days:vec![valid],template_name:None}).unwrap(),vec![0]);
        assert!(!temp.0.exists());
    }
    /// Dedicated heatmap fixture with explicit local day boundaries from the
    /// Windows acceptance script; no assumption about the runner's time zone.
    #[cfg(windows)]
    #[test]
    #[ignore = "creates synthetic DPAPI-protected heatmap history for Windows UI runner"]
    fn seed_windows_heatmap_fixture(){
        assert_eq!(std::env::var("GITHUB_ACTIONS").ok().as_deref(),Some("true"));
        let runner=std::env::var_os("RUNNER_TEMP").map(PathBuf::from).expect("RUNNER_TEMP must be set");
        assert!(runner.is_absolute() && !runner.components().any(|c| matches!(c,std::path::Component::ParentDir)) &&
            real_dir(&runner).unwrap_or(false));
        let days:Vec<HistoryDay>=serde_json::from_str(&std::env::var("MDL_HEATMAP_FIXTURE_DAYS").unwrap()).unwrap();
        let today:HistoryDay=serde_json::from_str(&std::env::var("MDL_HEATMAP_FIXTURE_TODAY").unwrap()).unwrap();
        assert_eq!(days.len(),7);
        assert!(valid_day_query(&HistoryDaysQuery{days:days.clone(),template_name:None}));
        assert!(valid_day_query(&HistoryDaysQuery{days:vec![today],template_name:None}));
        assert!(days[6].to<=today.from||today.to<=days[0].from);
        let fixture=runner.join("mdl-heatmap-appdata-v1");
        fs::create_dir(&fixture).expect("refusing to seed into a pre-existing fixture directory");
        let book=History::open(&fixture.join("MinioDropLink")).unwrap();
        let names=["热图模板A","热图模板B"];
        let mut rows=vec![(days[0].from,0),(days[0].to-1,1),(days[1].from,0),
            (days[3].from,0),((days[3].from+days[3].to)/2,0),(days[3].to-1,1),
            (days[4].from,1)];
        // Both higher heat bands are represented without changing the
        // cross-month range fixture or template A filter expectations.
        for (day,count) in [(days[5],5i64),(days[6],10i64)] {
            for i in 0..count {rows.push((day.from+i,1));}
        }
        rows.push(((today.from+today.to)/2,0));
        let last=rows.len()-1;
        for (i,(t,template)) in rows.into_iter().enumerate(){
            let mut row=sample(i+1,t,names[template]);
            row.file_name=if i==last{"QA-heatmap-today.txt".into()}else{format!("QA-heatmap-{}.txt",i+1)};
            row.target.object_key=format!("jobs/synthetic-heatmap-{}/{}",i+1,row.file_name);
            row.url=format!("https://download.example.invalid:9443/test-bucket/{}?X-Amz-Signature=fixture-only",row.target.object_key);
            row.expires_at=None;
            book.record_success(row).unwrap();
        }
        let query=|template:Option<&str>|HistoryDaysQuery{days:days.clone(),template_name:template.map(str::to_owned)};
        assert_eq!(book.day_counts(query(None)).unwrap(),vec![2,1,0,3,1,5,10]);
        assert_eq!(book.day_counts(query(Some(names[0]))).unwrap(),vec![1,1,0,2,0,0,0]);
        assert_eq!(book.day_counts(query(Some(names[1]))).unwrap(),vec![1,0,0,1,1,5,10]);
        assert_eq!(book.day_counts(HistoryDaysQuery{days:vec![today],template_name:None}).unwrap(),vec![1]);
    }
    #[test]
    fn homepage_cursor_and_clear_preserve_full_history_across_reopen() {
        let temp=Temp::new();
        let book=History::open(&temp.0).unwrap();
        assert_eq!(book.clear_home().unwrap().cleared_through,"0");
        assert!(!temp.0.exists());
        for i in 1..=105 {book.record_success(sample(i,1000,"模板")).unwrap();}
        let first=book.home_page(None,1001).unwrap();
        assert_eq!(first.records.len(),50);
        let id=|n:usize|format!("{n:032x}");
        assert_eq!(first.records[0].id,id(105));
        let cursor=first.next_cursor.clone().unwrap();
        // A new success in the same session (or during a backward wall-clock
        // adjustment) belongs at the top but cannot shift an existing cursor.
        book.record_success(sample(106,999,"模板")).unwrap();
        assert_eq!(book.home_page(None,1001).unwrap().records[0].id,id(106));
        let second=book.home_page(Some(&cursor),1001).unwrap();
        let third=book.home_page(second.next_cursor.as_deref(),1001).unwrap();
        assert_eq!((second.records.len(),third.records.len()),(50,5));
        assert!(third.next_cursor.is_none());
        let all=first.records.into_iter().chain(second.records).chain(third.records).map(|r|r.id).collect::<Vec<_>>();
        assert_eq!(all,(1..=105).rev().map(id).collect::<Vec<_>>());
        assert!(book.home_page(Some("broken"),1001).is_err());
        let full_before=fs::read(temp.0.join(DIRECTORY).join(format!("{}.dat",id(1)))).unwrap();
        assert_eq!(book.clear_home().unwrap().cleared_through,"106");
        assert_eq!(book.clear_home().unwrap().cleared_through,"106");
        assert!(book.home_page(None,1001).unwrap().records.is_empty());
        assert!(book.home_page(Some(&cursor),1001).unwrap().records.is_empty());
        assert_eq!(book.list(HistoryQuery::default(),1001).unwrap().total,106);
        assert!(book.copyable_url(&id(1),1001).is_ok());
        assert_eq!(fs::read(temp.0.join(DIRECTORY).join(format!("{}.dat",id(1)))).unwrap(),full_before);
        let cipher=fs::read(temp.0.join(DIRECTORY).join(HOME_MARK)).unwrap();
        assert!(serde_json::from_slice::<HomeMarker>(&cipher).is_err());
        drop(book);
        let book=History::open(&temp.0).unwrap();
        assert!(book.home_page(None,1001).unwrap().records.is_empty());
        // A duplicate notification for a prior success cannot make it reappear.
        book.record_success(sample(1,1000,"模板")).unwrap();
        book.record_success(sample(107,999,"模板")).unwrap();
        let page=book.home_page(None,1001).unwrap();
        assert_eq!(page.cleared_through,"106");
        assert_eq!(page.records.iter().map(|r|r.id.clone()).collect::<Vec<_>>(),vec![id(107)]);
        assert_eq!(book.list(HistoryQuery::default(),1001).unwrap().total,107);
    }
    #[test]
    fn homepage_clear_and_success_serialize_and_survive_reopen() {
        let temp=Temp::new();let book=History::open(&temp.0).unwrap();
        book.record_success(sample(1,1000,"模板")).unwrap();
        let gate=std::sync::Barrier::new(2);
        let mark=std::thread::scope(|scope| {
            let clearing=scope.spawn(||{gate.wait();book.clear_home().unwrap().cleared_through});
            gate.wait();book.record_success(sample(2,1000,"模板")).unwrap();
            clearing.join().unwrap()
        });
        assert!(mark=="1"||mark=="2");
        drop(book);
        let reopened=History::open(&temp.0).unwrap();
        let page=reopened.home_page(None,1001).unwrap();
        assert_eq!(page.cleared_through,mark);
        assert_eq!(page.records.len(),if mark=="1"{1}else{0});
        if mark=="1" {assert_eq!(page.records[0].id,format!("{:032x}",2));}
        assert_eq!(reopened.list(HistoryQuery::default(),1001).unwrap().total,2);
    }
    #[test]
    fn damaged_or_orphan_home_marker_does_not_reexpose_or_delete_history() {
        let temp=Temp::new();let book=History::open(&temp.0).unwrap();
        book.record_success(sample(1,1000,"模板")).unwrap();
        book.clear_home().unwrap();drop(book);
        let path=temp.0.join(DIRECTORY).join(HOME_MARK);
        let original=fs::read(&path).unwrap();
        fs::write(&path,b"invalid marker").unwrap();
        let book=History::open(&temp.0).unwrap();
        assert!(book.home_page(None,1001).is_err());
        assert!(book.clear_home().is_err());
        book.record_success(sample(2,1001,"模板")).unwrap();
        assert_eq!(book.list(HistoryQuery::default(),1002).unwrap().total,2);
        assert_eq!(fs::read(&path).unwrap(),b"invalid marker");
        drop(book);
        fs::write(&path,&original).unwrap();
        let backup=path.with_file_name(format!("{HOME_MARK}.{}.backup",uuid::Uuid::new_v4().simple()));
        fs::rename(&path,&backup).unwrap();
        let book=History::open(&temp.0).unwrap();
        assert!(book.home_page(None,1002).is_err());
        assert_eq!(book.list(HistoryQuery::default(),1002).unwrap().total,2);
        assert_eq!(fs::read(backup).unwrap(),original);
    }
    #[test]
    fn protected_reopen_views_do_not_expose_url_and_checks_do_not_refresh_expiry() {
        let temp=Temp::new();
        let book=History::open(&temp.0).unwrap();
        assert!(!temp.0.exists());
        let a=sample(1,1000,"初始模板");
        let id=a.id.clone();
        let url=a.url.clone();
        book.record_success(a).unwrap();
        book.record_success(sample(1,1000,"初始模板")).unwrap();
        assert!(book.record_success(sample(1,1001,"改名")).is_err());
        book.record_check(&id,Check { status:CheckStatus::Missing,checked_at:1080 }).unwrap();
        book.record_check(&id,Check { status:CheckStatus::Available,checked_at:1060 }).unwrap();
        let cipher=fs::read(temp.0.join(DIRECTORY).join(format!("{id}.dat"))).unwrap();
        assert!(!cipher.windows(url.len()).any(|w| w==url.as_bytes()));
        drop(book);
        let book=History::open(&temp.0).unwrap();
        let r=book.recent(1100).unwrap().remove(0);
        assert!(r.expired && r.expires_at==Some(1100));
        assert_eq!(r.template_name,"初始模板");
        assert!(r.check.is_some_and(|c| c.status==CheckStatus::Missing && c.checked_at==1080));
        let public=serde_json::to_string(&r).unwrap();
        assert!(!public.contains("https") && !public.contains("target") && !public.contains("signature"));
        assert_eq!(book.target(&id).unwrap().object_key,"jobs/unique/中文 #1.jpg");
        assert_eq!(book.copyable_url(&id,1099).unwrap(),url);
        assert_eq!(book.copyable_url(&id,1100).err().as_deref(),Some(EXPIRED));
        assert_eq!(book.inspect_url(&id).unwrap(),url);
    }
    #[test]
    fn source_path_is_protected_explicit_and_missing_on_legacy_history() {
        let temp=Temp::new();
        let book=History::open(&temp.0).unwrap();
        let legacy=sample(11,1000,"原版");
        let legacy_id=legacy.id.clone();
        // Deserialize exactly the old wire shape, not a null value guessed by the UI.
        let old_shape=serde_json::to_value(&legacy).unwrap();
        assert!(old_shape.get("sourcePath").is_none());
        assert_eq!(serde_json::from_value::<CompletedLink>(old_shape).unwrap().source_path.as_deref(),None);
        book.record_success(legacy).unwrap();
        let mut current=sample(12,1001,"当前");
        let id=current.id.clone();
        let path=PathBuf::from(r"C:\private-local-folder-合成\中文 #1.jpg");
        current.source_path=Some(path.clone());
        book.record_success(current).unwrap();
        let cipher=fs::read(temp.0.join(DIRECTORY).join(format!("{id}.dat"))).unwrap();
        let marker="private-local-folder-".as_bytes();
        assert!(!cipher.windows(marker.len()).any(|w| w==marker));
        drop(book);
        let book=History::open(&temp.0).unwrap();
        let recent=serde_json::to_string(&book.recent(1100).unwrap()).unwrap();
        let listing=serde_json::to_string(&book.list(HistoryQuery::default(),1100).unwrap()).unwrap();
        for public in [&recent,&listing] {
            assert!(!public.contains("sourcePath")&&!public.contains("private-local-folder-"));
        }
        assert_eq!(book.source_path(&legacy_id).unwrap(),None);
        assert_eq!(book.source_path(&id).unwrap(),Some(path.clone()));
        book.record_check(&id,Check{status:CheckStatus::Unknown,checked_at:1050}).unwrap();
        assert_eq!(book.source_path(&id).unwrap(),Some(path));
        assert!(book.source_path("../untrusted").is_err());
    }
    #[test]
    fn invalid_source_shapes_do_not_discard_a_valid_link() {
        let temp=Temp::new();
        let book=History::open(&temp.0).unwrap();
        for (n,bad) in [r"\\server\share\中文 #1.jpg",r"\\?\UNC\server\share\中文 #1.jpg",
            r"relative\中文 #1.jpg",r"C:中文 #1.jpg",r"C:\..\中文 #1.jpg",
            r"C:\suffix:stream\中文 #1.jpg",r"C:\AUX.txt\中文 #1.jpg",r"C:\folder\different.jpg"].into_iter().enumerate() {
            let mut row=sample(n+20,1000,"模板");
            let id=row.id.clone();
            row.source_path=Some(PathBuf::from(bad));
            book.record_success(row).unwrap();
            assert_eq!(book.source_path(&id).unwrap(),None);
            assert!(book.copyable_url(&id,1001).is_ok());
        }
        assert!(valid_source_path(Path::new(r"\\?\D:\本地 目录\中文 #1.jpg"),"中文 #1.jpg"));
    }
    #[test]
    fn paging_recent_filters_and_unknown_expiry_are_distinct() {
        let temp=Temp::new(); let book=History::open(&temp.0).unwrap();
        for i in 1..=53 {
            let mut a=sample(i,1000+i as i64,if i%2==0 {"偶数"}else{"奇数"});
            if i==53 { a.expires_at=None; }
            book.record_success(a).unwrap();
        }
        let recent=book.recent(1200).unwrap();
        assert_eq!(recent.iter().map(|r|r.completed_at).collect::<Vec<_>>(),vec![1053,1052,1051,1050,1049]);
        assert!(!recent[0].expired && recent[0].expires_at.is_none());
        assert!(book.copyable_url(&recent[0].id,9999).is_ok());
        let first=book.list(HistoryQuery::default(),1020).unwrap();
        let second=book.list(HistoryQuery { page:1,..Default::default() },1020).unwrap();
        assert_eq!((first.total,first.records.len(),second.records.len()),(53,50,3));
        assert_eq!(second.records[2].completed_at,1001);
        let filtered=book.list(HistoryQuery { from:Some(1002),to:Some(1008),template_name:Some("偶数".into()),page:99 },1030).unwrap();
        assert_eq!((filtered.total,filtered.page,filtered.templates.len()),(3,0,2));
        assert_eq!(filtered.records.iter().map(|r|r.completed_at).collect::<Vec<_>>(),vec![1006,1004,1002]);
    }
    #[test]
    fn same_second_finishes_use_insertion_order_even_after_reopen() {
        let temp=Temp::new(); let book=History::open(&temp.0).unwrap();
        for i in (2..=8).rev() { book.record_success(sample(i,1000,"模板")).unwrap(); }
        drop(book);
        let book=History::open(&temp.0).unwrap();
        book.record_success(sample(1,1000,"模板")).unwrap();
        let ids=book.recent(1100).unwrap().into_iter().map(|r| r.id).collect::<Vec<_>>();
        assert_eq!(ids,(1..=5).map(|i| format!("{i:032x}")).collect::<Vec<_>>());
    }
    #[test]
    fn explicitly_configured_http_history_never_crosses_origin() {
        let temp=Temp::new(); let book=History::open(&temp.0).unwrap();
        let mut accepted=sample(51,1000,"HTTP 模板");
        let id=accepted.id.clone();
        accepted.url=accepted.url.replacen("https://","http://",1);
        accepted.target.download=accepted.target.download.replacen("https://","http://",1);
        let original=accepted.url.clone();
        book.record_success(accepted).unwrap();
        drop(book);
        let reopened=History::open(&temp.0).unwrap();
        assert_eq!(reopened.copyable_url(&id,1001).unwrap(),original);
        let mut downgrade=sample(52,1000,"HTTPS 模板");
        downgrade.url=downgrade.url.replacen("https://","http://",1);
        assert!(reopened.record_success(downgrade).is_err());
        let mut changed_scheme=sample(53,1000,"HTTP 模板");
        changed_scheme.target.download=changed_scheme.target.download.replacen("https://","http://",1);
        assert!(reopened.record_success(changed_scheme).is_err());
        let mut changed_port=sample(54,1000,"HTTP 模板");
        changed_port.target.download=changed_port.target.download.replacen("https://","http://",1);
        changed_port.url=changed_port.url.replacen("https://","http://",1).replace(":9443",":9442");
        assert!(reopened.record_success(changed_port).is_err());
    }
    #[test]
    fn wrong_origins_paths_and_invalid_fields_are_rejected_before_write() {
        let temp=Temp::new(); let book=History::open(&temp.0).unwrap();
        let mut a=sample(1,1000,"模板"); a.url=a.url.replace("download.example.invalid","other.example.invalid");
        assert!(book.record_success(a).is_err());
        let mut b=sample(2,1000,"模板"); b.url=b.url.replace("/jobs/unique/","/jobs/wrong/");
        assert!(book.record_success(b).is_err());
        let mut c=sample(3,1000,"模板"); c.target.upload=Some("http://credentials@internal.example.invalid/".into());
        assert!(book.record_success(c).is_err());
        assert!(!temp.0.exists());
        assert!(book.target("../../malicious").is_err());
    }
    #[test]
    fn corrupted_cipher_and_orphan_replacement_never_overwrite_prior_data() {
        let temp=Temp::new(); let book=History::open(&temp.0).unwrap();
        let a=sample(1,1000,"模板"); let id=a.id.clone();
        book.record_success(a).unwrap();
        let dest=temp.0.join(DIRECTORY).join(format!("{id}.dat"));
        let original=fs::read(&dest).unwrap();
        let mut bad=original.clone(); bad[0]^=0xFF;
        fs::write(&dest,&bad).unwrap();
        assert!(book.copyable_url(&id,1001).is_err());
        assert!(book.record_check(&id,Check{status:CheckStatus::Unknown,checked_at:1001}).is_err());
        assert!(History::open(&temp.0).is_err());
        assert_eq!(fs::read(&dest).unwrap(),bad);
        fs::write(&dest,&original).unwrap();
        let backup=dest.with_file_name(format!("{id}.dat.{}.backup",uuid::Uuid::new_v4().simple()));
        fs::rename(&dest,&backup).unwrap();
        assert!(History::open(&temp.0).is_err());
        assert_eq!(fs::read(backup).unwrap(),original);
    }
}
