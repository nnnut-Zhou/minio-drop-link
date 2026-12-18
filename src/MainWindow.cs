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

    internal sealed class MainWindow : Form
    {
        readonly TextBox upload=NewBox(), download=NewBox(), access=NewBox(), secret=NewBox(), bucket=NewBox(), prefix=NewBox();
        readonly ComboBox templates=new ComboBox{Dock=DockStyle.Fill,DropDownStyle=ComboBoxStyle.DropDown,MaxLength=40,AccessibleName="模板名称"};
        readonly Label status=new Label{Dock=DockStyle.Fill,AutoEllipsis=true,TextAlign=ContentAlignment.MiddleLeft};
        readonly Label meter=new Label{Dock=DockStyle.Fill,AutoEllipsis=true,TextAlign=ContentAlignment.MiddleLeft};
        readonly Label drop=new Label{Text="拖入文件开始，重启后不会自动继续",Dock=DockStyle.Fill,TextAlign=ContentAlignment.MiddleCenter,
            BackColor=Color.FromArgb(232,241,250),BorderStyle=BorderStyle.FixedSingle,AllowDrop=true};
        readonly ListBox list=new ListBox{Dock=DockStyle.Fill,HorizontalScrollbar=true};
        readonly ProgressBar activity=new ProgressBar{Dock=DockStyle.Fill,Style=ProgressBarStyle.Marquee,MarqueeAnimationSpeed=0,Visible=false};
        readonly Button loadFiles=Button("选文件"), start=Button("上传待办"), stop=Button("取消当前批次"), copy=Button("复制链接"),
            check=Button("查验远端"), signAgain=Button("仅重新签名"), requeue=Button("用新对象重传"), locate=Button("定位原文件"),
            save=Button("保存模板"), clear=Button("清除已结束记录");
        readonly string executable=Path.Combine(AppDomain.CurrentDomain.BaseDirectory,"mc.exe");
        readonly bool workerSafe;
        readonly HashSet<string> trustedHttp=new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        CancellationTokenSource running;
        WorkspaceDocument state;
        bool closePending, writeFault, pickingTemplate;

        static TextBox NewBox(){return new TextBox{Dock=DockStyle.Fill,MaxLength=3000};}
        static Button Button(string text){return new Button{Text=text,AutoSize=true,MinimumSize=new Size(78,28)};}

        public MainWindow(bool workerSafe)
        {
            this.workerSafe=workerSafe;
            Text="MinioDropLink";StartPosition=FormStartPosition.CenterScreen;AutoScaleMode=AutoScaleMode.Dpi;
            ClientSize=new Size(866,620);MinimumSize=new Size(750,555);AllowDrop=true;
            secret.UseSystemPasswordChar=true;
            var stack=new TableLayoutPanel{Dock=DockStyle.Fill,ColumnCount=1,RowCount=7,Padding=new Padding(12)};
            stack.RowStyles.Add(new RowStyle(SizeType.Absolute,223));
            stack.RowStyles.Add(new RowStyle(SizeType.Absolute,49));
            stack.RowStyles.Add(new RowStyle(SizeType.Percent,100));
            stack.RowStyles.Add(new RowStyle(SizeType.Absolute,68));
            stack.RowStyles.Add(new RowStyle(SizeType.Absolute,24));
            stack.RowStyles.Add(new RowStyle(SizeType.Absolute,12));
            stack.RowStyles.Add(new RowStyle(SizeType.Absolute,30));
            var settings=new TableLayoutPanel{Dock=DockStyle.Fill,ColumnCount=2,RowCount=7};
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
            var actions=new FlowLayoutPanel{Dock=DockStyle.Fill,AutoScroll=true,WrapContents=true};
            actions.Controls.AddRange(new Control[]{loadFiles,start,stop,check,signAgain,requeue,locate,copy,clear});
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
            signAgain.Click+=async(s,e)=>await RunOne(false);
            check.Click+=async(s,e)=>await RunOne(true);
            requeue.Click+=(s,e)=>RetryWithNewObject();
            locate.Click+=(s,e)=>LocateOriginal();
            clear.Click+=(s,e)=>ClearEnded();
            stop.Click+=(s,e)=>{if(running!=null){running.Cancel();status.Text="正在取消，已保存的任务会保留。";}};
            copy.Click+=(s,e)=>{var j=Selected();if(j!=null&&j.Link!=null)PutClipboard(j.Link);};
            FormClosing+=(s,e)=>{
                if(running==null)return;
                e.Cancel=true;
                if(closePending)return;
                if(MessageBox.Show(this,"当前操作还没完成。取消操作并退出？下次启动不会自动重传，也不会删除服务器对象。","退出确认",
                    MessageBoxButtons.YesNo,MessageBoxIcon.Warning,MessageBoxDefaultButton.Button2)!=DialogResult.Yes)return;
                closePending=true;running.Cancel();status.Text="正在安全结束，任务会保留。";
            };
            try
            {
                state=WorkspaceStore.Load();
                RefreshTemplates(state.SelectedTemplate);
                foreach(var job in state.Jobs)list.Items.Add(job);
                status.Text=state.Jobs.Count>0?"已恢复本地队列。选任务查验、重签或手动继续。":"下载链接有效 24 小时。";
                if(!workerSafe)status.Text="当前环境不能安全约束子进程，未启用上传或签名。";
            }
            catch { Block("无法读取本地模板或队列。未覆盖原文件、未启动任何任务。"); }
            RefreshControls();
        }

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
            try{Fill(selected.Profile.ToProfile());state.SelectedTemplate=selected.Name;WorkspaceStore.Save(state);}
            catch{Block("无法保存当前模板选择，操作已停止。");}
        }
        void SaveTemplate()
        {
            if(writeFault)return;
            try
            {
                string name=WorkspaceDocument.CheckedName(templates.Text);Profile p=CurrentProfile();
                var previous=state.Find(name);
                if(previous!=null && MessageBox.Show(this,"更新这个模板？已排队的任务仍使用各自的原配置。","更新模板",
                    MessageBoxButtons.YesNo,MessageBoxIcon.Question,MessageBoxDefaultButton.Button2)!=DialogResult.Yes)return;
                state.Upsert(name,p);WorkspaceStore.Save(state);RefreshTemplates(state.SelectedTemplate);status.Text="模板已保护保存。";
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
            int before=state.Jobs.Count;
            if(AddFiles(e.Data.GetData(DataFormats.FileDrop) as string[]??new string[0])&&workerSafe)
                await RunUploads(state.Jobs.Skip(before).ToArray());
        }
        bool AddFiles(IEnumerable<string> files)
        {
            if(writeFault||state==null)return false;
            Profile p;string name;
            try{p=CurrentProfile();name=WorkspaceDocument.CheckedName(templates.Text);}
            catch(ArgumentException e){status.Text=e.Message;return false;}
            var added=new List<UploadJob>();int rejected=0;
            foreach(string file in files)
            {
                try
                {
                    if(state.Jobs.Count+added.Count>=WorkspaceDocument.JobLimit||!File.Exists(file)){rejected++;continue;}
                    added.Add(UploadJob.New(file,p,name));
                }
                catch(ArgumentException){rejected++;}
                catch(IOException){rejected++;}
                catch(UnauthorizedAccessException){rejected++;}
            }
            if(added.Count==0){status.Text="没有可加入的文件。最多保留 250 条记录，可清除已结束任务。";return false;}
            state.Jobs.AddRange(added);
            try{WorkspaceStore.Save(state);}
            catch{Block("无法保存新任务，未启动上传。");return false;}
            foreach(var j in added)list.Items.Add(j);
            if(list.SelectedIndex<0)list.SelectedIndex=0;
            status.Text=String.Format("已保存 {0} 个任务{1}。",added.Count,rejected==0?"":"，部分文件未加入");
            RefreshControls();return true;
        }
        UploadJob Selected(){return list.SelectedItem as UploadJob;}

        void RefreshControls()
        {
            bool idle=running==null&&!writeFault;
            bool active=idle&&workerSafe;
            UploadJob j=Selected();
            loadFiles.Enabled=save.Enabled=templates.Enabled=idle;
            start.Enabled=active&&state!=null&&state.Jobs.Any(x=>x.Phase==JobPhase.Queued);
            check.Enabled=active&&j!=null&&j.Phase==JobPhase.Uncertain;
            signAgain.Enabled=active&&j!=null&&(j.Phase==JobPhase.Uploaded||j.Phase==JobPhase.Complete);
            requeue.Enabled=idle&&j!=null&&j.Phase==JobPhase.Uncertain;
            locate.Enabled=idle&&j!=null&&(j.Phase==JobPhase.Queued||j.Phase==JobPhase.SourceChanged||j.Phase==JobPhase.Uncertain);
            copy.Enabled=idle&&j!=null&&j.Link!=null;
            clear.Enabled=idle&&state!=null&&state.Jobs.Any(x=>x.Phase==JobPhase.Complete||x.Phase==JobPhase.Replaced);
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
        {WorkspaceStore.Transition(state,j,phase);Caption(j,detail);}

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
            var jobs=(only??state.Jobs.ToArray()).Where(j=>j.Phase==JobPhase.Queued).ToArray();if(jobs.Length==0)return;
            var links=new List<string>();
            running=new CancellationTokenSource();RefreshControls();
            try
            {
                if(!await VerifyBinary())return;
                var runner=new McRunner(executable);
                foreach(var j in jobs)
                {
                    if(running.IsCancellationRequested)break;
                    Profile p=j.Snapshot.ToProfile();
                    if(!ConfirmHttp(p))break;
                    try
                    {
                        using(var locked=j.LockOriginal())
                        {
                            Advance(j,JobPhase.Uploading,null);Busy("等待 mc 返回实时进度…");
                            var progress=new Progress<McProgress>(value=>DisplayProgress(j,value));
                            await runner.Upload(j.FilePath,p,j.ObjectKey,j.Id,progress,running.Token);
                            Advance(j,JobPhase.Uploaded,null);
                        }
                        if(running.IsCancellationRequested)break;
                        string link=await SignJob(j,p,runner,running.Token);
                        if(link==null)break;
                        links.Add(link);if(PutClipboard(String.Join(Environment.NewLine,links)))status.Text="已复制 "+links.Count+" 个链接。";
                    }
                    catch(SourceChangedException){Advance(j,JobPhase.SourceChanged,"请定位原文件，或者将新版文件作为新任务加入。");}
                    catch(JournalFailure){throw;}
                    catch(OperationCanceledException)
                    {
                        if(j.Phase==JobPhase.Uploading)Advance(j,JobPhase.Uncertain,"已取消，请先查验远端。");
                        break;
                    }
                    catch(Exception e)
                    {
                        if(j.Phase==JobPhase.Uploading)
                            Advance(j,JobPhase.Uncertain,e is McFailure?e.Message:"上传结果无法确认，请先查验远端。");
                        else if(j.Phase==JobPhase.Queued)
                            Advance(j,JobPhase.SourceChanged,"无法打开原文件，请检查位置和权限。");
                        break;
                    }
                }
            }
            catch(JournalFailure){Block("无法写入任务记录，已停止。请检查磁盘；重启后查验远端，不要覆盖。");}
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
            catch(JournalFailure){throw;}
            catch(OperationCanceledException){Advance(j,JobPhase.Uploaded,"签名已取消，文件已上传；可以仅重签。");return null;}
            catch(Exception e){Advance(j,JobPhase.Uploaded,e is McFailure?e.Message:"签名失败，可以仅重签。");return null;}
        }

        async Task RunOne(bool stat)
        {
            UploadJob j=Selected();if(j==null||running!=null||writeFault||!workerSafe)return;
            if(stat?j.Phase!=JobPhase.Uncertain:j.Phase!=JobPhase.Complete&&j.Phase!=JobPhase.Uploaded)return;
            Profile p=j.Snapshot.ToProfile();
            if(stat&&!ConfirmHttp(p))return;
            running=new CancellationTokenSource();RefreshControls();
            try
            {
                if(!await VerifyBinary())return;
                var runner=new McRunner(executable);
                if(stat)
                {
                    Busy("正在查验原内网入口上的对象…");
                    bool matched=await runner.IsCommitted(p,j.ObjectKey,j.Id,j.Length,running.Token);
                    if(matched)Advance(j,JobPhase.Uploaded,"已核对任务标识和大小，可仅重新签名。");
                    else Caption(j,"未核对到匹配的任务标识和大小，未覆盖、未重新上传。");
                }
                else
                {
                    string link=await SignJob(j,p,runner,running.Token);
                    if(link!=null&&PutClipboard(link))status.Text="已复制新链接。";
                }
            }
            catch(JournalFailure){Block("无法保存任务状态；已停止操作。");}
            catch(OperationCanceledException){Caption(j,"已取消；原对象和记录未修改。");}
            catch(Exception e){Caption(j,e is McFailure?e.Message:"无法查验或签名；没有重传。");}
            finally{FinishRun();}
        }

        void FinishRun()
        {
            running.Dispose();running=null;RefreshControls();if(closePending)Close();
        }

        void LocateOriginal()
        {
            var j=Selected();if(j==null)return;
            using(var picker=new OpenFileDialog{Title="定位这项任务的原文件",CheckFileExists=true})
            {
                if(picker.ShowDialog(this)!=DialogResult.OK)return;
                try
                {
                    if(!j.MatchesFile(picker.FileName)){status.Text="大小或修改时间不一致。新版文件请作为新任务加入。";return;}
                    if(MessageBox.Show(this,"大小和修改时间匹配。确认选择的是原文件？旧对象键不会更改。","确认原文件",
                        MessageBoxButtons.YesNo,MessageBoxIcon.Question,MessageBoxDefaultButton.Button2)!=DialogResult.Yes)return;
                    j.FilePath=Path.GetFullPath(picker.FileName);
                    if(j.Phase==JobPhase.SourceChanged)j.Phase=JobPhase.Queued;
                    WorkspaceStore.Save(state);Caption(j,"原文件位置已保存。");
                }
                catch{Block("无法保存原文件位置，操作已停止。");}
            }
            RefreshControls();
        }
        void RetryWithNewObject()
        {
            var j=Selected();if(j==null||j.Phase!=JobPhase.Uncertain)return;
            if(!j.MatchesFile(j.FilePath)){status.Text="先定位原文件，或者把改过的文件作为新任务加入。";return;}
            if(state.Jobs.Count>=WorkspaceDocument.JobLimit){status.Text="队列已满，请先清除已结束记录。";return;}
            if(MessageBox.Show(this,"会另建新对象键，旧对象可能已存在，不会被覆盖或删除。继续？","用新对象重传",
                MessageBoxButtons.YesNo,MessageBoxIcon.Warning,MessageBoxDefaultButton.Button2)!=DialogResult.Yes)return;
            try
            {
                var next=UploadJob.New(j.FilePath,j.Snapshot.ToProfile(),j.Template);
                state.Jobs.Add(next);j.Phase=JobPhase.Replaced;WorkspaceStore.Save(state);
                Caption(j,null);list.Items.Add(next);list.SelectedItem=next;status.Text="已保存新任务。点击「上传待办」才会开始。";
            }
            catch{Block("无法保存重传任务，未发起远端操作。");}
            RefreshControls();
        }
        void ClearEnded()
        {
            if(MessageBox.Show(this,"只清除本机已完成及已另建重传的记录，不会删除任何远端对象。","清除已结束记录",
                MessageBoxButtons.YesNo,MessageBoxIcon.Question,MessageBoxDefaultButton.Button2)!=DialogResult.Yes)return;
            try
            {
                state.Jobs.RemoveAll(j=>j.Phase==JobPhase.Complete||j.Phase==JobPhase.Replaced);
                WorkspaceStore.Save(state);
                list.Items.Clear();foreach(var j in state.Jobs)list.Items.Add(j);
                status.Text="已清除本机记录。";
            }
            catch{Block("无法清除记录，操作已停止。");}
            RefreshControls();
        }
    }
}
