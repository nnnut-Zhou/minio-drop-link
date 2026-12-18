using System;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.IO;
using System.Runtime.InteropServices;
using System.Windows.Forms;

namespace MinioDropLink
{
    internal sealed partial class MainWindow
    {
        Panel viewport,home,drawer;
        Label targetName,targetPath,emptyList;
        MiniButton settingsButton,closeButton,minimizeButton;
        readonly ToolTip uiTips=new ToolTip{AutoPopDelay=8500,InitialDelay=500};
        readonly Timer slideTimer=new Timer{Interval=16};
        readonly Stopwatch slideClock=Stopwatch.StartNew();
        bool settingsOpen;
        double settingsPosition,settingsFrom;
        long settingsStarted;

        [DllImport("user32.dll")] static extern bool ReleaseCapture();
        [DllImport("user32.dll")] static extern IntPtr SendMessage(IntPtr h,int m,IntPtr w,IntPtr l);
        [DllImport("dwmapi.dll")] static extern int DwmSetWindowAttribute(IntPtr h,int a,ref int v,int size);
        void CaptionDrag(object sender,MouseEventArgs e){if(e.Button==MouseButtons.Left){ReleaseCapture();SendMessage(Handle,0x00A1,new IntPtr(2),IntPtr.Zero);}}
        protected override void OnHandleCreated(EventArgs e)
        {
            base.OnHandleCreated(e);
            try{int rounded=2;DwmSetWindowAttribute(Handle,33,ref rounded,4);}catch(DllNotFoundException){}catch(EntryPointNotFoundException){}
        }
        protected override bool ProcessCmdKey(ref Message msg,Keys keys)
        {
            if(keys==(Keys.Control|Keys.Oemcomma)){ToggleSettings(!settingsOpen);return true;}
            if(keys==Keys.Escape&&settingsOpen){ToggleSettings(false);return true;}
            return base.ProcessCmdKey(ref msg,keys);
        }

