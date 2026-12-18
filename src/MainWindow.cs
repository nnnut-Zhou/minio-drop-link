using System;
using System.Collections.Generic;
using System.Drawing;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Threading;
using System.Threading.Tasks;
using System.Windows.Forms;

[assembly: System.Reflection.AssemblyTitle("MinioDropLink")]
[assembly: System.Reflection.AssemblyVersion("0.4.0.0")]
[assembly: System.Reflection.AssemblyFileVersion("0.4.0.0")]
[assembly: System.Runtime.Versioning.TargetFramework(".NETFramework,Version=v4.8")]

namespace MinioDropLink
{
    internal static class Program
    {
        [STAThread]
        static void Main(string[] args)
        {
            bool startupRequest=args.Length==1&&String.Equals(args[0],"--startup",StringComparison.Ordinal);
            if(startupRequest&&!WindowsStartup.IsEnabled(Application.ExecutablePath))return;
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            using (var installerGuard = new Mutex(false, @"Local\MinioDropLinkInstallBlock"))
            using (var guard = new Mutex(false, @"Local\MinioDropLink-" + WindowsIdentity.GetCurrent().User.Value))
            {
                bool held;
                try { held=guard.WaitOne(0); } catch (AbandonedMutexException) { held=true; }
                if (!held) { if(!startupRequest)MessageBox.Show("MinioDropLink 已在运行。", "MinioDropLink"); return; }
                try
                {
                    try { StoragePaths.Sweep(); }
                    catch (Exception) { MessageBox.Show("无法准备私有配置目录，未启动上传。", "MinioDropLink"); return; }
                    using(var window=new MainWindow(WorkerIsolation.Install()))
                    {
                        if(startupRequest)window.PrepareQuietStartup();
                        Application.Run(window);
                    }
                }
                finally { guard.ReleaseMutex(); }
            }
        }
    }

    internal enum JobPhase { Queued, Uploading, Uncertain, Uploaded, Signing, Complete, SourceChanged, Skipped }

    internal sealed class UploadJob
    {
        public string FilePath, ObjectKey, Template, Link, Detail;
        public long Length, WriteTicks;
        public JobPhase Phase;
        public Profile Snapshot;

        public static UploadJob New(string path,Profile p,string template)
        {
            var file=new FileInfo(path);
            return new UploadJob{FilePath=file.FullName,ObjectKey=p.MakeObjectKey(file.FullName),Template=template,
                Length=file.Length,WriteTicks=file.LastWriteTimeUtc.Ticks,Phase=JobPhase.Queued,Snapshot=p};
        }
        public FileStream LockOriginal()
        {
            var info=new FileInfo(FilePath);
            if(!info.Exists||info.Length!=Length||info.LastWriteTimeUtc.Ticks!=WriteTicks)throw new SourceChangedException();
            var file=new FileStream(FilePath,FileMode.Open,FileAccess.Read,FileShare.Read);
            try{info.Refresh();if(file.Length!=Length||info.LastWriteTimeUtc.Ticks!=WriteTicks)throw new SourceChangedException();return file;}
            catch{file.Dispose();throw;}
        }
        public static string Label(JobPhase phase)
        {
            switch(phase){
            case JobPhase.Queued:return "待上传";
            case JobPhase.Uploading:return "上传中";
            case JobPhase.Uncertain:return "上传未确认";
            case JobPhase.Uploaded:return "已上传，待签名";
            case JobPhase.Signing:return "正在签名";
            case JobPhase.Complete:return "已完成";
            case JobPhase.Skipped:return "未上传";
            default:return "原文件移动或修改";
            }
        }
        public override string ToString()
        {return Label(Phase)+" · "+Path.GetFileName(FilePath)+" · "+Template+(String.IsNullOrEmpty(Detail)?"":" · "+Detail);}
    }
    internal sealed class SourceChangedException : IOException {}

