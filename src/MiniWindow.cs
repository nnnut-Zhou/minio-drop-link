using System;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.IO;
using System.Linq;
using Microsoft.Win32;
using System.Runtime.InteropServices;
using System.Windows.Forms;

namespace MinioDropLink
{
    internal sealed partial class MainWindow
    {
        Panel viewport,home,drawer;
        MiniButton targetPicker,setupButton;
        TableLayoutPanel settingsGrid;
        bool fitting;
#if TEST
        internal Rectangle? TestWorkArea;
        internal int TestVirtualDpi;
#endif
        TableLayoutPanel homeLayout;
        MiniPickerPopup templateMenu;
        ContextMenuStrip appearanceTrayMenu;
        Form appearanceDialog;
        bool appearanceQueued;
        MiniToast toast;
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

        [DllImport("uxtheme.dll",CharSet=CharSet.Unicode)] static extern int SetWindowTheme(IntPtr h,string name,string sub); 
        [DllImport("user32.dll")] static extern bool ReleaseCapture();
        [DllImport("user32.dll")] static extern IntPtr SendMessage(IntPtr h,int m,IntPtr w,IntPtr l);
        [DllImport("dwmapi.dll")] static extern int DwmSetWindowAttribute(IntPtr h,int a,ref int v,int size);
        void CaptionDrag(object sender,MouseEventArgs e){if(e.Button==MouseButtons.Left){ReleaseCapture();SendMessage(Handle,0x00A1,new IntPtr(2),IntPtr.Zero);}}
        protected override void OnHandleCreated(EventArgs e)
        {
            base.OnHandleCreated(e);
            ApplyWindowFrame(this);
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
            Font=MiniColors.Font(MiniColors.Body);FormBorderStyle=FormBorderStyle.None;MaximizeBox=false;MinimizeBox=true;ShowIcon=true;ShowInTaskbar=true;
            try{Icon=MiniBrand.ApplicationIcon();}catch(System.ComponentModel.Win32Exception){}
            ClientSize=new Size(448,208);
            BackColor=MiniColors.Paper;ForeColor=MiniColors.Ink;
            var outer=Grid(1,2);outer.Padding=new Padding(16,12,16,16);Rows(outer,48,-1);
            Action updateEdge=()=>{MiniWindowEdge.Clip(this,Logical(14));outer.Invalidate();};
            HandleCreated+=(s,e)=>updateEdge();
            ClientSizeChanged+=(s,e)=>updateEdge();
            outer.Paint+=(s,e)=>MiniWindowEdge.Draw(e.Graphics,outer.ClientRectangle,Logical(14),Logical(1));
            var top=Grid(8,1);Cols(top,40,-1,32,8,32,8,32,0);
            top.MouseDown+=CaptionDrag;
            var mark=new Panel{Margin=new Padding(0,8,8,8)};
            mark.Paint+=(sender,args)=>{
                var g=args.Graphics;int edge=Math.Min(mark.ClientSize.Width,mark.ClientSize.Height);
                if(edge>=4)MinioDropLink.BrandArt.Draw(g,new RectangleF((mark.Width-edge)/2f,(mark.Height-edge)/2f,edge,edge));
            };
            mark.MouseDown+=CaptionDrag;
            var title=TextLabel("MinioDropLink",MiniColors.Hero,MiniColors.Ink,true);title.Font=MiniColors.Font(MiniColors.Hero,FontStyle.Bold,true);title.MouseDown+=CaptionDrag;
            settingsButton=IconButton("设置","settings");settingsButton.Click+=(s,e)=>ToggleSettings(!settingsOpen);
            minimizeButton=IconButton("最小化","minus");minimizeButton.Click+=(s,e)=>WindowState=FormWindowState.Minimized;
            closeButton=IconButton("关闭","close");closeButton.DangerHover=true;closeButton.Click+=(s,e)=>Close();
            Place(top,mark,0,0);Place(top,title,1,0);Place(top,settingsButton,2,0);Place(top,minimizeButton,4,0);Place(top,closeButton,6,0);
            uiTips.SetToolTip(settingsButton,"设置  ·  Ctrl+,");uiTips.SetToolTip(minimizeButton,"最小化");uiTips.SetToolTip(closeButton,"关闭");
            viewport=new Panel{Margin=new Padding(0),BackColor=MiniColors.Paper};
            home=new Panel{BackColor=MiniColors.Paper,TabStop=false};
            drawer=new Panel{BackColor=MiniColors.Paper,TabStop=false,Enabled=false,AutoScroll=true};
            viewport.Controls.Add(home);viewport.Controls.Add(drawer);drawer.BringToFront();
            toast=new MiniToast();
            VisibleChanged+=(s,e)=>{if(!Visible&&toast.Visible)toast.Hide();};
            BuildHome();BuildDrawer();
            Place(outer,top,0,0);Place(outer,viewport,0,1);
            Controls.Add(outer);
            viewport.Resize+=(s,e)=>PlacePages();slideTimer.Tick+=(s,e)=>MoveDrawer();
            Shown+=(s,e)=>{RefreshMini();PlacePages();};
            Activated+=(s,e)=>ApplyAppearance();
            DpiChanged+=(s,e)=>BeginInvoke((Action)(()=>{RefreshMini();ResizeMini(settingsOpen);PlacePages();updateEdge();Invalidate(true);}));
            ResizeEnd+=(s,e)=>{ResizeMini(settingsOpen);if(toast.Visible)toast.Hide();};
            FormClosed+=(s,e)=>{slideTimer.Dispose();toast.Dispose();templateMenu.Dispose();uiTips.Dispose();};
            PlacePages();
        }
        void BuildHome()
        {
            homeLayout=Grid(1,5);Rows(homeLayout,30,96,0,0,0);
            targetPicker=new MiniButton(""){Quiet=true,AccessibleName="切换上传模板"};
            templateMenu=new MiniPickerPopup();
            targetPicker.Click+=(sender,args)=>ShowTemplates();
            Place(homeLayout,targetPicker,0,0);
            drop.Dashed=true;drop.IconOnly=true;drop.Margin=new Padding(0,4,0,0);
            uiTips.SetToolTip(drop,"拖入文件，或单击选择");
            setupButton=new MiniButton("添加上传模板"){Primary=true,Margin=new Padding(0,7,0,5)};
            setupButton.Click+=(sender,args)=>ToggleSettings(true);
            Place(homeLayout,drop,0,1);

            queueCard=new MiniSurface{Borderless=true,Margin=new Padding(0,8,0,0),Padding=new Padding(7)};
            list.BorderStyle=BorderStyle.None;list.BackColor=MiniColors.Card;list.ForeColor=MiniColors.Ink;
            list.Font=MiniColors.Font(MiniColors.Body);list.Margin=new Padding(0);list.IntegralHeight=false;
            list.HorizontalScrollbar=false;list.DrawMode=DrawMode.OwnerDrawFixed;
            list.ItemHeight=Logical(36);
            list.DrawItem+=PaintJob;list.HandleCreated+=(s,e)=>ThemeNative(list);
            list.MouseMove+=(s,e)=>{
                int row=list.IndexFromPoint(e.Location);
                var job=row>=0&&row<list.Items.Count?list.Items[row] as UploadJob:null;
                list.Cursor=QueueActionAt(e.Location)==null?Cursors.Default:Cursors.Hand;
                if(row==hotRow)return;
                int previous=hotRow;hotRow=row;
                if(previous>=0&&previous<list.Items.Count)list.Invalidate(list.GetItemRectangle(previous));
                if(job!=null)
                {
                    list.Invalidate(list.GetItemRectangle(row));string action=JobAction(job);
                    uiTips.SetToolTip(list,job.ToString()+(action==null?"":action=="copy"?" · 点右侧图标复制链接":" · 点右侧图标重新签名"));
                }
                else uiTips.SetToolTip(list,"");
            };
            list.MouseLeave+=(s,e)=>{int old=hotRow;hotRow=-1;if(old>=0&&old<list.Items.Count)list.Invalidate(list.GetItemRectangle(old));};
            list.MouseUp+=async(s,e)=>{
                if(e.Button==MouseButtons.Left)
                    await ActOnJob(QueueActionAt(e.Location));
            };
            list.KeyDown+=async(s,e)=>{
                if(e.KeyCode!=Keys.Enter&&!(e.Control&&e.KeyCode==Keys.C&&JobAction(Selected())=="copy"))return;
                e.Handled=true;e.SuppressKeyPress=true;await ActOnJob(Selected());
            };
            queueCard.Controls.Add(list);Place(homeLayout,queueCard,0,2);

            progressCard=new MiniSurface{Borderless=true,Padding=new Padding(10,5,8,5),Margin=new Padding(0,8,0,0)};
            var transfer=Grid(3,1);transfer.BackColor=MiniColors.Card;Cols(transfer,-1,8,32);
            var stats=Grid(1,2);stats.BackColor=MiniColors.Card;Rows(stats,-1,6);
            activity.Margin=new Padding(0);meter.Font=MiniColors.Font(MiniColors.Caption);meter.ForeColor=MiniColors.Muted;
            meter.TextChanged+=(s,e)=>uiTips.SetToolTip(meter,meter.Text);
            Place(stats,meter,0,0);Place(stats,activity,0,1);Place(transfer,stats,0,0);
            stop.Margin=new Padding(0,0,0,0);uiTips.SetToolTip(stop,"取消当前批次");
            Place(transfer,stop,2,0);progressCard.Controls.Add(transfer);Place(homeLayout,progressCard,0,3);
            status.Font=MiniColors.Font(MiniColors.Caption);status.ForeColor=MiniColors.Muted;
            status.TextChanged+=(s,e)=>{uiTips.SetToolTip(status,status.Text);RefreshMini();};
            var hero=new Panel{Margin=new Padding(0),BackColor=MiniColors.Paper};
            homeLayout.Controls.Remove(drop);hero.Controls.Add(drop);drop.Dock=DockStyle.Fill;hero.Controls.Add(setupButton);
            hero.Layout+=(s,e)=>{
                int w=Math.Min(hero.ClientSize.Width,Logical(180)),h=Math.Min(hero.ClientSize.Height,Logical(42));
                setupButton.SetBounds((hero.ClientSize.Width-w)/2,(hero.ClientSize.Height-h)/2,w,h);
            };
            Place(homeLayout,hero,0,1);homeLayout.RowStyles[1].Height=96;
            Place(homeLayout,status,0,4);home.Controls.Add(homeLayout);
        }

