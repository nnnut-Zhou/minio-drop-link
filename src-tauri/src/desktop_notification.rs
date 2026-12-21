//! Submit one count-only Windows shell toast when an installed queue drains.
use crate::engine::QueueSummary;
use std::sync::{atomic::{AtomicBool,Ordering},mpsc};
use std::time::Duration;
use windows::{
    core::HSTRING,
    Data::Xml::Dom::XmlDocument,
    Foundation::TypedEventHandler,
    UI::Notifications::{NotificationMirroring,NotificationSetting,ToastFailedEventArgs,ToastNotification,ToastNotificationManager},
    Win32::System::WinRT::{RoInitialize,RoUninitialize,RO_INIT_MULTITHREADED},
};

const APP_ID:&str="com.nnnut-zhou.minio-drop-link";
static EXITING:AtomicBool=AtomicBool::new(false);

pub fn begin_exit(){EXITING.store(true,Ordering::Release);}

fn text(summary:QueueSummary)->(&'static str,String){
    let title=if summary.stopped{"上传已停止"}
        else if summary.ready==summary.total(){"上传完成"}
        else{"上传队列已结束"};
    let mut terms=Vec::with_capacity(4);
    if summary.ready>0{terms.push(format!("{} 个链接已就绪",summary.ready));}
    if summary.unsigned>0{terms.push(format!("{} 个已上传，链接待生成",summary.unsigned));}
    if summary.unconfirmed>0{terms.push(format!("{} 个未确认完成",summary.unconfirmed));}
    if summary.skipped>0{terms.push(format!("{} 个未开始",summary.skipped));}
    (title,terms.join("；"))
}

#[link(name = "shell32")]
extern "system" {
    fn SetCurrentProcessExplicitAppUserModelID(app_id: *const u16) -> i32;
}

pub fn register_process_identity()->i32 {
    let id:Vec<u16>=APP_ID.encode_utf16().chain(std::iter::once(0)).collect();
    unsafe { SetCurrentProcessExplicitAppUserModelID(id.as_ptr()) }
}

struct Apartment;
impl Drop for Apartment {fn drop(&mut self){unsafe{RoUninitialize();}}}

fn toast_for(title:&str,body:&str)->windows::core::Result<ToastNotification>{
    let xml=XmlDocument::new()?;
    xml.LoadXml(&HSTRING::from(format!(
        "<toast><visual><binding template=\"ToastGeneric\"><text>{title}</text><text>{body}</text></binding></visual></toast>"
    )))?;
    let toast=ToastNotification::CreateToastNotification(&xml)?;
    // Upload notifications are local-only and contain just decimal counts.
    let _=toast.SetNotificationMirroring(NotificationMirroring::Disabled);
    Ok(toast)
}

fn fmt_code(code:i32)->String { format!("0x{:08X}",code as u32) }

/// Runs only from an explicitly requested installed launch, with no upload, local files, or credentials.
pub fn test_installed()->String {
    let process=register_process_identity();
    let mut lines=vec![format!("process_app_id={}",fmt_code(process))];
    if process<0 { return lines.join("\n"); }
    let run=(|| -> windows::core::Result<()> {
        unsafe{RoInitialize(RO_INIT_MULTITHREADED)?;}
        let _apartment=Apartment;
        let id=HSTRING::from(APP_ID);
        let notifier=ToastNotificationManager::CreateToastNotifierWithId(&id)?;
        lines.push("notifier=ready".into());
        let setting=notifier.Setting()?;
        lines.push(format!("notification_setting={}",setting.0));
        if setting!=NotificationSetting::Enabled {
            lines.push("toast=blocked_by_windows_setting".into());
            return Ok(());
        }
        let toast=toast_for("MinioDropLink 通知测试","这是一条测试通知，未上传文件。")?;
        let tag=HSTRING::from("mdl-local-check");
        let group=HSTRING::from("mdl-preview");
        toast.SetTag(&tag)?;
        toast.SetGroup(&group)?;
        toast.SetNotificationMirroring(NotificationMirroring::Disabled)?;
        let (tx,rx)=mpsc::sync_channel(1);
        let on_failed=TypedEventHandler::<ToastNotification,ToastFailedEventArgs>::new(move |_,args|{
            if let Some(error)=args.as_ref().and_then(|args|args.ErrorCode().ok()){
                let _=tx.try_send(error.0);
            }
            Ok(())
        });
        let token=toast.Failed(&on_failed)?;
        let show=notifier.Show(&toast);
        let result=match &show {
            Ok(()) => "show=OK".into(),
            Err(e) => format!("show={}",fmt_code(e.code().0)),
        };
        lines.push(result);
        if show.is_ok() {
            lines.push(match rx.recv_timeout(Duration::from_millis(1600)){
                Ok(hr)=>format!("failed_event={}",fmt_code(hr)),
                Err(mpsc::RecvTimeoutError::Timeout)=>"failed_event=not_observed".into(),
                Err(mpsc::RecvTimeoutError::Disconnected)=>"failed_event=unavailable".into(),
            });
            let history=(||->windows::core::Result<bool>{
                let entries=ToastNotificationManager::History()?.GetHistoryWithId(&id)?;
                for entry in entries {
                    if entry.Tag().ok().as_ref()==Some(&tag)&&entry.Group().ok().as_ref()==Some(&group){return Ok(true);}
                }
                Ok(false)
            })();
            lines.push(match history{
                Ok(true)=>"test_tag_history=present".into(),
                Ok(false)=>"test_tag_history=not_observed".into(),
                Err(e)=>format!("test_tag_history={}",fmt_code(e.code().0)),
            });
        }
        let _=toast.RemoveFailed(token);
        Ok(())
    })();
    if let Err(e)=run { lines.push(format!("windows_error={}",fmt_code(e.code().0))); }
    lines.join("\n")
}

fn submit(title:&str, body:&str)->windows::core::Result<()>{
    // WinRT is initialized and released on the same worker thread.
    unsafe{RoInitialize(RO_INIT_MULTITHREADED)?;}
    let _apartment=Apartment;
    let notifier=ToastNotificationManager::CreateToastNotifierWithId(&HSTRING::from(APP_ID))?;
    if notifier.Setting()?!=NotificationSetting::Enabled||EXITING.load(Ordering::Acquire){return Ok(());}
    let toast=toast_for(title,body)?;
    if EXITING.load(Ordering::Acquire){return Ok(());}
    notifier.Show(&toast)
}

pub fn send(summary:QueueSummary){
    if summary.total()==0||EXITING.load(Ordering::Acquire){return;}
    let (title,body)=text(summary);
    // A disabled or unavailable notification service does not change job state.
    let _=std::thread::Builder::new().name("desktop-toast".into()).spawn(move||{
        if !EXITING.load(Ordering::Acquire){let _=submit(title,&body);}
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn success_mixed_and_stopped_titles_do_not_overstate_results(){
        assert_eq!(text(QueueSummary{ready:2,..QueueSummary::default()}),("上传完成","2 个链接已就绪".into()));
        let mixed=QueueSummary{ready:1,unsigned:1,unconfirmed:2,skipped:0,stopped:false};
        assert_eq!(text(mixed),("上传队列已结束","1 个链接已就绪；1 个已上传，链接待生成；2 个未确认完成".into()));
        let stopped=QueueSummary{skipped:2,stopped:true,..mixed};
        assert_eq!(text(stopped).0,"上传已停止");
        assert!(text(stopped).1.ends_with("2 个未开始"));
    }
}
