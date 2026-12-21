//! A single upload worker. Only typed, redacted state crosses the UI boundary.
use regex::Regex;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    ffi::OsString,
    fs::{self, File, Metadata, OpenOptions},
    io::{self, Read},
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc, Mutex, MutexGuard, OnceLock,
    },
    thread,
    time::{Duration, Instant, SystemTime},
};
use url::{Position, Url};
use uuid::Uuid;

pub const MC_SHA256: &str = "c8db13ebeda31497f354c0e950809db0ae9b2a2a69b8afee68c128c37300c157";
const MAX_PENDING: usize = 250;
const MAX_HISTORY: usize = 500;
pub const DEFAULT_LINK_EXPIRY_SECONDS: u64 = 7 * 24 * 60 * 60;
const MAX_OUTPUT: usize = 65_536;
const MAX_FRAME: usize = 4_096;

#[derive(Clone)]
pub struct Profile {
    pub upload: String,
    pub download: String,
    pub access: String,
    pub secret: String,
    pub bucket: String,
    pub prefix: String,
    pub expiry: Option<String>,
    pub template_name: Option<String>,
}

struct Destination {
    upload: Url,
    download: Url,
    profile: Profile,
}
impl Destination {
    fn validate(mut p: Profile) -> Result<Self, String> {
        let upload = endpoint(&p.upload, false)?;
        let download = endpoint(&p.download, true)?;
        if !(3..=128).contains(&p.access.len())
            || !p.access.bytes().all(|c| c.is_ascii_alphanumeric() || b"_.+-".contains(&c))
            || p.secret.is_empty()
            || p.secret.encode_utf16().count() > 512
            || p.secret.contains(':')
            || p.secret.chars().any(char::is_control)
        {
            return Err("请填写访问密钥和秘密密钥；不支持 STS 或含冒号的秘密密钥。".into());
        }
        p.bucket = p.bucket.trim().to_owned();
        let bucket = p.bucket.as_bytes();
        let ip_like: Vec<_> = p.bucket.split('.').collect();
        if !(3..=63).contains(&bucket.len())
            || !bucket[0].is_ascii_alphanumeric()
            || !bucket[bucket.len() - 1].is_ascii_alphanumeric()
            || !bucket.iter().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || b"-.".contains(c))
            || p.bucket.contains("..")
            || (ip_like.len() == 4 && ip_like.iter().all(|n| n.bytes().all(|b| b.is_ascii_digit())))
        {
            return Err("请输入有效的 S3 Bucket 名称。".into());
        }
        p.prefix = p.prefix.trim().trim_matches('/').to_owned();
        if p.prefix.len() > 700
            || (!p.prefix.is_empty() && p.prefix.split('/').any(|s| {
                s.is_empty() || s == "." || s == ".."
                    || s.chars().any(|c| c.is_control() || "\\:?#".contains(c))
            }))
        {
            return Err("对象前缀过长或包含空路径、点路径、保留符号。".into());
        }
        Ok(Self { upload, download, profile: p })
    }
    fn object_key(&self, name: &str) -> Result<String, String> {
        if name.trim().is_empty() || name == "." || name == ".." || name.chars().any(char::is_control) {
            return Err("不能使用这个文件名。".into());
        }
        let key = if self.profile.prefix.is_empty() {
            format!("{}/{name}", Uuid::new_v4().simple())
        } else {
            format!("{}/{}/{name}", self.profile.prefix, Uuid::new_v4().simple())
        };
        if key.len() > 1024 {
            return Err("对象键超过 1024 字节。".into());
        }
        Ok(key)
    }
    fn sign_args(&self, key: &str) -> Vec<OsString> {
        let mut args = vec!["--json".into(), "share".into(), "download".into()];
        args.push(format!("dlout/{}/{key}", self.profile.bucket).into());
        args
    }
    fn host_env(&self, sign: bool) -> (OsString, OsString) {
        let u = if sign { &self.download } else { &self.upload };
        // This pinned mc parses its own raw user-info; do not URL-encode the secret.
        (
            (if sign { "MC_HOST_dlout" } else { "MC_HOST_dlin" }).into(),
            format!("{}://{}:{}@{}", u.scheme(), self.profile.access, self.profile.secret,
                &u[Position::BeforeHost..Position::AfterPort]).into(),
        )
    }
}
pub fn validate_profile(profile: Profile) -> Result<(), String> {
    Destination::validate(profile).map(|_| ())
}

/// Parse whole seconds, optionally as a descending d/h/m/s expression.
/// A missing or blank duration leaves mc's flag unset.
fn expiry_seconds(raw: Option<&str>) -> Result<Option<u64>, String> {
    let value = raw.unwrap_or("").trim();
    if value.is_empty() { return Ok(None); }
    let bad = || "链接有效时长请输入 1 秒至 7 天，例如 30m、12h 或 2d6h。".to_owned();
    if value.len() > 32 || !value.is_ascii() { return Err(bad()); }
    let mut previous = 86_401u64;
    let mut total = 0u64;
    let mut n = None::<u64>;
    for ch in value.bytes() {
        if ch.is_ascii_digit() {
            n = Some(n.unwrap_or_default().checked_mul(10)
                .and_then(|v| v.checked_add(u64::from(ch-b'0'))).ok_or_else(bad)?);
            continue;
        }
        let unit = match ch {
            b'd' | b'D' => 86_400, b'h' | b'H' => 3_600, b'm' | b'M' => 60, b's' | b'S' => 1,
            _ => return Err(bad()),
        };
        if unit >= previous { return Err(bad()); }
        previous = unit;
        let count = n.take().ok_or_else(bad)?;
        total = total.checked_add(count.checked_mul(unit).ok_or_else(bad)?).ok_or_else(bad)?;
        if total > DEFAULT_LINK_EXPIRY_SECONDS { return Err(bad()); }
    }
    if n.is_some() || total == 0 { return Err(bad()); }
    Ok(Some(total))
}

pub(crate) fn normalize_expiry(raw: Option<&str>) -> Result<Option<String>, String> {
    Ok(expiry_seconds(raw)?.map(|mut seconds| {
        let mut value = String::new();
        for (unit, letter) in [(86_400, 'd'), (3_600, 'h'), (60, 'm'), (1, 's')] {
            let n = seconds / unit;
            if n != 0 { value.push_str(&n.to_string()); value.push(letter); }
            seconds %= unit;
        }
        value
    }))
}

fn endpoint(raw: &str, download: bool) -> Result<Url, String> {
    let error = || if download {
        "下载链接地址必须是 HTTP(S) S3 入口，只填协议、域名和可选端口。".to_owned()
    } else {
        "上传地址必须是 HTTP(S) S3 入口，只填协议、域名和可选端口。".to_owned()
    };
    let raw = raw.trim();
    if raw.contains('\\') || raw.chars().any(char::is_control) { return Err(error()); }
    let u = Url::parse(raw).map_err(|_| error())?;
    let authority = raw.split_once("://").map(|(_, suffix)| suffix).ok_or_else(error)?;
    let authority = authority.strip_suffix('/').unwrap_or(authority);
    if !matches!(u.scheme(), "http" | "https")
        || authority.contains(['/', '@', '?', '#'])
        || u.host().is_none() || u.path() != "/" || u.query().is_some() || u.fragment().is_some()
    {
        return Err(error());
    }
    Ok(u)
}

#[derive(Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
enum Phase { Queued, Uploading, Uploaded, Signing, Complete, Uncertain, SourceChanged, Skipped }
fn transfer_counts(phases:impl IntoIterator<Item=Phase>)->(usize,usize){
    phases.into_iter().fold((0,0),|(up,waiting),phase|match phase {
        Phase::Uploading=>(up+1,waiting), Phase::Queued=>(up,waiting+1), _=>(up,waiting)
    })
}


#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Progress {
    pub percent: f64,
    pub approximate: bool,
    pub counters: String,
    pub speed: String,
    pub eta: String,
}
#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct JobView {
    pub id: String,
    pub name: String,
    phase: Phase,
    pub detail: Option<&'static str>,
    pub progress: Option<Progress>,
    pub action: Option<&'static str>,
    pub archived: bool,
    pub dismissible: bool,
}
#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Snapshot {
    pub jobs: Vec<JobView>,
    pub running: bool,
    pub revision: u64,
    pub notice: Option<&'static str>,
}
struct Job {
    view: JobView,
    original: FileIdentity,
    path: PathBuf,
    destination: Option<Arc<Destination>>,
    key: String,
    link: Option<(String, Instant)>,
}
#[derive(PartialEq, Eq)]
struct FileIdentity { size: u64, modified: SystemTime }
impl FileIdentity {
    fn new(meta: Metadata) -> io::Result<Self> {
        if !meta.is_file() { return Err(io::Error::new(io::ErrorKind::InvalidInput, "not a file")); }
        Ok(Self { size: meta.len(), modified: meta.modified()? })
    }
}
struct State {
    jobs: Vec<Job>,
    run: Option<Arc<AtomicBool>>,
    revision: u64,
    notice: Option<&'static str>,
    recent_batch: Vec<String>,
    dismissed_failures: std::collections::HashSet<String>,
}
impl State {
    fn tick(&mut self) { self.revision = self.revision.wrapping_add(1); }
    // Compact only with no in-flight numerical job index (at idle, or at the
    // worker's job boundary). Appenders must never shift indices mid-transfer.
    fn trim_history(&mut self,limit:usize) {
        let mut excess=self.jobs.len().saturating_sub(limit);
        if excess==0{return;}
        let mut removed=std::collections::HashSet::new();
        self.jobs.retain(|job| {
            if excess>0&&!matches!(job.view.phase,Phase::Queued|Phase::Uploading|Phase::Signing) {
                excess-=1;
                removed.insert(job.view.id.clone());
                false
            }else{true}
        });
        if !removed.is_empty(){
            self.recent_batch.retain(|id|!removed.contains(id));
            self.dismissed_failures.retain(|id|!removed.contains(id));
            self.tick();
        }
    }
    fn finish_run(&mut self,notice:Option<&'static str>,skip_queued:bool)->usize {
        let mut skipped=0;
        if skip_queued {
            for i in 0..self.jobs.len(){
                if self.jobs[i].view.phase==Phase::Queued {
                    self.set(i,Phase::Skipped,Some("未上传。需要时重新拖入该文件。"));
                    skipped+=1;
                }
            }
        }
        if notice.is_some(){self.notice=notice;}
        self.run=None;
        self.trim_history(MAX_HISTORY);
        self.tick();
        skipped
    }
    fn set(&mut self, index: usize, phase: Phase, detail: Option<&'static str>) {
        let j = &mut self.jobs[index];
        j.view.phase = phase;
        j.view.detail = detail;
        j.view.progress = None;
        if matches!(phase, Phase::Complete | Phase::Uncertain | Phase::Skipped | Phase::SourceChanged) {
            j.destination = None;
        }
        self.tick();
    }
}
struct Inner {
    executable: PathBuf,
    session_root: PathBuf,
    state: Mutex<State>,
}
/// Emitted only for a completed, accepted signing response. It deliberately carries no credentials.
pub struct CompletedLink {
    pub id: String,
    pub filename: String,
    // Native only, never part of JobView or the clipboard.
    pub source_path: PathBuf,
    pub template_name: Option<String>,
    pub upload: String,
    pub download: String,
    pub bucket: String,
    pub prefix: String,
    pub object_key: String,
    pub signed_url: String,
    pub signed_at: SystemTime,
    pub expires_at: SystemTime,
}
type CompletedLinkHook = Arc<dyn Fn(CompletedLink) -> bool + Send + Sync>;

