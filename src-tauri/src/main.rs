#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]
#![allow(non_snake_case)]

#[cfg(windows)]
mod engine;
#[cfg(windows)]
mod settings;
#[cfg(windows)]
mod link_health;
#[cfg(windows)]
mod history;
#[cfg(windows)]
mod explorer_ipc;
#[cfg(windows)]
mod tray_badge;
#[cfg(any(windows, test))]
mod outline;
#[cfg(windows)]
mod reveal_source;

#[cfg(not(windows))]
fn main() {
    eprintln!("MinioDropLink runs on Windows. For frontend development use npm run dev.");
}

#[cfg(any(windows,test))]
mod window_geometry {
    use std::time::{Duration,Instant};
    pub const COMPACT_DIP:i32=232;
    const EXPANDED_DIP:i32=430;
    const SETTINGS_HEIGHT_DIP:u32=496;
    const FIT_TIME_MS:u64=192;
    #[derive(Clone,Copy,PartialEq,Eq,Debug)]
    pub struct Rect { pub x:i32,pub y:i32,pub w:i32,pub h:i32 }
    #[derive(Clone,Copy,PartialEq,Eq)]
    pub struct Work { pub bounds:Rect,pub dpi:u32 }
    #[derive(Clone,Copy,PartialEq,Eq)]
    pub struct Request { pub settings:bool,pub height:u32,pub expanded:bool,pub reduce_motion:bool }
    impl Default for Request {
        fn default()->Self{Self{settings:false,height:165,expanded:false,reduce_motion:false}}
    }
    impl Request {
        pub fn normalized(self)->Self{
            Self{height:if self.settings{SETTINGS_HEIGHT_DIP}else{self.height.clamp(145,4096)},..self}
        }
    }
    impl Work {
        pub fn constrain(self,r:Rect)->Rect {
            let a=self.bounds;
            let inset=(7.0*f64::from(self.dpi.max(1))/96.0).round() as i32;
            let ix=inset.min((a.w-1).max(0)/2);
            let iy=inset.min((a.h-1).max(0)/2);
            let w=r.w.clamp(1,(a.w-2*ix).max(1));
            let h=r.h.clamp(1,(a.h-2*iy).max(1));
            let (left,top)=(a.x.saturating_add(ix),a.y.saturating_add(iy));
            let right=a.x.saturating_add(a.w).saturating_sub(ix+w).max(left);
            let bottom=a.y.saturating_add(a.h).saturating_sub(iy+h).max(top);
            Rect{x:r.x.clamp(left,right),y:r.y.clamp(top,bottom),w,h}
        }
        pub fn target(self,at:Rect,want:Request)->Rect {
            let scale=f64::from(self.dpi.max(1))/96.0;
            let w=if want.settings||want.expanded{EXPANDED_DIP}else{COMPACT_DIP};
            self.constrain(Rect{w:(f64::from(w)*scale).round() as i32,
                h:(f64::from(want.normalized().height)*scale).ceil() as i32,..at})
        }
    }
    // Keep the user's top-left separate from the actual constrained frame.
    // Otherwise a temporary taskbar/edge clamp is adopted as the next anchor.
    #[derive(Clone,Copy)]
    pub struct Placement { x:i32,y:i32,last:Rect,pub work:Work }
    impl Placement {
        pub fn observe(prior:Option<Self>,at:Rect,work:Work)->Self {
            if let Some(p)=prior.filter(|p|p.work==work&&p.last.x==at.x&&p.last.y==at.y) {
                Self{last:at,..p}
            }else{Self{x:at.x,y:at.y,last:at,work}}
        }
        pub fn target(self,want:Request)->Rect {
            self.work.target(Rect{x:self.x,y:self.y,..self.last},want)
        }
        pub fn frame(self,width:i32,height:i32)->Rect {
            // Move only after the actual interpolating size needs the space,
            // not just because the eventual destination is clamped.
            self.work.constrain(Rect{x:self.x,y:self.y,w:width,h:height})
        }
        pub fn applied(self,last:Rect)->Self { Self{last,..self} }
    }
    // Both dimensions share one clock and one damping ratio. Retargeting
    // preserves their physical velocity vector unless an axis needs braking.
    #[derive(Clone,Copy,PartialEq,Debug)]
    pub struct JointSize { from:(i32,i32),to:(i32,i32),velocity:(f64,f64),started:Instant }
    const SPRING_RATE:f64=30.0; // 1/s; damping ratio 1 (no ringing)
    const TAIL_TIME_MS:u64=128;
    const MAX_REVERSAL_DIP:f64=12.0;

    fn spring_axis(from:i32,to:i32,velocity:f64,t:f64)->(f64,f64) {
        let cutoff=FIT_TIME_MS as f64/1000.0;
        if t>=cutoff{return (f64::from(to),0.0);}
        let tail=TAIL_TIME_MS as f64/1000.0;
        let u=((t-tail)/(cutoff-tail)).clamp(0.0,1.0);
        // Feather only the final residual. Its slope and acceleration are
        // zero at the start of the tail, avoiding a second speed peak.
        let weight=(1.0-u).powi(2)*(1.0+2.0*u+3.0*u*u);
        let slope=-12.0*u*u*(1.0-u)/(cutoff-tail);
        let offset=f64::from(from)-f64::from(to);
        let b=velocity+SPRING_RATE*offset;
        let decay=(-SPRING_RATE*t).exp();
        let residual=offset+b*t;
        (f64::from(to)+residual*decay*weight,
         decay*((velocity-SPRING_RATE*b*t)*weight+residual*slope))
    }

    // Distance traveled before an away-going critical spring turns around.
    // It turns by 1/ω, before the finite tail can affect the extremum.
    fn reversal_excursion(distance:f64,speed:f64)->f64 {
        let t=speed/(SPRING_RATE*(speed+SPRING_RATE*distance));
        ((distance+(speed+SPRING_RATE*distance)*t)*(-SPRING_RATE*t).exp()-distance).max(0.0)
    }

    fn retarget_velocity(from:i32,to:i32,old_to:i32,velocity:f64,max_drift:f64)->f64 {
        let offset=f64::from(from)-f64::from(to);
        if velocity==0.0||offset==0.0{return 0.0;}
        let distance=offset.abs();
        if velocity*offset<0.0 {
            // Over-eager motion could cross the new target. Limit once, at
            // retarget, rather than cutting the velocity during later frames.
            return velocity.signum()*velocity.abs().min(SPRING_RATE*distance);
        }
        let headroom=((f64::from(old_to)-f64::from(from))*velocity.signum()).max(0.0);
        let limit=headroom.min(max_drift);
        if limit==0.0{return 0.0;}
        let speed=velocity.abs();
        if reversal_excursion(distance,speed)<=limit{return velocity;}
        // Preserve as much velocity as fits the one-time bound. Some braking
        // is unavoidable near an edge or for very fast, repeated reversals.
        let (mut lo,mut hi)=(0.0,speed);
        for _ in 0..20 {
            let mid=(lo+hi)/2.0;
            if reversal_excursion(distance,mid)<=limit{lo=mid;}else{hi=mid;}
        }
        velocity.signum()*lo
    }