        internal static Rectangle FitInWorkArea(Rectangle bounds,Rectangle work,Size desired)
        {
            int w=Math.Min(desired.Width,Math.Max(1,work.Width)),h=Math.Min(desired.Height,Math.Max(1,work.Height));
            return new Rectangle(Math.Max(work.Left,Math.Min(bounds.Left,work.Right-w)),
                Math.Max(work.Top,Math.Min(bounds.Top,work.Bottom-h)),w,h);
        }
        int Logical(int n)
        {
#if TEST
            if(TestVirtualDpi>0)return (int)Math.Round(n*TestVirtualDpi/96d);
#endif
            return (int)Math.Round(n*DeviceDpi/96d);
        }
        void RefreshMini()
        {
            if(homeLayout==null||queueCard==null||progressCard==null||IsDisposed)return;
            int rowHeight=Math.Min(255,Logical(36));
            if(list.ItemHeight!=rowHeight)list.ItemHeight=rowHeight;
            int count=Math.Min(3,jobs.Count);
            bool configured=HasTemplate,live=running!=null,notice=!String.IsNullOrEmpty(status.Text);
            int queue=count==0?0:23+36*count;
            homeLayout.RowStyles[0].Height=Logical(configured?30:0);
            homeLayout.RowStyles[1].Height=Logical(configured?96:66);
            homeLayout.RowStyles[2].Height=Logical(queue);
            homeLayout.RowStyles[3].Height=Logical(live?50:0);
            homeLayout.RowStyles[4].Height=Logical(notice?25:0);
            targetPicker.Visible=configured;drop.Visible=configured;
            setupButton.Visible=!configured;setupButton.Enabled=state!=null&&!writeFault;
            queueCard.Visible=count>0;progressCard.Visible=live;activity.Visible=live&&progressVisible;
            var stats=meter.Parent as TableLayoutPanel;
            if(stats!=null)stats.RowStyles[1].Height=live&&progressVisible?Logical(6):0;
            status.Visible=notice;
            if(!settingsOpen&&!slideTimer.Enabled)ResizeMini(false);
        }
        void ResizeMini(bool settings)
        {
            if(fitting||!IsHandleCreated||IsDisposed||WindowState!=FormWindowState.Normal)return;
            int desired=settings?Logical(592):Logical(76)+homeLayout.RowStyles.Cast<RowStyle>().Sum(x=>(int)x.Height);
            Rectangle work=Screen.FromHandle(Handle).WorkingArea;
#if TEST
            if(TestWorkArea.HasValue)work=TestWorkArea.Value;
#endif
            int g=Logical(6);
            if(work.Width>2*g&&work.Height>2*g)work.Inflate(-g,-g);
            var fit=FitInWorkArea(Bounds,work,new Size(Logical(448),desired));
            if(fit==Bounds)return;
            fitting=true;try{Bounds=fit;}finally{fitting=false;}
        }
        void FlashCopy(bool unavailable=false)
        {
            if(!Visible||toast==null)return;
            int width=Logical(unavailable?158:91);
            var position=viewport.PointToScreen(new Point(viewport.Width-width-Logical(14),Logical(39)));
            toast.ShowToast(this,unavailable?"暂时无法复制":"已复制",unavailable,new Rectangle(position,new Size(width,Logical(30))));
        }
        string JobAction(UploadJob j)
        {
            if(j==null||running!=null||writeFault)return null;
            if(j.Link!=null)return "copy";
            if(j.Phase==JobPhase.Uploaded&&workerSafe)return "retry";
            return null;
        }
        Rectangle QueueActionBounds(Rectangle row)
        {
            int edge=Logical(26);
            return new Rectangle(row.Right-Logical(32),row.Top+(row.Height-edge)/2,edge,edge);
        }
        UploadJob QueueActionAt(Point point)
        {
            if(!list.ClientRectangle.Contains(point))return null;
            int row=list.IndexFromPoint(point);
            if(row<0||row>=list.Items.Count||!QueueActionBounds(list.GetItemRectangle(row)).Contains(point))return null;
            var job=list.Items[row] as UploadJob;
            return JobAction(job)==null?null:job;
        }
        async System.Threading.Tasks.Task ActOnJob(UploadJob job)
        {
            string action=JobAction(job);
            if(action=="copy")PutClipboard(job.Link);
            else if(action=="retry")await RunOne(job);
        }
        void ShowTemplates(Control anchor=null,Control alignment=null)
        {
            if(running!=null||state==null||!HasTemplate){ToggleSettings(true);return;}
            if(anchor==null)anchor=targetPicker;
            templateMenu.Items.Clear();
            foreach(var template in state.Templates)
            {
                var record=template;
                var p=record.Profile.ToProfile();
                templateMenu.AddOption(record.Name+"  ·  "+p.Bucket,String.Equals(state.SelectedTemplate,record.Name,StringComparison.OrdinalIgnoreCase),
                    ()=>{templates.Text=record.Name;SwitchTemplate();});
            }
            if(anchor==targetPicker)templateMenu.AddOption("管理模板",false,()=>ToggleSettings(true));
            templateMenu.Open(anchor,alignment??anchor);
        }
        void BuildDrawer()
        {
            var grid=Grid(3,13);Cols(grid,112,8,-1);
            Rows(grid,44,40,40,40,40,40,40,40,40,40,40,44,-1);
            var head=Grid(3,1);Cols(head,32,8,-1);
            settingsBack=IconButton("返回上传","back");settingsBack.Margin=new Padding(0,6,0,6);settingsBack.Click+=(s,e)=>ToggleSettings(false);
            Place(head,settingsBack,0,0);var title=TextLabel("设置",MiniColors.Hero,MiniColors.Ink,true);Place(head,title,2,0);
            Place(grid,head,0,0);grid.SetColumnSpan(head,3);
            closeBehavior.Items.AddRange(new object[]{"询问","退出软件","转入后台"});
            firstSetting=AddMiniSetting(grid,1,"模板名称",templates,true);
            AddMiniSetting(grid,2,"上传地址",upload);
            uiTips.SetToolTip(upload,"用于上传对象的 S3 API 地址。");
            AddMiniSetting(grid,3,"下载链接地址",download);
            uiTips.SetToolTip(download,"用于签名下载链接的 HTTPS S3 API 地址；不会改写已签名的域名。");
            AddMiniSetting(grid,4,"Access Key",access);
            AddMiniSetting(grid,5,"Secret Key",secret);
            AddMiniSetting(grid,6,"Bucket",bucket);
            AddMiniSetting(grid,7,"对象前缀",prefix);uiTips.SetToolTip(prefix,"可留空，文件会上传到 Bucket 下。");
            AddMiniSetting(grid,8,"点击 × 时",closeBehavior);
            themePicker.Items.AddRange(new object[]{"跟随系统","浅色","暗色"});
            AddMiniSetting(grid,9,"外观",themePicker);
            startupPicker.Items.AddRange(new object[]{"关闭","开启","仅安装版支持"});
            lastSetting=AddMiniSetting(grid,10,"登录时启动",startupPicker);
            uiTips.SetToolTip(startupPicker,"下次登录 Windows 时仅启动到托盘，不会恢复上传。");
            var foot=Grid(3,1);Cols(foot,-1,8,98);save.Primary=true;save.Margin=new Padding(0,6,0,6);
            var hint=TextLabel("密钥由当前 Windows 用户保护",MiniColors.Caption,MiniColors.Muted);
            Place(foot,hint,0,0);Place(foot,save,2,0);
            Place(grid,foot,0,11);grid.SetColumnSpan(foot,3);
            var info=TextLabel("",MiniColors.Caption,MiniColors.Muted);
            status.TextChanged+=(s,e)=>{info.Text=status.Text;uiTips.SetToolTip(info,info.Text);};
            Place(grid,info,0,12);grid.SetColumnSpan(info,3);
            settingsGrid=grid;grid.Dock=DockStyle.Top;grid.Height=Logical(516);drawer.Controls.Add(grid);
            foreach(var field in new Control[]{templates,bucket,prefix,upload})field.TextChanged+=(s,e)=>SetRoute();
        }
        MiniSurface AddMiniSetting(TableLayoutPanel t,int row,string name,Control value,bool templateEntry=false)
        {
            var label=TextLabel(name,MiniColors.Body,MiniColors.Muted);Place(t,label,0,row);
            value.AccessibleName=name;value.Font=MiniColors.Font(MiniColors.Body);value.ForeColor=MiniColors.Ink;
            value.BackColor=MiniColors.Card;
            var field=new MiniSurface{Radius=MiniColors.Radius,Field=true,Padding=new Padding(11,4,8,4),Margin=new Padding(0,4,0,4)};
            value.GotFocus+=(sender,args)=>field.Invalidate();value.LostFocus+=(sender,args)=>field.Invalidate();
            if(value is TextBox)
            {
                ((TextBox)value).BorderStyle=BorderStyle.None;value.Dock=DockStyle.None;value.Anchor=AnchorStyles.Top|AnchorStyles.Left;
                var center=new Panel{Dock=DockStyle.Fill,Margin=new Padding(0),BackColor=field.BackColor};
                MiniButton pick=null;
                if(templateEntry)
                {
                    pick=new MiniButton("从已有模板选择"){Glyph="more",Inset=true,Font=MiniColors.Font(MiniColors.Body)};
                    pick.Click+=(sender,args)=>ShowTemplates(pick,field);center.Controls.Add(pick);
                }
                center.Controls.Add(value);
                center.Layout+=(sender,args)=>{
                    int arrow=pick==null?0:(int)Math.Round(23*field.DeviceDpi/96d);
                    int h=Math.Min(center.ClientSize.Height,((TextBox)value).PreferredHeight);
                    value.SetBounds(0,(center.ClientSize.Height-h)/2,Math.Max(1,center.ClientSize.Width-arrow),h);
                    if(pick!=null)pick.SetBounds(center.ClientSize.Width-arrow,0,arrow,center.ClientSize.Height);
                };
                field.Controls.Add(center);

            }
            else{value.Dock=DockStyle.Fill;field.Controls.Add(value);}
            value.HandleCreated+=(sender,args)=>ThemeNative(value);
            Place(t,field,2,row);return field;
        }
        Form MiniChoice(string title,string detail,MiniButton[] actions)
        {
            var dialog=new Form{Text="MinioDropLink",StartPosition=FormStartPosition.CenterParent,
                FormBorderStyle=FormBorderStyle.None,MaximizeBox=false,MinimizeBox=false,ShowInTaskbar=false,
                AutoScaleMode=AutoScaleMode.Dpi,AutoScaleDimensions=new SizeF(96,96),BackColor=MiniColors.Paper,ClientSize=new Size(416,186)};
            Action updateEdge=()=>MiniWindowEdge.Clip(dialog,Math.Max(1,(int)Math.Round(14*dialog.DeviceDpi/96d)));
            dialog.HandleCreated+=(sender,args)=>updateEdge();
            dialog.ClientSizeChanged+=(sender,args)=>updateEdge();
            dialog.DpiChanged+=(sender,args)=>updateEdge();
            dialog.Shown+=(sender,args)=>{appearanceDialog=dialog;ApplyWindowFrame(dialog);};
            dialog.FormClosed+=(sender,args)=>{if(Object.ReferenceEquals(appearanceDialog,dialog))appearanceDialog=null;};
            var surface=new Panel{Dock=DockStyle.Fill,Padding=new Padding(16,12,16,16),BackColor=MiniColors.Card};
            surface.Paint+=(s,e)=>MiniWindowEdge.Draw(e.Graphics,surface.ClientRectangle,
                Math.Max(1,(int)Math.Round(14*dialog.DeviceDpi/96d)),Math.Max(1,(int)Math.Round(dialog.DeviceDpi/96d)));
            var layout=Grid(1,3);layout.BackColor=MiniColors.Card;Rows(layout,44,-1,40);
            var header=Grid(3,1);header.BackColor=MiniColors.Card;Cols(header,-1,8,32);
            var heading=TextLabel(title,MiniColors.Hero,MiniColors.Ink,true);
            heading.MouseDown+=(sender,args)=>{if(args.Button==MouseButtons.Left){ReleaseCapture();SendMessage(dialog.Handle,0x00A1,new IntPtr(2),IntPtr.Zero);}};
            var cancelIcon=IconButton("关闭此提示","close");cancelIcon.DangerHover=true;cancelIcon.Margin=new Padding(0,6,0,6);cancelIcon.DialogResult=DialogResult.Cancel;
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
#if TEST
        internal static Func<bool> TestSystemDark;
#endif
        static bool ReadWindowsDark()
        {
#if TEST
            if(TestSystemDark!=null)return TestSystemDark();
#endif
            try
            {
                using(var key=Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize"))
                {var value=key==null?null:key.GetValue("AppsUseLightTheme",1);return value is int&&(int)value==0;}
            }
            catch(System.Security.SecurityException){return false;}
            catch(UnauthorizedAccessException){return false;}
            catch(IOException){return false;}
        }
        static void ApplyWindowFrame(Form window)
        {
            if(!window.IsHandleCreated)return;
            try{int dark=MiniColors.IsDark?1:0;DwmSetWindowAttribute(window.Handle,20,ref dark,4);}
            catch(DllNotFoundException){}catch(EntryPointNotFoundException){}
        }
        protected override void WndProc(ref Message m)
        {
            base.WndProc(ref m);
            if((m.Msg==0x007E||(m.Msg==0x001A&&m.WParam.ToInt64()==0x002F))&&homeLayout!=null&&IsHandleCreated&&!IsDisposed)
                BeginInvoke((Action)(()=>{if(!IsDisposed)ResizeMini(settingsOpen);}));
            if((m.Msg!=0x001A&&m.Msg!=0x031A&&m.Msg!=0x0015)||appearanceQueued||
                state==null||state.Theme!=ThemePreference.System||!IsHandleCreated||IsDisposed)return;
            appearanceQueued=true;
            BeginInvoke((Action)(()=>{appearanceQueued=false;if(!IsDisposed)ApplyAppearance();}));
        }
        void SaveTheme(ThemePreference choice)
        {
            if(state==null||writeFault)return;
            var prior=state.Theme;
            if(prior==choice)return;
            state.Theme=choice;
            try{TemplateStore.Save(state);}
            catch(Exception)
            {
                state.Theme=prior;themePicker.SelectedIndex=(int)prior;
                status.Text="未能保存外观设置";return;
            }
            ApplyAppearance();
        }
        void ApplyAppearance()
        {
            if(viewport==null||IsDisposed)return;
            ThemePreference choice=state==null?ThemePreference.System:state.Theme;
            bool dark=choice==ThemePreference.Dark||(choice==ThemePreference.System&&ReadWindowsDark());
            var next=dark?MiniColors.Dark:MiniColors.Light;
            var previous=MiniColors.Current;
            if(previous==next)return;
            MiniColors.Current=next;
            ApplyWindowFrame(this);
            Recolor(this,previous,next);
            if(appearanceDialog!=null&&!appearanceDialog.IsDisposed)
            {ApplyWindowFrame(appearanceDialog);Recolor(appearanceDialog,previous,next);}
            ColorMenu(templateMenu);
            ColorMenu(appearanceTrayMenu);
            if(toast!=null)toast.ApplyAppearance();
        }
        static void ColorMenu(ContextMenuStrip menu)
        {
            if(menu==null||menu.IsDisposed)return;
            menu.BackColor=MiniColors.Card;menu.ForeColor=MiniColors.Ink;
            foreach(ToolStripItem item in menu.Items){item.BackColor=MiniColors.Card;item.ForeColor=MiniColors.Ink;}
            menu.Invalidate(true);
        }
        static void Recolor(Control control,MiniColors.Palette prior,MiniColors.Palette next)
        {
            if(control.BackColor==prior.Paper)control.BackColor=next.Paper;
            else if(control.BackColor==prior.Card)control.BackColor=next.Card;
            if(control.ForeColor==prior.Ink)control.ForeColor=next.Ink;
            else if(control.ForeColor==prior.Muted)control.ForeColor=next.Muted;
            else if(control.ForeColor==prior.Warn)control.ForeColor=next.Warn;
            else if(control.ForeColor==prior.Green)control.ForeColor=next.Green;
            ThemeNative(control);
            foreach(Control child in control.Controls)Recolor(child,prior,next);
            control.Invalidate();
        }
        static void ThemeNative(Control control)
        {
            if(!control.IsHandleCreated||!(control is ComboBox||control is TextBox||control is ListBox))return;
            try{SetWindowTheme(control.Handle,MiniColors.IsDark?"DarkMode_Explorer":null,null);}
            catch(DllNotFoundException){}catch(EntryPointNotFoundException){}
        }
        void SetRoute()
        {
            if(targetPicker==null)return;
            var record=state==null?null:state.Find(state.SelectedTemplate);
            if(record==null){targetPicker.Text="设置上传目标";uiTips.SetToolTip(targetPicker,"先选择或保存上传模板");return;}
            var p=record.Profile.ToProfile();
            string path=p.Bucket+(String.IsNullOrEmpty(p.Prefix)?"":"/"+p.Prefix);
            targetPicker.Text=record.Name+"  ·  "+path;
            targetPicker.AccessibleName="上传目标："+targetPicker.Text;
            uiTips.SetToolTip(targetPicker,record.Name+"  ·  "+p.Upload.Authority+"/"+path);
        }
        void PaintJob(object sender,DrawItemEventArgs e)
        {
            if(e.Index<0||e.Index>=list.Items.Count)return;
            var j=(UploadJob)list.Items[e.Index];var g=e.Graphics;float scale=Logical(96)/96f;
            bool selected=(e.State&DrawItemState.Selected)!=0,hovered=e.Index==hotRow;
            string action=JobAction(j);
            bool issue=j.Phase==JobPhase.Uncertain||j.Phase==JobPhase.SourceChanged||
                (j.Phase==JobPhase.Uploaded&&!String.IsNullOrEmpty(j.Detail));
            string glyph=action??(issue?"alert":j.Phase==JobPhase.Uploading?"upload":j.Phase==JobPhase.Complete?"check":null);
            Color accent=issue?MiniColors.Warn:MiniColors.Green;
            using(var brush=new SolidBrush(MiniColors.Card))g.FillRectangle(brush,e.Bounds);
            g.SmoothingMode=SmoothingMode.AntiAlias;
            if(selected||hovered)
                MiniColors.Frame(g,new RectangleF(e.Bounds.Left,e.Bounds.Top+scale,e.Bounds.Width-1,e.Bounds.Height-2*scale),
                    MiniColors.Radius*scale,selected?MiniColors.Mint:MiniColors.Paper);
            var iconBox=QueueActionBounds(e.Bounds);
            int x=e.Bounds.Left+(int)(8*scale);
            int right=glyph==null?e.Bounds.Right-(int)(7*scale):iconBox.Left;
            int w=Math.Max(1,right-x-(int)(5*scale));
            using(var text=MiniColors.Font(MiniColors.Body))
            using(var small=MiniColors.Font(MiniColors.Caption))
            {
                if(issue||j.Phase==JobPhase.Skipped)
                {
                    TextRenderer.DrawText(g,Path.GetFileName(j.FilePath),text,new Rectangle(x,e.Bounds.Top+(int)(2*scale),w,(int)(17*scale)),MiniColors.Ink,
                        TextFormatFlags.EndEllipsis|TextFormatFlags.NoPrefix|TextFormatFlags.VerticalCenter|TextFormatFlags.NoPadding);
                    string reason=j.Phase==JobPhase.Skipped?"未上传":String.IsNullOrEmpty(j.Detail)?UploadJob.Label(j.Phase):j.Detail;
                    TextRenderer.DrawText(g,reason,small,new Rectangle(x,e.Bounds.Top+(int)(19*scale),w,(int)(15*scale)),issue?MiniColors.Warn:MiniColors.Muted,
                        TextFormatFlags.EndEllipsis|TextFormatFlags.NoPrefix|TextFormatFlags.VerticalCenter|TextFormatFlags.NoPadding);
                }
                else TextRenderer.DrawText(g,Path.GetFileName(j.FilePath),text,new Rectangle(x,e.Bounds.Top,w,e.Bounds.Height),MiniColors.Ink,
                    TextFormatFlags.EndEllipsis|TextFormatFlags.NoPrefix|TextFormatFlags.VerticalCenter|TextFormatFlags.NoPadding);
            }
            if(glyph!=null)
            {
                if(action!=null)MiniColors.Frame(g,iconBox,8*scale,selected?MiniColors.Card:MiniColors.Mint);
                var art=Rectangle.Inflate(iconBox,-Logical(4),-Logical(4));
                MiniColors.Icon(g,art.X,art.Y,art.Width,glyph,accent);
            }
            if(selected&&(e.State&DrawItemState.Focus)!=0)ControlPaint.DrawFocusRectangle(g,Rectangle.Inflate(e.Bounds,-3,-2),MiniColors.Green,MiniColors.Mint);
        }
        void ToggleSettings(bool show)
        {
            if(settingsOpen==show)return;
            settingsOpen=show;
            if(show){drawer.AutoScrollPosition=Point.Empty;ResizeMini(true);}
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
            if(settingsOpen)settingsBack.Focus();else{ResizeMini(false);settingsButton.Focus();}
        }
        void PlacePages()
        {
            int width=viewport.ClientSize.Width,height=viewport.ClientSize.Height;
            int displacement=(int)Math.Round(width*settingsPosition);
            var content=new Rectangle(0,0,width,height);
            if(home.Bounds!=content)home.Bounds=content;
            settingsGrid.Height=Logical(516);
            var sheet=new Rectangle(width-displacement,0,width,height);
            if(drawer.Bounds!=sheet)drawer.Bounds=sheet;
        }
#if TEST
        internal Action<double> TestSlideFrame;
        internal bool TestAlignedMain()
        {
            int expected=viewport.ClientSize.Width,left=drop.PointToScreen(Point.Empty).X;
            return Math.Abs(drop.Width-expected)<=2&&Math.Abs(targetPicker.Width-expected)<=2&&
                (!queueCard.Visible||Math.Abs(queueCard.Width-expected)<=2&&Math.Abs(left-queueCard.PointToScreen(Point.Empty).X)<=2)&&
                (!progressCard.Visible||Math.Abs(progressCard.Width-expected)<=2)&&
                Math.Abs(settingsButton.Height-closeButton.Height)<=2&&Math.Abs(settingsButton.Width-minimizeButton.Width)<=2;
        }
        internal bool TestDark{get{return MiniColors.IsDark&&BackColor==MiniColors.Dark.Paper;}}
        internal bool TestThemeMenu(ThemePreference choice){return themePicker.PickForTest((int)choice);}
        internal MiniPickerPopup TestPicker(int index)
        {
            if(index==3){ShowTemplates();return templateMenu;}
            var select=index==0?themePicker:index==1?closeBehavior:startupPicker;
            drawer.ScrollControlIntoView(select);
            if(index==2)select.Enabled=true; // Display the installed-only picker with synthetic settings.
            return select.PopupForTest();
        }
        internal Rectangle TestPickerAnchor(int index)
        {
            Control select=index==0?themePicker:index==1?closeBehavior:index==2?startupPicker:targetPicker;
            Control a=index==3?select:select.Parent;
            return a.RectangleToScreen(a.ClientRectangle);
        }
        internal void TestTheme(ThemePreference choice){themePicker.SelectedIndex=(int)choice;SaveTheme(choice);}
        internal void TestThemeBroadcast(){var message=Message.Create(Handle,0x001A,IntPtr.Zero,IntPtr.Zero);WndProc(ref message);}
        internal void PreviewSigningFailure(){PreviewProblem();}
        internal bool TestIconOnly {get{return drop.Visible&&drop.IconOnly&&drop.Text==""&&drop.AccessibleName.Length>0;}}
        internal bool TestQueueVisible {get{return queueCard.Visible;}}
        internal bool TestLiveVisible {get{return progressCard.Visible&&activity.Visible;}}
        internal void PreviewToast(){FlashCopy();}
        internal Form PreviewToastWindow {get{return toast;}}
        internal bool TestToast {get{return toast.Visible&&String.IsNullOrEmpty(status.Text);}}
        internal bool TestRowCopy {get{return JobAction(Selected())=="copy";}}
        internal bool TestRowRetry {get{return JobAction(Selected())=="retry";}}
        internal bool TestAlignedDrawer()
        {
            return Math.Abs(firstSetting.Width-lastSetting.Width)<=2&&Math.Abs(firstSetting.Height-lastSetting.Height)<=2&&
                Math.Abs(firstSetting.PointToScreen(Point.Empty).X-lastSetting.PointToScreen(Point.Empty).X)<=2&&
                Math.Abs(lastSetting.PointToScreen(Point.Empty).X+lastSetting.Width-(save.PointToScreen(Point.Empty).X+save.Width))<=2;
        }
        internal string TestLayoutDescription {get{return "header="+settingsButton.Bounds+" viewport="+viewport.Bounds+" target="+targetPicker.Bounds+" progress="+activity.Bounds+" grid="+String.Join(", ",new Control[]{drop,queueCard,progressCard}.Select(x=>x.Bounds.ToString()));}}
        internal bool TestThreeCompleteRows {get{return list.Items.Count>=3&&list.GetItemRectangle(2).Bottom<=list.ClientSize.Height+1;}}
        internal bool TestQueueActionGeometry(bool enabled)
        {
            var row=list.GetItemRectangle(0);var action=QueueActionBounds(row);
            if(row.Height!=Logical(36)||!row.Contains(action)||!list.ClientRectangle.Contains(action))return false;
            int y=action.Top+action.Height/2;
            return (QueueActionAt(new Point(action.Left+1,y))!=null)==enabled&&
                (QueueActionAt(new Point(action.Right-1,y))!=null)==enabled&&
                QueueActionAt(new Point(action.Left-1,y))==null&&
                QueueActionAt(new Point(action.Right,y))==null&&
                QueueActionAt(new Point(action.Left+1,action.Top-1))==null&&
                QueueActionAt(new Point(action.Left+1,action.Bottom))==null;
        }
        internal void TestPreviewDpi(int dpi)
        {
            TestVirtualDpi=dpi;
            RefreshMini();ResizeMini(settingsOpen);PlacePages();Invalidate(true);
        }
        internal void TestOpenUpload(){if(HasTemplate)drop.PerformClick();else setupButton.PerformClick();}
        [StructLayout(LayoutKind.Sequential)]
        struct TestRect { internal int Left,Top,Right,Bottom; }
        [StructLayout(LayoutKind.Sequential)]
        struct TestGuiThreadInfo
        {
            internal uint Size,Flags;
            internal IntPtr Active,Focus,Capture,Menu,MoveSize,Caret;
            internal TestRect CaretRect;
        }
        [DllImport("user32.dll")] static extern bool GetGUIThreadInfo(uint thread,ref TestGuiThreadInfo result);
        [DllImport("kernel32.dll")] static extern uint GetCurrentThreadId();
        internal void TestCloseHover(bool hover){closeButton.Highlight(hover);}
        internal MiniTrayMenu TestTrayContext{get{return (MiniTrayMenu)appearanceTrayMenu;}}
        internal void TestShowTrayContext()
        {
            appearanceTrayMenu.Show(this,new Point(18,42));
        }
        internal void TestFocusEdit(){Activate();templates.Focus();templates.SelectionStart=templates.TextLength;}
        internal string TestCaretEvidence()
        {
            var info=new TestGuiThreadInfo{Size=(uint)Marshal.SizeOf(typeof(TestGuiThreadInfo))};
            if(!GetGUIThreadInfo(GetCurrentThreadId(),ref info)||info.Caret!=templates.Handle)
                return "LIMIT: the runner's native desktop did not expose the focused edit caret.";
            var r=info.CaretRect;
            var caret=templates.RectangleToScreen(new Rectangle(r.Left,r.Top,Math.Max(1,r.Right-r.Left),r.Bottom-r.Top));
            var frame=firstSetting.RectangleToScreen(firstSetting.ClientRectangle);
            double delta=Math.Abs((caret.Top+caret.Bottom-frame.Top-frame.Bottom)/2d);
            return (frame.Contains(caret)&&delta<=Logical(4)?"PASS: ":"FAIL: ")+"real caret "+caret+
                "; input "+frame+"; vertical centers differ by "+delta+" px.";
        }
        internal bool TestSetupOnly{get{return setupButton.Visible&&!drop.Visible&&!targetPicker.Visible;}}
        internal bool TestScrollSave()
        {drawer.ScrollControlIntoView(save);return drawer.AutoScrollPosition.Y<0&&drawer.RectangleToScreen(drawer.ClientRectangle).Contains(save.RectangleToScreen(save.ClientRectangle));}
        internal bool TestFieldInset
        {
            get{var shell=firstSetting.RectangleToScreen(firstSetting.ClientRectangle);var edit=templates.RectangleToScreen(templates.ClientRectangle);
                return shell.Contains(edit)&&edit.Left-shell.Left>=Logical(7)&&Math.Abs((shell.Top+shell.Bottom)-(edit.Top+edit.Bottom))<=Logical(4);}
        }
        internal void TestDropHighlight(bool value){drop.Highlight(value);}
        internal void TestToggleSettings(bool value){ToggleSettings(value);}
        internal bool TestSettingsVisible{get{return settingsOpen&&drawer.Visible&&!home.Visible;}}
        internal string TestDestination{get{return targetPicker.Text;}}
        internal void PreviewUpload(params string[] paths)
        {
            AddFiles(paths);var job=Selected();
            running=new System.Threading.CancellationTokenSource();
            Advance(job,JobPhase.Uploading,null);RefreshControls();Busy("等待进度…",true);
            DisplayProgress(job,McProgress.Parse("fixture : 6.20 MiB / 10.00 MiB 2.40 MiB/s"));
        }
        internal void PreviewProblem()
        {
            var job=Selected();job.Link=null;
            Advance(job,JobPhase.Uploaded,"签名失败；无需重新上传");if(running!=null)FinishRun();else RefreshControls();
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
            foreach(var job in jobs){Advance(job,JobPhase.Complete,null);job.Link="https://example.invalid/test";}
            FinishRun();
        }
#endif
    }
}