        static Label TextLabel(string text,float size,Color color,bool bold=false)
        {
            return new Label{Text=text,Font=MiniColors.Font(size,bold?FontStyle.Bold:FontStyle.Regular),Dock=DockStyle.Fill,
                AutoEllipsis=true,ForeColor=color,TextAlign=ContentAlignment.MiddleLeft,Margin=new Padding(0)};
        }
        static TableLayoutPanel Grid(int cols,int rows)
        {
            var result=new TableLayoutPanel{Dock=DockStyle.Fill,ColumnCount=cols,RowCount=rows,
                Margin=new Padding(0),Padding=new Padding(0),BackColor=MiniColors.Paper};
            if(rows==1)result.RowStyles.Add(new RowStyle(SizeType.Percent,100));
            return result;
        }
        static void Rows(TableLayoutPanel t,params int[] heights)
        {foreach(int h in heights)t.RowStyles.Add(new RowStyle(h<0?SizeType.Percent:SizeType.Absolute,h<0?100:h));}
        static void Cols(TableLayoutPanel t,params int[] widths)
        {foreach(int w in widths)t.ColumnStyles.Add(new ColumnStyle(w<0?SizeType.Percent:SizeType.Absolute,w<0?100:w));}
        static void Place(TableLayoutPanel t,Control c,int col,int row)
        {c.Dock=DockStyle.Fill;t.Controls.Add(c,col,row);}
        static MiniButton IconButton(string name,string glyph)
        {return new MiniButton(name){Glyph=glyph,Margin=new Padding(2,7,2,7)};}
        void BuildMini()
        {
            AutoScaleDimensions=new SizeF(96,96);AutoScaleMode=AutoScaleMode.Dpi;
            Font=MiniColors.Font(9);FormBorderStyle=FormBorderStyle.None;MaximizeBox=false;MinimizeBox=true;ShowIcon=false;
            MinimumSize=new Size(432,526);ClientSize=new Size(432,526);
            BackColor=MiniColors.Paper;ForeColor=MiniColors.Ink;
            var outer=Grid(1,2);outer.Padding=new Padding(19,10,19,13);Rows(outer,56,-1);
            var top=Grid(5,1);Cols(top,46,-1,38,38,38);
            top.MouseDown+=CaptionDrag;
            var mark=new Panel{Margin=new Padding(0,6,8,6)};
            mark.Paint+=(s,e)=>{
                var g=e.Graphics;var b=mark.ClientRectangle;g.SmoothingMode=SmoothingMode.AntiAlias;
                int edge=Math.Min(b.Width,b.Height)-3;if(edge<4)return;
                int x=(b.Width-edge)/2,y=(b.Height-edge)/2;
                MiniColors.Frame(g,new RectangleF(x,y,edge,edge),11*MiniColors.Scale(g),MiniColors.Green);
                MiniColors.Icon(g,x+edge/5,y+edge/5,edge*.6f,"upload",Color.White);
            };
            mark.MouseDown+=CaptionDrag;
            var title=TextLabel("MinioDropLink",13,MiniColors.Ink,true);title.MouseDown+=CaptionDrag;
            settingsButton=IconButton("设置","settings");settingsButton.Click+=(s,e)=>ToggleSettings(!settingsOpen);
            minimizeButton=IconButton("最小化","minus");minimizeButton.Click+=(s,e)=>WindowState=FormWindowState.Minimized;
            closeButton=IconButton("关闭","close");closeButton.Click+=(s,e)=>Close();
            Place(top,mark,0,0);Place(top,title,1,0);Place(top,settingsButton,2,0);Place(top,minimizeButton,3,0);Place(top,closeButton,4,0);
            uiTips.SetToolTip(settingsButton,"设置  ·  Ctrl+,");uiTips.SetToolTip(minimizeButton,"最小化");uiTips.SetToolTip(closeButton,"关闭");
            viewport=new Panel{Margin=new Padding(0),BackColor=MiniColors.Paper};
            home=new Panel{BackColor=MiniColors.Paper,TabStop=false};
            drawer=new Panel{BackColor=MiniColors.Paper,TabStop=false,Visible=false};
            viewport.Controls.Add(home);viewport.Controls.Add(drawer);
            BuildHome();BuildDrawer();
            Place(outer,top,0,0);Place(outer,viewport,0,1);
            Controls.Add(outer);
            viewport.Resize+=(s,e)=>PlacePages();slideTimer.Tick+=(s,e)=>MoveDrawer();
            FormClosed+=(s,e)=>{slideTimer.Dispose();uiTips.Dispose();};
            PlacePages();
        }
        void BuildHome()
        {
            var layout=Grid(1,7);
            Rows(layout,45,112,32,-1,35,70,38);
            var destination=Grid(3,1);Cols(destination,46,-1,76);
            var targetLabel=TextLabel("上传至",8.5f,MiniColors.Muted,true);
            var route=Grid(1,2);Rows(route,20,18);route.Padding=new Padding(0,3,4,4);
            targetName=TextLabel("未配置模板",9,MiniColors.Ink,true);targetPath=TextLabel("从右上角设置上传目标",8,MiniColors.Muted);
            Place(route,targetName,0,0);Place(route,targetPath,0,1);
            loadFiles.Text="选文件";loadFiles.AccessibleName="选文件并开始上传";loadFiles.Margin=new Padding(0,6,0,6);
            Place(destination,targetLabel,0,0);Place(destination,route,1,0);Place(destination,loadFiles,2,0);
            Place(layout,destination,0,0);
            drop.Text="拖入文件开始";drop.AccessibleName="拖入或选择文件开始上传";drop.Subtitle="上传后自动生成链接，有效 24 小时";
            drop.Dashed=true;drop.Margin=new Padding(0,3,0,0);
            Place(layout,drop,0,1);

            var queueHeading=Grid(2,1);Cols(queueHeading,-1,102);
            var jobsLabel=TextLabel("本次任务",9.5f,MiniColors.Ink,true);jobsLabel.Margin=new Padding(0,4,0,0);
            start.Text="继续待办";start.Margin=new Padding(8,4,0,2);
            Place(queueHeading,jobsLabel,0,0);Place(queueHeading,start,1,0);Place(layout,queueHeading,0,2);
            var queue=new Panel{BackColor=MiniColors.Card,Margin=new Padding(0,4,0,4)};
            list.BorderStyle=BorderStyle.None;list.Visible=false;list.BackColor=MiniColors.Card;list.ForeColor=MiniColors.Ink;
            list.Margin=new Padding(0);list.IntegralHeight=false;list.DrawMode=DrawMode.OwnerDrawVariable;
            list.MeasureItem+=(s,e)=>e.ItemHeight=Math.Max(18,(int)(36*list.DeviceDpi/96f));
            list.DrawItem+=PaintJob;
            emptyList=TextLabel("等待第一份文件",9,MiniColors.Muted);emptyList.TextAlign=ContentAlignment.MiddleCenter;
            emptyList.BackColor=MiniColors.Card;
            queue.Controls.Add(list);queue.Controls.Add(emptyList);emptyList.BringToFront();
            Place(layout,queue,0,3);

            var buttons=Grid(4,1);Cols(buttons,-1,-1,-1,-1);
            int i=0;
            foreach(var button in new[]{copy,signAgain,stop,background})
            {
                buttons.ColumnStyles[i].SizeType=SizeType.Percent;buttons.ColumnStyles[i].Width=25;
                button.Margin=new Padding(i==0?0:4,1,i==3?0:4,1);Place(buttons,button,i++,0);
            }
            copy.Text="复制链接";copy.Primary=true;
            signAgain.Text="重新签名";signAgain.AccessibleName="仅重新签名，不重复上传";
            stop.Text="取消批次";stop.AccessibleName="取消当前批次";
            background.Text="转入后台";
            Place(layout,buttons,0,4);

            var transfer=Grid(1,3);transfer.BackColor=MiniColors.Card;transfer.Padding=new Padding(13,6,13,6);transfer.Margin=new Padding(0,7,0,3);
            Rows(transfer,20,7,-1);
            var progressLabel=TextLabel("传输进度",9,MiniColors.Ink,true);
            activity.Margin=new Padding(0);
            Place(transfer,progressLabel,0,0);Place(transfer,activity,0,1);
            meter.Font=MiniColors.Font(8);meter.ForeColor=MiniColors.Muted;
            meter.TextChanged+=(s,e)=>uiTips.SetToolTip(meter,meter.Text);
            Place(transfer,meter,0,2);Place(layout,transfer,0,5);
            status.Font=MiniColors.Font(8.5f);status.ForeColor=MiniColors.Muted;
            status.TextChanged+=(s,e)=>uiTips.SetToolTip(status,status.Text);
            Place(layout,status,0,6);home.Controls.Add(layout);
            uiTips.SetToolTip(start,"继续本次尚未上传的文件");
        }
        void BuildDrawer()
        {
            var grid=Grid(2,11);Cols(grid,128,-1);
            Rows(grid,39,36,36,36,36,36,36,36,36,41,-1);
            var head=Grid(2,1);Cols(head,37,-1);
            var back=IconButton("返回上传","back");back.Margin=new Padding(0,2,4,4);back.Click+=(s,e)=>ToggleSettings(false);
            Place(head,back,0,0);var title=TextLabel("设置",14,MiniColors.Ink,true);title.Margin=new Padding(6,0,0,0);Place(head,title,1,0);
            Place(grid,head,0,0);grid.SetColumnSpan(head,2);
            closeBehavior.Items.AddRange(new object[]{"询问","退出软件","转入后台"});
            AddMiniSetting(grid,1,"模板名称",templates);
            AddMiniSetting(grid,2,"内网上传地址",upload);
            AddMiniSetting(grid,3,"外网 HTTPS 地址",download);
            AddMiniSetting(grid,4,"Access Key",access);
            AddMiniSetting(grid,5,"Secret Key",secret);
            AddMiniSetting(grid,6,"Bucket",bucket);
            AddMiniSetting(grid,7,"对象前缀（可空）",prefix);
            AddMiniSetting(grid,8,"点击 × 时",closeBehavior);
            var foot=Grid(2,1);Cols(foot,-1,99);save.Primary=true;
            var hint=TextLabel("模板密钥仅由当前 Windows 用户解密",8,MiniColors.Muted);
            Place(foot,hint,0,0);Place(foot,save,1,0);
            foot.Margin=new Padding(0,5,0,1);Place(grid,foot,0,9);grid.SetColumnSpan(foot,2);
            var info=TextLabel("",8.5f,MiniColors.Muted);
            status.TextChanged+=(s,e)=>{info.Text=status.Text;uiTips.SetToolTip(info,info.Text);};
            Place(grid,info,0,10);grid.SetColumnSpan(info,2);drawer.Controls.Add(grid);
            foreach(var field in new Control[]{templates,bucket,prefix,upload})field.TextChanged+=(s,e)=>SetRoute();
        }
        static void AddMiniSetting(TableLayoutPanel t,int row,string name,Control value)
        {
            var label=TextLabel(name,8.5f,MiniColors.Muted);Place(t,label,0,row);
            value.AccessibleName=name;value.Font=MiniColors.Font(9);value.ForeColor=MiniColors.Ink;
            value.BackColor=MiniColors.Card;
            var field=new Panel{BackColor=MiniColors.Card,Padding=new Padding(8,4,8,2),Margin=new Padding(0,4,0,4)};
            if(value is TextBox){((TextBox)value).BorderStyle=BorderStyle.None;value.Dock=DockStyle.Top;}
            else{((ComboBox)value).FlatStyle=FlatStyle.Flat;value.Dock=DockStyle.Top;}
            field.Controls.Add(value);Place(t,field,1,row);
        }
        void SetRoute()
        {
            if(targetName==null)return;
            string bucketName=bucket.Text.Trim(), template=templates.Text.Trim();
            targetName.Text=String.IsNullOrEmpty(bucketName)?"未配置模板":(String.IsNullOrEmpty(template)?"未命名模板":template);
            Uri endpoint;
            string host=Uri.TryCreate(upload.Text,UriKind.Absolute,out endpoint)?endpoint.Authority:"";
            string keyPrefix=prefix.Text.Trim().Trim('/');
            targetPath.Text=String.IsNullOrEmpty(bucketName)?"从右上角设置上传目标":
                bucketName+(String.IsNullOrEmpty(keyPrefix)?"":"/"+keyPrefix)+(String.IsNullOrEmpty(host)?"":"  ·  "+host);
            uiTips.SetToolTip(targetName,targetName.Text+"  →  "+targetPath.Text);
            uiTips.SetToolTip(targetPath,targetName.Text+"  →  "+targetPath.Text);
        }
        void PaintJob(object sender,DrawItemEventArgs e)
        {
            if(e.Index<0||e.Index>=list.Items.Count)return;
            var j=(UploadJob)list.Items[e.Index];var g=e.Graphics;
            float scale=MiniColors.Scale(g);bool selected=(e.State&DrawItemState.Selected)!=0;
            using(var b=new SolidBrush(selected?MiniColors.Mint:MiniColors.Card))g.FillRectangle(b,e.Bounds);
            using(var p=new Pen(MiniColors.Line))g.DrawLine(p,e.Bounds.Left+8*scale,e.Bounds.Bottom-1,e.Bounds.Right-8*scale,e.Bounds.Bottom-1);
            Color badge=j.Phase==JobPhase.Complete?MiniColors.Green:j.Phase==JobPhase.Uncertain||j.Phase==JobPhase.SourceChanged?MiniColors.Warn:MiniColors.Muted;
            g.SmoothingMode=SmoothingMode.AntiAlias;
            using(var dot=new SolidBrush(badge))g.FillEllipse(dot,e.Bounds.Left+10*scale,e.Bounds.Top+10*scale,6*scale,6*scale);
            using(var font=MiniColors.Font(8.5f,FontStyle.Bold))
            using(var small=MiniColors.Font(7.5f))
            {
                int x=e.Bounds.Left+(int)(23*scale),w=Math.Max(1,e.Bounds.Right-x-9);
                TextRenderer.DrawText(g,Path.GetFileName(j.FilePath),font,new Rectangle(x,e.Bounds.Top+(int)(3*scale),w,(int)(17*scale)),MiniColors.Ink,TextFormatFlags.EndEllipsis|TextFormatFlags.NoPrefix|TextFormatFlags.VerticalCenter);
                string detail=UploadJob.Label(j.Phase)+"  ·  "+j.Template+(String.IsNullOrEmpty(j.Detail)?"":"  ·  "+j.Detail);
                TextRenderer.DrawText(g,detail,small,new Rectangle(x,e.Bounds.Top+(int)(20*scale),w,(int)(13*scale)),badge,TextFormatFlags.EndEllipsis|TextFormatFlags.NoPrefix|TextFormatFlags.VerticalCenter);
            }
            if(selected&&(e.State&DrawItemState.Focus)!=0)e.DrawFocusRectangle();
        }
        void ToggleSettings(bool show)
        {
            if(settingsOpen==show)return;
            settingsOpen=show;
            settingsButton.AccessibleName=show?"收起设置":"打开设置";
            settingsButton.Highlight(show);
            settingsFrom=settingsPosition;
            drawer.Visible=true;drawer.Enabled=show;home.Visible=true;home.Enabled=!show;
            settingsStarted=slideClock.ElapsedMilliseconds;
            if(!MiniMotion.Allowed){settingsPosition=show?1:0;EndSlide();}else slideTimer.Start();
        }
        void MoveDrawer()
        {
            var t=MiniMotion.Ease((slideClock.ElapsedMilliseconds-settingsStarted)/190d);
            settingsPosition=settingsFrom+((settingsOpen?1:0)-settingsFrom)*t;
            PlacePages();
#if TEST
            if(TestSlideFrame!=null)TestSlideFrame(settingsPosition);
#endif
            if(t>=1)EndSlide();
        }
        void EndSlide()
        {
            slideTimer.Stop();PlacePages();drawer.Visible=settingsOpen;home.Visible=!settingsOpen;
            if(settingsOpen)templates.Focus();else settingsButton.Focus();
        }
        void PlacePages()
        {
            int width=viewport.ClientSize.Width,height=viewport.ClientSize.Height;
            int displacement=(int)Math.Round(width*settingsPosition);
            home.Bounds=new Rectangle(-displacement,0,width,height);
            drawer.Bounds=new Rectangle(width-displacement,0,width,height);
        }
#if TEST
        internal Action<double> TestSlideFrame;
        internal string TestLayoutDescription {get{return "header="+settingsButton.Bounds+" viewport="+viewport.Bounds+" target="+targetPath.Bounds+" progress="+activity.Bounds;}}
        internal void TestToggleSettings(bool value){ToggleSettings(value);}
        internal bool TestSettingsVisible{get{return settingsOpen&&drawer.Visible&&!home.Visible;}}
        internal string TestDestination{get{return targetPath.Text;}}
        internal void PreviewUpload(string path)
        {
            AddFiles(new[]{path});var job=Selected();
            running=new System.Threading.CancellationTokenSource();
            Advance(job,JobPhase.Uploading,null);RefreshControls();Busy("等待 mc 返回实时进度…");
            DisplayProgress(job,McProgress.Parse("fixture : 6.20 MiB / 10.00 MiB 2.40 MiB/s"));
        }
        internal void PreviewSuccess()
        {
            var job=Selected();Advance(job,JobPhase.Complete,null);activity.Confirmed();
            job.Link="https://example.invalid/test";FinishRun();
            status.Text="已复制 1 个链接。";
        }
#endif
    }
}

