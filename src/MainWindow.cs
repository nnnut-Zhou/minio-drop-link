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
[assembly: System.Reflection.AssemblyVersion("0.1.0.0")]
[assembly: System.Reflection.AssemblyFileVersion("0.1.0.0")]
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
                    Application.Run(new MainWindow());
                }
                finally { guard.ReleaseMutex(); }
            }
        }
    }

    internal sealed class UploadJob
    {
        public string FilePath;
        public string ObjectKey;
        public string State = "待上传";
        public string Link;
        public Profile UsedProfile;
        public bool Started, Uploaded;
        public override string ToString() { return State + "  ·  " + Path.GetFileName(FilePath); }
    }

    internal sealed class MainWindow : Form
    {
        readonly TextBox upload = NewBox(), download=NewBox(), access=NewBox(), secret=NewBox(), bucket=NewBox(), prefix=NewBox();
        readonly Label status = new Label {Dock=DockStyle.Fill,AutoEllipsis=true,TextAlign=ContentAlignment.MiddleLeft};
        readonly Label drop = new Label {Text="将文件拖到这里", Dock=DockStyle.Fill,TextAlign=ContentAlignment.MiddleCenter,
                                         BackColor=Color.FromArgb(232,241,250), BorderStyle=BorderStyle.FixedSingle, AllowDrop=true };
        readonly ListBox list = new ListBox {Dock=DockStyle.Fill,HorizontalScrollbar=true};
        readonly ProgressBar activity = new ProgressBar {Dock=DockStyle.Fill,Style=ProgressBarStyle.Marquee,MarqueeAnimationSpeed=0,Visible=false};
        readonly Button loadFiles=Button("选文件"), start=Button("开始上传"), stop=Button("取消当前批次"),
                        copy=Button("复制选中链接"), signAgain=Button("仅重新签名"), save=Button("保存设置");
        readonly string executable=Path.Combine(AppDomain.CurrentDomain.BaseDirectory,"mc.exe");
        CancellationTokenSource running;
        bool closePending;
        Uri acknowledgedPlaintext;

        static TextBox NewBox(){return new TextBox {Dock=DockStyle.Fill,MaxLength=3000};}
        static Button Button(string s){return new Button {Text=s,AutoSize=true,MinimumSize=new Size(80,28)};}

        public MainWindow()
        {
            Text="MinioDropLink"; StartPosition=FormStartPosition.CenterScreen;
            AutoScaleMode=AutoScaleMode.Dpi; ClientSize=new Size(700,540); MinimumSize=new Size(590,490); AllowDrop=true;
            secret.UseSystemPasswordChar=true;
            var stack=new TableLayoutPanel {Dock=DockStyle.Fill,ColumnCount=1,RowCount=6,Padding=new Padding(12)};
            stack.RowStyles.Add(new RowStyle(SizeType.Absolute,193));
            stack.RowStyles.Add(new RowStyle(SizeType.Absolute,52));
            stack.RowStyles.Add(new RowStyle(SizeType.Percent,100));
            stack.RowStyles.Add(new RowStyle(SizeType.Absolute,36));
            stack.RowStyles.Add(new RowStyle(SizeType.Absolute,14));
            stack.RowStyles.Add(new RowStyle(SizeType.Absolute,31));
            var settings=new TableLayoutPanel {Dock=DockStyle.Fill,ColumnCount=2,RowCount=6};
            settings.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute,136));
            settings.ColumnStyles.Add(new ColumnStyle(SizeType.Percent,100));
            AddSetting(settings,0,"内网 S3 上传地址",upload);
            AddSetting(settings,1,"外网 HTTPS S3 地址",download);
            AddSetting(settings,2,"Access Key",access);
            AddSetting(settings,3,"Secret Key",secret);
            AddSetting(settings,4,"Bucket",bucket);
            AddSetting(settings,5,"对象前缀（可空）",prefix);
            var actions=new FlowLayoutPanel {Dock=DockStyle.Fill,AutoScroll=true,WrapContents=false};
            actions.Controls.AddRange(new Control[]{loadFiles,start,stop,copy,signAgain,save});
            stack.Controls.Add(settings,0,0);stack.Controls.Add(drop,0,1);stack.Controls.Add(list,0,2);
            stack.Controls.Add(actions,0,3);stack.Controls.Add(activity,0,4);stack.Controls.Add(status,0,5);
            Controls.Add(stack);
            DragEnter+=Enter;DragDrop+=AddDrop;drop.DragEnter+=Enter;drop.DragDrop+=AddDrop;
            list.SelectedIndexChanged+=(s,e)=>RefreshControls();
            loadFiles.Click+=(s,e)=>{ using(var dialog=new OpenFileDialog {Multiselect=true,CheckFileExists=true})
                if(dialog.ShowDialog(this)==DialogResult.OK) AddFiles(dialog.FileNames); };
            save.Click+=(s,e)=>SaveSettings();
            start.Click+=async(s,e)=>await RunBatch(false);
            signAgain.Click+=async(s,e)=>await RunBatch(true);
            stop.Click+=(s,e)=>{if(running!=null) { running.Cancel(); status.Text="正在取消；不会删除服务器上的对象。"; }};
            copy.Click+=(s,e)=>{UploadJob j=Selected(); if(j!=null&&j.Link!=null)PutClipboard(j.Link);};
            FormClosing+=(s,e)=>{
                if(running==null)return;
                closePending=true;running.Cancel();e.Cancel=true;
                status.Text="正在安全结束当前操作…";
            };
            try
            {
                var profile=SettingsStore.Load();
                if(profile!=null)
                {
                    upload.Text=profile.Upload.GetLeftPart(UriPartial.Authority);
                    download.Text=profile.Download.GetLeftPart(UriPartial.Authority);
                    access.Text=profile.Access;secret.Text=profile.Secret;bucket.Text=profile.Bucket;prefix.Text=profile.Prefix;
                }
                status.Text="下载链接有效 24 小时。";
            }
            catch (Exception) {status.Text="无法读取旧设置，请重新输入。";}
            RefreshControls();
        }

        static void AddSetting(TableLayoutPanel grid,int row,string name,TextBox value)
        {
            grid.RowStyles.Add(new RowStyle(SizeType.Absolute,30));
            grid.Controls.Add(new Label { Dock=DockStyle.Fill,Text=name,TextAlign=ContentAlignment.MiddleLeft },0,row);
            value.AccessibleName=name;grid.Controls.Add(value,1,row);
        }

        void Enter(object sender,DragEventArgs e)
        {
            e.Effect=running==null&&e.Data!=null&&e.Data.GetDataPresent(DataFormats.FileDrop)?DragDropEffects.Copy:DragDropEffects.None;
        }

        async void AddDrop(object sender,DragEventArgs e)
        {
            if(running!=null||e.Data==null)return;
            AddFiles(e.Data.GetData(DataFormats.FileDrop) as string[]??new string[0]);
            if(start.Enabled)await RunBatch(false);
        }

        void AddFiles(IEnumerable<string> files)
        {
            int rejected=0, accepted=0;
            foreach(string f in files)
            {
                if(!File.Exists(f)) {rejected++;continue;}
                string path=Path.GetFullPath(f);
                if(list.Items.Cast<UploadJob>().Any(j=>!j.Started&&String.Equals(j.FilePath,path,StringComparison.OrdinalIgnoreCase)))continue;
                list.Items.Add(new UploadJob {FilePath=path});accepted++;
            }
            if(list.SelectedIndex<0&&list.Items.Count>0)list.SelectedIndex=0;
            status.Text=String.Format("加入 {0} 个文件{1}。",accepted,rejected==0?"":"；目录或不存在的文件已跳过");
            RefreshControls();
        }

        Profile CurrentProfile()
        {
            return new Profile(upload.Text,download.Text,access.Text,secret.Text,bucket.Text,prefix.Text);
        }

        void SaveSettings()
        {
            try { Profile p=CurrentProfile();SettingsStore.Save(p);status.Text="设置已保存，凭据仅当前 Windows 账号可解密。"; }
            catch(ArgumentException e){status.Text=e.Message;}
            catch(Exception){status.Text="无法保存设置；请检查当前账号对应用目录的权限。";}
        }

        UploadJob Selected(){return list.SelectedItem as UploadJob;}

        void RefreshControls()
        {
            bool idle=running==null;
            loadFiles.Enabled=save.Enabled=idle;stop.Enabled=!idle;
            start.Enabled=idle&&list.Items.Cast<UploadJob>().Any(j=>!j.Started);
            UploadJob job=Selected();copy.Enabled=idle&&job!=null&&job.Link!=null;
            signAgain.Enabled=idle&&job!=null&&job.Uploaded;
            foreach(TextBox input in new[]{upload,download,bucket,prefix,access,secret})input.Enabled=idle;
            activity.Visible=!idle;activity.MarqueeAnimationSpeed=idle?0:24;
        }

        void Update(UploadJob j,string state)
        {
            j.State=state;
            int i=list.Items.IndexOf(j);
            if(i>=0)
            {
                bool wasSelected=list.SelectedIndex==i;list.Items[i]=j;
                if(wasSelected)list.SelectedIndex=i;
            }
            status.Text=state+" · "+Path.GetFileName(j.FilePath);
        }

        bool PutClipboard(string text)
        {
            try {Clipboard.SetText(text);return true;}
            catch(ExternalException) {status.Text="链接已生成，剪贴板暂不可用。请选中此行后重试复制。";return false;}
        }

        async Task RunBatch(bool retry)
        {
            if(running!=null)return;
            Profile profile;try{profile=CurrentProfile();}
            catch(ArgumentException e){status.Text=e.Message;return;}
            if(retry&&(Selected()==null||!Selected().Uploaded||!Selected().UsedProfile.SameDestination(profile)))
            {status.Text="仅能给同一内网入口、外网入口和 Bucket 内的已上传对象重新签名。";return;}
            if(!retry&&profile.Upload.Scheme=="http"&&acknowledgedPlaintext!=profile.Upload)
            {
                if(MessageBox.Show(this,"当前内网上传地址使用 HTTP，文件内容不加密。仅在你信任并获准使用该内网时继续。","确认内网上传",MessageBoxButtons.OKCancel,MessageBoxIcon.Warning)!=DialogResult.OK)return;
                acknowledgedPlaintext=profile.Upload;
            }
            var jobs=retry?new[]{Selected()}:list.Items.Cast<UploadJob>().Where(j=>!j.Started).ToArray();
            var links=new List<string>();
            var runner=new McRunner(executable);
            running=new CancellationTokenSource();RefreshControls();
            try
            {
                status.Text="校验随包提供的 mc.exe…";
                if(!File.Exists(executable)||!await Task.Run(()=>McBinary.Verify(executable)))
                {status.Text="随包的 mc.exe 丢失或校验不一致，请重新解压完整 ZIP。";return;}
                foreach(UploadJob j in jobs)
                {
                    if(running.IsCancellationRequested)break;
                    try
                    {
                        if(!retry)
                        {
                            j.ObjectKey=profile.MakeObjectKey(j.FilePath);j.UsedProfile=profile;j.Started=true;
                            Update(j,"内网上传中");
                            await runner.Upload(j.FilePath,profile,j.ObjectKey,running.Token);
                            j.Uploaded=true;
                        }
                        Update(j,"已上传，正在生成外网链接");
                        j.Link=await runner.Sign(profile,j.ObjectKey,running.Token);
                        links.Add(j.Link);Update(j,"链接就绪");PutClipboard(String.Join(Environment.NewLine,links));
                    }
                    catch(OperationCanceledException)
                    {
                        Update(j,j.Uploaded?"已上传，签名取消":"上传中止，请先检查远端对象或未完成分片");
                        break;
                    }
                    catch(McFailure e) {Update(j,(j.Uploaded?"已上传，可重签：":"")+e.Message);}
                    catch(ArgumentException e) {Update(j,e.Message);}
                    catch(Exception) {Update(j,j.Uploaded?"已上传，可重签：无法执行签名":"无法启动或完成上传");}
                }
                if(links.Count>0&&!running.IsCancellationRequested)
                {
                    int count=links.Count;
                    if(PutClipboard(String.Join(Environment.NewLine,links)))
                        status.Text=String.Format("已复制 {0} 个外网链接，有效 24 小时{1}。",count,
                            count==jobs.Length?"":"；其他文件状态见列表");
                }
            }
            catch(Exception) {status.Text="无法读取或校验随包的 mc.exe。";}
            finally
            {
                running.Dispose();running=null;RefreshControls();
                if(closePending)Close();
            }
        }
    }
}
