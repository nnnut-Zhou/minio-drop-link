"""Patch/reverse only the exact v0.5.1 notification source for a disposable CI diagnostic.

The generated executable is diagnostic-only, must never be attached to a public
Release, and must not replace any already verified installer in a publishing job.
"""
import argparse
import hashlib
import os
from pathlib import Path

BASE = {
    "src-tauri/src/main.rs": "8817823681d3cb7e89817af17c27e5a5031f0d90",
    "src-tauri/src/desktop_notification.rs": "2a7a48afbdea3f35bdebe4633b840a1b1e2625db",
}
TRACE = r'''
// CI-ONLY DIAGNOSTIC. Ordinal event names and numbers only; no payloads.
mod qa_notification_trace {
    use std::{
        fs::{self,File,OpenOptions},
        io::Write,
        os::windows::fs::{MetadataExt,OpenOptionsExt},
        path::{Component,PathBuf,Prefix},
        sync::{Mutex,OnceLock,atomic::{AtomicUsize,Ordering}},
    };
    const DIR:&str="mdl-native-toast-evidence";
    const NAME:&str="notification-native-trace.jsonl";
    const ENV:&str="MINIODROPLINK_NOTIFICATION_QA_TRACE";
    const MAX_ROWS:usize=128;
    const REPARSE_POINT:u32=0x400;
    const OPEN_REPARSE_POINT:u32=0x0020_0000;
    const BACKUP_SEMANTICS:u32=0x0200_0000;
    const SHARE_READ_WRITE:u32=3;
    static FILE:OnceLock<Option<Mutex<File>>>=OnceLock::new();
    static ROWS:AtomicUsize=AtomicUsize::new(0);

    fn clean_absolute(path:&std::path::Path)->bool{
        path.is_absolute()&&matches!(path.components().next(),
            Some(Component::Prefix(p)) if matches!(p.kind(),Prefix::Disk(_)|Prefix::VerbatimDisk(_)))&&
            !path.components().any(|p|matches!(p,Component::ParentDir|Component::CurDir))
    }
    fn open()->Option<Mutex<File>>{
        if std::env::var("GITHUB_ACTIONS").as_deref()!=Ok("true")||
           std::env::var("RUNNER_ENVIRONMENT").as_deref()!=Ok("github-hosted"){return None;}
        let displayed_root=PathBuf::from(std::env::var_os("RUNNER_TEMP")?);
        let requested=PathBuf::from(std::env::var_os(ENV)?);
        if !clean_absolute(&displayed_root)||!clean_absolute(&requested)||
            requested!=displayed_root.join(DIR).join(NAME){return None;}
        // RUNNER_TEMP itself may have a Windows spelling alias. Resolve that
        // trusted root, but do not allow the evidence directory to redirect.
        let root=fs::canonicalize(&displayed_root).ok()?;
        let parent=root.join(DIR);
        if !clean_absolute(&root)||fs::canonicalize(requested.parent()?).ok()?!=parent{return None;}
        // Keep each directory handle non-delete-shared until CREATE_NEW has
        // finished, so a rename/reparse swap cannot retarget the pathname.
        let mut folders=parent.ancestors().collect::<Vec<_>>();
        folders.reverse();
        let mut handles=Vec::new();
        for path in folders{
            let handle=OpenOptions::new().access_mode(0).share_mode(SHARE_READ_WRITE)
                .custom_flags(BACKUP_SEMANTICS|OPEN_REPARSE_POINT).open(path).ok()?;
            let meta=handle.metadata().ok()?;
            if !meta.is_dir()||meta.file_attributes()&REPARSE_POINT!=0{return None;}
            handles.push(handle);
        }
        let file=OpenOptions::new().write(true).create_new(true).share_mode(1)
            .custom_flags(OPEN_REPARSE_POINT).open(parent.join(NAME)).ok()?;
        let meta=file.metadata().ok()?;
        if !meta.is_file()||meta.file_attributes()&REPARSE_POINT!=0{return None;}
        drop(handles);
        Some(Mutex::new(file))
    }
    pub fn event(stage:&'static str,value:i64){
        let Some(file)=FILE.get_or_init(open).as_ref() else{return;};
        if ROWS.fetch_add(1,Ordering::Relaxed)>=MAX_ROWS{return;}
        if let Ok(mut handle)=file.lock(){
            let _=writeln!(handle,"{{\"stage\":\"{stage}\",\"value\":{value}}}");
        }
    }
    pub fn hr<T>(stage:&'static str,result:windows::core::Result<T>)->windows::core::Result<T>{
        // The windows-rs Result collapses successful HRESULTs to Ok.
        // Normalize success to 0, preserving the exact failing HRESULT.
        event(stage,result.as_ref().err().map_or(0,|e|i64::from(e.code().0)));
        result
    }
}
pub fn qa_registration(installed:bool){
    qa_notification_trace::event(if installed{"installed-yes"}else{"installed-no"},0);
}
'''
REPLACEMENTS = {
    "src-tauri/src/main.rs": [
        ('''            let engine=if settings::is_installed() {
                engine.with_queue_finished_hook(desktop_notification::send)''',
         '''            let installed_for_notification=settings::is_installed();
            desktop_notification::qa_registration(installed_for_notification);
            let engine=if installed_for_notification {
                engine.with_queue_finished_hook(desktop_notification::send)'''),
    ],
    "src-tauri/src/desktop_notification.rs": [
        ('''pub fn begin_exit(){EXITING.store(true,Ordering::Release);}''',
         '''pub fn begin_exit(){EXITING.store(true,Ordering::Release);}
'''+TRACE),
        ('''    unsafe{RoInitialize(RO_INIT_MULTITHREADED)?;}''',
         '''    qa_notification_trace::event("ro-initialize-enter",0);
    qa_notification_trace::hr("ro-initialize-result",unsafe{RoInitialize(RO_INIT_MULTITHREADED)})?;'''),
        ('''    let notifier=ToastNotificationManager::CreateToastNotifierWithId(&HSTRING::from(APP_ID))?;
    if notifier.Setting()?!=NotificationSetting::Enabled||EXITING.load(Ordering::Acquire){return Ok(());}''',
         '''    qa_notification_trace::event("notifier-create-enter",0);
    let notifier=qa_notification_trace::hr("notifier-create-result",
        ToastNotificationManager::CreateToastNotifierWithId(&HSTRING::from(APP_ID)))?;
    let setting=qa_notification_trace::hr("notifier-setting-result",notifier.Setting())?;
    qa_notification_trace::event("notifier-setting-value",i64::from(setting.0));
    if setting!=NotificationSetting::Enabled{
        qa_notification_trace::event("skip-setting-not-enabled",i64::from(setting.0));
        return Ok(());
    }
    if EXITING.load(Ordering::Acquire){qa_notification_trace::event("skip-exiting-before-xml",0);return Ok(());}'''),
        ('''    let xml=XmlDocument::new()?;
    xml.LoadXml(&HSTRING::from(format!(
        "<toast><visual><binding template=\\"ToastGeneric\\"><text>{title}</text><text>{body}</text></binding></visual></toast>"
    )))?;
    let toast=ToastNotification::CreateToastNotification(&xml)?;
    if EXITING.load(Ordering::Acquire){return Ok(());}
    notifier.Show(&toast)''',
         '''    let xml=qa_notification_trace::hr("xml-create-result",XmlDocument::new())?;
    qa_notification_trace::hr("xml-load-result",xml.LoadXml(&HSTRING::from(format!(
        "<toast><visual><binding template=\\"ToastGeneric\\"><text>{title}</text><text>{body}</text></binding></visual></toast>"
    ))))?;
    let toast=qa_notification_trace::hr("toast-create-result",ToastNotification::CreateToastNotification(&xml))?;
    if EXITING.load(Ordering::Acquire){qa_notification_trace::event("skip-exiting-before-show",0);return Ok(());}
    qa_notification_trace::event("show-enter",0);
    qa_notification_trace::hr("show-result",notifier.Show(&toast))'''),
        ('''    if summary.total()==0||EXITING.load(Ordering::Acquire){return;}
    let (title,body)=text(summary);
    // A disabled or unavailable notification service does not change job state.
    let _=std::thread::Builder::new().name("desktop-toast".into()).spawn(move||{
        if !EXITING.load(Ordering::Acquire){let _=submit(title,&body);}
    });''',
         '''    qa_notification_trace::event("queue-hook-enter",0);
    if summary.total()==0{qa_notification_trace::event("queue-hook-empty",0);return;}
    if EXITING.load(Ordering::Acquire){qa_notification_trace::event("queue-hook-exiting",0);return;}
    let (title,body)=text(summary);
    // A disabled or unavailable notification service does not change job state.
    qa_notification_trace::event("thread-spawn-enter",0);
    let spawned=std::thread::Builder::new().name("desktop-toast".into()).spawn(move||{
        qa_notification_trace::event("thread-enter",0);
        if !EXITING.load(Ordering::Acquire){let _=submit(title,&body);}
        else{qa_notification_trace::event("thread-skip-exiting",0);}
    });
    match spawned {
        Ok(_)=>qa_notification_trace::event("thread-spawn-ok",0),
        Err(e)=>qa_notification_trace::event("thread-spawn-error",i64::from(e.raw_os_error().unwrap_or(0))),
    }'''),
    ],
}