    impl JointSize {
        pub fn retarget(prior:Option<Self>,current:(i32,i32),to:(i32,i32),now:Instant,dpi:u32)->Option<Self> {
            if current==to{return None;}
            if let Some(p)=prior.filter(|p|p.to==to){return Some(p);}
            let max_drift=MAX_REVERSAL_DIP*f64::from(dpi.max(1))/96.0;
            let velocity=prior.map_or((0.0,0.0),|p|{
                // Position starts from the last actual integer HWND size.
                // Inherit the model derivative, not rounded pixel deltas.
                let ((_,vx),(_,vy))=p.state(now);
                let x=retarget_velocity(current.0,to.0,p.to.0,vx,max_drift);
                let y=retarget_velocity(current.1,to.1,p.to.1,vy,max_drift);
                // When both axes move, apply the stricter brake to the pair.
                // A proportional reversal then keeps its shape/timing.
                if vx!=0.0&&vy!=0.0&&current.0!=to.0&&current.1!=to.1 {
                    let brake=(x/vx).min(y/vy);
                    (vx*brake,vy*brake)
                }else{(x,y)}
            });
            Some(Self{from:current,to,velocity,started:now})
        }
        fn state(self,now:Instant)->((f64,f64),(f64,f64)) {
            let t=now.saturating_duration_since(self.started).as_secs_f64();
            (spring_axis(self.from.0,self.to.0,self.velocity.0,t),
             spring_axis(self.from.1,self.to.1,self.velocity.1,t))
        }
        pub fn sample(self,now:Instant)->((i32,i32),Option<Self>) {
            if now.saturating_duration_since(self.started)>=Duration::from_millis(FIT_TIME_MS){return (self.to,None);}
            let ((width,_),(height,_))=self.state(now);
            // Position is clamped to the active monitor by Placement::frame.
            ((width.round() as i32,height.round() as i32),Some(self))
        }
    }
    #[cfg(test)]
    mod tests {
        use super::*;
        #[test]
        fn widths_follow_dpi_on_negative_origin_monitor(){
            let work=Work{bounds:Rect{x:-1440,y:0,w:1440,h:900},dpi:144};
            let at=Rect{x:-290,y:520,w:348,h:248};
            let home=work.target(at,Request::default());
            let drawer=work.target(at,Request{expanded:true,..Request::default()});
            let settings=work.target(at,Request{settings:true,height:654,..Request::default()});
            let settings_after_navigation=work.target(at,Request{settings:true,height:235,..Request::default()});
            assert_eq!((home.w,drawer.w,settings.w),(348,645,645));
            assert_eq!((home.h,settings.h),(248,744));
            assert_eq!(settings,settings_after_navigation);
            assert!(settings.x+settings.w<=-11&&settings.y+settings.h<=889);
            let short=Work{bounds:Rect{h:560,..work.bounds},..work};
            assert_eq!(short.target(at,Request{settings:true,..Request::default()}).h,538);
            assert_eq!(Request{height:12,..Request::default()}.normalized().height,145);
            assert_eq!(Request{height:12_000,..Request::default()}.normalized().height,4096);
        }
        #[test]
        fn edge_clamps_only_when_needed_and_shrink_restores_the_user_anchor(){
            let work=Work{bounds:Rect{x:-1024,y:-768,w:1024,h:768},dpi:96};
            let at=Rect{x:-310,y:-255,w:232,h:165};
            let place=Placement::observe(None,at,work);
            let wide=place.target(Request{expanded:true,height:380,..Request::default()});
            assert_eq!((wide.x,wide.y),(-437,-387));
            let early=place.frame(250,190);
            assert_eq!((early.x,early.y),(at.x,at.y));
            let mid=place.frame(355,275);
            assert_eq!((mid.x,mid.y),(-362,-282));
            assert_eq!(mid,work.constrain(mid));
            let contracted=Placement::observe(Some(place.applied(wide)),wide,work);
            assert_eq!(contracted.target(Request::default()),at);
            // An actual user drag replaces the remembered origin.
            let moved=Rect{x:-628,y:-490,..wide};
            assert_eq!(Placement::observe(Some(place.applied(wide)),moved,work)
                .target(Request::default()),Rect{x:-628,y:-490,..at});
        }
        #[test]
        fn ample_space_keeps_left_and_top_fixed_throughout(){
            let work=Work{bounds:Rect{x:0,y:0,w:1280,h:800},dpi:96};
            let home=Rect{x:280,y:100,w:232,h:165};
            let place=Placement::observe(None,home,work);
            for n in 0..20 {
                let frame=place.frame(232+n*10,165+n*14);
                assert_eq!((frame.x,frame.y),(home.x,home.y));
            }
        }
        #[test]
        fn drawer_dimensions_follow_one_nonlinear_time_curve_in_both_directions(){
            let now=Instant::now();
            let closed=(232,185);
            let open=(430,492);
            for (from,to) in [(closed,open),(open,closed)] {
                let motion=JointSize::retarget(None,from,to,now,96).unwrap();
                assert_eq!(motion.sample(now).0,from);
                let quarter=now+Duration::from_millis(41);
                let (sample,still)=motion.sample(quarter);
                assert_eq!(still,Some(motion));
                assert!(sample.0!=from.0&&sample.1!=from.1);
                let x=f64::from(sample.0-from.0)/f64::from(to.0-from.0);
                let y=f64::from(sample.1-from.1)/f64::from(to.1-from.1);
                assert!((x-y).abs()<0.01&&x>0.34&&x<0.36);
                let early=motion.sample(now+Duration::from_millis(8)).0;
                let ramp_end=motion.sample(now+Duration::from_millis(16)).0;
                assert!(early.0.abs_diff(from.0)<ramp_end.0.abs_diff(early.0));
                assert!(early.1.abs_diff(from.1)<ramp_end.1.abs_diff(early.1));
                let later=motion.sample(now+Duration::from_millis(82)).0;
                let last=motion.sample(now+Duration::from_millis(123)).0;
                assert!(later.0.abs_diff(sample.0)>last.0.abs_diff(later.0));
                assert!(later.1.abs_diff(sample.1)>last.1.abs_diff(later.1));
                assert_eq!(motion.sample(now+Duration::from_millis(FIT_TIME_MS)),(to,None));
            }
        }
        #[test]
        fn critically_damped_speed_has_one_peak_and_continuous_endpoints(){
            let e=1.0e-7;
            let peak=1.0/SPRING_RATE;
            let tail=TAIL_TIME_MS as f64/1000.0;
            let end=FIT_TIME_MS as f64/1000.0;
            let (p0,v0)=spring_axis(0,1,0.0,0.0);
            let (p1,v1)=spring_axis(0,1,0.0,end);
            assert_eq!((p0,v0,p1,v1),(0.0,0.0,1.0,0.0));
            let v=|t| spring_axis(0,1,0.0,t).1;
            assert!((v(peak)-SPRING_RATE/std::f64::consts::E).abs()<1.0e-12);
            assert!((v(tail-e)-v(tail+e)).abs()<1.0e-4);
            assert!(v(end-e)<1.0e-4);
            let mut last=f64::INFINITY;
            for i in 334..=1920 {
                let t=f64::from(i)/10_000.0;
                let (p,speed)=spring_axis(0,1,0.0,t);
                assert!((0.0..=1.0).contains(&p));
                assert!(speed>=0.0&&speed<=last+1.0e-9, "second velocity peak at {t}: {last} -> {speed}");
                last=speed;
            }
            // The visible journey is short even though residual slope settles
            // at a mathematically exact zero at 192ms.
            assert!(spring_axis(0,1,0.0,0.154).0>0.95);
            assert!(spring_axis(0,1,0.0,0.178).0>0.99);
        }
        #[test]
        fn continuous_deceleration_is_joint_monotone_bounded_and_exact(){
            let now=Instant::now();
            let work=Work{bounds:Rect{x:-900,y:0,w:900,h:520},dpi:96};
            let at=Rect{x:-240,y:330,w:232,h:165};
            let placement=Placement::observe(None,at,work);
            let target=placement.target(Request{settings:true,..Request::default()});
            let home=(at.w,at.h);let end=(target.w,target.h);
            for (from,to) in [(home,end),(end,home)] {
                let m=JointSize::retarget(None,from,to,now,96).unwrap();
                let mut previous=from;
                for ms in 0..=FIT_TIME_MS {
                    let ((w,h),_)=m.sample(now+Duration::from_millis(ms));
                    assert!(w.abs_diff(from.0)>=previous.0.abs_diff(from.0));
                    assert!(h.abs_diff(from.1)>=previous.1.abs_diff(from.1));
                    previous=(w,h);
                    assert!((from.0.min(to.0)..=from.0.max(to.0)).contains(&w));
                    assert!((from.1.min(to.1)..=from.1.max(to.1)).contains(&h));
                    let x=f64::from(w-from.0)/f64::from(to.0-from.0);
                    let y=f64::from(h-from.1)/f64::from(to.1-from.1);
                    assert!((x-y).abs()<0.01);
                    let frame=placement.frame(w,h);
                    assert_eq!(work.constrain(frame),frame);
                    assert!(frame.h<=496);
                }
                let late=m.sample(now+Duration::from_millis(144)).0;
                let almost=m.sample(now+Duration::from_millis(176)).0;
                assert!(late.1.abs_diff(to.1)>almost.1.abs_diff(to.1));
                assert!(almost.1.abs_diff(to.1)>0);
                assert_eq!(m.sample(now+Duration::from_millis(FIT_TIME_MS)),(to,None));
                assert!(JointSize::retarget(Some(m),to,to,now+Duration::from_millis(176),96).is_none());
            }
        }
        #[test]
        fn reflow_and_reversal_inherit_both_velocities_when_safe(){
            let now=Instant::now();
            let closed=(232,185);
            let target=(430,500);
            let first=JointSize::retarget(None,closed,target,now,96).unwrap();
            let midway=now+Duration::from_millis(80);
            let (actual,_)=first.sample(midway);
            let ((_,vx),(_,vy))=first.state(midway);
            assert_eq!(JointSize::retarget(Some(first),actual,target,midway,96),Some(first));
            for dest in [(430,540),closed] {
                let next=JointSize::retarget(Some(first),actual,dest,midway,96).unwrap();
                assert_eq!(next.sample(midway).0,actual);
                let ((x,dx),(y,dy))=next.state(midway);
                assert_eq!((x,y),(f64::from(actual.0),f64::from(actual.1)));
                assert!((dx-vx).abs()<1.0e-9&&(dy-vy).abs()<1.0e-9);
                // Both axes turn before 1/ω and finish together; no
                // destination crossing even at subpixel precision.
                let mut farthest=(0.0f64,0.0f64);
                for tenth_ms in 1..=1920 {
                    let t=midway+Duration::from_micros(tenth_ms*100);
                    let ((px,sx),(py,sy))=next.state(t);
                    if dest==closed {
                        assert!(px>=f64::from(dest.0)&&py>=f64::from(dest.1));
                        farthest.0=farthest.0.max(px-f64::from(actual.0));
                        farthest.1=farthest.1.max(py-f64::from(actual.1));
                        if tenth_ms>=334 {assert!(sx<=0.0&&sy<=0.0);}
                    }else{
                        assert!(px<=f64::from(dest.0)&&py<=f64::from(dest.1));
                        assert!(sx>=0.0&&sy>=0.0);
                    }
                }
                if dest==closed{
                    assert!(farthest.0>0.5&&farthest.1>0.5);
                    assert!(farthest.0<=MAX_REVERSAL_DIP&&farthest.1<=MAX_REVERSAL_DIP);
                }
                assert_eq!(next.sample(midway+Duration::from_millis(FIT_TIME_MS)),(dest,None));
            }
        }