/// Count-only, process-local result of one continuous queue run. It is
/// separate from clipboard URLs, encrypted history, and the retained job list.
#[derive(Clone,Copy,Debug,Default,PartialEq,Eq)]
pub struct QueueSummary {
    pub ready:usize,
    pub unsigned:usize,
    pub unconfirmed:usize,
    pub skipped:usize,
    pub stopped:bool,
}
impl QueueSummary {
    pub fn total(&self)->usize {
        self.ready.saturating_add(self.unsigned).saturating_add(self.unconfirmed).saturating_add(self.skipped)
    }
    fn record(&mut self,outcome:TurnOutcome){
        let count=match outcome{
            TurnOutcome::Ready=>&mut self.ready,
            TurnOutcome::Unsigned=>&mut self.unsigned,
            TurnOutcome::Unconfirmed=>&mut self.unconfirmed,
            TurnOutcome::Skipped=>&mut self.skipped,
        };
        *count=count.saturating_add(1);
    }
}
enum TurnOutcome { Ready,Unsigned,Unconfirmed,Skipped }
type QueueFinishedHook=Arc<dyn Fn(QueueSummary)+Send+Sync>;

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct BucketEvidence {
    /// CLI policy summary only. Unavailable is not evidence of a private bucket.
    pub anonymous: Option<AnonymousSummary>,
    /// Configuration summary only. Rules can be conditional or apply to other keys.
    pub lifecycle: Option<LifecycleSummary>,
}
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AnonymousSummary {
    pub reported_permission: String,
    pub statements: Option<usize>,
}
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LifecycleSummary {
    pub rules: usize,
    pub enabled_expiration_rules: usize,
}

#[derive(Clone, Copy)]
enum BucketRead { Anonymous, Lifecycle }
impl BucketRead {
    fn args(self) -> &'static [&'static str] {
        match self {
            BucketRead::Anonymous => &["anonymous","get-json"],
            BucketRead::Lifecycle => &["ilm","rule","ls"],
        }
    }
}
fn anonymous_summary(raw: &[u8], expected: &str) -> Option<AnonymousSummary> {
    let j: serde_json::Value=serde_json::from_slice(raw).ok()?;
    if j.get("status")?.as_str()? != "success" || j.get("operation")?.as_str()? != "get-json" ||
        j.get("bucket")?.as_str()? != expected { return None; }
    let permission=j.get("permission")?.as_str()?;
    let reported_permission=match permission {
        "private" | "none" | "download" | "upload" | "public" | "custom" => permission,
        _ => "unknown",
    }.to_owned();
    let statements=match j.get("anonymous") {
        None => Some(0),
        Some(policy)=>policy.get("Statement").and_then(|value|value.as_array()).map(Vec::len),
    };
    Some(AnonymousSummary { reported_permission,statements })
}
fn lifecycle_summary(raw: &[u8], expected: &str) -> Option<LifecycleSummary> {
    let j:serde_json::Value=serde_json::from_slice(raw).ok()?;
    if j.get("status")?.as_str()? != "success" || j.get("target")?.as_str()? != expected { return None; }
    let rules=j.get("config")?.get("Rules")?.as_array()?;
    if !rules.iter().all(|r|r.is_object()) { return None; }
    let enabled_expiration_rules=rules.iter().filter(|r|
        r.get("Status").and_then(|s|s.as_str())==Some("Enabled") &&
        ["Expiration","NoncurrentVersionExpiration","AllVersionsExpiration","DelMarkerExpiration"]
            .iter().any(|k|r.get(*k).is_some_and(|v|v.is_object()))
    ).count();
    Some(LifecycleSummary { rules:rules.len(),enabled_expiration_rules })
}