def blob(value):
    return hashlib.sha1(b"blob "+str(len(value)).encode("ascii")+b"\x00"+value).hexdigest()


def transform(relative, content, reverse=False):
    for before, after in (reversed(REPLACEMENTS[relative]) if reverse else REPLACEMENTS[relative]):
        a,b=(after,before) if reverse else (before,after)
        a=a.encode("utf8"); b=b.encode("utf8")
        if content.count(a)!=1:
            raise RuntimeError(f"unexpected exact source structure in {relative}")
        content=content.replace(a,b,1)
    return content


def change(root, mode):
    writes=[]
    for relative, expected in BASE.items():
        path=root/relative
        data=path.read_bytes()
        canonical=data.replace(b"\r\n",b"\n")
        use_crlf=data!=canonical
        if b"\r" in canonical or use_crlf and canonical.replace(b"\n",b"\r\n")!=data:
            raise RuntimeError(f"unexpected line-ending style in {relative}")
        if mode=="restore":
            if blob(canonical)==expected:
                print(f"already original: {relative}")
                continue
            after=transform(relative,canonical,reverse=True)
            if blob(after)!=expected or transform(relative,after)!=canonical:
                raise RuntimeError(f"refusing to restore unrelated modifications in {relative}")
        else:
            if blob(canonical)!=expected:
                raise RuntimeError(f"original blob mismatch: {relative}")
            after=transform(relative,canonical)
            if transform(relative,after,reverse=True)!=canonical:
                raise RuntimeError(f"patch did not reverse byte-for-byte in {relative}")
        print(f"{mode} {relative}: {blob(canonical)} -> {blob(after)}")
        if mode!="check":
            writes.append((path,data,after.replace(b"\n",b"\r\n") if use_crlf else after))
    applied=[]
    def atomic(path, data):
        scratch=path.with_name(path.name+".mdl-notification-qa-tmp")
        with scratch.open("xb") as f:
            f.write(data)
        try:
            os.replace(scratch,path)
        finally:
            scratch.unlink(missing_ok=True)
    try:
        for path,before,after in writes:
            atomic(path,after)
            applied.append((path,before))
    except BaseException:
        for path,before in reversed(applied):
            atomic(path,before)
        raise


if __name__=="__main__":
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--checkout",type=Path,required=True)
    choices=parser.add_mutually_exclusive_group(required=True)
    choices.add_argument("--check",dest="mode",action="store_const",const="check")
    choices.add_argument("--apply",dest="mode",action="store_const",const="apply")
    choices.add_argument("--restore",dest="mode",action="store_const",const="restore")
    args=parser.parse_args()
    target=args.checkout.resolve(strict=True)
    if args.mode!="check":
        if (os.name,os.getenv("GITHUB_ACTIONS"),os.getenv("RUNNER_ENVIRONMENT"))!=("nt","true","github-hosted"):
            parser.error("mutation is restricted to a disposable GitHub-hosted Windows checkout")
        workspace=Path(os.environ["GITHUB_WORKSPACE"]).resolve(strict=True)
        temp=Path(os.environ["RUNNER_TEMP"]).resolve(strict=True)
        if target!=workspace and (target==temp or not target.is_relative_to(temp)):
            parser.error("checkout must be the isolated checkout or a strict child of RUNNER_TEMP")
    change(target,args.mode)
