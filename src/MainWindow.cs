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
[assembly: System.Reflection.AssemblyVersion("0.2.0.0")]
[assembly: System.Reflection.AssemblyFileVersion("0.2.0.0")]
[assembly: System.Runtime.Versioning.TargetFramework(".NETFramework,Version=v4.8")]

namespace MinioDropLink
{
    internal static class Program
    {
        [STAThread]
        static void Main()
        {
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            using (var guard = new Mutex(false, @"Local\MinioDropLink-" + WindowsIdentity.GetCurrent().User.Value))
            {
                bool held;
                try { held=guard.WaitOne(0); } catch (AbandonedMutexException) { held=true; }
                if (!held) { MessageBox.Show("MinioDropLink 已在运行。", "MinioDropLink"); return; }
                try
                {
                    try { StoragePaths.Sweep(); }
                    catch (Exception) { MessageBox.Show("无法准备私有配置目录，未启动上传。", "MinioDropLink"); return; }
                    Application.Run(new MainWindow(WorkerIsolation.Install()));
                }
                finally { guard.ReleaseMutex(); }
            }
        }
    }

    internal enum JobPhase { Queued, Uploading, Uncertain, Uploaded, Signing, Complete, SourceChanged }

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
            default:return "原文件移动或修改";
            }
        }
        public override string ToString()
        {return Label(Phase)+" · "+Path.GetFileName(FilePath)+" · "+Template+(String.IsNullOrEmpty(Detail)?"":" · "+Detail);}
    }
    internal sealed class SourceChangedException : IOException {}

    internal sealed class MainWindow : Form
    {
        readonly TextBox upload=NewBox(), download=NewBox(), access=NewBox(), secret=NewBox(), bucket=NewBox(), prefix=NewBox();
        readonly ComboBox templates=new ComboBox{Dock=DockStyle.Fill,DropDownStyle=ComboBoxStyle.DropDown,MaxLength=40,AccessibleName="模板名称"};
        readonly ComboBox closeBehavior=new ComboBox{Dock=DockStyle.Fill,DropDownStyle=ComboBoxStyle.DropDownList,AccessibleName="窗口关闭行为"};
        readonly Label status=new Label{Dock=DockStyle.Fill,AutoEllipsis=true,TextAlign=ContentAlignment.MiddleLeft};
        readonly Label meter=new Label{Dock=DockStyle.Fill,AutoEllipsis=true,TextAlign=ContentAlignment.MiddleLeft};
        readonly Label drop=new Label{Text="拖入文件开始，关闭软件会结束本次任务",Dock=DockStyle.Fill,TextAlign=ContentAlignment.MiddleCenter,
            BackColor=Color.FromArgb(232,241,250),BorderStyle=BorderStyle.FixedSingle,AllowDrop=true};
        readonly ListBox list=new ListBox{Dock=DockStyle.Fill,HorizontalScrollbar=true};
        readonly ProgressBar activity=new ProgressBar{Dock=DockStyle.Fill,Style=ProgressBarStyle.Marquee,MarqueeAnimationSpeed=0,Visible=false};
        readonly Button loadFiles=Button("选文件"), start=Button("上传待办"), stop=Button("取消当前批次"), copy=Button("复制链接"),
            signAgain=Button("仅重新签名"), background=Button("转入后台"), save=Button("保存模板");
        readonly NotifyIcon tray=new NotifyIcon{Text="MinioDropLink",Icon=SystemIcons.Application};
        readonly List<UploadJob> jobs=new List<UploadJob>();
        readonly string executable=Path.Combine(AppDomain.CurrentDomain.BaseDirectory,"mc.exe");
        readonly bool workerSafe;
        readonly HashSet<string> trustedHttp=new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        CancellationTokenSource running;
        TemplateBook state;
        bool closePending, explicitExit, writeFault, pickingTemplate;
        readonly Func<ClosePreference?> askClose;

        static TextBox NewBox(){return new TextBox{Dock=DockStyle.Fill,MaxLength=3000};}
        static Button Button(string text){return new Button{Text=text,AutoSize=true,MinimumSize=new Size(78,28)};}

        public MainWindow(bool workerSafe,Func<ClosePreference?> askClose=null)
        {
            this.workerSafe=workerSafe;
            this.askClose=askClose??ShowCloseChoice;
            Text="MinioDropLink";StartPosition=FormStartPosition.CenterScreen;AutoScaleMode=AutoScaleMode.Dpi;
            ClientSize=new Size(866,620);MinimumSize=new Size(750,555);AllowDrop=true;
            secret.UseSystemPasswordChar=true;
            var stack=new TableLayoutPanel{Dock=DockStyle.Fill,ColumnCount=1,RowCount=7,Padding=new Padding(12)};
            stack.RowStyles.Add(new RowStyle(SizeType.Absolute,254));
            stack.RowStyles.Add(new RowStyle(SizeType.Absolute,49));
            stack.RowStyles.Add(new RowStyle(SizeType.Percent,100));
            stack.RowStyles.Add(new RowStyle(SizeType.Absolute,68));
            stack.RowStyles.Add(new RowStyle(SizeType.Absolute,24));
            stack.RowStyles.Add(new RowStyle(SizeType.Absolute,12));
            stack.RowStyles.Add(new RowStyle(SizeType.Absolute,30));
            var settings=new TableLayoutPanel{Dock=DockStyle.Fill,ColumnCount=2,RowCount=8};
            settings.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute,153));
            settings.ColumnStyles.Add(new ColumnStyle(SizeType.Percent,100));
            var templateRow=new TableLayoutPanel{Dock=DockStyle.Fill,ColumnCount=2,RowCount=1,Padding=new Padding(0),Margin=new Padding(0)};
            templateRow.ColumnStyles.Add(new ColumnStyle(SizeType.Percent,100));
            templateRow.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
            templateRow.Controls.Add(templates,0,0);templateRow.Controls.Add(save,1,0);
            AddSetting(settings,0,"选择或填写模板名称",templateRow);
            AddSetting(settings,1,"内网 S3 上传地址",upload);
            AddSetting(settings,2,"外网 HTTPS S3 地址",download);
            AddSetting(settings,3,"Access Key",access);
            AddSetting(settings,4,"Secret Key",secret);
            AddSetting(settings,5,"Bucket",bucket);
            AddSetting(settings,6,"对象前缀（可空）",prefix);
            closeBehavior.Items.AddRange(new object[]{"询问","退出软件","转入后台"});
            AddSetting(settings,7,"点击 × 时",closeBehavior);
            closeBehavior.SelectionChangeCommitted+=(sender,args)=>SaveCloseBehavior((ClosePreference)closeBehavior.SelectedIndex);
            var actions=new FlowLayoutPanel{Dock=DockStyle.Fill,AutoScroll=true,WrapContents=true};
            actions.Controls.AddRange(new Control[]{loadFiles,start,stop,signAgain,copy,background});
            stack.Controls.Add(settings,0,0);stack.Controls.Add(drop,0,1);stack.Controls.Add(list,0,2);
            stack.Controls.Add(actions,0,3);stack.Controls.Add(meter,0,4);stack.Controls.Add(activity,0,5);stack.Controls.Add(status,0,6);
            Controls.Add(stack);
            DragEnter+=OnDragEnter;DragDrop+=AddDrop;drop.DragEnter+=OnDragEnter;drop.DragDrop+=AddDrop;
            list.SelectedIndexChanged+=(s,e)=>RefreshControls();
            templates.SelectionChangeCommitted+=(s,e)=>SwitchTemplate();
            save.Click+=(s,e)=>SaveTemplate();
            loadFiles.Click+=(s,e)=>{using(var dialog=new OpenFileDialog{Multiselect=true,CheckFileExists=true})
                if(dialog.ShowDialog(this)==DialogResult.OK)AddFiles(dialog.FileNames);};
            start.Click+=async(s,e)=>await RunUploads();
            signAgain.Click+=async(s,e)=>await RunOne();
            background.Click+=(s,e)=>EnterBackground();
            var trayMenu=new ContextMenuStrip();
            trayMenu.Items.Add("退出",null,(s,e)=>ExitFromTray());
            tray.ContextMenuStrip=trayMenu;
            tray.DoubleClick+=(s,e)=>ShowFromTray();
            FormClosed+=(s,e)=>{tray.Visible=false;tray.Dispose();trayMenu.Dispose();};
            stop.Click+=(s,e)=>{if(running!=null){running.Cancel();status.Text="正在取消当前批次。";}};
            copy.Click+=(s,e)=>{var j=Selected();if(j!=null&&j.Link!=null)PutClipboard(j.Link);};
            FormClosing+=HandleClose;
            try
            {
                state=TemplateStore.Load();
                RefreshTemplates(state.SelectedTemplate);
                closeBehavior.SelectedIndex=(int)state.CloseBehavior;
                status.Text="下载链接有效 24 小时。";
                if(!workerSafe)status.Text="当前环境不能安全约束子进程，未启用上传或签名。";
            }
            catch { Block("无法读取本地模板。未覆盖原文件、未启动任何任务。"); }
            RefreshControls();
        }

        ClosePreference? ShowCloseChoice()
        {
            using(var dialog=new Form{Text="关闭 MinioDropLink",StartPosition=FormStartPosition.CenterParent,
                FormBorderStyle=FormBorderStyle.FixedDialog,MaximizeBox=false,MinimizeBox=false,ShowInTaskbar=false,
                ClientSize=new Size(460,139)})
            {
                var layout=new TableLayoutPanel{Dock=DockStyle.Fill,ColumnCount=1,RowCount=2,Padding=new Padding(12)};
                layout.RowStyles.Add(new RowStyle(SizeType.Percent,100));layout.RowStyles.Add(new RowStyle(SizeType.Absolute,36));
                string taskNote=running!=null?"退出会停止上传或签名。":"退出后不保留本次任务和链接。";
                layout.Controls.Add(new Label{Dock=DockStyle.Fill,Text="退出软件，还是转入后台？\r\n"+taskNote+
                    " 转入后台会保留本次任务，你可以从托盘打开。\r\n会记住选择，可在窗口的「点击 × 时」修改。"},0,0);
                var options=new FlowLayoutPanel{Dock=DockStyle.Fill,FlowDirection=FlowDirection.RightToLeft};
                var cancel=Button("取消");cancel.DialogResult=DialogResult.Cancel;
                var bg=Button("转入后台");bg.DialogResult=DialogResult.No;
                var exit=Button("退出软件");exit.DialogResult=DialogResult.Yes;
                options.Controls.AddRange(new Control[]{cancel,bg,exit});
                layout.Controls.Add(options,0,1);dialog.Controls.Add(layout);dialog.CancelButton=cancel;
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

        static void AddSetting(TableLayoutPanel grid,int row,string name,Control value)
        {
            grid.RowStyles.Add(new RowStyle(SizeType.Absolute,31));
            grid.Controls.Add(new Label{Dock=DockStyle.Fill,Text=name,TextAlign=ContentAlignment.MiddleLeft},0,row);
            if(!(value is TableLayoutPanel))value.AccessibleName=name;
            grid.Controls.Add(value,1,row);
        }

        void RefreshTemplates(string selected)
        {
            pickingTemplate=true;
            templates.Items.Clear();
            foreach(var t in state.Templates)templates.Items.Add(t.Name);
            templates.Text=selected??"默认";
            var record=state.Find(templates.Text);if(record!=null)Fill(record.Profile.ToProfile());
            pickingTemplate=false;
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
            try{Fill(selected.Profile.ToProfile());state.SelectedTemplate=selected.Name;TemplateStore.Save(state);}
            catch{Block("无法保存当前模板选择，操作已停止。");}
        }
        void SaveTemplate()
        {
            if(writeFault)return;
            try
            {
                string name=TemplateBook.CheckedName(templates.Text);Profile p=CurrentProfile();
                var previous=state.Find(name);
                if(previous!=null && MessageBox.Show(this,"更新这个模板？已排队的任务仍使用各自的原配置。","更新模板",
                    MessageBoxButtons.YesNo,MessageBoxIcon.Question,MessageBoxDefaultButton.Button2)!=DialogResult.Yes)return;
                state.SaveNamed(name,p);TemplateStore.Save(state);RefreshTemplates(state.SelectedTemplate);status.Text="模板已保护保存。";
            }
            catch(ArgumentException e){status.Text=e.Message;}
            catch{Block("无法保存模板，操作已停止。");}
        }

        void OnDragEnter(object sender,DragEventArgs e)
        {
            e.Effect=running==null&&!writeFault&&e.Data!=null&&e.Data.GetDataPresent(DataFormats.FileDrop)?DragDropEffects.Copy:DragDropEffects.None;
        }
        async void AddDrop(object sender,DragEventArgs e)
        {
            if(running!=null||writeFault||e.Data==null)return;
            int before=jobs.Count;
            if(AddFiles(e.Data.GetData(DataFormats.FileDrop) as string[]??new string[0])&&workerSafe)
                await RunUploads(jobs.Skip(before).ToArray());
        }
        bool AddFiles(IEnumerable<string> files)
        {
            if(writeFault||state==null)return false;
            Profile p;string name;
            try{p=CurrentProfile();name=TemplateBook.CheckedName(templates.Text);}
            catch(ArgumentException e){status.Text=e.Message;return false;}
            var added=new List<UploadJob>();int rejected=0;
            foreach(string file in files)
            {
                try
                {
                    if(jobs.Count+added.Count>=250||!File.Exists(file)){rejected++;continue;}
                    added.Add(UploadJob.New(file,p,name));
                }
                catch(ArgumentException){rejected++;}
                catch(IOException){rejected++;}
                catch(UnauthorizedAccessException){rejected++;}
            }
            if(added.Count==0){status.Text="没有可加入的文件。本次最多 250 个任务；关闭后不保留列表。";return false;}
            jobs.AddRange(added);
            foreach(var j in added)list.Items.Add(j);
            if(list.SelectedIndex<0)list.SelectedIndex=0;
            status.Text=String.Format("已加入 {0} 个任务{1}。",added.Count,rejected==0?"":"，部分文件未加入");
            RefreshControls();return true;
        }
        UploadJob Selected(){return list.SelectedItem as UploadJob;}

        void RefreshControls()
        {
            bool idle=running==null&&!writeFault;
            bool active=idle&&workerSafe;
            UploadJob j=Selected();
            loadFiles.Enabled=save.Enabled=templates.Enabled=idle;
            closeBehavior.Enabled=state!=null&&!writeFault;
            start.Enabled=active&&state!=null&&jobs.Any(x=>x.Phase==JobPhase.Queued);
             signAgain.Enabled=active&&j!=null&&(j.Phase==JobPhase.Uploaded||j.Phase==JobPhase.Complete);
             copy.Enabled=idle&&j!=null&&j.Link!=null;
             stop.Enabled=running!=null&&!writeFault;
            foreach(var val in new[]{upload,download,bucket,prefix,access,secret})val.Enabled=idle;
            activity.Visible=running!=null;
            if(running==null){activity.MarqueeAnimationSpeed=0;meter.Text="";}
        }
        void RefreshRow(UploadJob j)
        {
            int row=list.Items.IndexOf(j);
            if(row>=0){bool picked=list.SelectedIndex==row;list.Items[row]=j;if(picked)list.SelectedIndex=row;}
        }
        void Caption(UploadJob j,string detail)
        {
            j.Detail=detail;RefreshRow(j);
            status.Text=UploadJob.Label(j.Phase)+" · "+Path.GetFileName(j.FilePath)+(String.IsNullOrEmpty(detail)?"":" · "+detail);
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
        bool PutClipboard(string text)
        {
            try{Clipboard.SetText(text);return true;}
            catch(ExternalException){status.Text="链接已生成，剪贴板暂不可用。请选中复制。";return false;}
        }
        void Busy(string label)
        {
            meter.Text=label;activity.Style=ProgressBarStyle.Marquee;activity.MarqueeAnimationSpeed=25;
        }
        void DisplayProgress(UploadJob j,McProgress data)
        {
            if(running==null||j.Phase!=JobPhase.Uploading)return;
            activity.Style=ProgressBarStyle.Continuous;
            activity.Value=Math.Min(100,(int)data.Percent);
            meter.Text=data.Counters+" · "+(data.Approximate?"约 ":"")+data.Percent.ToString("0.##")+"%"+
                (String.IsNullOrEmpty(data.Speed)?"":" · "+data.Speed)+
                (String.IsNullOrEmpty(data.Eta)?(data.Percent<100?" · mc 未提供 ETA":""):" · 预计剩余 "+data.Eta)+
                (data.Percent>=100?" · 等待服务端确认":"");
        }

        bool ConfirmHttp(Profile p)
        {
            string address=p.Upload.GetLeftPart(UriPartial.Authority);
            if(p.Upload.Scheme=="https"||trustedHttp.Contains(address))return true;
            if(MessageBox.Show(this,"内网入口 "+address+" 使用 HTTP，不加密传输。确认在获准的可信内网继续？",
                "确认内网连接",MessageBoxButtons.OKCancel,MessageBoxIcon.Warning,MessageBoxDefaultButton.Button2)!=DialogResult.OK)return false;
            trustedHttp.Add(address);return true;
        }
        async Task<bool> VerifyBinary()
        {
            status.Text="校验随包的 mc.exe…";
            if(File.Exists(executable)&&await Task.Run(()=>McBinary.Verify(executable)))return true;
            status.Text="随包的 mc.exe 丢失或校验不一致，请重新解压完整 ZIP。";return false;
        }

        async Task RunUploads(UploadJob[] only=null)
        {
            if(writeFault||!workerSafe||running!=null||state==null)return;
            var batch=(only??jobs.ToArray()).Where(j=>j.Phase==JobPhase.Queued).ToArray();if(batch.Length==0)return;
            var links=new List<string>();
            running=new CancellationTokenSource();RefreshControls();
            try
            {
                if(!await VerifyBinary())return;
                var runner=new McRunner(executable);
                foreach(var j in batch)
                {
                    if(running.IsCancellationRequested)break;
                    Profile p=j.Snapshot;
                    if(!ConfirmHttp(p))break;
                    try
                    {
                        using(var locked=j.LockOriginal())
                        {
                            Advance(j,JobPhase.Uploading,null);Busy("等待 mc 返回实时进度…");
                            var progress=new Progress<McProgress>(value=>DisplayProgress(j,value));
                            await runner.Upload(j.FilePath,p,j.ObjectKey,progress,running.Token);
                            Advance(j,JobPhase.Uploaded,null);
                        }
                        if(running.IsCancellationRequested)break;
                        string link=await SignJob(j,p,runner,running.Token);
                        if(link==null)break;
                        links.Add(link);if(PutClipboard(String.Join(Environment.NewLine,links)))status.Text="已复制 "+links.Count+" 个链接。";
                    }
                    catch(SourceChangedException){Advance(j,JobPhase.SourceChanged,"可把当前文件重新加入队列。");}
                    catch(OperationCanceledException)
                    {
                        if(j.Phase==JobPhase.Uploading)Advance(j,JobPhase.Uncertain,"已取消。远端可能留下对象或未完成分片。");
                        break;
                    }
                    catch(Exception e)
                    {
                        if(j.Phase==JobPhase.Uploading)
                            Advance(j,JobPhase.Uncertain,e is McFailure?e.Message:"上传结果无法确认。重新加入文件时会使用新对象键。");
                        else if(j.Phase==JobPhase.Queued)
                            Advance(j,JobPhase.SourceChanged,"无法打开原文件，请检查位置和权限。");
                        break;
                    }
                }
            }
            catch(Exception){status.Text="操作未完成；请检查本地磁盘和 mc.exe。";}
            finally{FinishRun();}
        }

        async Task<string> SignJob(UploadJob j,Profile p,McRunner runner,CancellationToken cancellation)
        {
            j.Link=null;
            Advance(j,JobPhase.Signing,null);Busy("正在签名（此步骤没有传输进度）…");
            try
            {
                string link=await runner.Sign(p,j.ObjectKey,cancellation);
                Advance(j,JobPhase.Complete,null);
                j.Link=link;return link;
            }
            catch(OperationCanceledException){Advance(j,JobPhase.Uploaded,"签名已取消，文件已上传；可以仅重签。");return null;}
            catch(Exception e){Advance(j,JobPhase.Uploaded,e is McFailure?e.Message:"签名失败，可以仅重签。");return null;}
        }

        async Task RunOne()
        {
            UploadJob j=Selected();
            if(j==null||running!=null||writeFault||!workerSafe||
                (j.Phase!=JobPhase.Complete&&j.Phase!=JobPhase.Uploaded))return;
            running=new CancellationTokenSource();RefreshControls();
            try
            {
                if(!await VerifyBinary())return;
                string link=await SignJob(j,j.Snapshot,new McRunner(executable),running.Token);
                if(link!=null&&PutClipboard(link))status.Text="已复制新链接。";
            }
            catch(Exception){Caption(j,"无法签名；没有重新上传。");}
            finally{FinishRun();}
        }

        void FinishRun()
        {
            running.Dispose();running=null;RefreshControls();if(closePending)Close();
        }

    }
}