#[derive(Clone)]
pub struct Engine {
    inner: Arc<Inner>,
    completed_link_hook: Option<CompletedLinkHook>,
    queue_finished_hook: Option<QueueFinishedHook>,
}
impl Engine {
    pub fn new(executable: PathBuf, session_root: PathBuf) -> Self {
        Self { inner: Arc::new(Inner {
            executable, session_root,
            state: Mutex::new(State { jobs: Vec::new(), run: None, revision: 0, notice: None, recent_batch: Vec::new(), dismissed_failures: Default::default() }),
        }), completed_link_hook: None, queue_finished_hook:None }
    }
    pub fn with_queue_finished_hook(mut self,hook:impl Fn(QueueSummary)+Send+Sync+'static)->Self{
        self.queue_finished_hook=Some(Arc::new(hook));
        self
    }
    pub fn with_completed_link_hook(mut self, hook: impl Fn(CompletedLink) -> bool + Send + Sync + 'static) -> Self {
        self.completed_link_hook = Some(Arc::new(hook));
        self
    }
    /// Call only after acquiring the shared single-instance guard. Never follow a reparse point.
    pub fn sweep_stale_sessions(&self) {
        let root = &self.inner.session_root;
        let Ok(meta) = fs::symlink_metadata(root) else { return; };
        if !root.is_absolute() || !meta.is_dir() || is_reparse(&meta) { return; }
        if root.parent().is_some_and(|p| fs::symlink_metadata(p).map(|m| is_reparse(&m)).unwrap_or(true)) { return; }
        let Ok(entries) = fs::read_dir(root) else { return; };
        for entry in entries.flatten() {
            let name = entry.file_name();
            let Some(name) = name.to_str() else { continue; };
            if name.len() != 32 || !name.bytes().all(|c| c.is_ascii_digit() || (b'a'..=b'f').contains(&c)) { continue; }
            let Ok(meta) = fs::symlink_metadata(entry.path()) else { continue; };
            if meta.is_dir() && !is_reparse(&meta) { let _ = fs::remove_dir_all(entry.path()); }
        }
    }
    /// Read-only probe of the explicitly configured upload endpoint and bucket.
    /// Does not test write permission or contact the download endpoint.
    pub fn test_connection(&self, profile: Profile) -> Result<ConnectionResult, String> {
        let destination=Destination::validate(profile)?;
        let _pinned=verify_mc(&self.inner.executable)
            .map_err(|_|"随包的 mc.exe 丢失或校验不一致。".to_owned())?;
        let scratch=Session::new(&self.inner.session_root)
            .map_err(|_|"无法创建测试连接所需的临时目录。".to_owned())?;
        let args:Vec<OsString>=vec!["--config-dir".into(),scratch.0.as_os_str().into(),
            "--no-color".into(),"--disable-pager".into(),"--json".into(),"stat".into(),"--no-list".into(),
            format!("dlin/{}",destination.profile.bucket).into()];
        let env=child_env(&scratch.0,destination.host_env(false));
        let mut child=native::launch(&self.inner.executable,&args,&scratch.0,env)
            .map_err(|_|"无法启动连接测试。".to_owned())?;
        let Some(mut stdout)=child.stdout.take() else {
            child.kill();
            return Err("无法读取连接测试结果。".into());
        };
        let reader=thread::Builder::new().name("miniodroplink-mc-connection".into()).spawn(move || {
            let mut data=zeroize::Zeroizing::new(Vec::new());
            let ok=(&mut stdout).take((MAX_OUTPUT+1) as u64).read_to_end(&mut data).is_ok();
            let _=io::copy(&mut stdout,&mut io::sink());
            (ok&&data.len()<=MAX_OUTPUT).then_some(data)
        });
        let Ok(reader)=reader else {child.kill();return Err("无法读取连接测试结果。".into());};
        let deadline=Instant::now()+Duration::from_secs(8);
        let outcome=loop {
            match child.try_exit() {
                Ok(Some(code))=>break Some(code==0),
                Ok(None) if Instant::now()<deadline=>thread::sleep(Duration::from_millis(35)),
                _=>break None,
            }
        };
        child.kill();
        let data=reader.join().ok().flatten();
        let status=match (outcome,data) {
            (None,_)=>ConnectionStatus::Unreachable,
            (Some(ok),Some(data))=>connection_status(ok,&data),
            _=>ConnectionStatus::Unknown,
        };
        Ok(ConnectionResult{status})
    }
    /// Explicit opt-in read over the template's exact configured HTTP(S) download
    /// endpoint. Never changes schemes or relaxes TLS verification.
    /// Never returns raw policies, conditions, URLs, or credentials to the frontend.
    pub fn inspect_bucket(&self, profile: Profile) -> Result<BucketEvidence,String> {
        let p=Destination::validate(profile)?;
        let _pinned=verify_mc(&self.inner.executable)
            .map_err(|_|"随包的 mc.exe 丢失或校验不一致。".to_owned())?;
        let expected=format!("dlout/{}",p.profile.bucket);
        let anonymous=self.read_bucket_json(&p,BucketRead::Anonymous,&expected)
            .and_then(|r|anonymous_summary(&r,&expected));
        let lifecycle=self.read_bucket_json(&p,BucketRead::Lifecycle,&expected)
            .and_then(|r|lifecycle_summary(&r,&expected));
        Ok(BucketEvidence { anonymous,lifecycle })
    }
    fn read_bucket_json(&self, p:&Destination, step:BucketRead, expected:&str) -> Option<Vec<u8>> {
        let scratch=Session::new(&self.inner.session_root).ok()?;
        let mut args:Vec<OsString>=vec!["--config-dir".into(),scratch.0.as_os_str().into(),
            "--no-color".into(),"--disable-pager".into(),"--json".into()];
        args.extend(step.args().iter().copied().map(OsString::from));
        args.push(expected.into());
        let env=child_env(&scratch.0,p.host_env(true));
        let mut child=native::launch(&self.inner.executable,&args,&scratch.0,env).ok()?;
        let mut stdout=child.stdout.take()?;
        let reader=thread::Builder::new().name("miniodroplink-mc-policy".into()).spawn(move || {
            let mut content=Vec::new();
            let ok=(&mut stdout).take((MAX_OUTPUT+1) as u64).read_to_end(&mut content).is_ok();
            let _=io::copy(&mut stdout,&mut io::sink());
            (ok&&content.len()<=MAX_OUTPUT).then_some(content)
        }).ok()?;
        let deadline=Instant::now()+Duration::from_secs(8);
        let success=loop {
            match child.try_exit() {
                Ok(Some(code))=>break code==0,
                Ok(None) if Instant::now()<deadline=>thread::sleep(Duration::from_millis(35)),
                _=>break false,
            }
        };
        child.kill();
        let data=reader.join().ok().flatten();
        success.then_some(data).flatten()
    }
    fn state(&self) -> MutexGuard<'_, State> {
        self.inner.state.lock().unwrap_or_else(|e| e.into_inner())
    }
    pub fn snapshot(&self) -> Snapshot {
        let s = self.state();
        let now = Instant::now();
        Snapshot { jobs: s.jobs.iter().filter(|j|!s.dismissed_failures.contains(&j.view.id)).map(|j| {
            let mut v = j.view.clone();
            v.dismissible = Self::failed_record(&v,s.run.is_none());
            if s.run.is_none() {
                if j.link.as_ref().is_some_and(|(_, expiry)| *expiry > now) { v.action = Some("copy"); }
                else if v.phase == Phase::Uploaded { v.action = Some("retry"); }
            }
            v
        }).collect(), running: s.run.is_some(), revision: s.revision, notice: s.notice }
    }
    fn failed_record(view: &JobView, idle: bool)->bool {
        // Uploaded with detail is a sign failure. While a worker owns the
        // queue, an uploaded job may be about to retry, so do not hide it.
        matches!(view.phase,Phase::Uncertain|Phase::SourceChanged) ||
            idle && view.phase==Phase::Uploaded && view.detail.is_some()
    }
    pub fn dismiss_failed_transfer(&self,id:&str)->bool {
        let mut s=self.state();
        if !s.jobs.iter().any(|j|j.view.id==id&&Self::failed_record(&j.view,s.run.is_none())) { return false; }
        // Do not remove a vector element while a worker holds a numeric
        // index. Ordinary history compaction reaps the tombstone later.
        if !s.dismissed_failures.insert(id.to_owned()){return false;}
        s.tick();
        true
    }
    pub fn is_running(&self) -> bool { self.state().run.is_some() }
    pub fn transfer_counts(&self) -> (usize,usize) {
        transfer_counts(self.state().jobs.iter().map(|job|job.view.phase))
    }
    pub fn enqueue(&self, paths: Vec<PathBuf>, profile: Profile) -> Result<usize, String> {
        // Use the submitted destination for every new file, even if another
        // template was selected for the current upload. Never switch scheme.
        let destination = Arc::new(Destination::validate(profile)?);
        if paths.is_empty(){return Err("没有可加入的文件。".into());}
        if paths.len()>MAX_PENDING{return Err("一次最多可加入 250 个文件，本次没有加入。".into());}
        // Validate the whole submission outside the shared lock; an invalid
        // path or capacity error never silently drops individual files.
        let added=paths.into_iter().map(|path|prepare_job(path,destination.clone()))
            .collect::<Result<Vec<_>,_>>().map_err(|why|format!("本次未加入任何文件：{why}"))?;
        let mut s=self.state();
        if s.run.as_ref().is_some_and(|run|cancelled(run)) {
            return Err("正在停止上传，请稍后重试。".into());
        }
        let waiting=s.jobs.iter().filter(|j|j.view.phase==Phase::Queued).count();
        let room=MAX_PENDING.saturating_sub(waiting);
        let count=added.len();
        if count>room {
            return Err(if room==0{"待上传队列已满，本次没有加入。".into()}
                else{format!("待上传队列只剩 {room} 个空位，本次没有加入。")});
        }
        if s.run.is_none(){s.trim_history(MAX_HISTORY.saturating_sub(count));}
        s.jobs.extend(added);
        s.notice=None;
        s.tick();
        if s.run.is_some(){return Ok(count);}
        // Preserve the previous idle/start clipboard behavior. Only appends
        // to the same continuous run keep that run's newly completed IDs.
        s.recent_batch.clear();
        let token=Arc::new(AtomicBool::new(false));
        s.run=Some(token.clone());
        drop(s);
        self.launch(token,None)?;
        Ok(count)
    }
    pub fn stop(&self) {
        let s = self.state();
        if let Some(token) = &s.run { token.store(true, Ordering::Release); }
    }
    pub fn retry_sign(&self, id: &str) -> Result<(), String> {
        let mut s = self.state();
        if s.run.is_some() { return Err("当前批次仍在运行。".into()); }
        let i = s.jobs.iter().position(|j| j.view.id == id && !s.dismissed_failures.contains(id) && j.view.phase == Phase::Uploaded && j.destination.is_some())
            .ok_or_else(|| "没有可重试签名的对象。".to_owned())?;
        s.recent_batch.clear();
        s.notice = None;
        let token = Arc::new(AtomicBool::new(false));
        s.run = Some(token.clone());
        s.tick();
        drop(s);
        self.launch(token, Some(i))
    }
    pub fn link_text(&self, id: &str) -> Result<String, String> {
        let s = self.state();
        if s.run.is_some() { return Err("请在本批任务完成后复制。".into()); }
        s.jobs.iter().find(|j| j.view.id == id)
            .and_then(Self::valid_link).map(str::to_owned).ok_or_else(|| "链接不存在或已超过有效期。".into())
    }
    /// Consume the newest batch once. The native caller must gate clipboard use on visible/focused.
    pub fn batch_links(&self) -> Option<String> {
        let mut s = self.state();
        if s.run.is_some() { return None; }
        let ids = std::mem::take(&mut s.recent_batch);
        let lines: Vec<_> = ids.iter().filter_map(|id| s.jobs.iter().find(|j| &j.view.id == id).and_then(Self::valid_link)).collect();
        (!lines.is_empty()).then(|| lines.join("\r\n"))
    }
    fn valid_link(job: &Job) -> Option<&str> {
        job.link.as_ref().and_then(|(s, expiry)| (*expiry > Instant::now()).then_some(s.as_str()))
    }
    fn finish_queue(&self,mut state:MutexGuard<'_,State>,notice:Option<&'static str>,
        skip_queued:bool,mut summary:QueueSummary)
    {
        let Some(token)=state.run.as_ref() else{return;};
        summary.stopped=cancelled(token);
        summary.skipped=summary.skipped.saturating_add(state.finish_run(notice,skip_queued));
        // The no-next-job decision and run reset are under the same lock as
        // enqueue. Do not call a notification sink while holding this lock.
        drop(state);
        if summary.total()!=0 {
            if let Some(hook)=self.queue_finished_hook.as_ref(){
                let _=std::panic::catch_unwind(std::panic::AssertUnwindSafe(||hook(summary)));
            }
        }
    }
    fn launch(&self, cancel: Arc<AtomicBool>, retry: Option<usize>) -> Result<(), String> {
        let worker=self.clone();
        if thread::Builder::new().name("miniodroplink-mc".into()).spawn(move||worker.process(&cancel,retry)).is_err(){
            let summary=QueueSummary{unsigned:usize::from(retry.is_some()),..QueueSummary::default()};
            self.finish_queue(self.state(),Some("不能启动上传工作线程。"),true,summary);
            return Err("不能启动上传工作线程。".into());
        }
        Ok(())
    }
    fn process(&self, cancel: &AtomicBool, retry: Option<usize>) {
        let mut summary=QueueSummary::default();
        let _pinned_file=match verify_mc(&self.inner.executable) {
            Ok(file)=>file,
            Err(_)=>{
                if retry.is_some(){summary.record(TurnOutcome::Unsigned);}
                self.finish_queue(self.state(),Some("随包的 mc.exe 丢失或校验不一致，请重新解压或安装完整软件。"),true,summary);
                return;
            }
        };
        if let Some(i)=retry {
            summary.record(if cancelled(cancel){TurnOutcome::Unsigned}else{self.sign_at(i,cancel)});
            // New uploads may have joined while this single retry was signing.
        }
        loop {
            let (i,path,key,p)={
                let mut s=self.state();
                if cancelled(cancel){self.finish_queue(s,None,true,summary);return;}
                s.trim_history(MAX_HISTORY);
                let Some(i)=s.jobs.iter().position(|j|j.view.phase==Phase::Queued) else {
                    // Check for work and relinquish ownership under the same
                    // lock appenders use. No queued job can be stranded here.
                    self.finish_queue(s,None,false,summary);
                    return;
                };
                let job=&s.jobs[i];
                (i,job.path.clone(),job.key.clone(),job.destination.as_ref().unwrap().clone())
            };
            let source_lock=stable_file(&path).and_then(|file|{
                let meta=FileIdentity::new(file.metadata()?)?;
                if self.state().jobs[i].original!=meta {
                    return Err(io::Error::new(io::ErrorKind::InvalidData,"changed"));
                }
                Ok(file)
            });
            let source_lock=match source_lock {
                Ok(file)=>file,
                Err(_)=>{
                    self.state().set(i,Phase::SourceChanged,Some("原文件有变动或无法读取。可重新拖入。"));
                    summary.record(TurnOutcome::Skipped);
                    continue;
                }
            };
            {
                let mut s=self.state();
                if cancelled(cancel){self.finish_queue(s,None,true,summary);return;}
                s.set(i,Phase::Uploading,None);
            }
            let mut last_tick=None;
            let result=self.run_mc(&p,&key,Some(&path),cancel,|progress|{
                let now=Instant::now();
                if progress.percent<100.0&&last_tick.is_some_and(|last|now.duration_since(last)<Duration::from_millis(76)){return;}
                last_tick=Some(now);
                let mut s=self.state();
                s.jobs[i].view.progress=Some(progress);
                s.tick();
            });
            drop(source_lock);
            let outcome=match result {
                Ok(_)=>{
                    self.state().set(i,Phase::Uploaded,None);
                    if cancelled(cancel){TurnOutcome::Unsigned}else{self.sign_at(i,cancel)}
                }
                Err(RunError::Cancelled)=>{
                    self.state().set(i,Phase::Uncertain,Some("上传已取消，远端结果未确认。"));
                    TurnOutcome::Unconfirmed
                }
                Err(_)=>{
                    self.state().set(i,Phase::Uncertain,Some("上传未能确认成功，请检查上传地址、Bucket 和写入权限。"));
                    TurnOutcome::Unconfirmed
                }
            };
            summary.record(outcome);
        }
    }
    fn sign_at(&self, i: usize, cancel: &AtomicBool)->TurnOutcome {
        let (key, p) = {
            let mut s = self.state();
            let j = &s.jobs[i];
            let result = (j.key.clone(), j.destination.as_ref().unwrap().clone());
            s.set(i, Phase::Signing, None);
            result
        };
        let result = self.run_mc(&p, &key, None, cancel, |_| {}).and_then(|stdout| {
            let link = signed_result(&stdout, &p, &key).ok_or(RunError::InvalidLink)?;
            let remaining = link.deadline.duration_since(SystemTime::now()).map_err(|_| RunError::Expired)?;
            let remaining = remaining.min(Duration::from_secs(DEFAULT_LINK_EXPIRY_SECONDS));
            if remaining.is_zero() { return Err(RunError::Expired); }
            Ok((link, Instant::now()+remaining))
        });
        match result {
            Ok((link, until))=>{
                self.commit_signed(i,link,until);
                TurnOutcome::Ready
            }
            Err(err)=>{
                self.state().set(i,Phase::Uploaded,Some(match err {
                    RunError::Cancelled => "已上传，签名取消。可只重试签名。",
                    RunError::InvalidLink => "已上传，但返回的签名地址、对象或有效时长不匹配。可重试签名。",
                    RunError::Expired => "已上传，但链接返回时已过期。可重试签名；后续批次建议用更长时长。",
                    _ => "已上传，但签名失败，请检查下载链接地址和读取权限。可重试签名。",
                }));
                TurnOutcome::Unsigned
            }
        }
    }
    fn commit_signed(&self, i: usize, link: SignedDownload, until: Instant) {
        let mut state = self.state();
        let id = state.jobs[i].view.id.clone();
        let completion = self.completed_link_hook.as_ref().and_then(|_| {
            let job = &state.jobs[i];
            let dest = job.destination.as_ref()?;
            Some(CompletedLink {
                id: id.clone(), filename: job.view.name.clone(), source_path: job.path.clone(),
                template_name: dest.profile.template_name.clone(),
                upload: dest.upload.origin().ascii_serialization(), download: dest.download.origin().ascii_serialization(),
                bucket: dest.profile.bucket.clone(),
                prefix: dest.profile.prefix.clone(), object_key: job.key.clone(), signed_url: link.url.clone(),
                signed_at: link.signed_at, expires_at: link.deadline,
            })
        });
        // Complete the job before the optional local history side effect; release the queue lock first.
        state.jobs[i].link = Some((link.url, until));
        state.recent_batch.push(id.clone());
        state.set(i, Phase::Complete, None);
        drop(state);
        if let (Some(hook), Some(record)) = (&self.completed_link_hook, completion) {
            if std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| hook(record))).unwrap_or(false) {
                let mut state=self.state();
                if let Some(job)=state.jobs.iter_mut().find(|job|job.view.id==id&&job.view.phase==Phase::Complete) {
                    job.view.archived=true;
                    state.tick();
                }
            }
        }
    }
    fn run_mc(&self, p: &Destination, key: &str, source: Option<&Path>, cancel: &AtomicBool,
        mut report: impl FnMut(Progress)) -> Result<Vec<u8>, RunError>
    {
        if cancelled(cancel) { return Err(RunError::Cancelled); }
        let scratch = Session::new(&self.inner.session_root).map_err(|_| RunError::Io)?;
        let sign = source.is_none();
        let mut args: Vec<OsString> = vec!["--config-dir".into(), scratch.0.as_os_str().into(), "--no-color".into(), "--disable-pager".into()];
        if let Some(path) = source {
            args.extend(["cp".into(), path.as_os_str().into(), format!("dlin/{}/{key}", p.profile.bucket).into()]);
        } else {
            args.extend(p.sign_args(key));
        }
        if cancelled(cancel) { return Err(RunError::Cancelled); }
        let env = child_env(scratch.0.as_path(), p.host_env(sign));
        let mut child = native::launch(&self.inner.executable, &args, &scratch.0, env).map_err(|_| RunError::Io)?;
        // The native process and its job remain local to this worker; a reader handles bounded stdout.
        let mut stdout = child.stdout.take().ok_or(RunError::Io)?;
        let (tx, rx) = std::sync::mpsc::sync_channel(2);
        let reader = thread::Builder::new().name("miniodroplink-mc-output".into()).spawn(move || {
            if sign {
                let mut data = Vec::new();
                let ok = (&mut stdout).take((MAX_OUTPUT + 1) as u64).read_to_end(&mut data).is_ok();
                let _ = tx.send(Output::Signing(if ok && data.len() <= MAX_OUTPUT { Some(data) } else { None }));
                // Drain without capturing remaining input to avoid a full pipe blocking mc exit.
                let _ = io::copy(&mut stdout, &mut io::sink());
            } else { read_progress(stdout, |p| { let _ = tx.try_send(Output::Uploading(p)); }); }
        }).map_err(|_| RunError::Io)?;
        let mut last = None;
        let mut done = None;
        while done.is_none() {
            if cancelled(cancel) {
                child.kill();
                break;
            }
            match rx.recv_timeout(Duration::from_millis(34)) {
                Ok(Output::Uploading(p)) => report(p),
                Ok(Output::Signing(data)) => last = data,
                Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => thread::sleep(Duration::from_millis(15)),
                Err(std::sync::mpsc::RecvTimeoutError::Timeout) => ()
            }
            done = child.try_exit().map_err(|_| RunError::Io)?;
        }
        let was_cancelled = cancelled(cancel);
        if was_cancelled { child.kill(); }
        // Close any descendants after the process exits, so a descendant cannot strand the pipe.
        child.kill();
        for event in rx.iter() {
            match event {
                Output::Uploading(p) if !was_cancelled => report(p),
                Output::Signing(data) => last = data,
                _ => {}
            }
        }
        let _ = reader.join();
        if was_cancelled { return Err(RunError::Cancelled); }
        if done != Some(0) { return Err(RunError::Io); }
        if sign { last.ok_or(RunError::InvalidLink) } else { Ok(Vec::new()) }
    }
}
fn cancelled(token: &AtomicBool) -> bool { token.load(Ordering::Acquire) }
enum RunError { Io, Cancelled, InvalidLink, Expired }
enum Output { Uploading(Progress), Signing(Option<Vec<u8>>) }