    internal sealed partial class MainWindow : Form
    {
        readonly TextBox upload=NewBox(), download=NewBox(), access=NewBox(), secret=NewBox(), bucket=NewBox(), prefix=NewBox();
        readonly TextBox templates=new TextBox{Dock=DockStyle.Fill,MaxLength=40,AccessibleName="模板名称"};
        readonly MiniSelect startupPicker=new MiniSelect("登录时启动");
        readonly MiniSelect themePicker=new MiniSelect("外观主题");
        readonly MiniSelect closeBehavior=new MiniSelect("窗口关闭行为");
        readonly Label status=new Label{Dock=DockStyle.Fill,AutoEllipsis=true,TextAlign=ContentAlignment.MiddleLeft};
        readonly Label meter=new Label{Dock=DockStyle.Fill,AutoEllipsis=true,TextAlign=ContentAlignment.MiddleLeft};
        readonly MiniButton drop=new MiniButton(""){AllowDrop=true,AccessibleName="上传文件：拖入或按回车选择"};
        readonly ListBox list=new ListBox{Dock=DockStyle.Fill,HorizontalScrollbar=true,AccessibleName="本次任务"};
        readonly MiniMeter activity=new MiniMeter{Dock=DockStyle.Fill};
        readonly MiniButton stop=new MiniButton("取消批次"){Glyph="stop"},save=new MiniButton("保存模板");
        readonly NotifyIcon tray=new NotifyIcon{Text="MinioDropLink"};
        readonly List<UploadJob> jobs=new List<UploadJob>();
        readonly string executable=Path.Combine(AppDomain.CurrentDomain.BaseDirectory,"mc.exe");
        readonly bool workerSafe;
        readonly HashSet<string> trustedHttp=new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        CancellationTokenSource running;
        TemplateBook state;
        bool suppressFirstShow;
        bool closePending, explicitExit, writeFault, pickingTemplate, progressVisible;
        bool CanAdd {get{return workerSafe&&!writeFault&&!closePending&&(running==null||!running.IsCancellationRequested);}}
        bool HasTemplate {get{return state!=null&&state.Find(state.SelectedTemplate)!=null;}}
        readonly Func<ClosePreference?> askClose;

        static TextBox NewBox(){return new TextBox{Dock=DockStyle.Fill,MaxLength=3000};}

        public MainWindow(bool workerSafe,Func<ClosePreference?> askClose=null)
        {
            this.workerSafe=workerSafe;
            this.askClose=askClose??ShowCloseChoice;
            Text="MinioDropLink";StartPosition=FormStartPosition.CenterScreen;AutoScaleMode=AutoScaleMode.Dpi;
            AllowDrop=true;secret.UseSystemPasswordChar=true;
            MiniColors.Current=ReadWindowsDark()?MiniColors.Dark:MiniColors.Light;
            BuildMini();
            DragEnter+=OnDragEnter;DragDrop+=AddDrop;DragLeave+=(s,e)=>drop.Highlight(false);
            drop.DragEnter+=OnDragEnter;drop.DragDrop+=AddDrop;drop.DragLeave+=(s,e)=>drop.Highlight(false);
            drop.Click+=(s,e)=>ChooseFiles();
            closeBehavior.SelectionChangeCommitted+=(sender,args)=>SaveCloseBehavior((ClosePreference)closeBehavior.SelectedIndex);
            themePicker.SelectionChangeCommitted+=(sender,args)=>SaveTheme((ThemePreference)themePicker.SelectedIndex);
            startupPicker.SelectionChangeCommitted+=(sender,args)=>SaveStartup(startupPicker.SelectedIndex==1);
            list.SelectedIndexChanged+=(s,e)=>RefreshControls();
            save.Click+=(s,e)=>SaveTemplate();
            var trayImage=MiniBrand.TrayIcon();tray.Icon=trayImage;
            var trayMenu=new ContextMenuStrip{ShowImageMargin=false,Padding=new Padding(5,4,5,4),MinimumSize=new Size(116,0),Font=MiniColors.Font(MiniColors.Body),ForeColor=MiniColors.Ink,
                BackColor=MiniColors.Card,Renderer=new ToolStripProfessionalRenderer(new MiniMenuPalette())};
            trayMenu.Items.Add(new ToolStripMenuItem("退出",null,(s,e)=>ExitFromTray()){Padding=new Padding(8,5,8,5),AccessibleName="退出 MinioDropLink"});
            tray.ContextMenuStrip=trayMenu;appearanceTrayMenu=trayMenu;
            tray.DoubleClick+=(s,e)=>ShowFromTray();
            FormClosed+=(s,e)=>{tray.Visible=false;tray.Dispose();trayImage.Dispose();trayMenu.Dispose();};
            stop.Click+=(s,e)=>{if(running!=null){running.Cancel();status.Text="正在取消";RefreshControls();}};
            FormClosing+=HandleClose;
            try
            {
                state=TemplateStore.Load();
                RefreshTemplates(state.SelectedTemplate);
                closeBehavior.SelectedIndex=(int)state.CloseBehavior;
                themePicker.SelectedIndex=(int)state.Theme;ApplyAppearance();
                status.Text="";
                if(!workerSafe)status.Text="当前环境不能安全约束子进程，未启用上传或签名。";

            }
            catch { Block("无法读取本地模板。未覆盖原文件、未启动任何任务。"); }
            RefreshControls();
        }