        #[test]
        fn fast_reversal_is_bounded_by_dpi_and_available_room(){
            let now=Instant::now();
            for (dpi,limit) in [(96,12.0),(144,18.0),(192,24.0)] {
                let prior=JointSize{from:(270,240),to:(430,700),velocity:(1e5,1e5),started:now};
                // Width has only two pixels left before the previous target;
                // height has enough clearance but shares the same brake.
                let (current,to)=((428,400),(348,260));
                let back=JointSize::retarget(Some(prior),current,to,now,dpi).unwrap();
                assert!(back.velocity.0>0.0&&back.velocity.0<1e5);
                assert!((back.velocity.0-back.velocity.1).abs()<1.0e-9);
                for ms in 0..=FIT_TIME_MS {
                    let ((x,_),(y,_))=back.state(now+Duration::from_millis(ms));
                    assert!((f64::from(to.0)..=430.0).contains(&x));
                    assert!((f64::from(to.1)..=400.0+limit).contains(&y));
                }
                let unrestricted=retarget_velocity(400,260,700,1e5,limit);
                let excursion=reversal_excursion(140.0,unrestricted);
                assert!((limit-0.001..=limit).contains(&excursion));
                assert_eq!(retarget_velocity(428,348,428,1e5,limit),0.0);
                assert_eq!(retarget_velocity(400,404,700,1e5,limit),120.0);
            }
        }
    }
}

