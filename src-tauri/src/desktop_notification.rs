//! Submit one count-only Windows shell toast when an installed queue drains.
use crate::engine::QueueSummary;
use std::sync::atomic::{AtomicBool,Ordering};
use windows::{
    core::HSTRING,
    Data::Xml::Dom::XmlDocument,
    UI::Notifications::{NotificationSetting,ToastNotification,ToastNotificationManager},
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

fn submit(title:&str, body:&str)->windows::core::Result<()>{
    // The notification thread never opens WebView2. WinRT is initialized
    // and released on that same thread, independent of the calling apartment.
    unsafe{RoInitialize(RO_INIT_MULTITHREADED)?;}
    struct Apartment;
    impl Drop for Apartment {fn drop(&mut self){unsafe{RoUninitialize();}}}
    let _apartment=Apartment;
    let notifier=ToastNotificationManager::CreateToastNotifierWithId(&HSTRING::from(APP_ID))?;
    if notifier.Setting()?!=NotificationSetting::Enabled||EXITING.load(Ordering::Acquire){return Ok(());}
    // Only fixed strings and decimal counts enter the XML. No launch action,
    // external image, local filename, endpoint, credential, or signed link.
    let xml=XmlDocument::new()?;
    xml.LoadXml(&HSTRING::from(format!(
        "<toast><visual><binding template=\"ToastGeneric\"><text>{title}</text><text>{body}</text></binding></visual></toast>"
    )))?;
    let toast=ToastNotification::CreateToastNotification(&xml)?;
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