        Form BuildCloseChoice()
        {
            string taskNote=running!=null?"退出会停止正在进行的上传或签名。":"退出后不保留本次任务。";
            return MiniChoice("退出，还是转入后台？",taskNote+"\r\n选项会记住，以后可在设置中修改。",new[]{
                new MiniButton("取消"){DialogResult=DialogResult.Cancel},
                new MiniButton("退出软件"){DialogResult=DialogResult.Yes},
                new MiniButton("转入后台"){DialogResult=DialogResult.No,Primary=true}
            });
        }

        ClosePreference? ShowCloseChoice()
        {
            using(var dialog=BuildCloseChoice())
            {
                var answer=dialog.ShowDialog(this);
                if(answer==DialogResult.Yes)return ClosePreference.Exit;
                if(answer==DialogResult.No)return ClosePreference.Background;
                return null;
            }
        }

        void SaveCloseBehavior(ClosePreference next)
        {
            if(state==null||writeFault)return;
            var previous=state.CloseBehavior;
            state.CloseBehavior=next;
            try{TemplateStore.Save(state);closeBehavior.SelectedIndex=(int)next;}
            catch
            {
                state.CloseBehavior=previous;closeBehavior.SelectedIndex=(int)previous;
                status.Text="无法保存关闭偏好，下次仍按原设置。";
            }
        }

        void HandleClose(object sender,FormClosingEventArgs e)
        {
            if(e.CloseReason==CloseReason.WindowsShutDown||e.CloseReason==CloseReason.TaskManagerClosing)
            {if(running!=null)running.Cancel();return;}
            if(!explicitExit)
            {
                ClosePreference behavior=state==null?ClosePreference.Exit:state.CloseBehavior;
                if(behavior==ClosePreference.Ask)
                {
                    ClosePreference? selected=askClose();
                    if(!selected.HasValue){e.Cancel=true;return;}
                    behavior=selected.Value;SaveCloseBehavior(behavior);
                }
                if(behavior==ClosePreference.Background){e.Cancel=true;EnterBackground();return;}
                explicitExit=true;
            }
            if(running==null)return;
            e.Cancel=true;
            if(closePending)return;
            closePending=true;running.Cancel();status.Text="正在结束 mc，随后退出。";
        }

        internal void ExitFromTray()
        {
            explicitExit=true;Close();
        }

        internal void PrepareQuietStartup()
        {
            suppressFirstShow=true;
            var windowHandle=Handle;
            tray.Visible=true;
        }

        protected override void SetVisibleCore(bool value)
        {
            if(value&&suppressFirstShow){suppressFirstShow=false;return;}
            base.SetVisibleCore(value);
        }

        void SaveStartup(bool enabled)
        {
            try{WindowsStartup.SetEnabled(Application.ExecutablePath,enabled);}
            catch(Exception){status.Text="未能修改登录启动，请检查当前用户的启动设置。";}
            RefreshStartup();
        }