fn prepare_job(path: PathBuf, destination: Arc<Destination>) -> Result<Job, String> {
    if !path.is_absolute() || path.as_os_str().to_str().is_none() { return Err("需要有效的文件路径。".into()); }
    let name = path.file_name().and_then(|n| n.to_str()).ok_or_else(|| "不支持此文件名。".to_owned())?.to_owned();
    let key = destination.object_key(&name)?;
    let meta = fs::symlink_metadata(&path).map_err(|_| "不能访问文件。")?;
    if is_reparse(&meta) { return Err("不支持作为链接的文件。".into()); }
    let original = FileIdentity::new(meta).map_err(|_| "不能访问文件。")?;
    let view = JobView { id: Uuid::new_v4().simple().to_string(), name, phase: Phase::Queued,
        detail: None, progress: None, action: None, archived: false, dismissible: false };
    Ok(Job { view, original, path, destination: Some(destination), key, link: None })
}
fn is_reparse(meta: &Metadata) -> bool {
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        meta.file_attributes() & 0x400 != 0
    }
    #[cfg(not(windows))]
    { meta.file_type().is_symlink() }
}
fn stable_file(path: &Path) -> io::Result<File> {
    let mut options = OpenOptions::new();
    options.read(true);
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        options.share_mode(1).custom_flags(0x00200000); // share reads, forbid writes/deletes; do not follow final reparse point
    }
    let file = options.open(path)?;
    let m = file.metadata()?;
    if !m.is_file() || is_reparse(&m) {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, "invalid file"));
    }
    Ok(file)
}
fn verify_mc(path: &Path) -> io::Result<File> {
    if !path.is_absolute() || !path.file_name().is_some_and(|x| x.eq_ignore_ascii_case("mc.exe")) {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, "invalid binary"));
    }
    let mut file = stable_file(path)?;
    let mut hash = Sha256::new();
    if file.metadata()?.len() > 128 * 1024 * 1024 { return Err(io::Error::other("wrong binary size")); }
    let mut buf = [0; 64 * 1024];
    loop {
        let n = file.read(&mut buf)?;
        if n == 0 { break; }
        hash.update(&buf[..n]);
    }
    if format!("{:x}", hash.finalize()) != MC_SHA256 {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "wrong binary"));
    }
    Ok(file)
}
struct Session(PathBuf);
impl Session {
    fn new(root: &Path) -> io::Result<Self> {
        if !root.is_absolute() { return Err(io::Error::new(io::ErrorKind::InvalidInput, "invalid workspace")); }
        if let Some(parent) = root.parent() {
            fs::create_dir_all(parent)?;
            if is_reparse(&fs::symlink_metadata(parent)?) { return Err(io::Error::other("invalid workspace")); }
        }
        match native::private_dir(root) {
            Ok(()) => (),
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => (),
            Err(e) => return Err(e),
        }
        let m = fs::symlink_metadata(root)?;
        if !m.is_dir() || is_reparse(&m) { return Err(io::Error::other("invalid workspace")); }
        let p = root.join(Uuid::new_v4().simple().to_string());
        native::private_dir(&p)?;
        Ok(Self(p))
    }
}
impl Drop for Session { fn drop(&mut self) { let _ = fs::remove_dir_all(&self.0); } }
#[derive(Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all="camelCase")]
enum ConnectionStatus { Exists, Denied, Unreachable, Unknown }

#[derive(Serialize)]
pub struct ConnectionResult { status: ConnectionStatus }