#[cfg(windows)]
mod app {
use super::{engine,explorer_ipc,history,link_health,settings,tray_badge};
use std::collections::VecDeque;
use std::path::PathBuf;
use std::sync::{Arc,Mutex,OnceLock};
use std::time::{Duration,Instant,SystemTime,UNIX_EPOCH};
use super::window_geometry::{COMPACT_DIP,JointSize as FitSize,Placement as FitPlacement,Rect as FitRect,Request as FitRequest,Work as FitWork};
use super::outline::windows::Outline;
use tauri::{
    AppHandle, DragDropEvent, Emitter, Manager, State, WebviewUrl,
    WebviewWindow, WebviewWindowBuilder, WindowEvent,
};
use tauri::menu::{Menu,MenuItem};
use tauri::tray::{MouseButton, MouseButtonState, TrayIconBuilder, TrayIconEvent};
use tauri_plugin_dialog::DialogExt;
use windows_sys::Win32::Foundation::{HWND,RECT};
use windows_sys::Win32::Graphics::Gdi::{GetMonitorInfoW,MonitorFromWindow,MONITORINFO,MONITOR_DEFAULTTONEAREST};
use windows_sys::Win32::UI::HiDpi::GetDpiForWindow;
use windows_sys::Win32::Graphics::Dwm::DwmSetWindowAttribute;
use windows_sys::Win32::System::Registry::{RegGetValueW,HKEY_CURRENT_USER,HKEY_LOCAL_MACHINE,RRF_RT_REG_DWORD,RRF_RT_REG_SZ,RRF_SUBKEY_WOW6432KEY};
use windows_sys::Win32::UI::Accessibility::{HIGHCONTRASTW,HCF_HIGHCONTRASTON};
use windows_sys::Win32::UI::Shell::ShellExecuteW;
use windows_sys::Win32::UI::WindowsAndMessaging::{
    GetSystemMetrics,GetWindowRect,IsIconic,SetWindowPos,SystemParametersInfoW,SM_REMOTESESSION,SPI_GETCLIENTAREAANIMATION,SPI_GETHIGHCONTRAST,
    SWP_NOACTIVATE,SWP_NOOWNERZORDER,SWP_NOZORDER,
    MessageBoxW, IDYES, MB_ICONERROR,MB_ICONWARNING, MB_OK,MB_YESNO,SW_SHOWNORMAL,
};

const PROJECT:&str="https://github.com/nnnut-Zhou/minio-drop-link";
const RELEASES:&str="https://github.com/nnnut-Zhou/minio-drop-link/releases";
const CONTACT_EMAIL:&str="leechou1212@foxmail.com";
const RUNTIME_HELP:&str="https://developer.microsoft.com/microsoft-edge/webview2/#download";
type Answer<T>=Result<T,String>;
struct AppState {
    preferences:Mutex<Answer<settings::Settings>>,
    engine:engine::Engine,
    restore_lock:Mutex<()>,
    runtime:Mutex<Runtime>,
    history:Arc<OnceLock<Answer<history::History>>>,
    history_root:PathBuf,
    explorer_notices:Mutex<VecDeque<ExplorerNotice>>,
}
struct Runtime { glass:bool, fit:FitControl }
#[derive(Default)]
struct FitControl {
    wanted:FitRequest,
    revision:u64,
    launch_id:u64,
    active:Option<u64>,
    snap:bool,
    deferred:bool,
    placement:Option<FitPlacement>,
    outline:Option<Arc<Outline>>,
}
#[derive(serde::Serialize)]
struct ExplorerNotice { kind:&'static str, detail:Option<String> }
#[derive(serde::Serialize)]
#[serde(rename_all="camelCase")]
struct View {
    #[serde(flatten)] settings:settings::SettingsView,
    installed:bool,
    startup:bool,
    glass:bool,
}
fn w(s:&str)->Vec<u16>{s.encode_utf16().chain(Some(0)).collect()}
fn open(url:&str)->Answer<()> {
    let action=w("open");let url=w(url);
    let ret=unsafe{ShellExecuteW(std::ptr::null_mut(),action.as_ptr(),url.as_ptr(),std::ptr::null(),std::ptr::null(),SW_SHOWNORMAL)};
    if ret as isize>32 {Ok(())}else{Err("无法打开系统浏览器".into())}
}
fn native_message(title:&str,detail:&str,flags:u32)->i32 {
    let title=w(title);let detail=w(detail);
    unsafe{MessageBoxW(std::ptr::null_mut(),detail.as_ptr(),title.as_ptr(),flags)}
}
fn has_runtime()->bool {
    let path=w(r"SOFTWARE\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}");
    let pv=w("pv");
    [(HKEY_LOCAL_MACHINE,RRF_RT_REG_SZ|RRF_SUBKEY_WOW6432KEY),(HKEY_CURRENT_USER,RRF_RT_REG_SZ)].into_iter().any(|(h,flags)|{
        let mut buf=[0u16;128];let mut bytes=std::mem::size_of_val(&buf) as u32;
        let ret=unsafe{RegGetValueW(h,path.as_ptr(),pv.as_ptr(),flags,std::ptr::null_mut(),buf.as_mut_ptr().cast(),&mut bytes)};
        ret==0 && String::from_utf16_lossy(&buf[..((bytes/2) as usize).saturating_sub(1).min(buf.len())])
           .split('.').any(|v|v.parse::<u32>().unwrap_or(0)>0)
    })
}
// Experimental native compositor comparison; normal launches stay unchanged.
// Do not treat an accepted composition request as evidence of real desktop blur.
fn accent_probe(hwnd:HWND, mode:&str)->bool {
    use windows_sys::Win32::System::LibraryLoader::{GetModuleHandleW,GetProcAddress};
    #[repr(C)]
    struct Accent {state:i32,flags:u32,tint:u32,animation:u32}
    #[repr(C)]
    struct Attribute {key:i32,data:*mut std::ffi::c_void,size:usize}
    let state=match mode {"accent"=>4,"blur"=>3,"off"=>0,_=>return false};
    let module_name=w("user32.dll");
    let module=unsafe{GetModuleHandleW(module_name.as_ptr())};
    if module.is_null(){return false;}
    let Some(raw)= (unsafe{GetProcAddress(module,b"SetWindowCompositionAttribute\0".as_ptr())}) else {return false;};
    // This legacy attribute is a QA experiment, not a shipping compatibility promise.
    type Set = unsafe extern "system" fn(HWND,*mut Attribute)->i32;
    let set:Set=unsafe{std::mem::transmute(raw)};
    let tint=if state==4{0x30909090}else{0};
    let mut policy=Accent{state,flags:0,tint,animation:0};
    let mut data=Attribute{key:19,data:(&mut policy as *mut Accent).cast(),size:std::mem::size_of::<Accent>()};
    unsafe{set(hwnd,&mut data)!=0}
}
// Preview policy checks the actual native hit region, without reading the
// desktop or inspecting any other process/window. Region equality is not
// evidence that the DWM material is visibly clipped: verify that on Windows.
fn accent_with_native_clip(hwnd:HWND)->bool {
    use windows_sys::Win32::Graphics::Gdi::{CreateRectRgn,DeleteObject,EqualRgn,GetWindowRgn,SetWindowRgn,HRGN};
    struct Region(HRGN);
    impl Drop for Region {
        fn drop(&mut self){if !self.0.is_null(){unsafe{DeleteObject(self.0);}}}
    }
    impl Region {
        fn read(hwnd:HWND)->Option<Self>{
            let native=Self(unsafe{CreateRectRgn(0,0,0,0)});
            // ERROR=0; NULLREGION=1. A drawable native region must be nonempty.
            if native.0.is_null()||unsafe{GetWindowRgn(hwnd,native.0)}<=1{return None;}
            Some(native)
        }
        fn unchanged(&self,hwnd:HWND)->bool{
            Self::read(hwnd).is_some_and(|after|unsafe{EqualRgn(self.0,after.0)}!=0)
        }
        fn restore(mut self,hwnd:HWND){
            if unsafe{SetWindowRgn(hwnd,self.0,1)}!=0{
                // HWND owns the shape after SetWindowRgn succeeds.
                self.0=std::ptr::null_mut();
            }
        }
    }
    let Some(before)=Region::read(hwnd) else{return false;};
    if accent_probe(hwnd,"accent")&&before.unchanged(hwnd){return true;}
    let _=accent_probe(hwnd,"off");
    if !before.unchanged(hwnd){before.restore(hwnd);}
    false
}
fn glass_effect(window:&WebviewWindow, custom_outline:bool)->bool {
    let key=w(r"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize");let setting=w("EnableTransparency");
    let mut enabled=1u32;let mut bytes=4;
    let mut contrast:HIGHCONTRASTW=unsafe{std::mem::zeroed()};
    contrast.cbSize=std::mem::size_of::<HIGHCONTRASTW>() as u32;
    let contrast_ok=unsafe{SystemParametersInfoW(SPI_GETHIGHCONTRAST,contrast.cbSize,(&mut contrast as *mut HIGHCONTRASTW).cast(),0)}!=0;
    // Keep ordinary fallback behavior unchanged. For the private experiment,
    // unavailable or malformed system transparency preference fails closed.
    let setting_ok=unsafe{RegGetValueW(HKEY_CURRENT_USER,key.as_ptr(),setting.as_ptr(),RRF_RT_REG_DWORD,std::ptr::null_mut(),(&mut enabled as *mut u32).cast(),&mut bytes)}==0&&bytes==4;
    let Ok(handle)=window.hwnd() else{return false;};let handle=handle.0 as HWND;
    let radius=if custom_outline {1i32} else {2i32}; // native fallback only if Win32 clipping fails
    let no_system_border=0xFFFFFFFE_u32;
    // A correct HWND hit region does not guarantee that the system backdrop
    // respects it. A desktop test showed an unclipped rectangular backdrop.
    // Keep normal use opaque, even if the shell falls back to system corners.
    // Engineering builds only: explicit one-run probe, never saved by the app.
    let preview=cfg!(feature="experimental-desktop-glass")&&{
        let mut args=std::env::args_os().skip(1);
        args.next().is_some_and(|a|a=="--test-window-glass")&&args.next().is_none()
    };
    let effects_allowed=enabled!=0&&contrast_ok&&contrast.dwFlags&HCF_HIGHCONTRASTON==0&&
        unsafe{GetSystemMetrics(SM_REMOTESESSION)}==0;
    let mode=1i32; // DWMSBT_NONE: ordinary launches stay solid.
    unsafe {
        DwmSetWindowAttribute(handle,33,(&radius as *const i32).cast(),4);
        DwmSetWindowAttribute(handle,34,(&no_system_border as *const u32).cast(),4);
        let result=DwmSetWindowAttribute(handle,38,(&mode as *const i32).cast(),4);
        if preview {
            // Require the modern DWM response, explicit Windows transparency,
            // and a preserved native hit region. Do not infer visual success.
            if custom_outline&&effects_allowed&&setting_ok&&result>=0&&accent_with_native_clip(handle) {
                return true;
            }
            let _=accent_probe(handle,"off");
            return false;
        }
        if custom_outline&&enabled!=0&&contrast_ok&&contrast.dwFlags&HCF_HIGHCONTRASTON==0&&
           std::env::var("GITHUB_ACTIONS").as_deref()==Ok("true")&&
           std::env::var("MINIODROPLINK_UPGRADE_QA").as_deref()==Ok("1") {
            if let Ok(probe)=std::env::var("MINIODROPLINK_GLASS_PROBE") {
                return probe!="off"&&accent_probe(handle,&probe);
            }
        }
        false
    }
}
const FIT_STEP:Duration=Duration::from_millis(16);
#[derive(Clone,Copy)]
struct FitMotion { last:FitRect,size:FitSize }

fn native_motion_allowed()->bool {
    let mut enabled=1i32;
    let found=unsafe{SystemParametersInfoW(SPI_GETCLIENTAREAANIMATION,0,(&mut enabled as *mut i32).cast(),0)};
    // If Windows cannot report the setting, the WebView preference still applies.
    found==0||enabled!=0
}

fn fit_rect(rect:RECT)->FitRect {
    FitRect{x:rect.left,y:rect.top,w:rect.right.saturating_sub(rect.left),h:rect.bottom.saturating_sub(rect.top)}
}
fn read_fit_geometry(hwnd:HWND)->Option<(FitRect,FitWork)> {
    let mut rect:RECT=unsafe{std::mem::zeroed()};
    let mut monitor:MONITORINFO=unsafe{std::mem::zeroed()};
    monitor.cbSize=std::mem::size_of::<MONITORINFO>() as u32;
    let active=unsafe{MonitorFromWindow(hwnd,MONITOR_DEFAULTTONEAREST)};
    if active.is_null()||unsafe{GetWindowRect(hwnd,&mut rect)==0||GetMonitorInfoW(active,&mut monitor)==0}{return None;}
    let dpi=unsafe{GetDpiForWindow(hwnd)};
    let bounds=fit_rect(monitor.rcWork);
    if bounds.w<1||bounds.h<1{return None;}
    Some((fit_rect(rect),FitWork{bounds,dpi:if dpi==0{96}else{dpi}}))
}
fn release_fit(app:&AppHandle,ticket:u64){
    let s=app.state::<AppState>();
    if let Ok(mut r)=s.runtime.lock(){if r.fit.active==Some(ticket){r.fit.active=None;}};
}
fn queue_fit(app:&AppHandle,window:&WebviewWindow,request:Option<FitRequest>,snap:bool)->Answer<()>{
    let ticket={
        let s=app.state::<AppState>();
        let mut r=s.runtime.lock().map_err(|_|"窗口暂不可用")?;
        let f=&mut r.fit;
        if let Some(request)=request {
            let wanted=request.normalized();
            if wanted==f.wanted&&!snap&&!f.deferred{return Ok(());}
            f.wanted=wanted;
        }
        f.revision=f.revision.wrapping_add(1);
        f.snap|=snap;
        f.deferred=false;
        if f.active.is_some(){return Ok(());}
        f.launch_id=f.launch_id.wrapping_add(1);
        f.active=Some(f.launch_id);
        f.launch_id
    };
    // At most one in-flight frame. UI callbacks never sleep/wait on the worker,
    // and a settled layout does not keep a timer or window-geometry polling.
    let (host,view)=(app.clone(),window.clone());
    if std::thread::Builder::new().name("mdl-window-fit".into()).spawn(move||{
        let mut motion=None;
        loop {
            let began=Instant::now();
            let (reply,recv)=std::sync::mpsc::sync_channel(1);
            let (a,w)=(host.clone(),view.clone());
            if host.run_on_main_thread(move||{
                let _=reply.send(fit_frame(&a,&w,ticket,motion));
            }).is_err(){break;}
            match recv.recv_timeout(Duration::from_secs(2)){
                Ok(Some(next))=>motion=next,
                _=>break,
            }
            std::thread::sleep(FIT_STEP.saturating_sub(began.elapsed()));
        }
        release_fit(&host,ticket);
    }).is_err(){
        release_fit(app,ticket);
        return Err("无法调整窗口".into());
    }
    Ok(())
}
// None means done; a new request arriving during the frame returns Some(None).
fn fit_frame(app:&AppHandle,window:&WebviewWindow,ticket:u64,prior:Option<FitMotion>)->Option<Option<FitMotion>>{
    let s=app.state::<AppState>();
    let (wanted,revision,snap,previous_place,outline)={
        let mut r=s.runtime.lock().ok()?;
        let f=&mut r.fit;
        if f.active!=Some(ticket){return None;}
        (f.wanted,f.revision,std::mem::take(&mut f.snap),f.placement,f.outline.clone())
    };
    let hwnd=window.hwnd().ok()?.0 as HWND;
    if unsafe{IsIconic(hwnd)}!=0{
        if let Ok(mut r)=s.runtime.lock(){
            if r.fit.active==Some(ticket){r.fit.deferred=true;r.fit.active=None;}
        }
        return None;
    }
    let (at,work)=read_fit_geometry(hwnd)?;
    let place=FitPlacement::observe(previous_place,at,work);
    let target=place.target(wanted);
    let snap=snap||wanted.reduce_motion||previous_place.is_some_and(|p|p.work!=work);
    let continued=prior.filter(|p|p.last==at);
    let current=(at.w,at.h);
    let end=(target.w,target.h);
    let mut active=None;
    let next=if !snap&&current!=end&&native_motion_allowed() {
        let now=Instant::now();
        // Retarget the pair from the last actual HWND frame, not the old
        // logical endpoint. Repeated identical target reports keep the clock.
        let size=FitSize::retarget(continued.map(|p|p.size),current,end,now,work.dpi);
        let ((w,h),size)=size.map_or((end,None),|m|m.sample(now));
        let frame=place.frame(w,h);
        active=size.map(|size|FitMotion{last:frame,size});
        frame
    }else{target};
    // SetWindowPos and SetWindowRgn can reenter resize/DPI handlers; hold
    // no runtime lock. Refresh the squircle for the frame we actually applied.
    let applied=if next==at{at}else if unsafe{SetWindowPos(hwnd,std::ptr::null_mut(),next.x,next.y,next.w,next.h,
        SWP_NOACTIVATE|SWP_NOZORDER|SWP_NOOWNERZORDER)}!=0 {
        if let Some(outline)=outline { outline.refresh(hwnd); }
        next
    }else{active=None;at};
    let mut r=s.runtime.lock().ok()?;
    if r.fit.active!=Some(ticket){return None;}
    r.fit.placement=Some(place.applied(applied));
    if active.is_none()&&r.fit.revision==revision{
        r.fit.active=None;
        None
    }else{Some(active)}
}
fn state_view(s:&AppState)->Answer<View>{
    let preferences=s.preferences.lock().map_err(|_|"设置暂不可用")?;
    let prefs=preferences.as_ref().map_err(Clone::clone)?;
    let glass=s.runtime.lock().map_err(|_|"窗口暂不可用")?.glass;
    Ok(View{settings:prefs.view(),installed:settings::is_installed(),startup:settings::startup_enabled(),glass})
}
fn mutate<F:FnOnce(&mut settings::Settings)->Answer<()>>(s:&AppState, f:F)->Answer<View>{
    {
        let mut p=s.preferences.lock().map_err(|_|"设置暂不可用")?;
        f(p.as_mut().map_err(|e|e.clone())?)?;
    }
    state_view(s)
}
#[tauri::command] fn bootstrap(s:State<'_,AppState>)->Answer<View>{state_view(&s)}
#[derive(serde::Serialize)]
struct TemplateCredentials { access:String, secret:String }
impl Drop for TemplateCredentials {
    fn drop(&mut self){use zeroize::Zeroize; self.access.zeroize();self.secret.zeroize();}
}
#[tauri::command] fn template_credentials(window:WebviewWindow,s:State<'_,AppState>,id:String)->Answer<TemplateCredentials>{
    if window.label()!="main"{return Err("仅能在上传模板编辑器中读取密钥。".into());}
    let state=s.preferences.lock().map_err(|_|"设置暂不可用")?;
    let prefs=state.as_ref().map_err(Clone::clone)?;
    let row=prefs.templates.iter().find(|t|t.template_id==id).ok_or("找不到该上传模板。")?;
    Ok(TemplateCredentials{access:row.profile.access.clone(),secret:row.profile.secret.clone()})
}
#[tauri::command] fn save_template(s:State<'_,AppState>,draft:settings::TemplateInput)->Answer<View>{mutate(&s,|p|p.save_template_input(draft))}
#[tauri::command] fn select_template(s:State<'_,AppState>,value:String)->Answer<View>{mutate(&s,|p|p.select_template(&value))}
#[tauri::command] fn reorder_templates(s:State<'_,AppState>,ordered_ids:Vec<String>,confirm_default:bool)->Answer<View>{
    mutate(&s,|prefs|prefs.reorder_templates(ordered_ids,confirm_default))
}
#[tauri::command] fn delete_template(s:State<'_,AppState>,id:String,confirm_default:bool)->Answer<View>{
    mutate(&s,|prefs|prefs.delete_template(&id,confirm_default))
}
#[tauri::command] fn set_explorer_default(s:State<'_,AppState>,value:Option<String>)->Answer<View>{
    mutate(&s,|prefs|prefs.set_explorer_default(value.as_deref()))
}
#[tauri::command] fn take_explorer_notices(s:State<'_,AppState>)->Vec<ExplorerNotice>{
    s.explorer_notices.lock().map(|mut queue|queue.drain(..).collect()).unwrap_or_default()
}
#[tauri::command] fn set_always_on_top(window:WebviewWindow,s:State<'_,AppState>,value:bool)->Answer<bool>{
    let mut preferences=s.preferences.lock().map_err(|_|"设置暂不可用")?;
    let prefs=preferences.as_mut().map_err(|e|e.clone())?;
    let previous=prefs.always_on_top;
    if previous==value{return Ok(value);}
    window.set_always_on_top(value).map_err(|_|"无法更改窗口置顶")?;
    if let Err(e)=prefs.set_always_on_top(value){
        let _=window.set_always_on_top(previous);
        return Err(e)
    }
    Ok(value)
}
#[tauri::command] fn set_close(s:State<'_,AppState>,value:settings::CloseBehavior)->Answer<View>{mutate(&s,|p|p.set_close_behavior(value))}
#[tauri::command] fn set_theme(s:State<'_,AppState>,value:settings::Theme)->Answer<View>{mutate(&s,|p|p.set_theme(value))}
#[tauri::command] fn set_startup(s:State<'_,AppState>,value:bool)->Answer<View>{settings::set_startup(value)?;state_view(&s)}
#[tauri::command] fn fit_window(window:WebviewWindow,app:AppHandle,settings:bool,home_height:u32,expanded:bool,reduce_motion:bool)->Answer<()> {
    queue_fit(&app,&window,Some(FitRequest{settings,height:home_height,expanded,reduce_motion}),false)
}
#[tauri::command] fn minimize_window(window:WebviewWindow)->Answer<()>{window.minimize().map_err(|_|"无法最小化窗口".into())}
#[derive(serde::Serialize)]
#[serde(rename_all="camelCase")]
struct AboutInfo { name:String, version:String }
#[tauri::command] fn about_info(app:AppHandle)->AboutInfo {
    let info=app.package_info();
    AboutInfo{name:info.name.clone(),version:info.version.to_string()}
}
#[tauri::command] fn open_contact_email()->Answer<()>{
    open(&format!("mailto:{CONTACT_EMAIL}")).map_err(|_|"无法打开系统邮件客户端".into())
}
#[tauri::command] fn open_project()->Answer<()>{open(PROJECT)}
#[tauri::command] fn open_updates()->Answer<()>{open(RELEASES)}
fn resolved_profile(q:&settings::Profile,name:Option<String>)->engine::Profile {
    engine::Profile{upload:q.upload.clone(),download:q.download.clone(),access:q.access.clone(),secret:q.secret.clone(),
        bucket:q.bucket.clone(),prefix:q.prefix.clone(),expiry:q.expiry.clone(),template_name:name}
}
fn profile(s:&AppState)->Answer<Option<engine::Profile>>{
    let prefs=s.preferences.lock().map_err(|_|"设置暂不可用")?;
    let p=prefs.as_ref().map_err(Clone::clone)?;
    Ok(p.active_profile().map(|q|resolved_profile(q,p.selected_template.clone())))
}
fn explorer_profile(s:&AppState)->Answer<Option<engine::Profile>>{
    let prefs=s.preferences.lock().map_err(|_|"设置暂不可用")?;
    let p=prefs.as_ref().map_err(Clone::clone)?;
    Ok(p.explorer_profile().map(|chosen|resolved_profile(&chosen.profile,Some(chosen.name.clone()))))
}
fn enqueue_profile(s:&AppState,paths:Vec<PathBuf>,p:engine::Profile)->Answer<&'static str>{
    if paths.is_empty(){return Ok("empty");}
    // Follow the explicitly configured transport; never retry over a different scheme.
    s.engine.enqueue(paths,p)?;
    Ok("queued")
}
fn enqueue(s:&AppState,paths:Vec<PathBuf>)->Answer<&'static str>{
    if paths.is_empty(){return Ok("empty");}
    let p=match profile(s)?{Some(p)=>p,None=>return Ok("setup")};
    enqueue_profile(s,paths,p)
}
fn explorer_notice(app:&AppHandle,s:&AppState,kind:&'static str,detail:Option<String>) {
    if let Ok(mut out)=s.explorer_notices.lock() {
        if out.len()>=12 {out.pop_front();}
        out.push_back(ExplorerNotice{kind,detail});
    }
    let _=app.emit("mdl://explorer",());
}
fn explorer_worker(app:AppHandle,listener:Option<explorer_ipc::Listener>,initial:Option<Vec<PathBuf>>) {
    let mut first=initial;
    loop {
        let Some(s)=app.try_state::<AppState>() else{return;};
        let incoming=if let Some(mut files)=first.take(){
            if let Some(mut later)=listener.as_ref().and_then(|pipe|pipe.wait_take_batch(Duration::from_millis(320))){
                files.append(&mut later);
            }
            let mut seen=std::collections::HashSet::new();
            files.retain(|file|seen.insert(file.clone()));
            Some(files)
        }else if let Some(pipe)=listener.as_ref(){
            pipe.wait_take_batch(Duration::from_secs(20))
        }else{return;};
        let Some(files)=incoming else{continue;};
        if files.is_empty(){continue;}
        // The explicit default is captured once for this submission, and then
        // handed to the same FIFO that accepts drag-and-drop and file picker.
        let p=match explorer_profile(&s) {
            Ok(Some(p))=>p,
            Ok(None)=>{restore(&app);explorer_notice(&app,&s,"setup",Some("文件尚未上传，请先设置默认模板。".into()));continue;},
            Err(e)=>{restore(&app);explorer_notice(&app,&s,"setup",Some(e));continue;}
        };
        if let Err(e)=explorer_ipc::validate_files(&files){
            restore(&app);explorer_notice(&app,&s,"error",Some(e));continue;
        }
        let busy=s.engine.is_running();
        match enqueue_profile(&s,files,p){
            Ok(_) if busy&&app.get_webview_window("main").is_some_and(|w|w.is_visible().unwrap_or(false))=>{
                explorer_notice(&app,&s,"notice",Some("文件已排队".into()));
            }
            Ok(_)=>{},
            Err(e)=>{restore(&app);explorer_notice(&app,&s,"error",Some(e));}
        }
    }
}
#[tauri::command] async fn pick_files(window:WebviewWindow,app:AppHandle)->Answer<&'static str>{
    let host=app.clone();
    let paths=tauri::async_runtime::spawn_blocking(move || {
        host.dialog().file().set_parent(&window).blocking_pick_files().unwrap_or_default()
          .into_iter().filter_map(|p|p.into_path().ok()).collect::<Vec<_>>()
    }).await.map_err(|_|"无法打开选择文件窗口")?;
    tauri::async_runtime::spawn_blocking(move||{let s=app.state::<AppState>();enqueue(&s,paths)})
        .await.map_err(|_|"无法读取入队文件".to_owned())?
}
#[tauri::command] fn queue_state(s:State<'_,AppState>)->engine::Snapshot{s.engine.snapshot()}
#[tauri::command] fn stop_queue(s:State<'_,AppState>){s.engine.stop();}
#[tauri::command] fn dismiss_failed_transfer(s:State<'_,AppState>,id:String)->bool{s.engine.dismiss_failed_transfer(&id)}
fn unix(t:SystemTime)->Option<i64>{
    i64::try_from(t.duration_since(UNIX_EPOCH).ok()?.as_secs()).ok()
}
fn unix_now()->Answer<i64>{unix(SystemTime::now()).ok_or_else(||"无法读取本机时间。".into())}
fn history_open<'a>(store:&'a OnceLock<Answer<history::History>>,root:&std::path::Path)->Answer<&'a history::History>{
    store.get_or_init(||history::History::open(root)).as_ref().map_err(Clone::clone)
}
fn history_in(s:&AppState)->Answer<&history::History>{history_open(&s.history,&s.history_root)}
fn archive_link(h:&history::History,complete:engine::CompletedLink)->Answer<()>{
    let time=unix_now()?;
    let expiry=unix(complete.expires_at);
    h.record_success(history::CompletedLink{
        id:complete.id,file_name:complete.filename,source_path:Some(complete.source_path),
        template_name:complete.template_name.unwrap_or_else(||"未命名模板".into()),
        url:complete.signed_url,completed_at:time,expires_at:expiry,
        target:history::Target{upload:Some(complete.upload),download:complete.download,bucket:complete.bucket,
            prefix:complete.prefix,object_key:complete.object_key},
    })
}
#[tauri::command] async fn history_recent(app:AppHandle)->Answer<Vec<history::RecordView>> {
    tauri::async_runtime::spawn_blocking(move|| {
        history_in(app.state::<AppState>().inner())?.recent(unix_now()?)
    }).await.map_err(|_|"无法读取历史记录".to_owned())?
}
#[tauri::command] async fn history_home(app:AppHandle,cursor:Option<String>)->Answer<history::HomePage> {
    tauri::async_runtime::spawn_blocking(move|| {
        history_in(app.state::<AppState>().inner())?.home_page(cursor.as_deref(),unix_now()?)
    }).await.map_err(|_|"无法读取首页记录".to_owned())?
}
#[tauri::command] async fn history_home_clear(app:AppHandle)->Answer<history::HomeClear> {
    tauri::async_runtime::spawn_blocking(move|| {
        history_in(app.state::<AppState>().inner())?.clear_home()
    }).await.map_err(|_|"无法清空首页显示".to_owned())?
}
#[tauri::command] async fn history_day_counts(app:AppHandle,query:history::HistoryDaysQuery)->Answer<Vec<usize>> {
    tauri::async_runtime::spawn_blocking(move|| {
        history_in(app.state::<AppState>().inner())?.day_counts(query)
    }).await.map_err(|_|"无法读取历史日期计数".to_owned())?
}
#[tauri::command] async fn history_list(app:AppHandle,query:history::HistoryQuery)->Answer<history::HistoryPage> {
    tauri::async_runtime::spawn_blocking(move|| {
        history_in(app.state::<AppState>().inner())?.list(query,unix_now()?)
    }).await.map_err(|_|"无法读取历史记录".to_owned())?
}
#[tauri::command] async fn history_copy(app:AppHandle,id:String)->Answer<()>{
    tauri::async_runtime::spawn_blocking(move|| {
        copy(history_in(app.state::<AppState>().inner())?.copyable_url(&id,unix_now()?)?)
    }).await.map_err(|_|"无法复制历史链接".to_owned())?
}
#[tauri::command] async fn history_source(app:AppHandle,id:String)->Answer<Option<String>> {
    tauri::async_runtime::spawn_blocking(move|| {
        history_in(app.state::<AppState>().inner())?.source_path(&id)
            .map(|path|path.and_then(|p|p.into_os_string().into_string().ok()))
    }).await.map_err(|_|"无法读取源文件位置".to_owned())?
}
#[tauri::command] async fn history_reveal_source(app:AppHandle,id:String)->Answer<()> {
    tauri::async_runtime::spawn_blocking(move|| {
        let path=history_in(app.state::<AppState>().inner())?.source_path(&id)?
            .ok_or_else(||"这条旧记录没有保存源文件位置。".to_owned())?;
        super::reveal_source::open(path)
    }).await.map_err(|_|"无法在文件资源管理器中定位".to_owned())?
}
#[tauri::command] async fn history_check(app:AppHandle,id:String)->Answer<link_health::LinkCheck>{
    tauri::async_runtime::spawn_blocking(move|| {
        let s=app.state::<AppState>();
        let h=history_in(s.inner())?;
        let target=h.target(&id)?;
        let value=zeroize::Zeroizing::new(h.inspect_url(&id)?);
        let result=link_health::check(&value,&target.download,&target.bucket,&target.prefix,Some(&target.object_key),true)
            .map_err(|e|match e {
                link_health::LinkInputError::ObjectMismatch=>"这种对象路径不适合安全地联网验证，仍可在记录中查看到期时间。".to_owned(),
                other=>other.to_string(),
            })?;
        use link_health::ProbeStatus::*;
        let status=match result.probe.status {
            PartialContent=>Some(history::CheckStatus::Available),
            NotFound=>Some(history::CheckStatus::Missing),
            NotRequested|SkippedOutsideTimeWindow|UnsupportedSignedHeaders=>None,
            _=>Some(history::CheckStatus::Unknown)
        };
        if let Some(status)=status {
            // Failure to persist a result never falsifies the live probe already returned.
            if h.record_check(&id,history::Check{status,checked_at:unix_now()?}).is_ok(){let _=app.emit("mdl://history",());}
        }
        Ok(result)
    }).await.map_err(|_|"无法完成历史链接检查".to_owned())?
}
#[tauri::command] async fn check_link(app:AppHandle,template_id:String,link:String,probe:bool)->Answer<link_health::LinkCheck> {
    tauri::async_runtime::spawn_blocking(move|| {
        let link=zeroize::Zeroizing::new(link);
        let s=app.state::<AppState>();
        let (endpoint,bucket,prefix)={
            let store=s.preferences.lock().map_err(|_|"设置暂不可用")?;
            let prefs=store.as_ref().map_err(Clone::clone)?;
            let p=&prefs.templates.iter().find(|t|t.template_id==template_id).ok_or("找不到该上传模板。")?.profile;
            (p.download.clone(),p.bucket.clone(),p.prefix.clone())
        };
        link_health::check(&link,&endpoint,&bucket,&prefix,None,probe).map_err(|e|e.to_string())
    }).await.map_err(|_|"无法完成链接检查".to_owned())?
}
#[derive(serde::Deserialize)]
struct ConnectionDraft {
    upload:String, access:String, secret:String, bucket:String,
}
#[tauri::command] async fn test_template_connection(app:AppHandle,template:ConnectionDraft)->Answer<engine::ConnectionResult>{
    tauri::async_runtime::spawn_blocking(move||{
        let profile=engine::Profile{download:template.upload.clone(),upload:template.upload,access:template.access,
            secret:template.secret,bucket:template.bucket,prefix:String::new(),expiry:None,template_name:None};
        app.state::<AppState>().engine.test_connection(profile)
    }).await.map_err(|_|"无法完成连接测试。".to_owned())?
}
#[tauri::command] async fn read_bucket_limits(app:AppHandle,template_id:String)->Answer<engine::BucketEvidence>{
    tauri::async_runtime::spawn_blocking(move||{
        let s=app.state::<AppState>();
        let profile={
            let store=s.preferences.lock().map_err(|_|"设置暂不可用")?;
            let prefs=store.as_ref().map_err(Clone::clone)?;
            let q=&prefs.templates.iter().find(|t|t.template_id==template_id).ok_or("找不到该上传模板。")?.profile;
            engine::Profile{upload:q.upload.clone(),download:q.download.clone(),access:q.access.clone(),secret:q.secret.clone(),
                bucket:q.bucket.clone(),prefix:q.prefix.clone(),expiry:q.expiry.clone(),template_name:None}
        };
        s.engine.inspect_bucket(profile)
    }).await.map_err(|_|"无法读取桶规则".to_owned())?
}
#[tauri::command] fn retry_sign(s:State<'_,AppState>,id:String)->Answer<()>{s.engine.retry_sign(&id)}
fn copy(content:String)->Answer<()>{arboard::Clipboard::new().and_then(|mut c|c.set_text(content)).map_err(|_|"暂时无法复制".into())}
#[tauri::command] fn copy_link(s:State<'_,AppState>,id:String)->Answer<()>{copy(s.engine.link_text(&id)?)}
fn copy_completed_on_desktop(s:&AppState,window:impl FnOnce()->Option<WebviewWindow>)->Answer<()>{
    // Consume each completion exactly once, even if no WebView exists. Do not
    // ask the Win32 event loop about a window during idle WebView2 construction.
    let Some(next)=s.engine.batch_links() else{return Ok(());};
    let Some(window)=window() else{return Ok(());};
    if window.is_focused().unwrap_or(false)&&window.is_visible().unwrap_or(false)&&!window.is_minimized().unwrap_or(true){
        copy(next)?;let _=window.emit("mdl://notice","已复制");
    }
    Ok(())
}
fn hide(window:&WebviewWindow){
    let _=window.hide();
}
fn qa_restore_trace(stage:&str) {
    if std::env::var("MINIODROPLINK_UPGRADE_QA").as_deref()!=Ok("1")||
       std::env::var("GITHUB_ACTIONS").as_deref()!=Ok("true")||
       !std::env::args_os().any(|arg|arg=="--startup-restore-self-test"){return;}
    let Some(root)=std::env::var_os("RUNNER_TEMP").map(PathBuf::from).filter(|p|p.is_absolute()) else{return;};
    use std::io::Write;
    if let Ok(mut log)=std::fs::OpenOptions::new().create(true).append(true).open(root.join("mdl-tray-restore-qa.log")){
        let _=writeln!(log,"{}",stage);
    }
}
fn restore(app:&AppHandle){
    qa_restore_trace("entered-restore");
    let state=app.state::<AppState>();
    let Ok(_guard)=state.restore_lock.lock() else{return;};
    let opened=app.get_webview_window("main").map(Ok).unwrap_or_else(||make_window(app));
    if let Ok(w)=opened{
        qa_restore_trace("window-built");
        let shown=w.show().is_ok();let _=w.unminimize();let _=w.set_focus();
        qa_restore_trace(if shown{"window-shown"}else{"window-show-failed"});
    }else{
        qa_restore_trace("window-build-failed");
        let _=native_message("MinioDropLink","无法打开主窗。请检查 Microsoft Edge WebView2 Runtime。",MB_OK|MB_ICONERROR);
    }
}
fn quit(app:&AppHandle){
    if let Some(s)=app.try_state::<AppState>(){s.engine.stop();}
    app.exit(0);
}
fn close(window:&WebviewWindow,app:&AppHandle,s:&AppState){
    let behavior=s.preferences.lock().ok().and_then(|x|x.as_ref().ok().map(|p|p.close_behavior));
    match behavior {
        Some(settings::CloseBehavior::Exit)=>quit(app),
        Some(settings::CloseBehavior::Background)=>hide(window),
        Some(settings::CloseBehavior::Ask)=>{let _=window.emit("mdl://prompt","close");}
        None=>quit(app),
    }
}
#[tauri::command] fn request_close(window:WebviewWindow,app:AppHandle,s:State<'_,AppState>){close(&window,&app,&s)}
#[tauri::command] fn resolve_close(window:WebviewWindow,app:AppHandle,s:State<'_,AppState>,value:settings::CloseBehavior)->Answer<()>{
    if matches!(value,settings::CloseBehavior::Ask){return Ok(());}
    mutate(&s,|p|p.set_close_behavior(value))?;
    close(&window,&app,&s);Ok(())
}
#[derive(Default)]
struct DragCheck {
    generation:u64,
    running:bool,
    pending:Option<(u64,Vec<PathBuf>)>,
}
fn drag_check_current(state:&Mutex<DragCheck>,ticket:u64)->bool{
    state.lock().ok().is_some_and(|s|s.generation==ticket)
}
fn ordinary_drag_file(path:&std::path::Path)->bool{
    use std::os::windows::fs::MetadataExt;
    path.is_absolute()&&path.file_name().and_then(|n|n.to_str()).is_some()&&
        std::fs::symlink_metadata(path).ok().is_some_and(|m|m.is_file()&&m.file_attributes()&0x400==0)
}
fn drag_candidates(paths:&[PathBuf],fresh:impl Fn()->bool)->bool{
    !paths.is_empty()&&paths.len()<=250&&paths.iter().all(|path|fresh()&&ordinary_drag_file(path))
}
fn queue_drag_check(app:&AppHandle,view:&WebviewWindow,state:&Arc<Mutex<DragCheck>>,paths:Option<Vec<PathBuf>>){
    // Reset visual immediately on a new Enter, Leave or Drop. The real enqueue
    // path retains all its own validation and performs the actual submission.
    let _=view.emit("mdl://drag",false);
    let start={
        let Ok(mut check)=state.lock() else{return;};
        check.generation=check.generation.wrapping_add(1);
        let generation=check.generation;
        check.pending=paths.filter(|p|!p.is_empty()&&p.len()<=250).map(|p|(generation,p));
        if check.running||check.pending.is_none(){false}else{check.running=true;true}
    };
    if !start{return;}
    let (host,panel,shared)=(app.clone(),view.clone(),Arc::clone(state));
    tauri::async_runtime::spawn_blocking(move||loop{
        let (ticket,files)={
            let Ok(mut check)=shared.lock() else{return;};
            match check.pending.take(){Some(job)=>job,None=>{check.running=false;return;}}
        };
        if !drag_candidates(&files,||drag_check_current(&shared,ticket)){continue;}
        let (view,state)=(panel.clone(),Arc::clone(&shared));
        let _=host.run_on_main_thread(move||{
            // Native input events and this final publication run on the same
            // UI thread. An older result cannot override a subsequent Leave/Drop.
            if drag_check_current(&state,ticket){let _=view.emit("mdl://drag",true);}
        });
    });
}
#[cfg(test)]
#[test]
fn drag_visual_eligibility_rejects_empty_folder_mixed_and_stale_probes(){
    let root=std::env::temp_dir().join(format!("mdl-drag-{}",uuid::Uuid::new_v4().simple()));
    struct Cleanup(PathBuf);impl Drop for Cleanup{fn drop(&mut self){let _=std::fs::remove_dir_all(&self.0);}}
    std::fs::create_dir(&root).unwrap();let _cleanup=Cleanup(root.clone());
    let file=root.join("synthetic.txt");std::fs::write(&file,b"fixture").unwrap();
    assert!(drag_candidates(&[file.clone()],||true));
    assert!(!drag_candidates(&[],||true));
    assert!(!drag_candidates(&[root.clone()],||true));
    assert!(!drag_candidates(&[file.clone(),root.clone()],||true));
    assert!(!drag_candidates(&[file.clone()],||false));
    assert!(!drag_candidates(&[root.join("missing.txt")],||true));
    let link=root.join("link.txt");
    if std::os::windows::fs::symlink_file(&file,&link).is_ok(){assert!(!drag_candidates(&[link],||true));}
    let state=Mutex::new(DragCheck::default());
    assert!(drag_check_current(&state,0));state.lock().unwrap().generation=1;
    assert!(!drag_check_current(&state,0));
}
fn make_window(app:&AppHandle)->tauri::Result<WebviewWindow>{
            qa_restore_trace("window-preferences-enter");
            let always_on_top=app.state::<AppState>().preferences.lock().ok()
                .and_then(|p|p.as_ref().ok().map(|p|p.always_on_top)).unwrap_or(false);
            qa_restore_trace("window-builder-enter");
            let window=WebviewWindowBuilder::new(app,"main",WebviewUrl::App("index.html".into()))
                .title("MinioDropLink").always_on_top(always_on_top).inner_size(f64::from(COMPACT_DIP),165.0).resizable(false).maximizable(false)
                .transparent(true).background_color(tauri::window::Color(0,0,0,0)).decorations(false).shadow(false).center().visible(false)
                .on_navigation(|url|match (url.scheme(),url.host_str(),url.port()){
                    ("tauri",Some("localhost"),_)|("http"|"https",Some("tauri.localhost"),_)=>true,
                    ("http",Some("127.0.0.1"),Some(5173))=>cfg!(debug_assertions),
                    _=>false
                }).build()?;
            qa_restore_trace("window-builder-returned");
            let outline=Arc::new(Outline::new());
            let shaped=window.hwnd().ok().is_some_and(|h|outline.refresh(h.0 as HWND));
            qa_restore_trace("window-outline-ready");
            let glass=glass_effect(&window,shaped);
            qa_restore_trace("window-backdrop-ready");
            if let Ok(mut r)=app.state::<AppState>().runtime.lock(){
                r.glass=glass;
                r.fit.placement=None;
                r.fit.outline=Some(Arc::clone(&outline));
            }
            let a=app.clone();let view=window.clone();
            let drag_check=Arc::new(Mutex::new(DragCheck::default()));
            window.on_window_event(move |event|{
                let s=a.state::<AppState>();
                match event {
                    WindowEvent::CloseRequested{api,..}=>{api.prevent_close();close(&view,&a,&s);}
                    WindowEvent::DragDrop(DragDropEvent::Enter{paths,..})=>{
                        let files=profile(&s).ok().flatten().map(|_|paths.clone());
                        queue_drag_check(&a,&view,&drag_check,files);
                    }
                    WindowEvent::DragDrop(DragDropEvent::Leave)=>{queue_drag_check(&a,&view,&drag_check,None);}
                    WindowEvent::DragDrop(DragDropEvent::Drop{paths,..})=>{
                        queue_drag_check(&a,&view,&drag_check,None);
                        let (host,panel,files)=(a.clone(),view.clone(),paths.clone());
                        tauri::async_runtime::spawn_blocking(move||{
                            let s=host.state::<AppState>();
                            match enqueue(&s,files){Ok(x)=>{let _=panel.emit("mdl://incoming",x);},Err(e)=>{let _=panel.emit("mdl://error",e);}}
                        });
                    }
                    WindowEvent::Resized(_)=>outline.schedule(&a,&view),
                    WindowEvent::ScaleFactorChanged{..}=>{
                        let _=queue_fit(&a,&view,None,true);
                        outline.schedule(&a,&view);
                    }
                    WindowEvent::Focused(true)=>{
                        let deferred=s.runtime.lock().ok().is_some_and(|r|r.fit.deferred);
                        if deferred{let _=queue_fit(&a,&view,None,true);}
                        let shaped=view.hwnd().ok().is_some_and(|h|outline.refresh(h.0 as HWND));
                        let effect=glass_effect(&view,shaped);
                        if let Ok(mut r)=s.runtime.lock(){if effect!=r.glass{r.glass=effect;let _=view.emit("mdl://glass",effect);}}
                    }
                    _=>{}
                }
            });
    Ok(window)
}
fn upgrade_test()->bool{
    let Ok(s)=settings::Settings::load() else{return false;};
    let view=s.view();
    view.selected_template.as_deref()==Some("移行测试二")&&
        view.close_behavior==settings::CloseBehavior::Background&&view.theme==settings::Theme::Dark&&
        !view.always_on_top&&view.explorer_default_template_id.is_none()&&
        ["升级测试一","移行测试二"].iter().enumerate().all(|(i,name)|s.profile_by_name(name).is_some_and(|p|
            p.access==format!("probe-access-{}",i+1)&&p.secret==format!("probe-secret-{}",i+1)&&
            p.upload=="https://minio-probe.example.invalid:9000"&&p.download=="https://files-probe.example.invalid"&&
            p.bucket==["first-probe","second-probe"][i]&&p.prefix==["probe-one","probe-two"][i]))
}
pub fn run(){
    // Automated same-user upgrade compatibility: no UI, no user data or values written to stdout.
    if std::env::args().any(|arg|arg=="--upgrade-self-test") {
        let allowed=std::env::var("MINIODROPLINK_UPGRADE_QA").as_deref()==Ok("1")&&std::env::var("GITHUB_ACTIONS").as_deref()==Ok("true");
        std::process::exit(if allowed&&upgrade_test(){0}else{71});
    }
    if std::env::args_os().any(|arg|arg=="--startup-self-test") {
        let allowed=std::env::var("MINIODROPLINK_UPGRADE_QA").as_deref()==Ok("1")&&std::env::var("GITHUB_ACTIONS").as_deref()==Ok("true");
        std::process::exit(if !allowed{71}else if !settings::is_installed(){72}else if !settings::startup_enabled(){73}else if !has_runtime(){74}else{0});
    }
    let qa_restore=std::env::args_os().any(|arg|arg=="--startup-restore-self-test")&&
        std::env::var("MINIODROPLINK_UPGRADE_QA").as_deref()==Ok("1")&&
        std::env::var("GITHUB_ACTIONS").as_deref()==Ok("true");
    let explorer=match explorer_ipc::parse_launch(std::env::args_os().skip(1)){
        Ok(x)=>x, Err(e)=>{let _=native_message("MinioDropLink",&e,MB_OK|MB_ICONERROR);return;}
    };
    let start=explorer.is_none()&&(qa_restore||std::env::args_os().any(|arg|arg=="--startup"));
    if start&&(!settings::is_installed()||!settings::startup_enabled()){return;}
    let _guard=match settings::acquire_guard(){
        Ok(Some(g))=>g,
        Ok(None)=>{
            if let Some(files)=explorer.as_ref(){
                if let Err(e)=explorer_ipc::forward(files){let _=native_message("MinioDropLink",&e,MB_OK|MB_ICONERROR);}
            }
            return;
        }
        Err(_)=>{let _=native_message("MinioDropLink","无法获取程序单实例锁。",MB_OK|MB_ICONERROR);return;}
    };
    if !has_runtime(){
        if start {return;}
        if native_message("MinioDropLink","缺少 Microsoft Edge WebView2 Runtime。可在微软网页下载 x64 Evergreen 独立安装程序，装好后再打开。现在打开微软下载页吗？",MB_YESNO|MB_ICONWARNING)==IDYES{let _=open(RUNTIME_HELP);}
        return;
    }
    let explorer_listener=explorer_ipc::start().ok();
    let app=tauri::Builder::default()
        .plugin(tauri_plugin_dialog::init())
        .invoke_handler(tauri::generate_handler![bootstrap,template_credentials,save_template,select_template,set_explorer_default,reorder_templates,delete_template,take_explorer_notices,set_always_on_top,set_close,set_theme,set_startup,fit_window,minimize_window,about_info,open_contact_email,open_project,open_updates,pick_files,queue_state,stop_queue,dismiss_failed_transfer,history_recent,history_home,history_home_clear,history_list,history_day_counts,history_copy,history_source,history_reveal_source,history_check,check_link,test_template_connection,read_bucket_limits,retry_sign,copy_link,request_close,resolve_close])
        .setup(move |app|{
            let exe=std::env::current_exe()?;
            let sidecar=exe.with_file_name("mc.exe");
            let state_path=settings::data_root().map_err(std::io::Error::other)?;
            let history=Arc::new(OnceLock::new());
            let history_for_worker=history.clone();
            let history_root=state_path.clone();
            let events=app.handle().clone();
            let archive_error=std::sync::atomic::AtomicBool::new(false);
            let engine=engine::Engine::new(sidecar,state_path.join("sessions-tauri"))
                .with_completed_link_hook(move|complete| {
                    let saved=history_open(&history_for_worker,&history_root).and_then(|h|archive_link(h,complete)).is_ok();
                    if saved {let _=events.emit("mdl://history",());}
                    else if !archive_error.swap(true,std::sync::atomic::Ordering::Relaxed) {
                        let _=events.emit("mdl://notice","链接已生成，但未能保存到历史。");
                    }
                    saved
                });
            engine.sweep_stale_sessions();
            app.manage(AppState{preferences:Mutex::new(settings::Settings::load()),engine,
                restore_lock:Mutex::new(()),runtime:Mutex::new(Runtime{glass:false,fit:FitControl::default()}),
                history,history_root:state_path,explorer_notices:Mutex::new(VecDeque::new())});
            let handle=app.handle();
            let menu=Menu::with_items(handle,&[&MenuItem::with_id(handle,"quit","退出",true,None::<&str>)?])?;
            let mut tray=TrayIconBuilder::with_id("main-tray").menu(&menu).show_menu_on_left_click(false).tooltip("MinioDropLink")
                .on_menu_event(|a,e|{if e.id.as_ref()=="quit"{quit(a);}})
                .on_tray_icon_event(|i,e|{if matches!(e,TrayIconEvent::Click{button:MouseButton::Left,button_state:MouseButtonState::Up,..}){let app=i.app_handle().clone();tauri::async_runtime::spawn_blocking(move||restore(&app));}});
            if let Some(icon)=app.default_window_icon(){tray=tray.icon(icon.clone());}
            let tray=tray.build(handle)?;
            // Keep one notification icon throughout foreground, background and restores.
            tray.set_visible(true)?;
            let watcher=app.handle().clone();
            // Tauri's default icon borrows App. The worker needs owned pixels,
            // not a clone that retains the setup closure's borrowed lifetime.
            let brand:Option<tauri::image::Image<'static>>=app.default_window_icon()
                .map(|icon|tauri::image::Image::new_owned(icon.rgba().to_vec(),icon.width(),icon.height()));
            std::thread::Builder::new().name("desktop-feedback".into()).spawn(move||{
                let mut last=(0usize,0usize);
                loop {
                    std::thread::sleep(Duration::from_millis(350));
                    let Some(s)=watcher.try_state::<AppState>() else{break;};
                    let (uploading,queued)=s.engine.transfer_counts();
                    let counts=(uploading,queued);
                    if counts!=last {
                        if let Some(tray)=watcher.tray_by_id("main-tray"){
                            let total=uploading.saturating_add(queued);
                            if let Some(base)=brand.as_ref() {
                                let icon=tray_badge::badge(base.rgba(),base.width(),base.height(),total)
                                    .map(|rgba|tauri::image::Image::new_owned(rgba,base.width(),base.height()))
                                    .unwrap_or_else(||base.clone());
                                let _=tray.set_icon(Some(icon));
                            }
                            let tip=if total==0 {"MinioDropLink".to_owned()}else {
                                format!("MinioDropLink · 上传中 {uploading} 个，排队 {queued} 个")
                            };
                            let _=tray.set_tooltip(Some(tip));
                        }
                        last=counts;
                    }
                    let _=copy_completed_on_desktop(s.inner(),||watcher.get_webview_window("main"));
                }
            })?;
            if !start {make_window(app.handle())?.show()?;}
            if explorer_listener.is_some()||explorer.is_some(){
                let shell=app.handle().clone();
                std::thread::Builder::new().name("explorer-batches".into())
                    .spawn(move||explorer_worker(shell,explorer_listener,explorer))?;
            }
            if qa_restore {
                qa_restore_trace("registered-qa-event");
                let handle=app.handle().clone();
                tauri::async_runtime::spawn_blocking(move||{
                    std::thread::sleep(std::time::Duration::from_millis(950));
                    restore(&handle);
                });
            }
            Ok(())
        }).run(tauri::generate_context!());
    if app.is_err(){let _=native_message("MinioDropLink","无法启动窗口。请检查 WebView2 是否可用。",MB_OK|MB_ICONERROR);}
}
}
#[cfg(windows)]
fn main(){app::run();}