        void RefreshStartup()
        {
            string path=Application.ExecutablePath;
            bool installed=WindowsStartup.IsInstalled(path);
            startupPicker.Enabled=installed;
            startupPicker.SelectedIndex=installed?(WindowsStartup.IsEnabled(path)?1:0):2;
        }

        internal void EnterBackground()
        {
            if(Disposing||IsDisposed)return;
            tray.Visible=true;
            Hide();
            tray.ShowBalloonTip(1600,"MinioDropLink 正在后台运行","双击托盘图标可重新打开窗口。",ToolTipIcon.Info);
        }

        internal void ShowFromTray()
        {
            if(Disposing||IsDisposed)return;
            Show();
            if(WindowState==FormWindowState.Minimized)WindowState=FormWindowState.Normal;
            Activate();tray.Visible=false;
        }

        internal bool TrayIsVisible{get{return tray.Visible;}}
        internal int TaskCount{get{return jobs.Count;}}

        bool RequireTemplate()
        {
            if(HasTemplate)return true;
            status.Text="先保存一个上传模板，再选文件。";
            ToggleSettings(true);return false;
        }

        async void ChooseFiles()
        {
            if(!CanAdd||!RequireTemplate())return;
            using(var dialog=new OpenFileDialog{Title="选择要上传的文件",Multiselect=true,CheckFileExists=true})
            {
                if(dialog.ShowDialog(this)!=DialogResult.OK)return;
                if(AddFiles(dialog.FileNames))await RunUploads();
            }
        }

        void RefreshTemplates(string selected)
        {
            pickingTemplate=true;
            templates.Text=selected??"默认";
            var record=state.Find(templates.Text);if(record!=null)Fill(record.Profile.ToProfile());
            pickingTemplate=false;SetRoute();
        }
        void Fill(Profile p)
        {
            upload.Text=p.Upload.GetLeftPart(UriPartial.Authority);download.Text=p.Download.GetLeftPart(UriPartial.Authority);
            access.Text=p.Access;secret.Text=p.Secret;bucket.Text=p.Bucket;prefix.Text=p.Prefix;
        }
        Profile CurrentProfile(){return new Profile(upload.Text,download.Text,access.Text,secret.Text,bucket.Text,prefix.Text);}
        void SwitchTemplate()
        {
            if(pickingTemplate||writeFault||state==null)return;
            var selected=state.Find(templates.Text);
            if(selected==null)return;
            try{state.SelectedTemplate=selected.Name;TemplateStore.Save(state);RefreshTemplates(selected.Name);}
            catch{Block("无法保存当前模板选择，操作已停止。");}
        }
        void SaveTemplate()
        {
            if(writeFault)return;
            try
            {
                string name=TemplateBook.CheckedName(templates.Text);Profile p=CurrentProfile();
                state.SaveNamed(name,p);TemplateStore.Save(state);RefreshTemplates(state.SelectedTemplate);
                status.Text="";ToggleSettings(false);
            }
            catch(ArgumentException e){status.Text=e.Message;}
            catch{Block("无法保存模板，操作已停止。");}
        }