fn connection_status(exit_ok:bool, data:&[u8])->ConnectionStatus {
    use ConnectionStatus::*;
    let mut rows=data.split(|b|*b==b'\n').filter(|row|!row.iter().all(u8::is_ascii_whitespace));
    let Some(row)=rows.next() else{return Unknown;};
    if rows.next().is_some(){return Unknown;}
    let Ok(json)=serde_json::from_slice::<serde_json::Value>(row) else{return Unknown;};
    match (exit_ok,json.get("status").and_then(|v|v.as_str())) {
        (true,Some("success"))=>return Exists,
        (false,Some("error"))=>{},
        _=>return Unknown,
    }
    let cause=&json["error"]["cause"];
    let code=cause["error"]["Code"].as_str().or_else(||cause["error"]["code"].as_str())
        .or_else(||cause["Code"].as_str()).unwrap_or_default();
    // The pinned S3 client synthesizes NoSuchBucket from a generic proxy 404.
    if code=="NoSuchBucket"{return Unknown;}
    if matches!(code,"AccessDenied"|"InvalidAccessKeyId"|"SignatureDoesNotMatch"|"InvalidToken"|"ExpiredToken"){return Denied;}
    let message=cause["message"].as_str().or_else(||cause["error"].as_str()).unwrap_or_default().to_ascii_lowercase();
    if matches!(message.as_str(),"access denied"|"access denied."|"permission denied"|"permission denied."){
        return Denied;
    }
    if ["no such host","connection refused","connection reset","i/o timeout","context deadline exceeded","x509:","tls handshake","network is unreachable"]
        .iter().any(|token|message.contains(token)){return Unreachable;}
    Unknown
}
#[test]
fn connection_status_only_reports_explicit_bucket_evidence(){
    use ConnectionStatus::*;
    assert_eq!(connection_status(true,br#"{"status":"success"}"#),Exists);
    assert_eq!(connection_status(false,br#"{"status":"success"}"#),Unknown);
    assert_eq!(connection_status(false,br#"{"status":"error","error":{"cause":{"error":{"Code":"NoSuchBucket"}}}}"#),Unknown);
    assert_eq!(connection_status(false,br#"{"status":"error","error":{"cause":{"error":{"Code":"NoSuchKey"}}}}"#),Unknown);
    assert_eq!(connection_status(false,br#"{"status":"error","error":{"cause":{"error":{"Code":"AccessDenied"}}}}"#),Denied);
    assert_eq!(connection_status(false,br#"{"status":"error","error":{"cause":{"message":"dial tcp: i/o timeout"}}}"#),Unreachable);
    assert_eq!(connection_status(false,br#"{"status":"error","error":{"message":"unable to stat dlin/bucket"}}"#),Unknown);
    assert_eq!(connection_status(false,br#"{"status":"error","error":{"cause":{"message":"Bucket `fixture-bucket` does not exist."}}}"#),Unknown);
}

fn child_env(scratch: &Path, host: (OsString, OsString)) -> Vec<(OsString, OsString)> {
    let mut e: Vec<_> = ["SystemRoot", "WINDIR", "SystemDrive", "ProgramData", "USERPROFILE", "LOCALAPPDATA", "APPDATA"]
        .into_iter().filter_map(|k| std::env::var_os(k).map(|v| (k.into(), v))).collect();
    e.extend([
        ("TEMP".into(), scratch.as_os_str().into()), ("TMP".into(), scratch.as_os_str().into()),
        ("MC_UPDATE".into(), "off".into()), ("MINIO_UPDATE".into(), "off".into()),
        ("NO_PROXY".into(), "*".into()), host,
    ]);
    e
}
fn percent_decode(s: &str) -> Option<String> {
    let mut out = Vec::with_capacity(s.len());
    let mut raw = s.as_bytes().iter().copied();
    while let Some(c) = raw.next() {
        if c == b'%' {
            let a = (raw.next()? as char).to_digit(16)? as u8;
            let b = (raw.next()? as char).to_digit(16)? as u8;
            out.push((a << 4) | b);
        } else { out.push(c); }
    }
    String::from_utf8(out).ok()
}
struct SignedDownload { url: String, signed_at: SystemTime, deadline: SystemTime }

/// Read the standard UTC signing timestamp. Never rewrite the returned URL or infer bucket policy.
fn amz_time(date: &str) -> Option<SystemTime> {
    if date.len() != 16 || !date.is_ascii() || &date[8..9] != "T" || &date[15..16] != "Z" ||
        !date.as_bytes()[..8].iter().chain(&date.as_bytes()[9..15]).all(u8::is_ascii_digit)
    { return None; }
    let y: u64 = date[..4].parse().ok()?;
    let m: usize = date[4..6].parse().ok()?;
    let d: u64 = date[6..8].parse().ok()?;
    let h: u64 = date[9..11].parse().ok()?;
    let minute: u64 = date[11..13].parse().ok()?;
    let second: u64 = date[13..15].parse().ok()?;
    let leap = |y: u64| y % 4 == 0 && (y % 100 != 0 || y % 400 == 0);
    let mut months = [31u64,28,31,30,31,30,31,31,30,31,30,31];
    if leap(y) { months[1] = 29; }
    if y < 1970 || !(1..=12).contains(&m) || !(1..=months[m-1]).contains(&d) ||
        h > 23 || minute > 59 || second > 59 { return None; }
    let before_leaps = |n: u64| n/4-n/100+n/400;
    let days = (y-1970)*365 + before_leaps(y-1)-before_leaps(1969)
        + months[..m-1].iter().sum::<u64>() + d-1;
    std::time::UNIX_EPOCH.checked_add(Duration::from_secs(days*86_400+h*3_600+minute*60+second))
}

fn valid_link(raw: &str, p: &Destination, key: &str) -> Option<(SystemTime,SystemTime)> {
    if raw.len() > 16_000 || raw.chars().any(|c| c.is_control() || c.is_whitespace()) || raw.contains('\\') { return None; }
    let u = Url::parse(raw).ok()?;
    let exact_path = format!("/{}/{key}", p.profile.bucket);
    let raw_authority = raw.split_once("://").map(|(_, s)| s.split('/').next().unwrap_or(""));
    // An explicitly configured HTTP address is allowed, but a signing
    // response cannot downgrade HTTPS (or switch host/port/scheme at all).
    if u.origin() != p.download.origin() || !u.username().is_empty() || u.password().is_some() || u.fragment().is_some()
        || raw_authority.is_some_and(|s| s.contains('@'))
        || percent_decode(u.path()).as_deref() != Some(exact_path.as_str())
    { return None; }
    let mut q = std::collections::HashMap::new();
    for pair in u.query()?.split('&') {
        let (k, v) = pair.split_once('=')?;
        let k = percent_decode(k)?;
        let v = percent_decode(v)?;
        if k.is_empty() || v.chars().any(char::is_control) || q.insert(k, v).is_some() { return None; }
    }
    let field = |k: &str| q.get(k).map(String::as_str).unwrap_or("");
    let signature = field("X-Amz-Signature");
    let seconds = DEFAULT_LINK_EXPIRY_SECONDS;
    if field("X-Amz-Algorithm") != "AWS4-HMAC-SHA256" || field("X-Amz-Expires") != seconds.to_string()
        || signature.len() != 64 || !signature.bytes().all(|x| x.is_ascii_hexdigit())
        || field("X-Amz-Credential").is_empty()
        || !field("X-Amz-SignedHeaders").split(';').any(|header| header == "host")
    { return None; }
    let signed_at=amz_time(field("X-Amz-Date"))?;
    Some((signed_at,signed_at.checked_add(Duration::from_secs(seconds))?))
}

fn signed_result(stdout: &[u8], p: &Destination, key: &str) -> Option<SignedDownload> {
    #[derive(Deserialize)]
    struct LinkRecord { status: Option<String>, share: Option<String> }
    let parser = serde_json::Deserializer::from_slice(stdout).into_iter::<LinkRecord>();
    let mut result = None;
    for item in parser {
        let row = item.ok()?;
        if row.status.as_deref() != Some("success") { continue; }
        let Some(link) = row.share else { continue; };
        let (signed_at,deadline) = valid_link(&link, p, key)?;
        if result.replace(SignedDownload { url: link, signed_at, deadline }).is_some() { return None; }
    }
    result
}

fn read_progress(mut stream: impl Read, mut callback: impl FnMut(Progress)) {
    let mut line = Vec::with_capacity(256);
    let mut bytes = [0u8; 4096];
    let mut overflow = false;
    loop {
        let count = match stream.read(&mut bytes) {
            Ok(0) => break,
            Ok(n) => n,
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(_) => return,
        };
        for &b in &bytes[..count] {
            if b == b'\r' || b == b'\n' {
                if !overflow {
                    if let Some(p) = parse_progress(&line) { callback(p); }
                }
                line.clear();
                overflow = false;
            } else if line.len() < MAX_FRAME { line.push(b); } else { overflow = true; }
        }
    }
    if !overflow { if let Some(p) = parse_progress(&line) { callback(p); } }
}
fn parse_progress(line: &[u8]) -> Option<Progress> {
    static ANSI: OnceLock<Regex> = OnceLock::new();
    static FRAME: OnceLock<Regex> = OnceLock::new();
    if line.is_empty() || line.len() > MAX_FRAME { return None; }
    let line = std::str::from_utf8(line).ok()?;
    let line = ANSI.get_or_init(|| Regex::new(r"\x1B\[[0-?]*[ -/]*[@-~]").unwrap()).replace_all(line, "");
    let get_re = || Regex::new(concat!(
        r"(?P<counters>(?P<done>[0-9]+(?:\.[0-9]+)?)\s*(?P<du>[KMGTPE]i?B|B)\s*/\s*",
        r"(?P<total>[0-9]+(?:\.[0-9]+)?)\s*(?P<tu>[KMGTPE]i?B|B))\s*",
        r"(?:\[[=> \-]*\]\s*)?(?:(?P<pct>[0-9]+(?:\.[0-9]+)?)%\s*)?",
        r"(?:(?P<speed>[0-9]+(?:\.[0-9]+)?\s*(?:[KMGTPE]i?B|B)/s)\s*)?",
        r"(?P<eta>(?:[0-9]+(?:\.[0-9]+)?(?:ns|µs|us|ms|s|m|h|d))+)?\s*$"
    )).unwrap();
    let c = FRAME.get_or_init(get_re).captures(&line)?;
    let field = |name| c.name(name).map(|m| m.as_str()).unwrap_or("");
    let bytes = |n: &str, u: &str| -> Option<f64> {
        let n: f64 = n.parse().ok()?;
        let multiplier: f64 = if u.contains('i') { 1024.0 } else { 1000.0 };
        let pow = if u == "B" { 0 } else { ("KMGTPE".find(u.as_bytes()[0] as char)? + 1) as i32 };
        let result = n * multiplier.powi(pow);
        result.is_finite().then_some(result)
    };
    let approximate = field("pct").is_empty();
    let percent = if approximate {
        let all = bytes(field("total"), field("tu"))?;
        if all <= 0.0 { return None; }
        (100.0 * (bytes(field("done"), field("du"))? / all)).min(100.0)
    } else {
        let parsed: f64 = field("pct").parse().ok()?;
        if !(0.0..=100.0).contains(&parsed) { return None; }
        parsed
    };
    Some(Progress { percent, approximate, counters: field("counters").to_owned(),
        speed: field("speed").to_owned(), eta: if percent >= 100.0 { String::new() } else { field("eta").to_owned() } })
}

#[cfg(windows)]
mod native {
    use super::*;
    use std::{
        ffi::{c_void, OsStr},
        mem::{size_of, MaybeUninit},
        os::windows::{
            ffi::OsStrExt,
            io::{AsRawHandle, FromRawHandle},
        },
        ptr::{null, null_mut},
    };
    use windows_sys::Win32::{
        Foundation::{CloseHandle, LocalFree, SetHandleInformation, HANDLE, HANDLE_FLAG_INHERIT, WAIT_OBJECT_0, WAIT_TIMEOUT},
        Security::{Authorization::ConvertStringSecurityDescriptorToSecurityDescriptorW, SECURITY_ATTRIBUTES},
        Storage::FileSystem::CreateDirectoryW,
        System::{
            JobObjects::{
                CreateJobObjectW, JobObjectExtendedLimitInformation, SetInformationJobObject,
                TerminateJobObject, JOBOBJECT_EXTENDED_LIMIT_INFORMATION, JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
            },
            Pipes::CreatePipe,
            Threading::{
                CreateProcessW, DeleteProcThreadAttributeList, GetExitCodeProcess,
                InitializeProcThreadAttributeList, UpdateProcThreadAttribute, WaitForSingleObject,
                CREATE_NO_WINDOW, CREATE_UNICODE_ENVIRONMENT, EXTENDED_STARTUPINFO_PRESENT,
                LPPROC_THREAD_ATTRIBUTE_LIST, PROCESS_INFORMATION, STARTF_USESTDHANDLES, STARTUPINFOEXW,
            },
        },
    };
    // Documented UpdateProcThreadAttribute identifiers (PROC_THREAD_ATTRIBUTE_INPUT flag set).
    const HANDLE_LIST: usize = 0x0002_0002;
    const JOB_LIST: usize = 0x0002_000d;

    fn check(v: i32) -> io::Result<()> {
        if v == 0 { Err(io::Error::last_os_error()) } else { Ok(()) }
    }
    struct Handle(HANDLE);
    impl Handle {
        fn checked(raw: HANDLE) -> io::Result<Self> {
            if raw.is_null() || raw as isize == -1 { Err(io::Error::last_os_error()) } else { Ok(Self(raw)) }
        }
    }
    impl Drop for Handle {
        fn drop(&mut self) { unsafe { CloseHandle(self.0); } }
    }
    fn wide(s: &OsStr) -> io::Result<Vec<u16>> {
        let mut b: Vec<_> = s.encode_wide().collect();
        if b.contains(&0) { return Err(io::Error::new(io::ErrorKind::InvalidInput, "interior null")); }
        b.push(0);
        Ok(b)
    }
    fn qword(s: &OsStr, dst: &mut Vec<u16>) -> io::Result<()> {
        let mut count = 0;
        dst.push(b'"' as u16);
        for u in s.encode_wide() {
            match u {
                0 => return Err(io::Error::new(io::ErrorKind::InvalidInput, "interior null")),
                92 => count += 1,
                34 => { dst.extend(std::iter::repeat(92).take(2*count+1)); dst.push(u); count = 0; }
                _ => { dst.extend(std::iter::repeat(92).take(count)); dst.push(u); count = 0; }
            }
        }
        dst.extend(std::iter::repeat(92).take(count*2));
        dst.push(b'"' as u16);
        Ok(())
    }
    struct Environment(Vec<u16>);
    impl Drop for Environment {
        fn drop(&mut self) {
            for w in &mut self.0 { unsafe { std::ptr::write_volatile(w, 0); } }
        }
    }
    impl Environment {
        fn new(mut vars: Vec<(OsString, OsString)>) -> io::Result<Self> {
            vars.sort_by_key(|(k, _)| k.to_string_lossy().to_ascii_uppercase());
            let mut b = Self(Vec::new());
            for (key, value) in vars {
                let key = wide(&key)?;
                let mut data = Environment(wide(&value)?);
                b.0.extend_from_slice(&key[..key.len()-1]);
                b.0.push(b'=' as u16);
                b.0.extend_from_slice(&data.0);
                // The copies used to pass the child environment are wiped on drop.
                let mut encoding = value.into_encoded_bytes();
                for x in &mut encoding { unsafe { std::ptr::write_volatile(x, 0); } }
                data.0.fill(0);
            }
            if b.0.is_empty() { b.0.push(0); }
            b.0.push(0);
            Ok(b)
        }
    }
    struct AttributeList {
        _memory: Vec<usize>,
        ptr: LPPROC_THREAD_ATTRIBUTE_LIST,
    }
    impl AttributeList {
        fn new(count: u32) -> io::Result<Self> {
            let mut bytes: usize = 0;
            unsafe { InitializeProcThreadAttributeList(null_mut(), count, 0, &mut bytes); }
            if bytes == 0 { return Err(io::Error::last_os_error()); }
            let mut memory = vec![0usize; bytes.div_ceil(size_of::<usize>())];
            let ptr = memory.as_mut_ptr().cast();
            unsafe { check(InitializeProcThreadAttributeList(ptr, count, 0, &mut bytes))?; }
            Ok(Self { _memory: memory, ptr })
        }
        fn set(&self, attr: usize, buffer: &[HANDLE]) -> io::Result<()> {
            unsafe {
                check(UpdateProcThreadAttribute(self.ptr, 0, attr, buffer.as_ptr().cast::<c_void>(),
                    std::mem::size_of_val(buffer), null_mut(), null_mut()))
            }
        }
    }
    impl Drop for AttributeList {
        fn drop(&mut self) { unsafe { DeleteProcThreadAttributeList(self.ptr); } }
    }
    pub(super) struct Child {
        process: Handle,
        job: Handle,
        pub(super) stdout: Option<File>,
    }
    impl Child {
        pub(super) fn try_exit(&mut self) -> io::Result<Option<u32>> {
            match unsafe { WaitForSingleObject(self.process.0, 0) } {
                WAIT_TIMEOUT => Ok(None),
                WAIT_OBJECT_0 => {
                    let mut n = 0;
                    unsafe { check(GetExitCodeProcess(self.process.0, &mut n))?; }
                    Ok(Some(n))
                }
                _ => Err(io::Error::last_os_error()),
            }
        }
        pub(super) fn kill(&mut self) {
            unsafe { TerminateJobObject(self.job.0, 1); }
        }
    }
    impl Drop for Child {
        fn drop(&mut self) { self.kill(); }
    }
    pub(super) fn launch(
        executable: &Path, args: &[OsString], root: &Path, env: Vec<(OsString, OsString)>,
    ) -> io::Result<Child> {
        let job = Handle::checked(unsafe { CreateJobObjectW(null(), null()) })?;
        let mut limits: JOBOBJECT_EXTENDED_LIMIT_INFORMATION = unsafe { MaybeUninit::zeroed().assume_init() };
        limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        unsafe {
            check(SetInformationJobObject(job.0, JobObjectExtendedLimitInformation,
                (&limits as *const JOBOBJECT_EXTENDED_LIMIT_INFORMATION).cast(), size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>() as u32))?;
        }
        let mut pr = null_mut();
        let mut pw = null_mut();
        let sa = SECURITY_ATTRIBUTES { nLength: size_of::<SECURITY_ATTRIBUTES>() as u32,
            lpSecurityDescriptor: null_mut(), bInheritHandle: 1 };
        unsafe { check(CreatePipe(&mut pr, &mut pw, &sa, 0))?; }
        let stdout = unsafe { File::from_raw_handle(pr) };
        let writer = Handle(pw);
        let stdin = File::open("NUL")?;
        let stderr = OpenOptions::new().write(true).open("NUL")?;
        unsafe {
            check(SetHandleInformation(pr, HANDLE_FLAG_INHERIT, 0))?;
            check(SetHandleInformation(stdin.as_raw_handle(), HANDLE_FLAG_INHERIT, HANDLE_FLAG_INHERIT))?;
            check(SetHandleInformation(stderr.as_raw_handle(), HANDLE_FLAG_INHERIT, HANDLE_FLAG_INHERIT))?;
        }
        let handles = [stdin.as_raw_handle(), pw, stderr.as_raw_handle()];
        let jobs = [job.0];
        let attrs = AttributeList::new(2)?;
        attrs.set(HANDLE_LIST, &handles)?;
        attrs.set(JOB_LIST, &jobs)?;
        let mut info: STARTUPINFOEXW = unsafe { MaybeUninit::zeroed().assume_init() };
        info.StartupInfo.cb = size_of::<STARTUPINFOEXW>() as u32;
        info.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
        info.StartupInfo.hStdInput = stdin.as_raw_handle();
        info.StartupInfo.hStdOutput = pw;
        info.StartupInfo.hStdError = stderr.as_raw_handle();
        info.lpAttributeList = attrs.ptr;
        let mut result: PROCESS_INFORMATION = unsafe { MaybeUninit::zeroed().assume_init() };
        let exe = wide(executable.as_os_str())?;
        let cwd = wide(root.as_os_str())?;
        let mut cmd = Vec::new();
        qword(executable.as_os_str(), &mut cmd)?;
        for arg in args { cmd.push(b' ' as u16); qword(arg, &mut cmd)?; }
        if cmd.len() >= 32767 { return Err(io::Error::new(io::ErrorKind::InvalidInput, "command too long")); }
        cmd.push(0);
        let block = Environment::new(env)?;
        unsafe {
            // The kernel receives the exact inherited handles and the kill-on-close job as
            // launch attributes. We never start an unconfined child if this fails.
            check(CreateProcessW(exe.as_ptr(), cmd.as_mut_ptr(), null(), null(), 1,
                CREATE_NO_WINDOW | CREATE_UNICODE_ENVIRONMENT | EXTENDED_STARTUPINFO_PRESENT,
                block.0.as_ptr().cast(), cwd.as_ptr(), &info.StartupInfo, &mut result))?;
        }
        let thread_handle = Handle(result.hThread);
        let process = Handle(result.hProcess);
        drop(thread_handle);
        drop(writer);
        Ok(Child { process, job, stdout: Some(stdout) })
    }
    pub(super) fn private_dir(path: &Path) -> io::Result<()> {
        let sddl = wide(OsStr::new("D:P(A;OICI;FA;;;OW)"))?;
        let mut descriptor = null_mut();
        // The owner-only DACL is protected against permissions inherited from a parent.
        unsafe {
            check(ConvertStringSecurityDescriptorToSecurityDescriptorW(sddl.as_ptr(), 1, &mut descriptor, null_mut()))?;
        }
        struct Descriptor(*mut c_void);
        impl Drop for Descriptor { fn drop(&mut self) { unsafe { LocalFree(self.0); } } }
        let _descriptor = Descriptor(descriptor);
        let sa = SECURITY_ATTRIBUTES { nLength: size_of::<SECURITY_ATTRIBUTES>() as u32,
            lpSecurityDescriptor: descriptor, bInheritHandle: 0 };
        let p = wide(path.as_os_str())?;
        unsafe { check(CreateDirectoryW(p.as_ptr(), &sa)) }
    }
    #[cfg(test)]
    mod tests {
        use super::*;
        #[test]
        fn native_redirect_and_job_smoke() {
            // This is a synthetic fixture via the Win32 gateway, not a bypass of the packaged
            // mc checksum. The public worker does not expose arbitrary executable launches.
            let root = std::env::temp_dir();
            let exe = PathBuf::from(std::env::var_os("SystemRoot").unwrap()).join("System32").join("whoami.exe");
            let env = child_env(&root, ("MDL_TEST_FIXTURE".into(), "only".into()));
            let mut p = launch(&exe, &[], &root, env).expect("native job + handle inheritance");
            let mut stdout = p.stdout.take().unwrap();
            let mut count = Vec::new();
            stdout.read_to_end(&mut count).unwrap();
            let deadline = Instant::now() + Duration::from_secs(4);
            while p.try_exit().unwrap().is_none() {
                assert!(Instant::now() < deadline); thread::sleep(Duration::from_millis(20));
            }
            assert_eq!(p.try_exit().unwrap(), Some(0));
            assert!(!count.is_empty());
        }
    }
}
#[cfg(not(windows))]
mod native {
    use super::*;
    pub(super) fn private_dir(path: &Path) -> io::Result<()> { fs::create_dir(path) }
    pub(super) struct Child { pub(super) stdout: Option<File> }
    impl Child {
        pub(super) fn try_exit(&mut self) -> io::Result<Option<u32>> { unsupported() }
        pub(super) fn kill(&mut self) {}
    }
    fn unsupported<T>() -> io::Result<T> { Err(io::Error::new(io::ErrorKind::Unsupported, "Windows only")) }
    pub(super) fn launch(_: &Path, _: &[OsString], _: &Path, _: Vec<(OsString, OsString)>) -> io::Result<Child> { unsupported() }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn tray_transfer_counts_ignore_signing_and_terminal_phases(){
        use Phase::*;
        assert_eq!(transfer_counts([Uploading,Queued,Queued,Signing,Complete]),(1,2));
        assert_eq!(transfer_counts([Signing,Queued,Uncertain]),(0,1));
        assert_eq!(transfer_counts([Signing,Uploaded,Complete,Uncertain,SourceChanged,Skipped]),(0,0));
    }
    fn p() -> Profile {
        Profile { upload: "https://internal.invalid:9000".into(), download: "https://downloads.invalid:9443".into(),
            access: "fixture".into(), secret: "synthetic+#@ /%".into(), bucket: "footage-v1".into(), prefix: "南区/影像".into(), expiry: None, template_name: None }
    }
    #[test]
    fn bucket_reads_report_only_summaries_from_exact_vendored_shapes() {
        let target="dlout/test-bucket";
        let anonymous=br#"{"operation":"get-json","status":"success","bucket":"dlout/test-bucket","permission":"custom","anonymous":{"Version":"2012-10-17","Statement":[{"Condition":{"StringLike":{"aws:example":"fixture-raw-policy-only"}}}]}}"#;
        let lifecycle=br#"{"status":"success","target":"dlout/test-bucket","config":{"Rules":[{"Status":"Enabled","Filter":{"Prefix":"private-fixture-filter/"},"Expiration":{"Days":3}},{"Status":"Disabled","Expiration":{"Days":1}},{"Status":"Enabled","Transition":{"Days":4}},{"Status":"Enabled","NoncurrentVersionExpiration":{"NoncurrentDays":1}}]}}"#;
        let data=BucketEvidence { anonymous:anonymous_summary(anonymous,target),lifecycle:lifecycle_summary(lifecycle,target) };
        let q=serde_json::to_value(data).unwrap();
        assert_eq!(q["anonymous"]["reportedPermission"],"custom");
        assert_eq!(q["anonymous"]["statements"],1);
        assert_eq!(q["lifecycle"]["rules"],4);
        assert_eq!(q["lifecycle"]["enabledExpirationRules"],2);
        assert!(!q.to_string().contains("fixture-raw-policy-only"));
        assert!(!q.to_string().contains("private-fixture-filter"));
        assert!(anonymous_summary(anonymous,"dlout/other-bucket").is_none());
        assert!(anonymous_summary(br#"{"status":"error","operation":"get-json","bucket":"dlout/test-bucket"}"#,target).is_none());
        assert!(lifecycle_summary(lifecycle,"dlout/other-bucket").is_none());
        assert!(lifecycle_summary(br#"{"status":"error","target":"dlout/test-bucket"}"#,target).is_none());
        assert_eq!(BucketRead::Anonymous.args(), &["anonymous","get-json"]);
        assert_eq!(BucketRead::Lifecycle.args(), &["ilm","rule","ls"]);
    }

    #[test]
    fn endpoint_and_profile_boundaries() {
        assert!(validate_profile(p()).is_ok());
        assert!(endpoint("https://user@downloads.invalid:9443",true).is_err());
        assert!(endpoint("https://downloads.invalid/d/..",true).is_err());
        assert!(endpoint("https://downloads.invalid:9443/?source=other",true).is_err());
        assert!(endpoint("https://downloads.invalid\\@evil.invalid",true).is_err());
        assert!(endpoint("http://downloads.invalid",true).is_ok());
        assert!(endpoint("ftp://downloads.invalid",true).is_err());
        assert!(endpoint("http://downloads.invalid/s3",true).is_err());
        assert!(endpoint("http://anonymous@downloads.invalid",true).is_err());
        assert!(endpoint("http://internal.invalid:9000",false).is_ok());
        let d = Destination::validate(p()).unwrap_or_else(|_| panic!("valid fixture"));
        assert!(d.object_key("greenhouse-001.jpg").unwrap().starts_with("南区/影像/"));
        let (key, raw_env) = d.host_env(true);
        assert_eq!(key, "MC_HOST_dlout");
        assert_eq!(raw_env, "https://fixture:synthetic+#@ /%@downloads.invalid:9443");
    }
    #[test]
    fn legacy_expiry_is_readable_but_new_shares_always_omit_the_flag() {
        for blank in [None, Some(""), Some("  ")] {
            assert_eq!(normalize_expiry(blank), Ok(None));
            let d = Destination::validate(p()).unwrap_or_else(|_|panic!("default template"));
            assert_eq!(d.sign_args("key"), ["--json","share","download","dlout/footage-v1/key"]);
        }
        for (value, normal) in [("1s","1s"),(" 1D2h03m04S ","1d2h3m4s"),
            ("604800s","7d"),("168h","7d"),("24h","1d")] {
            assert_eq!(normalize_expiry(Some(value)), Ok(Some(normal.to_owned())));
            let mut profile=p();
            profile.expiry=Some(value.into());
            let d=Destination::validate(profile).unwrap_or_else(|_|panic!("valid duration"));
            assert_eq!(d.sign_args("key"), ["--json","share","download","dlout/footage-v1/key"]);
            // A retry calls the same destination snapshot; arguments remain untouched.
            assert_eq!(d.sign_args("key"),d.sign_args("key"));
        }
        for invalid in ["0s","604801s","8d","168h1s","-1m","1.5h","1h30","1m1h",
            "1h2h","1h 2m","30","1h --insecure","9999999999999999999999999999999d","∞"] {
            assert!(normalize_expiry(Some(invalid)).is_err(),"{invalid}");
        }
        assert!(amz_time("20260229T000000Z").is_none());
        assert!(amz_time("20240229T000000Z").is_some());
        assert!(amz_time("20241201T246000Z").is_none());
        assert_eq!(amz_time("19700101T000000Z"),Some(std::time::UNIX_EPOCH));
    }
    #[test]
    fn signing_does_not_rewrite_or_accept_wrong_object() {
        let d = Destination::validate(p()).unwrap_or_else(|_| panic!("valid fixture"));
        let sig = "a".repeat(64);
        let q = format!("X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Expires=604800&X-Amz-Date=20261219T090000Z&X-Amz-SignedHeaders=host&X-Amz-Credential=fixture%2Fs3&X-Amz-Signature={sig}");
        let key = "南区/影像/uuid/相册 1.jpg";
        let good = format!("https://downloads.invalid:9443/footage-v1/%E5%8D%97%E5%8C%BA/%E5%BD%B1%E5%83%8F/uuid/%E7%9B%B8%E5%86%8C%201.jpg?{q}");
        assert!(valid_link(&good, &d, key).is_some());
        assert!(valid_link(&good, &d, "wrong.jpg").is_none());
        assert!(valid_link(&good.replace("downloads.invalid","relay.invalid"), &d, key).is_none());
        assert!(valid_link(&good.replace(":9443",":443"), &d, key).is_none());
        assert!(valid_link(&format!("{good}&X-Amz-Expires=604800"), &d, key).is_none());
        assert!(valid_link(&format!("{good}#wrong"), &d, key).is_none());
        let object = serde_json::json!({"status":"success","share":good}).to_string();
        assert_eq!(signed_result(object.as_bytes(), &d, key).map(|x|x.url), Some(good.clone()));

        let mut clear_profile=p();
        clear_profile.download="http://downloads.invalid:9443".into();
        let clear=Destination::validate(clear_profile).unwrap_or_else(|_|panic!("explicit HTTP"));
        assert!(clear.host_env(true).1.to_string_lossy().starts_with("http://"));
        assert!(clear.host_env(false).1.to_string_lossy().starts_with("https://"));
        let clear_link=good.replacen("https://","http://",1);
        let clear_object=serde_json::json!({"status":"success","share":clear_link}).to_string();
        assert_eq!(signed_result(clear_object.as_bytes(), &clear, key).map(|x|x.url),Some(clear_link.clone()));
        assert!(signed_result(clear_object.as_bytes(), &d, key).is_none());
        assert!(signed_result(object.as_bytes(), &clear, key).is_none());
        assert!(valid_link(&clear_link.replace(":9443",":80"), &clear, key).is_none());
        assert!(valid_link(&clear_link.replace("downloads.invalid","relay.invalid"), &clear, key).is_none());

        let mut custom=p();
        custom.expiry=Some("30m".into());
        let custom=Destination::validate(custom).unwrap_or_else(|_|panic!("validated custom"));
        assert!(valid_link(&good, &custom, key).is_some());
        let custom_link=good.replace("X-Amz-Expires=604800","X-Amz-Expires=1800");
        assert!(valid_link(&custom_link, &custom, key).is_none());
        assert!(valid_link(&custom_link, &d, key).is_none());
        assert!(signed_result(format!("{object}\n{object}").as_bytes(), &d, key).is_none());
    }
    #[test]
    fn completion_uses_queued_template_snapshot_and_records_only_verified_result() {
        let records=Arc::new(Mutex::new(Vec::<CompletedLink>::new()));
        let received=records.clone();
        let engine=Engine::new(PathBuf::new(),PathBuf::new()).with_completed_link_hook(move |record| {
            received.lock().unwrap().push(record);
            true
        });
        let mut source=p();
        source.expiry=Some("2h".into());
        source.template_name=Some("按批次冻结".into());
        let frozen=Arc::new(Destination::validate(source.clone()).unwrap_or_else(|_|panic!("valid fixture")));
        let key=frozen.object_key("现场.jpg").unwrap();
        let original_path=PathBuf::from(r"C:\成品 Private\现场.jpg");
        engine.state().jobs.push(Job {
            view:JobView { id:"prior-job".into(),name:"现场.jpg".into(),phase:Phase::Uploaded,detail:None,progress:None,action:None,archived: false, dismissible: false },
            original:FileIdentity { size:0,modified:SystemTime::now() },path:original_path.clone(),destination:Some(frozen),
            key:key.clone(),link:None,
        });
        assert!(records.lock().unwrap().is_empty());
        source.template_name=Some("不是这次的模板".into());
        source.expiry=Some("1s".into());
        let current=Destination::validate(source).unwrap_or_else(|_|panic!("valid replacement"));
        assert_eq!(current.sign_args(&key), ["--json", "share", "download", &format!("dlout/footage-v1/{key}")]);
        assert_eq!(engine.state().jobs[0].destination.as_ref().unwrap().sign_args(&key), current.sign_args(&key));
        let signed_at=SystemTime::now();
        let deadline=signed_at+Duration::from_secs(7200);
        let url="https://downloads.invalid/fixture-only-secret-URL".to_owned();
        engine.commit_signed(0,SignedDownload { url:url.clone(),signed_at,deadline },Instant::now()+Duration::from_secs(120));
        assert_eq!(engine.link_text("prior-job"),Ok(url.clone()));
        assert!(engine.snapshot().jobs[0].archived);
        let r=records.lock().unwrap();
        assert_eq!(r.len(),1);
        assert_eq!(r[0].id,"prior-job");
        assert_eq!(r[0].template_name.as_deref(),Some("按批次冻结"));
        assert_eq!(r[0].filename,"现场.jpg");
        assert_eq!(r[0].source_path,original_path);
        assert_eq!(r[0].object_key,key);
        assert_eq!(r[0].bucket,"footage-v1");
        assert_eq!(r[0].upload,"https://internal.invalid:9000");
        assert_eq!(r[0].download,"https://downloads.invalid:9443");
        assert_eq!(r[0].signed_at,signed_at);
        assert_eq!(r[0].expires_at,deadline);
        assert_eq!(r[0].signed_url,url);
        let snapshot=serde_json::to_string(&engine.snapshot()).unwrap();
        assert!(!snapshot.contains("fixture-only-secret-URL")&&!snapshot.contains("成品 Private")&&!snapshot.contains("sourcePath"));
        let no_storage=Engine::new(PathBuf::new(),PathBuf::new()).with_completed_link_hook(|_|false);
        no_storage.state().jobs.push(Job {
            view:JobView { id:"new-job".into(),name:"源文件.jpg".into(),phase:Phase::Uploaded,detail:None,progress:None,action:None,archived: false, dismissible: false },
            original:FileIdentity { size:0,modified:SystemTime::now() },path:PathBuf::new(),
            destination:Some(Arc::new(current)), key,link:None,
        });
        no_storage.commit_signed(0,SignedDownload { url:url.clone(),signed_at,deadline },Instant::now()+Duration::from_secs(120));
        assert!(!no_storage.snapshot().jobs[0].archived);
        assert_eq!(no_storage.link_text("new-job"),Ok(url));
    }

    #[test]
    fn separate_submissions_append_and_cancellation_does_not_move_the_active_index() {
        let root=std::env::temp_dir().join(format!("mdl-queue-test-{}",Uuid::new_v4().simple()));
        fs::create_dir(&root).unwrap();
        struct Cleanup(PathBuf);
        impl Drop for Cleanup {fn drop(&mut self){let _=fs::remove_dir_all(&self.0);}}
        let _cleanup=Cleanup(root.clone());
        let one=root.join("first.txt");let two=root.join("second.txt");
        fs::write(&one,b"first").unwrap();fs::write(&two,b"second").unwrap();
        let (tx,rx)=std::sync::mpsc::channel();
        let engine=Engine::new(root.join("mc.exe"),root.join("sessions"));
        let observe=engine.clone();
        let e=engine.with_queue_finished_hook(move|summary|{
            // Reenter the state to catch any callback held under the mutex.
            assert!(!observe.is_running());
            tx.send(summary).unwrap();
        });
        let lock=Arc::new(AtomicBool::new(false));
        e.state().run=Some(lock.clone()); // deterministic stand-in for the sole worker
        assert_eq!(e.enqueue(vec![one],p()),Ok(1));
        e.state().set(0,Phase::Uploading,None);
        assert!(e.enqueue(vec![two.clone(),root.join("not-present.txt")],p()).is_err());
        assert_eq!(e.state().jobs.len(),1);
        let mut other=p();
        other.bucket="other-fixture".into();other.template_name=Some("另一个模板".into());
        assert_eq!(e.enqueue(vec![two.clone()],other),Ok(1));
        {
            let s=e.state();
            assert!(Arc::ptr_eq(s.run.as_ref().unwrap(),&lock));
            assert!(s.jobs[0].view.phase==Phase::Uploading&&s.jobs[1].view.phase==Phase::Queued);
            assert_eq!(s.jobs[0].destination.as_ref().unwrap().profile.bucket,"footage-v1");
            assert_eq!(s.jobs[1].destination.as_ref().unwrap().profile.bucket,"other-fixture");
        }
        let too_many=(0..MAX_PENDING).map(|_|two.clone()).collect();
        let err=e.enqueue(too_many,p()).unwrap_err();
        assert!(err.contains("只剩 249 个空位"));
        assert_eq!(e.state().jobs.len(),2);
        e.stop();
        assert!(e.enqueue(vec![two],p()).is_err());
        let mut s=e.state();
        s.set(0,Phase::Uncertain,None);
        let summary=QueueSummary{unconfirmed:1,..QueueSummary::default()};
        e.finish_queue(s,None,true,summary);
        assert!(e.state().jobs[1].view.phase==Phase::Skipped);
        let result=rx.recv_timeout(Duration::from_secs(1)).unwrap();
        assert_eq!(result,QueueSummary{unconfirmed:1,skipped:1,stopped:true,..QueueSummary::default()});
        assert_eq!(result.total(),2);
        e.finish_queue(e.state(),None,true,summary);
        assert!(rx.try_recv().is_err());
    }

    #[test]
    fn queue_works_without_leaking_profile_or_starting_unverified_binary() {
        let root = std::env::temp_dir().join(format!("mdl-engine-test-{}", Uuid::new_v4().simple()));
        fs::create_dir(&root).unwrap();
        struct Cleanup(PathBuf);
        impl Drop for Cleanup {
            fn drop(&mut self) { let _ = fs::remove_dir_all(&self.0); }
        }
        let _cleanup = Cleanup(root.clone());
        let local = root.join("synthetic fixture.txt");
        fs::write(&local, b"fixture").unwrap();
        let (tx,rx)=std::sync::mpsc::channel();
        let engine=Engine::new(root.join("mc.exe"),root.join("sessions"))
            .with_queue_finished_hook(move|item|{let _=tx.send(item);});
        let mut invalid = p();
        invalid.upload.replace_range(..5, "ftp");
        assert!(engine.enqueue(vec![local.clone()], invalid).is_err());
        assert!(engine.snapshot().jobs.is_empty());
        let mut http = p();
        http.upload.replace_range(..5, "http");
        assert_eq!(engine.enqueue(vec![local], http), Ok(1));
        let deadline = Instant::now() + Duration::from_secs(4);
        while engine.snapshot().running {
            assert!(Instant::now() < deadline);
            thread::sleep(Duration::from_millis(20));
        }
        let snapshot = engine.snapshot();
        let data = serde_json::to_value(&snapshot).unwrap();
        assert_eq!(data["jobs"][0]["phase"], "skipped");
        assert!(snapshot.notice.is_some_and(|v| v.contains("mc.exe")));
        assert!(!data.to_string().contains("synthetic+#@"));
        assert!(engine.batch_links().is_none());
        assert_eq!(rx.recv_timeout(Duration::from_secs(1)).unwrap(),
            QueueSummary{skipped:1,..QueueSummary::default()});
        assert!(rx.try_recv().is_err());
    }

    #[cfg(windows)]
    #[test]
    fn dismissing_failed_progress_keeps_worker_indices_counts_and_completed_history() {
        let engine=Engine::new(PathBuf::new(),PathBuf::new());
        let row=|id:&str,phase,detail| Job {
            view:JobView {id:id.into(),name:format!("{id}.txt"),phase,detail,progress:None,action:None,archived:phase==Phase::Complete,dismissible:false},
            original:FileIdentity{size:0,modified:SystemTime::UNIX_EPOCH},path:PathBuf::from("synthetic.txt"),
            destination:None,key:String::new(),link:None,
        };
        let mut s=engine.state();
        s.jobs=vec![row("done",Phase::Complete,None),row("fail",Phase::Uncertain,Some("synthetic failed")),
            row("active",Phase::Uploading,None),row("next",Phase::Queued,None),
            row("sign",Phase::Uploaded,Some("synthetic sign failed"))];
        s.run=Some(Arc::new(AtomicBool::new(false)));
        let revision=s.revision;
        drop(s);
        assert!(!engine.dismiss_failed_transfer("done"));
        assert!(!engine.dismiss_failed_transfer("active"));
        assert!(!engine.dismiss_failed_transfer("next"));
        assert!(!engine.dismiss_failed_transfer("sign"));
        assert!(engine.dismiss_failed_transfer("fail"));
        assert!(!engine.dismiss_failed_transfer("fail"));
        assert_eq!(engine.transfer_counts(),(1,1));
        let snapshot=engine.snapshot();
        assert!(snapshot.running);
        assert_ne!(snapshot.revision,revision);
        assert_eq!(snapshot.jobs.iter().map(|j|j.id.as_str()).collect::<Vec<_>>(),["done","active","next","sign"]);
        let mut s=engine.state();
        assert_eq!(s.jobs[2].view.id,"active");
        assert!(s.jobs[0].view.archived);
        s.run=None;
        drop(s);
        assert!(engine.dismiss_failed_transfer("sign"));
        assert!(!engine.snapshot().jobs.iter().any(|j|j.id=="sign"));
    }

    #[test]
    #[ignore = "uses the verified packaged mc.exe and the dedicated local S3 fixtures"]
    fn pinned_mc_tests_connection_against_read_only_loopback() {
        fn local(name:&str)->String {
            let raw=std::env::var(name).expect("use tests/tauri_template_connection_windows.py");
            let u=endpoint(&raw,false).expect("valid local fixture origin");
            assert_eq!(u.scheme(),"http");
            assert_eq!(u.host_str(),Some("127.0.0.1"));
            assert!(u.port().is_some_and(|p|p>=1024));
            raw
        }
        let upload=local("MDL_CONN_UPLOAD");
        let download=local("MDL_CONN_DOWNLOAD");
        assert_ne!(upload,download);
        let mc=PathBuf::from(std::env::var_os("MDL_CONN_MC").expect("use dedicated test launcher"));
        let _verified=verify_mc(&mc).expect("test requires pinned official mc.exe");
        let root=std::env::temp_dir().join(format!("mdl-conn-{}",Uuid::new_v4().simple()));
        fs::create_dir(&root).unwrap();
        struct Cleanup(PathBuf);
        impl Drop for Cleanup { fn drop(&mut self){let _=fs::remove_dir_all(&self.0);} }
        let _cleanup=Cleanup(root.clone());
        let e=Engine::new(mc,root.join("sessions"));
        for (bucket,expected) in [
            ("exists-fixture",ConnectionStatus::Exists),
            ("denied-fixture",ConnectionStatus::Denied),
            ("generic404-fixture",ConnectionStatus::Unknown),
            ("stall-fixture",ConnectionStatus::Unreachable),
        ] {
            let result=e.test_connection(Profile{
                upload:upload.clone(),download:download.clone(),access:"fixture-key".into(),
                secret:"fixture-secret".into(),bucket:bucket.into(),prefix:String::new(),expiry:None,template_name:None,
            }).expect("native connection probe should produce a sanitized result");
            assert_eq!(result.status,expected,"local simulated bucket status: {bucket}");
        }
        println!("PASS: pinned Windows mc classified four local read-only connection outcomes; generic 404 stayed unknown.");
    }

    #[cfg(windows)]
    #[test]
    #[ignore = "run with tests/tauri_real_mc_loopback.py and pinned Windows mc.exe"]
    fn pinned_mc_uploads_synthetic_bytes_over_loopback() {
        // Fixture mode is available only to the compiled test harness, never to the shipped app.
        // The supplied tool must pass exactly the same pinned-binary check as the normal worker.
        let mc = PathBuf::from(std::env::var_os("MDL_TEST_MC_PATH").expect("use the loopback test helper"));
        let upload = std::env::var("MDL_TEST_LOOPBACK_URL").expect("use the loopback test helper");
        let u = endpoint(&upload, false).expect("valid loopback endpoint");
        assert_eq!(u.scheme(), "http");
        assert_eq!(u.host_str(), Some("127.0.0.1"));
        assert!(u.port().is_some_and(|port| port >= 1024));
        let _pinned = verify_mc(&mc).expect("verified pinned mc.exe");
        let root = std::env::temp_dir().join(format!("mdl-real-mc-{}", Uuid::new_v4().simple()));
        fs::create_dir(&root).unwrap();
        struct Cleanup(PathBuf);
        impl Drop for Cleanup {
            fn drop(&mut self) { let _ = fs::remove_dir_all(&self.0); }
        }
        let _cleanup = Cleanup(root.clone());
        let local = root.join("合成 源.bin");
        {
            use std::io::Write;
            let mut f = File::create(&local).unwrap();
            let fixture: Vec<_> = (0..65536).map(|i| ((i * 29 + 7) % 251) as u8).collect();
            for _ in 0..160 { f.write_all(&fixture).unwrap(); }
        }
        let profile = Profile {
            download: upload.clone(), upload, access: "fixture-key".into(),
            secret: "fixture-secret".into(), bucket: "test-bucket".into(), prefix: "fixture".into(), expiry: None, template_name: None,
        };
        let second=root.join("另一份 源.bin");
        fs::copy(&local,&second).unwrap();
        let mut next_profile=profile.clone();
        next_profile.bucket="second-fixture".into();
        next_profile.prefix="other-prefix".into();
        next_profile.template_name=Some("second destination".into());
        let mut next=Some((second,next_profile));
        let (finish_tx,finish_rx)=std::sync::mpsc::channel();
        let engine=Engine::new(mc,root.join("sessions"))
            .with_queue_finished_hook(move|summary|{let _=finish_tx.send(summary);});
        assert_eq!(engine.enqueue(vec![local], profile), Ok(1), "explicit HTTP entered the normal upload queue");
        let deadline = Instant::now() + Duration::from_secs(75);
        let mut revision = None;
        let mut intermediate_speed = false;
        let mut samples = 0usize;
        loop {
            let snap=engine.snapshot();
            if revision!=Some(snap.revision) {
                revision=Some(snap.revision);
                if let Some(progress)=snap.jobs[0].progress.as_ref() {
                    let genuine=progress.percent>0.0&&progress.percent<100.0&&!progress.speed.is_empty();
                    intermediate_speed|=genuine;
                    if genuine&&progress.percent<95.0&&snap.jobs[0].phase==Phase::Uploading {
                        if let Some((second,profile))=next.take(){
                            assert!(finish_rx.try_recv().is_err(),"do not publish during active upload");
                            assert_eq!(engine.enqueue(vec![second],profile),Ok(1),"second submit while uploading");
                            assert_eq!(engine.transfer_counts(),(1,1),"the second file waits behind the active upload");
                        }
                    }
                    samples+=1;
                }
            }
            if !snap.running {
                assert!(next.is_none()&&snap.jobs.len()==2&&snap.jobs.iter().all(|j|j.phase==Phase::Complete),
                    "both separately submitted files must finish upload and signing");
                break;
            }
            if Instant::now()>=deadline {
                engine.stop();
                panic!("the real HTTP queue did not finish within the local probe deadline");
            }
            thread::sleep(Duration::from_millis(24));
        }
        assert!(intermediate_speed, "no intermediate upload sample with real transfer speed");
        let result=engine.batch_links().expect("the pinned mc did not sign both queued objects via configured HTTP loopback");
        let links=result.lines().collect::<Vec<_>>();
        assert_eq!(links.len(),2);
        let origin=u.origin().ascii_serialization();
        assert!(links[0].starts_with(&format!("{origin}/test-bucket/fixture/")));
        assert!(links[1].starts_with(&format!("{origin}/second-fixture/other-prefix/")));
        assert!(engine.batch_links().is_none(),"links are still consumed once after the queue drains");
        let finished=finish_rx.recv_timeout(Duration::from_secs(2)).expect("one native notification payload for the drained queue");
        assert_eq!(finished,QueueSummary{ready:2,..QueueSummary::default()});
        assert_eq!(finished.total(),2);
        assert!(finish_rx.try_recv().is_err(),"appended submissions must not produce individual queue notifications");
        println!("PASS: pinned Windows mc uploaded two separate submits serially, each to its original bucket; one count-only queue result ({} progress observations).",samples);
    }

    #[test]
    fn bounded_status_frames_contain_only_metrics() {
        let mut data = vec![b'x'; MAX_FRAME + 16];
        data.extend_from_slice(b"\r\x1b[2Kprivate.jpg: 1 MiB / 4 MiB [==> ] 10 MiB/s 2s\rblocked\r4 MiB / 4 MiB 100% 2s");
        let mut got = Vec::new();
        read_progress(data.as_slice(), |v| got.push(v));
        assert_eq!(got.len(),2);
        assert_eq!(got[0].percent, 25.0);
        assert!(got[0].approximate);
        assert_eq!(got[0].speed, "10 MiB/s");
        assert_eq!(got[0].eta, "2s");
        assert_eq!(got[1].percent, 100.0);
        assert!(got[1].eta.is_empty());
        assert!(!serde_json::to_string(&got).unwrap().contains("private"));
    }
}

