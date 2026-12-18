using System;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Windows.Forms;

namespace MinioDropLink
{
    internal sealed partial class MainWindow
    {
        Panel viewport,home,drawer;
        Label targetName,targetPath,emptyList;
        MiniButton settingsButton,closeButton,minimizeButton,settingsBack;
        MiniSurface queueCard,progressCard;
        Control firstSetting,lastSetting;
        int hotRow=-1;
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
            if(cols==1)result.ColumnStyles.Add(new ColumnStyle(SizeType.Percent,100));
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
        {return new MiniButton(name){Glyph=glyph,Margin=new Padding(0,8,0,8)};}
        void BuildMini()
        {
            AutoScaleDimensions=new SizeF(96,96);AutoScaleMode=AutoScaleMode.Dpi;
            Font=MiniColors.Font(MiniColors.Body);FormBorderStyle=FormBorderStyle.None;MaximizeBox=false;MinimizeBox=true;ShowIcon=false;
            MinimumSize=new Size(448,552);ClientSize=new Size(432,526);
            BackColor=MiniColors.Paper;ForeColor=MiniColors.Ink;
            var outer=Grid(1,2);outer.Padding=new Padding(16,12,16,16);Rows(outer,48,-1);
            var top=Grid(8,1);Cols(top,40,-1,32,8,32,8,32,0);
            top.MouseDown+=CaptionDrag;
            var mark=new Panel{Margin=new Padding(0,8,8,8)};
            mark.Paint+=(s,e)=>{
                var g=e.Graphics;var b=mark.ClientRectangle;g.SmoothingMode=SmoothingMode.AntiAlias;
                int edge=Math.Min(b.Width,b.Height);if(edge<4)return;
                int x=(b.Width-edge)/2,y=(b.Height-edge)/2;
                MiniColors.Frame(g,new RectangleF(x,y,edge,edge),MiniColors.Radius*MiniColors.Scale(g),MiniColors.Green);
                MiniColors.Icon(g,x+edge/5,y+edge/5,edge*.6f,"upload",Color.White);
            };
            mark.MouseDown+=CaptionDrag;
            var title=TextLabel("MinioDropLink",MiniColors.Hero,MiniColors.Ink,true);title.Font=MiniColors.Font(MiniColors.Hero,FontStyle.Bold,true);title.MouseDown+=CaptionDrag;
            settingsButton=IconButton("设置","settings");settingsButton.Click+=(s,e)=>ToggleSettings(!settingsOpen);
            minimizeButton=IconButton("最小化","minus");minimizeButton.Click+=(s,e)=>WindowState=FormWindowState.Minimized;
            closeButton=IconButton("关闭","close");closeButton.Click+=(s,e)=>Close();
            Place(top,mark,0,0);Place(top,title,1,0);Place(top,settingsButton,2,0);Place(top,minimizeButton,4,0);Place(top,closeButton,6,0);
            uiTips.SetToolTip(settingsButton,"设置  ·  Ctrl+,");uiTips.SetToolTip(minimizeButton,"最小化");uiTips.SetToolTip(closeButton,"关闭");
            viewport=new Panel{Margin=new Padding(0),BackColor=MiniColors.Paper};
            home=new Panel{BackColor=MiniColors.Paper,TabStop=false};
            drawer=new Panel{BackColor=MiniColors.Paper,TabStop=false,Enabled=false};
            viewport.Controls.Add(home);viewport.Controls.Add(drawer);drawer.BringToFront();
            BuildHome();BuildDrawer();
            Place(outer,top,0,0);Place(outer,viewport,0,1);
            Controls.Add(outer);
            viewport.Resize+=(s,e)=>PlacePages();slideTimer.Tick+=(s,e)=>MoveDrawer();
            Shown+=(s,e)=>PlacePages();
            DpiChanged+=(s,e)=>BeginInvoke((Action)PlacePages);
            FormClosed+=(s,e)=>{slideTimer.Dispose();uiTips.Dispose();};
            PlacePages();
        }
        void BuildHome()
        {
            var layout=Grid(1,7);
            Rows(layout,48,112,40,-1,44,68,32);
            var destination=Grid(3,1);Cols(destination,-1,8,98);
            var route=Grid(1,2);Rows(route,22,18);route.Padding=new Padding(0,4,0,4);
            targetName=TextLabel("上传至 · 未配置模板",MiniColors.Body,MiniColors.Ink,true);
            targetPath=TextLabel("从右上角设置上传目标",MiniColors.Caption,MiniColors.Muted);
            Place(route,targetName,0,0);Place(route,targetPath,0,1);
            loadFiles.Text="选文件";loadFiles.AccessibleName="选文件并开始上传";loadFiles.Margin=new Padding(0,8,0,8);
            Place(destination,route,0,0);Place(destination,loadFiles,2,0);
            Place(layout,destination,0,0);
            drop.Text="拖入文件开始";drop.AccessibleName="拖入或选择文件开始上传";drop.Subtitle="上传后自动生成链接 · 有效 24 小时";
            drop.Dashed=true;drop.Margin=new Padding(0,4,0,0);Place(layout,drop,0,1);

            var queueHeading=Grid(3,1);Cols(queueHeading,-1,8,98);
            var jobsLabel=TextLabel("本次任务",MiniColors.Section,MiniColors.Ink,true);
            start.Text="继续待办";start.Margin=new Padding(0,4,0,4);
            Place(queueHeading,jobsLabel,0,0);Place(queueHeading,start,2,0);Place(layout,queueHeading,0,2);
            queueCard=new MiniSurface{Margin=new Padding(0,0,0,4),Padding=new Padding(8)};
            list.BorderStyle=BorderStyle.None;list.Visible=false;list.BackColor=MiniColors.Card;list.ForeColor=MiniColors.Ink;
            list.Font=MiniColors.Font(MiniColors.Body);list.Margin=new Padding(0);list.IntegralHeight=false;
            list.HorizontalScrollbar=false;list.DrawMode=DrawMode.OwnerDrawVariable;
            list.MeasureItem+=(s,e)=>e.ItemHeight=Math.Max(18,(int)(36*list.DeviceDpi/96f));
            list.DrawItem+=PaintJob;
            list.MouseMove+=(s,e)=>{
                int row=list.IndexFromPoint(e.Location);if(row==hotRow)return;
                int previous=hotRow;hotRow=row;
                if(previous>=0&&previous<list.Items.Count)list.Invalidate(list.GetItemRectangle(previous));
                if(row>=0&&row<list.Items.Count)
                {list.Invalidate(list.GetItemRectangle(row));uiTips.SetToolTip(list,list.Items[row].ToString());}
                else uiTips.SetToolTip(list,"");
            };
            list.MouseLeave+=(s,e)=>{int old=hotRow;hotRow=-1;if(old>=0&&old<list.Items.Count)list.Invalidate(list.GetItemRectangle(old));};
            emptyList=TextLabel("等待第一份文件",MiniColors.Body,MiniColors.Muted);emptyList.TextAlign=ContentAlignment.MiddleCenter;
            emptyList.BackColor=MiniColors.Card;
            queueCard.Controls.Add(list);queueCard.Controls.Add(emptyList);emptyList.BringToFront();
            Place(layout,queueCard,0,3);

            var buttons=Grid(7,1);Cols(buttons,-1,8,-1,8,-1,8,-1);
            foreach(int col in new[]{0,2,4,6})buttons.ColumnStyles[col].Width=25;
            int n=0;
            foreach(var button in new[]{copy,signAgain,stop,background})
            {button.Margin=new Padding(0,6,0,6);Place(buttons,button,n,0);n+=2;}
            copy.Text="复制链接";copy.Primary=true;
            signAgain.Text="重新签名";signAgain.AccessibleName="仅重新签名，不重复上传";
            stop.Text="取消批次";stop.AccessibleName="取消当前批次";
            background.Text="转入后台";
            Place(layout,buttons,0,4);

            progressCard=new MiniSurface{Padding=new Padding(12,7,12,7),Margin=new Padding(0,4,0,0)};
            var transfer=Grid(1,3);transfer.BackColor=MiniColors.Card;Rows(transfer,22,6,-1);
            var progressLabel=TextLabel("传输进度",MiniColors.Section,MiniColors.Ink,true);
            activity.Margin=new Padding(0);
            Place(transfer,progressLabel,0,0);Place(transfer,activity,0,1);
            meter.Font=MiniColors.Font(MiniColors.Caption);
            meter.ForeColor=MiniColors.Muted;
            meter.TextChanged+=(s,e)=>uiTips.SetToolTip(meter,meter.Text);
            Place(transfer,meter,0,2);progressCard.Controls.Add(transfer);Place(layout,progressCard,0,5);
            status.Font=MiniColors.Font(MiniColors.Caption);status.ForeColor=MiniColors.Muted;
            status.TextChanged+=(s,e)=>uiTips.SetToolTip(status,status.Text);
            Place(layout,status,0,6);home.Controls.Add(layout);
            uiTips.SetToolTip(start,"继续本次尚未上传的文件");
        }
        void BuildDrawer()
        {
            var grid=Grid(3,11);Cols(grid,112,8,-1);
            Rows(grid,44,40,40,40,40,40,40,40,40,44,-1);
            var head=Grid(3,1);Cols(head,32,8,-1);
            settingsBack=IconButton("返回上传","back");settingsBack.Margin=new Padding(0,6,0,6);settingsBack.Click+=(s,e)=>ToggleSettings(false);
            Place(head,settingsBack,0,0);var title=TextLabel("设置",MiniColors.Hero,MiniColors.Ink,true);Place(head,title,2,0);
            Place(grid,head,0,0);grid.SetColumnSpan(head,3);
            closeBehavior.Items.AddRange(new object[]{"询问","退出软件","转入后台"});
            firstSetting=AddMiniSetting(grid,1,"模板名称",templates);
            AddMiniSetting(grid,2,"内网上传地址",upload);
            AddMiniSetting(grid,3,"外网 HTTPS 地址",download);
            AddMiniSetting(grid,4,"Access Key",access);
            AddMiniSetting(grid,5,"Secret Key",secret);
            AddMiniSetting(grid,6,"Bucket",bucket);
            AddMiniSetting(grid,7,"对象前缀",prefix);uiTips.SetToolTip(prefix,"可留空，文件会上传到 Bucket 下。");
            lastSetting=AddMiniSetting(grid,8,"点击 × 时",closeBehavior);
            var foot=Grid(3,1);Cols(foot,-1,8,98);save.Primary=true;save.Margin=new Padding(0,6,0,6);
            var hint=TextLabel("密钥由当前 Windows 用户保护",MiniColors.Caption,MiniColors.Muted);
            Place(foot,hint,0,0);Place(foot,save,2,0);
            Place(grid,foot,0,9);grid.SetColumnSpan(foot,3);
            var info=TextLabel("",MiniColors.Caption,MiniColors.Muted);
            status.TextChanged+=(s,e)=>{info.Text=status.Text;uiTips.SetToolTip(info,info.Text);};
            Place(grid,info,0,10);grid.SetColumnSpan(info,3);drawer.Controls.Add(grid);
            foreach(var field in new Control[]{templates,bucket,prefix,upload})field.TextChanged+=(s,e)=>SetRoute();
        }
        static MiniSurface AddMiniSetting(TableLayoutPanel t,int row,string name,Control value)
        {
            var label=TextLabel(name,MiniColors.Body,MiniColors.Muted);Place(t,label,0,row);
            value.AccessibleName=name;value.Font=MiniColors.Font(MiniColors.Body);value.ForeColor=MiniColors.Ink;
            value.BackColor=MiniColors.Card;
            var field=new MiniSurface{Radius=MiniColors.Radius,Field=true,Padding=new Padding(10,5,10,2),Margin=new Padding(0,4,0,4)};
            value.GotFocus+=(s,e)=>field.Invalidate();value.LostFocus+=(s,e)=>field.Invalidate();
            if(value is TextBox)
            {
                ((TextBox)value).BorderStyle=BorderStyle.None;
                var center=Grid(1,1);center.BackColor=MiniColors.Card;
                value.Anchor=AnchorStyles.Left|AnchorStyles.Right;value.Margin=new Padding(0);
                center.Controls.Add(value,0,0);field.Controls.Add(center);
            }
            else{((ComboBox)value).FlatStyle=FlatStyle.Flat;value.Dock=DockStyle.Top;field.Controls.Add(value);}
            Place(t,field,2,row);return field;
        }
        Form MiniChoice(string title,string detail,MiniButton[] actions)
        {
            var dialog=new Form{Text="MinioDropLink",StartPosition=FormStartPosition.CenterParent,
                FormBorderStyle=FormBorderStyle.None,MaximizeBox=false,MinimizeBox=false,ShowInTaskbar=false,
                AutoScaleMode=AutoScaleMode.Dpi,AutoScaleDimensions=new SizeF(96,96),BackColor=MiniColors.Paper,ClientSize=new Size(416,186)};
            dialog.HandleCreated+=(sender,args)=>{try{int rounded=2;DwmSetWindowAttribute(dialog.Handle,33,ref rounded,4);}
                catch(DllNotFoundException){}catch(EntryPointNotFoundException){}};
            var surface=new MiniSurface{Dock=DockStyle.Fill,Padding=new Padding(16,12,16,16)};
            var layout=Grid(1,3);layout.BackColor=MiniColors.Card;Rows(layout,44,-1,40);
            var header=Grid(3,1);header.BackColor=MiniColors.Card;Cols(header,-1,8,32);
            var heading=TextLabel(title,MiniColors.Hero,MiniColors.Ink,true);
            heading.MouseDown+=(sender,args)=>{if(args.Button==MouseButtons.Left){ReleaseCapture();SendMessage(dialog.Handle,0x00A1,new IntPtr(2),IntPtr.Zero);}};
            var cancelIcon=IconButton("关闭此提示","close");cancelIcon.Margin=new Padding(0,6,0,6);cancelIcon.DialogResult=DialogResult.Cancel;
            Place(header,heading,0,0);Place(header,cancelIcon,2,0);Place(layout,header,0,0);
            var note=TextLabel(detail,MiniColors.Body,MiniColors.Muted);note.Margin=new Padding(0,0,0,8);
            Place(layout,note,0,1);
            var options=Grid(7,1);options.BackColor=MiniColors.Card;Cols(options,-1,98,8,98,8,98,0);
            int col=7-2*actions.Length;
            foreach(var action in actions)
            {
                action.Margin=new Padding(0,4,0,4);Place(options,action,col,0);col+=2;
                if(action.DialogResult==DialogResult.Cancel){dialog.CancelButton=action;
                    dialog.Shown+=(sender,args)=>action.Focus();}
            }
            Place(layout,options,0,2);surface.Controls.Add(layout);dialog.Controls.Add(surface);return dialog;
        }
        bool Decide(string title,string detail,string action)
        {
            using(var dialog=MiniChoice(title,detail,new[]{
                new MiniButton("取消"){DialogResult=DialogResult.Cancel},
                new MiniButton(action){DialogResult=DialogResult.Yes,Primary=true}
            }))return dialog.ShowDialog(this)==DialogResult.Yes;
        }
        void SetRoute()
        {
            if(targetName==null)return;
            string bucketName=bucket.Text.Trim(), template=templates.Text.Trim();
            targetName.Text="上传至 · "+(String.IsNullOrEmpty(bucketName)?"未配置模板":(String.IsNullOrEmpty(template)?"未命名模板":template));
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
            var j=(UploadJob)list.Items[e.Index];var g=e.Graphics;float scale=MiniColors.Scale(g);
            bool selected=(e.State&DrawItemState.Selected)!=0, hovered=e.Index==hotRow;
            bool issue=j.Phase==JobPhase.Uncertain||j.Phase==JobPhase.SourceChanged||(j.Phase==JobPhase.Uploaded&&!String.IsNullOrEmpty(j.Detail));
            Color badge=j.Phase==JobPhase.Complete||j.Phase==JobPhase.Uploading?MiniColors.Green:issue?MiniColors.Warn:MiniColors.Muted;
            Color badgeBack=issue?Color.FromArgb(255,239,225):MiniColors.Mint;
            using(var b=new SolidBrush(MiniColors.Card))g.FillRectangle(b,e.Bounds);
            g.SmoothingMode=SmoothingMode.AntiAlias;
            if(selected||hovered)MiniColors.Frame(g,new RectangleF(e.Bounds.Left,e.Bounds.Top+scale,e.Bounds.Width-1,e.Bounds.Height-2*scale),
                MiniColors.Radius*scale,selected?MiniColors.Mint:MiniColors.Paper,selected?(Color?)MiniColors.Line:null);
            int tx=e.Bounds.Left+(int)(36*scale);
            MiniColors.Frame(g,new RectangleF(e.Bounds.Left+4*scale,e.Bounds.Top+5*scale,25*scale,25*scale),8*scale,selected?MiniColors.Card:badgeBack);
            MiniColors.Icon(g,e.Bounds.Left+(int)(8*scale),e.Bounds.Top+(int)(9*scale),17*scale,j.Phase==JobPhase.Complete?"check":"upload",badge);
            using(var font=MiniColors.Font(MiniColors.Body,FontStyle.Bold))
            using(var small=MiniColors.Font(MiniColors.Caption))
            {
                string summary=UploadJob.Label(j.Phase),secondary=j.Template+(String.IsNullOrEmpty(j.Detail)?"":"  ·  "+j.Detail);
                int pillWidth=TextRenderer.MeasureText(g,summary,small,new Size(Int32.MaxValue,Int32.MaxValue),TextFormatFlags.NoPadding).Width+(int)(14*scale);
                int pillX=e.Bounds.Right-pillWidth-(int)(6*scale);
                int w=Math.Max(1,pillX-tx-(int)(6*scale));
                var pill=new Rectangle(pillX,e.Bounds.Top+(int)(8*scale),pillWidth,(int)(20*scale));
                MiniColors.Frame(g,pill,pill.Height/2f,selected?MiniColors.Card:badgeBack);
                TextRenderer.DrawText(g,summary,small,pill,badge,TextFormatFlags.HorizontalCenter|TextFormatFlags.VerticalCenter|TextFormatFlags.NoPrefix|TextFormatFlags.NoPadding);
                TextRenderer.DrawText(g,Path.GetFileName(j.FilePath),font,new Rectangle(tx,e.Bounds.Top+(int)(1*scale),w,(int)(18*scale)),MiniColors.Ink,TextFormatFlags.EndEllipsis|TextFormatFlags.NoPrefix|TextFormatFlags.VerticalCenter|TextFormatFlags.NoPadding);
                TextRenderer.DrawText(g,secondary,small,new Rectangle(tx,e.Bounds.Top+(int)(18*scale),w,(int)(16*scale)),MiniColors.Muted,TextFormatFlags.EndEllipsis|TextFormatFlags.NoPrefix|TextFormatFlags.VerticalCenter|TextFormatFlags.NoPadding);
            }
            if(selected&&(e.State&DrawItemState.Focus)!=0)
                ControlPaint.DrawFocusRectangle(g,Rectangle.Inflate(e.Bounds,-3,-2),MiniColors.Green,MiniColors.Mint);
        }
        void ToggleSettings(bool show)
        {
            if(settingsOpen==show)return;
            settingsOpen=show;
            settingsButton.AccessibleName=show?"收起设置":"打开设置";
            settingsButton.Highlight(show);
            settingsFrom=settingsPosition;
            drawer.Enabled=true;home.Visible=true;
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
            slideTimer.Stop();PlacePages();drawer.Enabled=settingsOpen;home.Visible=!settingsOpen;
            if(settingsOpen)settingsBack.Focus();else settingsButton.Focus();
        }
        void PlacePages()
        {
            int width=viewport.ClientSize.Width,height=viewport.ClientSize.Height;
            int displacement=(int)Math.Round(width*settingsPosition);
            var content=new Rectangle(0,0,width,height);
            if(home.Bounds!=content)home.Bounds=content;
            var sheet=new Rectangle(width-displacement,0,width,height);
            if(drawer.Bounds!=sheet)drawer.Bounds=sheet;
        }
#if TEST
        internal Action<double> TestSlideFrame;
        internal bool TestAlignedMain()
        {
            var cards=new Control[]{drop,queueCard,progressCard};
            var buttons=new Control[]{copy,signAgain,stop,background};
            int width=cards[0].Width,left=cards[0].PointToScreen(Point.Empty).X;
            return Math.Abs(width-viewport.ClientSize.Width)<=2&&
                cards.All(x=>Math.Abs(width-x.Width)<=2&&Math.Abs(left-x.PointToScreen(Point.Empty).X)<=2)&&
                buttons.All(x=>Math.Abs(x.Width-copy.Width)<=2&&Math.Abs(x.Height-copy.Height)<=2)&&
                Math.Abs(left+width-(background.PointToScreen(Point.Empty).X+background.Width))<=2&&
                Math.Abs(settingsButton.Height-closeButton.Height)<=2&&Math.Abs(settingsButton.Width-minimizeButton.Width)<=2;
        }
        internal bool TestAlignedDrawer()
        {
            return Math.Abs(firstSetting.Width-lastSetting.Width)<=2&&Math.Abs(firstSetting.Height-lastSetting.Height)<=2&&
                Math.Abs(firstSetting.PointToScreen(Point.Empty).X-lastSetting.PointToScreen(Point.Empty).X)<=2&&
                Math.Abs(lastSetting.PointToScreen(Point.Empty).X+lastSetting.Width-(save.PointToScreen(Point.Empty).X+save.Width))<=2;
        }
        internal string TestLayoutDescription {get{return "header="+settingsButton.Bounds+" viewport="+viewport.Bounds+" target="+targetPath.Bounds+" progress="+activity.Bounds+" grid="+String.Join(", ",new Control[]{drop,queueCard,progressCard,copy,signAgain,stop,background}.Select(x=>x.Bounds.ToString()));}}
        internal bool TestThreeCompleteRows {get{return list.Items.Count>=3&&list.GetItemRectangle(2).Bottom<=list.ClientSize.Height+1;}}
        internal void TestDropHighlight(bool value){drop.Highlight(value);}
        internal void TestToggleSettings(bool value){ToggleSettings(value);}
        internal bool TestSettingsVisible{get{return settingsOpen&&drawer.Visible&&!home.Visible;}}
        internal string TestDestination{get{return targetPath.Text;}}
        internal void PreviewUpload(params string[] paths)
        {
            AddFiles(paths);var job=Selected();
            running=new System.Threading.CancellationTokenSource();
            Advance(job,JobPhase.Uploading,null);RefreshControls();Busy("等待 mc 返回实时进度…");
            DisplayProgress(job,McProgress.Parse("fixture : 6.20 MiB / 10.00 MiB 2.40 MiB/s"));
        }
        internal void PreviewProblem()
        {
            var job=Selected();job.Link=null;activity.Set(true);activity.Set(false);
            Advance(job,JobPhase.Uploaded,"签名失败 · 可以单独重试");if(running!=null)FinishRun();else RefreshControls();
        }
        internal void PreviewCloseDialog(Action<Form> snapshot)
        {
            using(var dialog=BuildCloseChoice())
            {
                dialog.Shown+=(s,e)=>{dialog.BeginInvoke((Action)(()=>{try{snapshot(dialog);}finally{dialog.DialogResult=DialogResult.Cancel;}}));};
                dialog.ShowDialog(this);
            }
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