        void OnDragEnter(object sender,DragEventArgs e)
        {
            e.Effect=CanAdd&&HasTemplate&&e.Data!=null&&e.Data.GetDataPresent(DataFormats.FileDrop)?DragDropEffects.Copy:DragDropEffects.None;
            drop.Highlight(e.Effect==DragDropEffects.Copy);
        }
        async void AddDrop(object sender,DragEventArgs e)
        {
            drop.Highlight(false);
            if(!CanAdd||e.Data==null||!RequireTemplate())return;
            if(AddFiles(e.Data.GetData(DataFormats.FileDrop) as string[]??new string[0]))await RunUploads();
        }
        bool AddFiles(IEnumerable<string> files)
        {
            if(!CanAdd||!RequireTemplate())return false;
            Profile p;string name;
            try{var selected=state.Find(state.SelectedTemplate);p=selected.Profile.ToProfile();name=selected.Name;}
            catch(ArgumentException e){status.Text=e.Message;ToggleSettings(true);return false;}
            var added=new List<UploadJob>();int rejected=0;
            int pending=jobs.Count(j=>j.Phase==JobPhase.Queued||j.Phase==JobPhase.Uploading||j.Phase==JobPhase.Signing);
            foreach(string file in files)
            {
                try
                {
                    if(pending+added.Count>=250||!File.Exists(file)){rejected++;continue;}
                    added.Add(UploadJob.New(file,p,name));
                }
                catch(ArgumentException){rejected++;}
                catch(IOException){rejected++;}
                catch(UnauthorizedAccessException){rejected++;}
            }
            if(added.Count==0){status.Text="没有可加入的文件。队列最多 250 个待处理任务。";return false;}
            jobs.AddRange(added);
            foreach(var j in added)list.Items.Add(j);
            if(list.SelectedIndex<0)list.SelectedIndex=0;
            if(rejected!=0)status.Text="部分文件未加入";
            RefreshControls();return true;
        }
        UploadJob Selected(){return list.SelectedItem as UploadJob;}

        void RefreshControls()
        {
            bool idle=running==null&&!writeFault;
            drop.Enabled=CanAdd&&HasTemplate;
            save.Enabled=templates.Enabled=idle;
            closeBehavior.Enabled=themePicker.Enabled=state!=null&&!writeFault;
            RefreshStartup();
            stop.Enabled=running!=null&&!running.IsCancellationRequested&&!writeFault;
            foreach(var val in new[]{upload,download,bucket,prefix,access,secret})val.Enabled=idle;
            if(running==null){progressVisible=false;activity.Set(false);}
            SetRoute();RefreshMini();list.Invalidate();
        }
        void RefreshRow(UploadJob j)
        {
            int row=list.Items.IndexOf(j);
            if(row>=0){bool picked=list.SelectedIndex==row;list.Items[row]=j;if(picked)list.SelectedIndex=row;}
        }
        void Caption(UploadJob j,string detail)
        {
            j.Detail=detail;RefreshRow(j);
            if(running==null)RefreshMini();
        }
        void Advance(UploadJob j,JobPhase phase,string detail)
        {j.Phase=phase;Caption(j,detail);}

        void Block(string reason)
        {
            writeFault=true;
            status.Text=reason;
            if(running!=null)running.Cancel();
            RefreshControls();
        }
        internal bool CanAutoCopy {get{return Visible&&Form.ActiveForm==this;}}
        bool PutClipboard(string text)
        {
            try{Clipboard.SetText(text);FlashCopy();return true;}
            catch(ExternalException){FlashCopy(true);return false;}
        }
        void Busy(string label,bool uploading)
        {
            progressVisible=uploading;meter.Text=label;activity.Set(uploading);RefreshMini();
        }
        void DisplayProgress(UploadJob j,McProgress data)
        {
            if(running==null||j.Phase!=JobPhase.Uploading)return;
            activity.Set(true,Math.Max(0,Math.Min(1,(double)data.Percent/100d)));
            meter.Text=data.Counters+" · "+(data.Approximate?"约 ":"")+data.Percent.ToString("0.##")+"%"+
                (String.IsNullOrEmpty(data.Speed)?"":" · "+data.Speed)+
                (String.IsNullOrEmpty(data.Eta)?"":" · 剩余 "+data.Eta)+
                (data.Percent>=100?" · 等待服务端确认":"");
        }

        bool ConfirmHttp(Profile p)
        {
            string address=p.Upload.GetLeftPart(UriPartial.Authority);
            if(p.Upload.Scheme=="https"||trustedHttp.Contains(address))return true;
            if(!Decide("确认内网连接","内网入口 "+address+" 使用 HTTP，不加密传输。\r\n请只在获准的可信内网继续。","继续上传"))return false;
            trustedHttp.Add(address);return true;
        }
        async Task<bool> VerifyBinary()
        {
            Busy("校验上传工具…",false);
            if(File.Exists(executable)&&await Task.Run(()=>McBinary.Verify(executable)))return true;
            status.Text="随包的 mc.exe 丢失或校验不一致，请重新解压完整 ZIP。";return false;
        }

        void SkipPending()
        {
            foreach(var waiting in jobs.Where(j=>j.Phase==JobPhase.Queued).ToArray())
                Advance(waiting,JobPhase.Skipped,"未上传。需要时重新拖入该文件。");
        }

        async Task RunUploads()
        {
            if(writeFault||!workerSafe||running!=null||state==null||!jobs.Any(j=>j.Phase==JobPhase.Queued))return;
            var links=new List<string>();
            status.Text="";
            running=new CancellationTokenSource();RefreshControls();
            try
            {
                if(!await VerifyBinary())return;
                var runner=new McRunner(executable);
                while(!running.IsCancellationRequested)
                {
                    var j=jobs.FirstOrDefault(candidate=>candidate.Phase==JobPhase.Queued);
                    if(j==null)break;
                    Profile p=j.Snapshot;
                    if(!ConfirmHttp(p))break;
                    try
                    {
                        using(var locked=j.LockOriginal())
                        {
                            Advance(j,JobPhase.Uploading,null);Busy("等待进度…",true);
                            var progress=new Progress<McProgress>(value=>DisplayProgress(j,value));
                            await runner.Upload(j.FilePath,p,j.ObjectKey,progress,running.Token);
                            Advance(j,JobPhase.Uploaded,null);
                        }
                        if(running.IsCancellationRequested)break;
                        string link=await SignJob(j,p,runner,running.Token);
                        if(link!=null)links.Add(link);
                    }
                    catch(SourceChangedException){Advance(j,JobPhase.SourceChanged,"原文件有变动。可重新拖入。");}
                    catch(OperationCanceledException)
                    {
                        if(j.Phase==JobPhase.Uploading)Advance(j,JobPhase.Uncertain,"上传已取消，远端结果未确认。");
                        break;
                    }
                    catch(Exception ex)
                    {
                        if(j.Phase==JobPhase.Uploading)
                            Advance(j,JobPhase.Uncertain,ex is McFailure?ex.Message:"上传结果未确认。可重新拖入。");
                        else if(j.Phase==JobPhase.Queued)
                            Advance(j,JobPhase.SourceChanged,"无法打开原文件，请检查位置和权限。");
                    }
                }
                if(links.Count!=0&&CanAutoCopy)PutClipboard(String.Join(Environment.NewLine,links));
            }
            catch(Exception){status.Text="操作未完成，请检查上传工具。";}
            finally{SkipPending();FinishRun();}
        }

        async Task<string> SignJob(UploadJob j,Profile p,McRunner runner,CancellationToken cancellation)
        {
            j.Link=null;
            Advance(j,JobPhase.Signing,null);Busy("正在生成链接…",false);
            try
            {
                string link=await runner.Sign(p,j.ObjectKey,cancellation);
                Advance(j,JobPhase.Complete,null);
                j.Link=link;return link;
            }
            catch(OperationCanceledException){Advance(j,JobPhase.Uploaded,"签名已取消，文件已上传；可以仅重签。");return null;}
            catch(Exception e){Advance(j,JobPhase.Uploaded,e is McFailure?e.Message:"签名失败，可以仅重签。");return null;}
        }

        async Task RunOne(UploadJob j)
        {
            if(j==null||running!=null||writeFault||!workerSafe||
                j.Phase!=JobPhase.Uploaded)return;
            running=new CancellationTokenSource();RefreshControls();
            try
            {
                if(!await VerifyBinary()){SkipPending();return;}
                string link=await SignJob(j,j.Snapshot,new McRunner(executable),running.Token);
                if(link!=null&&CanAutoCopy)PutClipboard(link);
            }
            catch(Exception){Caption(j,"无法签名；没有重新上传。");}
            finally{if(running.IsCancellationRequested||writeFault)SkipPending();FinishRun();}
            if(!IsDisposed&&!closePending)await RunUploads();
        }

        void FinishRun()
        {
            running.Dispose();running=null;
            if(status.Text=="正在取消")status.Text="";
            RefreshControls();if(closePending)Close();
        }

    }
}
