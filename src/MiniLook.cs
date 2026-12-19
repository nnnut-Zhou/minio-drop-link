using System;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Runtime.InteropServices;
using System.Windows.Forms;
using System.Linq;
using System.IO;

namespace MinioDropLink
{
    internal static class MiniColors
    {
        internal sealed class Palette
        {
            internal readonly Color Paper,Card,Ink,Muted,Line,Mint,Hover,Dashed,Green,Primary,PrimaryText,Deep,Warn,Toast;
            internal Palette(params int[] values)
            {
                Paper=Rgb(values[0]);Card=Rgb(values[1]);Ink=Rgb(values[2]);Muted=Rgb(values[3]);
                Line=Rgb(values[4]);Mint=Rgb(values[5]);Hover=Rgb(values[6]);Dashed=Rgb(values[7]);
                Green=Rgb(values[8]);Primary=Rgb(values[9]);PrimaryText=Rgb(values[10]);Deep=Rgb(values[11]);Warn=Rgb(values[12]);Toast=Rgb(values[13]);
            }
        }
        internal static readonly Palette Light=new Palette(0xFAFCFB,0xFFFFFF,0x112A23,0x4B625A,0xE4ECE8,0xEDF9F2,0xD7F0E4,0xB1DAC6,0x096A4B,0x096A4B,0xFFFFFF,0x034A34,0xA34519,0xDCF4E6);
        internal static readonly Palette Dark=new Palette(0x171D23,0x212B33,0xE7EFF1,0xA9BDC4,0x3A4C56,0x233C37,0x31534B,0x5D9580,0x87DEC0,0x8FDEC4,0x112B23,0x6CB79D,0xFFBE96,0x2D463E);
        internal static Palette Current=Light;
        internal static Color Paper{get{return Current.Paper;}}
        internal static Color Card{get{return Current.Card;}}
        internal static Color Ink{get{return Current.Ink;}}
        internal static Color Muted{get{return Current.Muted;}}
        internal static Color Line{get{return Current.Line;}}
        internal static Color Mint{get{return Current.Mint;}}
        internal static Color Green{get{return Current.Green;}}
        internal static Color Deep{get{return Current.Deep;}}
        internal static Color Warn{get{return Current.Warn;}}
        internal static readonly Color Brand=Rgb(0x096A4B);
        internal static bool IsDark{get{return Current==Dark;}}
        static Color Rgb(int v){return Color.FromArgb((v>>16)&255,(v>>8)&255,v&255);}
        internal const float Caption=8.5f, Body=9.5f, Section=10.5f, Hero=14f;
        internal const int Radius=10, CardRadius=14, IconEdge=32, Gap=8, ActionWidth=98;
        internal static Font Font(float points,FontStyle style=FontStyle.Regular,bool latin=false){return new Font(latin?"Segoe UI":"Microsoft YaHei UI",points,style);}
        internal static GraphicsPath Shape(RectangleF box,float r)
        {
            var p=new GraphicsPath();
            float d=Math.Min(r*2,Math.Min(box.Width,box.Height));
            if(d<2){p.AddRectangle(box);return p;}
            p.AddArc(box.X,box.Y,d,d,180,90);p.AddArc(box.Right-d,box.Y,d,d,270,90);
            p.AddArc(box.Right-d,box.Bottom-d,d,d,0,90);p.AddArc(box.X,box.Bottom-d,d,d,90,90);
            p.CloseFigure();return p;
        }
        internal static Color Blend(Color a,Color b,double t)
        {return Color.FromArgb((int)(a.R+(b.R-a.R)*t),(int)(a.G+(b.G-a.G)*t),(int)(a.B+(b.B-a.B)*t));}
        internal static float Scale(Graphics g){return g.DpiX/96f;}
        internal static void Frame(Graphics g,RectangleF b,float radius,Color fill,Color? border=null)
        {
            using(var p=Shape(b,radius)){using(var brush=new SolidBrush(fill))g.FillPath(brush,p);
                if(border.HasValue)using(var pen=new Pen(border.Value,Scale(g)))g.DrawPath(pen,p);}
        }
        internal static void Icon(Graphics g,int x,int y,float d,string name,Color color)
        {
            var s=g.Save();g.TranslateTransform(x,y);g.ScaleTransform(d/24f,d/24f);
            using(var p=new Pen(color,1.9f)){p.StartCap=p.EndCap=LineCap.Round;p.LineJoin=LineJoin.Round;
            if(name=="settings"){
                g.DrawEllipse(p,7,7,10,10);g.DrawEllipse(p,10.2f,10.2f,3.6f,3.6f);
                for(int i=0;i<8;i++){double a=i*Math.PI/4;float c=(float)Math.Cos(a),b=(float)Math.Sin(a);g.DrawLine(p,12+6.5f*c,12+6.5f*b,12+9*c,12+9*b);}
            }else if(name=="close"){g.DrawLine(p,7,7,17,17);g.DrawLine(p,17,7,7,17);}
            else if(name=="minus"){g.DrawLine(p,6,12,18,12);}
            else if(name=="back"){g.DrawLine(p,7,12,17,12);g.DrawLines(p,new[]{new Point(12,7),new Point(7,12),new Point(12,17)});}
            else if(name=="check"){g.DrawLines(p,new[]{new Point(6,12),new Point(10,16),new Point(18,8)});}
            else if(name=="copy"){g.DrawRectangle(p,9,8,10,12);g.DrawLines(p,new[]{new Point(6,16),new Point(5,16),new Point(5,4),new Point(15,4),new Point(15,5)});}
            else if(name=="retry"){g.DrawArc(p,5,5,14,14,-35,288);g.DrawLines(p,new[]{new Point(13,4),new Point(19,6),new Point(18,11)});}
            else if(name=="stop"){g.DrawRectangle(p,8,8,8,8);}
            else if(name=="more"){g.DrawLines(p,new[]{new Point(7,10),new Point(12,15),new Point(17,10)});}
            else if(name=="alert"){g.DrawLines(p,new[]{new Point(12,4),new Point(21,19),new Point(3,19),new Point(12,4)});g.DrawLine(p,12,9,12,13);g.DrawLine(p,12,16,12,16.1f);}
            else {g.DrawLines(p,new[]{new Point(5,14),new Point(5,19),new Point(19,19),new Point(19,14)});
                g.DrawLine(p,12,14,12,5);g.DrawLines(p,new[]{new Point(8,9),new Point(12,5),new Point(16,9)});}
            }
            g.Restore(s);
        }
    }

    internal static class MiniBrand
    {
        internal static Icon ApplicationIcon()
        {
            var icon=Icon.ExtractAssociatedIcon(Application.ExecutablePath);
            return icon??(Icon)SystemIcons.Application.Clone();
        }
        internal static Icon TrayIcon(){return ApplicationIcon();}
    }

    internal sealed class MiniMenuPalette:ProfessionalColorTable
    {
        public override Color MenuBorder {get{return MiniColors.Line;}}
        public override Color MenuItemBorder {get{return MiniColors.Line;}}
        public override Color MenuItemSelected {get{return MiniColors.Mint;}}
        public override Color ToolStripDropDownBackground {get{return MiniColors.Card;}}
        public override Color ImageMarginGradientBegin{get{return MiniColors.Card;}}
        public override Color ImageMarginGradientMiddle{get{return MiniColors.Card;}}
        public override Color ImageMarginGradientEnd{get{return MiniColors.Card;}}
        public override Color MenuItemSelectedGradientBegin{get{return MiniColors.Mint;}}
        public override Color MenuItemSelectedGradientEnd{get{return MiniColors.Mint;}}
        public override Color MenuItemPressedGradientBegin{get{return MiniColors.Current.Hover;}}
        public override Color MenuItemPressedGradientMiddle{get{return MiniColors.Current.Hover;}}
        public override Color MenuItemPressedGradientEnd{get{return MiniColors.Current.Hover;}}
        public override Color SeparatorDark{get{return MiniColors.Line;}}
        public override Color SeparatorLight{get{return MiniColors.Card;}}
    }

    internal sealed class MiniTrayMenu:ContextMenuStrip
    {
        internal MiniTrayMenu()
        {
            ShowImageMargin=false;Padding=new Padding(5,4,5,4);
            Font=MiniColors.Font(MiniColors.Body);ForeColor=MiniColors.Ink;BackColor=MiniColors.Card;
            Renderer=new InkCenteredTrayRenderer();
        }
#if TEST
        internal bool TestKey(Keys keys){return ProcessDialogKey(keys);}
#endif
    }
    internal sealed class InkCenteredTrayRenderer:ToolStripProfessionalRenderer
    {
        internal InkCenteredTrayRenderer():base(new MiniMenuPalette()){}
        protected override void OnRenderItemText(ToolStripItemTextRenderEventArgs e)
        {
            if(String.IsNullOrEmpty(e.Text))return;
            using(var ink=new GraphicsPath())
            {
                // Center the visible glyphs, not the font's ascent/descent line box.
                float em=e.TextFont.SizeInPoints*e.Graphics.DpiY/72f;
                ink.AddString(e.Text,e.TextFont.FontFamily,(int)e.TextFont.Style,em,PointF.Empty,StringFormat.GenericTypographic);
                var bounds=ink.GetBounds();
                if(bounds.IsEmpty){base.OnRenderItemText(e);return;}
                var state=e.Graphics.Save();
                try
                {
                    e.Graphics.SmoothingMode=SmoothingMode.AntiAlias;
                    e.Graphics.TranslateTransform(e.TextRectangle.Left-bounds.Left,(e.Item.Height-bounds.Height)*.5f-bounds.Top);
                    using(var brush=new SolidBrush(e.TextColor))e.Graphics.FillPath(brush,ink);
                }
                finally{e.Graphics.Restore(state);}
            }
        }
    }

    internal static class MiniMotion
    {
        [DllImport("user32.dll")] static extern bool SystemParametersInfo(int a,int b,out int value,int f);
        #if TEST
        internal static bool? TestAnimate;
        #endif
        internal static bool Allowed
        {get{
        #if TEST
        if(TestAnimate.HasValue)return TestAnimate.Value;
        #endif
        try{int v;return SystemParametersInfo(0x1042,0,out v,0)&&v!=0;}catch{return false;}}}
        internal static double Ease(double t){t=Math.Min(Math.Max(t,0),1);return 1-Math.Pow(1-t,3);}
    }

    internal sealed class MiniSurface : Panel
    {
        internal int Radius=MiniColors.CardRadius;
        internal bool Field,Borderless;
        internal MiniSurface(){SetStyle(ControlStyles.UserPaint|ControlStyles.OptimizedDoubleBuffer|ControlStyles.ResizeRedraw,true);BackColor=MiniColors.Card;}
        protected override void OnPaintBackground(PaintEventArgs e)
        {
            var g=e.Graphics;g.Clear(Parent==null?MiniColors.Paper:Parent.BackColor);
            if(Width<3||Height<3)return;
            g.SmoothingMode=SmoothingMode.AntiAlias;
            MiniColors.Frame(g,new RectangleF(1,1,Width-3,Height-3),Radius*DeviceDpi/96f,BackColor,Borderless?(Color?)null:Field&&ContainsFocus?MiniColors.Green:MiniColors.Line);
        }
    }

    internal class MiniButton : Button
    {
        internal bool Primary,Dashed,Hot,IconOnly,Quiet,Inset,DangerHover;
        internal string Glyph,Subtitle;
        bool hover,down;
        double glow,from;
        long began;
        readonly Stopwatch time=Stopwatch.StartNew();
        readonly Timer timer=new Timer{Interval=16};
        internal MiniButton(string text)
        {
            Text=text;AccessibleName=text;FlatStyle=FlatStyle.Flat;UseVisualStyleBackColor=false;
            FlatAppearance.BorderSize=0;Margin=new Padding(0);Font=MiniColors.Font(MiniColors.Body,FontStyle.Bold);
            SetStyle(ControlStyles.UserPaint|ControlStyles.OptimizedDoubleBuffer|ControlStyles.ResizeRedraw,true);
            Cursor=Cursors.Hand;
            timer.Tick+=(s,e)=>{double t=MiniMotion.Ease((time.ElapsedMilliseconds-began)/140d);glow=from+((hover||Hot?1:0)-from)*t;
                Invalidate();if(t>=1)timer.Stop();};
        }
        internal void Highlight(bool on){if(Hot==on)return;Hot=on;Turn();}
        void Turn(){from=glow;began=time.ElapsedMilliseconds;if(MiniMotion.Allowed)timer.Start();else{glow=hover||Hot?1:0;Invalidate();}}
        protected override void OnMouseEnter(EventArgs e){hover=true;Turn();base.OnMouseEnter(e);}
        protected override void OnMouseLeave(EventArgs e){hover=false;down=false;Turn();base.OnMouseLeave(e);}
        protected override void OnMouseDown(MouseEventArgs e){down=true;Invalidate();base.OnMouseDown(e);}
        protected override void OnMouseUp(MouseEventArgs e){down=false;Invalidate();base.OnMouseUp(e);}
        protected override void OnPaint(PaintEventArgs e)
        {
            var g=e.Graphics;var r=ClientRectangle;float s=DeviceDpi/96f;g.SmoothingMode=SmoothingMode.AntiAlias;
            g.Clear(Parent==null?MiniColors.Paper:Parent.BackColor);
            if(r.Width<4||r.Height<4)return;
            Color fill=Primary?MiniColors.Blend(MiniColors.Current.Primary,MiniColors.Deep,glow):MiniColors.Blend(Dashed?MiniColors.Mint:MiniColors.Card,MiniColors.Current.Hover,glow);
            if(DangerHover&&Enabled)fill=MiniColors.Blend(MiniColors.Card,MiniColors.IsDark?Color.FromArgb(164,49,63):Color.FromArgb(187,40,56),glow);
            if(!Enabled)fill=MiniColors.Paper;
            else if(down)fill=MiniColors.Blend(fill,MiniColors.Deep,0.14);
            Color text=Enabled?(Primary?MiniColors.Current.PrimaryText:MiniColors.Ink):MiniColors.Muted;
            if(DangerHover&&Enabled&&glow>0.35)text=Color.White;
            var box=new RectangleF(1,1,r.Width-3,r.Height-3);
            MiniColors.Frame(g,box,(Dashed?MiniColors.CardRadius:MiniColors.Radius)*s,(Quiet||Inset)?MiniColors.Blend(Inset&&Parent!=null?Parent.BackColor:MiniColors.Paper,MiniColors.Mint,glow):fill,
                Quiet||Inset||Primary&&Enabled?(Color?)null:MiniColors.Line);
            if(Dashed)
            {
                using(var path=MiniColors.Shape(box,MiniColors.CardRadius*s))
                using(var pen=new Pen(MiniColors.Blend(MiniColors.Current.Dashed,MiniColors.Green,glow),1.1f*s))
                {pen.DashStyle=DashStyle.Dash;g.DrawPath(pen,path);}
                int center=r.Width/2, icon=(int)(25*s);
                if(IconOnly)
                {
                    int edge=(int)(48*s),size=(int)(28*s),middle=r.Height/2;
                    MiniColors.Frame(g,new RectangleF(center-edge/2f,middle-edge/2f,edge,edge),14*s,MiniColors.Card);
                    MiniColors.Icon(g,center-size/2,middle-size/2,size,"upload",Enabled?MiniColors.Green:MiniColors.Muted);
                    if(Focused&&ShowFocusCues)ControlPaint.DrawFocusRectangle(g,Rectangle.Inflate(r,-5,-5),MiniColors.Green,fill);
                    return;
                }
                int top=Math.Max(0,(r.Height-(int)(102*s))/2);
                MiniColors.Frame(g,new RectangleF(center-19*s,top+12*s,38*s,38*s),12*s,MiniColors.Card);
                MiniColors.Icon(g,center-icon/2,top+(int)(18*s),icon,"upload",MiniColors.Green);
                using(var title=MiniColors.Font(MiniColors.Hero,FontStyle.Bold))
                using(var hint=MiniColors.Font(MiniColors.Caption))
                {
                    TextRenderer.DrawText(g,Text,title,new Rectangle(4,top+(int)(55*s),r.Width-8,(int)(25*s)),text,TextFormatFlags.HorizontalCenter|TextFormatFlags.VerticalCenter|TextFormatFlags.EndEllipsis);
                    TextRenderer.DrawText(g,Subtitle,hint,new Rectangle(4,top+(int)(82*s),r.Width-8,(int)(18*s)),MiniColors.Muted,TextFormatFlags.HorizontalCenter|TextFormatFlags.VerticalCenter|TextFormatFlags.EndEllipsis);
                }
            }
            else if(Quiet)
            {
                TextRenderer.DrawText(g,Text,Font,new Rectangle(5,0,Math.Max(1,r.Width-(int)(31*s)),r.Height),text,TextFormatFlags.VerticalCenter|TextFormatFlags.EndEllipsis|TextFormatFlags.NoPrefix);
                MiniColors.Icon(g,r.Width-(int)(23*s),(r.Height-(int)(16*s))/2,16*s,"more",MiniColors.Muted);
            }
            else if(Glyph!=null)MiniColors.Icon(g,(r.Width-(int)(18*s))/2,(r.Height-(int)(18*s))/2,18*s,Glyph,text);
            else TextRenderer.DrawText(g,Text,Font,r,text,TextFormatFlags.HorizontalCenter|TextFormatFlags.VerticalCenter|TextFormatFlags.EndEllipsis);
            if(Focused&&ShowFocusCues){var inner=Rectangle.Inflate(r,-(int)(5*s),-(int)(5*s));ControlPaint.DrawFocusRectangle(g,inner,text,fill);}
        }
        protected override void Dispose(bool disposing){if(disposing)timer.Dispose();base.Dispose(disposing);}
    }

    // The border/region is intentional: DWM rounding can be absent in VMs and on Windows 10.
    internal static class MiniWindowEdge
    {
        internal static void Clip(Control control,int radius)
        {
            if(control.ClientSize.Width<4||control.ClientSize.Height<4)return;
            using(var path=MiniColors.Shape(new RectangleF(0,0,control.ClientSize.Width,control.ClientSize.Height),radius))
            {
                var previous=control.Region;
                control.Region=new Region(path);
                if(previous!=null)previous.Dispose();
            }
        }
        internal static Color Stroke {get{return MiniColors.Blend(MiniColors.Line,MiniColors.Muted,MiniColors.IsDark ? .35 : .44);}}
        internal static void Draw(Graphics graphics,Rectangle area,int radius,int edge)
        {
            if(area.Width<=edge*2||area.Height<=edge*2)return;
            var state=graphics.Save();
            try
            {
                graphics.SmoothingMode=SmoothingMode.AntiAlias;
                float inset=edge*.5f;
                using(var path=MiniColors.Shape(new RectangleF(area.Left+inset,area.Top+inset,area.Width-edge,area.Height-edge),radius-inset))
                using(var pen=new Pen(Stroke,edge))graphics.DrawPath(pen,path);
            }
            finally{graphics.Restore(state);}
        }
    }

    internal sealed class MiniPickerPopup:ContextMenuStrip
    {
        int dpi=96;
        internal int ScalePx(int n){return Math.Max(1,(int)Math.Round(n*dpi/96d));}
        internal int Curve {get{return ScalePx(MiniColors.Radius);}}
        internal MiniPickerPopup()
        {
            ShowImageMargin=false;ShowCheckMargin=false;DropShadowEnabled=false;
            BackColor=MiniColors.Card;ForeColor=MiniColors.Ink;
            Renderer=new PickerRenderer(this);
        }
        internal void AddOption(string label,bool selected,Action action)
        {
            var item=new ToolStripMenuItem(label){Checked=selected,AccessibleName=label,ShowShortcutKeys=false};
            item.Click+=(s,e)=>action();Items.Add(item);
        }
        internal static Point PlacePopup(Rectangle anchor,Size size,Rectangle area,int gap)
        {
            int x=Math.Max(area.Left,Math.Min(anchor.Left,area.Right-size.Width));
            int below=anchor.Bottom+gap,above=anchor.Top-gap-size.Height;
            int y=below+size.Height<=area.Bottom?below:above>=area.Top?above:
                Math.Max(area.Top,Math.Min(below,area.Bottom-size.Height));
            return new Point(x,y);
        }
        internal void Open(Control source,Control alignment)
        {
            dpi=alignment.DeviceDpi;Font=alignment is MiniButton?alignment.Font:source.Font;
            BackColor=MiniColors.Card;ForeColor=MiniColors.Ink;
            var box=alignment.RectangleToScreen(alignment.ClientRectangle);
            var area=Screen.FromRectangle(box).WorkingArea;
            int pad=ScalePx(3),width=Math.Min(area.Width,Math.Max(ScalePx(138),box.Width));
            Padding=new Padding(pad);
            MinimumSize=new Size(width,0);MaximumSize=new Size(width,Math.Max(1,area.Height));
            foreach(ToolStripItem item in Items)
            {
                item.ForeColor=MiniColors.Ink;
                item.BackColor=MiniColors.Card;
                item.AutoSize=false;
                item.Size=new Size(Math.Max(1,width-pad*2),ScalePx(31));
            }
            var size=GetPreferredSize(Size.Empty);
            size.Width=width;
            var location=PlacePopup(box,size,area,ScalePx(4));
            Show(source,source.PointToClient(location));
        }
        protected override void OnSizeChanged(EventArgs e)
        {
            base.OnSizeChanged(e);MiniWindowEdge.Clip(this,Curve);
        }
#if TEST
        internal bool TestKey(Keys keys){return ProcessDialogKey(keys);}
#endif
        sealed class PickerRenderer:ToolStripProfessionalRenderer
        {
            readonly MiniPickerPopup popup;
            internal PickerRenderer(MiniPickerPopup popup):base(new MiniMenuPalette()){this.popup=popup;RoundedEdges=false;}
            protected override void OnRenderToolStripBackground(ToolStripRenderEventArgs e)
            {
                using(var brush=new SolidBrush(MiniColors.Card))e.Graphics.FillRectangle(brush,e.AffectedBounds);
            }
            protected override void OnRenderToolStripBorder(ToolStripRenderEventArgs e)
            {MiniWindowEdge.Draw(e.Graphics,e.ToolStrip.ClientRectangle,popup.Curve,popup.ScalePx(1));}
            protected override void OnRenderMenuItemBackground(ToolStripItemRenderEventArgs e)
            {
                var item=e.Item as ToolStripMenuItem;
                if(item==null||!(item.Selected||item.Checked))return;
                var g=e.Graphics;g.SmoothingMode=SmoothingMode.AntiAlias;
                int a=popup.ScalePx(4),b=popup.ScalePx(2);
                MiniColors.Frame(g,new RectangleF(a,b,Math.Max(1,item.Width-a*2),Math.Max(1,item.Height-b*2)),
                    popup.ScalePx(7),item.Selected?MiniColors.Current.Hover:MiniColors.Mint);
            }
            protected override void OnRenderItemCheck(ToolStripItemImageRenderEventArgs e){}
            protected override void OnRenderItemText(ToolStripItemTextRenderEventArgs e)
            {
                var item=e.Item as ToolStripMenuItem;
                if(item==null||String.IsNullOrWhiteSpace(e.Text))return;
                int left=popup.ScalePx(12),reserve=popup.ScalePx(30),icon=popup.ScalePx(14);
                TextRenderer.DrawText(e.Graphics,e.Text,e.TextFont,new Rectangle(left,0,Math.Max(1,item.Width-left-reserve),item.Height),
                    item.Enabled?MiniColors.Ink:MiniColors.Muted,TextFormatFlags.NoPrefix|TextFormatFlags.EndEllipsis|
                    TextFormatFlags.SingleLine|TextFormatFlags.VerticalCenter|TextFormatFlags.NoPadding);
                if(item.Checked)MiniColors.Icon(e.Graphics,item.Width-popup.ScalePx(13)-icon,(item.Height-icon)/2,icon,"check",MiniColors.Green);
            }
        }
    }

    internal sealed class MiniSelect:MiniButton
    {
        internal readonly System.Collections.Generic.List<object> Items=new System.Collections.Generic.List<object>();
        internal event EventHandler SelectionChangeCommitted;
        readonly string label;
        MiniPickerPopup choices;
        int selected=-1;
        internal MiniSelect(string name):base("")
        {
            label=name;Quiet=true;Inset=true;AccessibleRole=AccessibleRole.ButtonMenu;
            AccessibleName=name;AccessibleDescription="按回车或向下键打开选项";
        }
        internal int SelectedIndex
        {
            get{return selected;}
            set
            {
                selected=value>=0&&value<Items.Count?value:-1;
                Text=selected<0?"":Convert.ToString(Items[selected]);
                AccessibleName=label+(Text.Length==0?"":"："+Text);
            }
        }
        protected override void OnClick(EventArgs e){base.OnClick(e);ShowChoices();}
        protected override bool ProcessCmdKey(ref Message msg,Keys keys)
        {
            if(keys==Keys.Down||keys==Keys.Up||keys==(Keys.Alt|Keys.Down)){ShowChoices();return true;}
            return base.ProcessCmdKey(ref msg,keys);
        }
        void ShowChoices()
        {
            if(!Enabled||Items.Count==0||choices!=null&&choices.Visible)return;
            var menu=new MiniPickerPopup();
            for(int n=0;n<Items.Count;n++)
            {
                int index=n;
                menu.AddOption(Convert.ToString(Items[n]),n==selected,
                    ()=>{SelectedIndex=index;var changed=SelectionChangeCommitted;if(changed!=null)changed(this,EventArgs.Empty);});
            }
            choices=menu;
            menu.Closed+=(s,e)=>{
                if(Object.ReferenceEquals(choices,menu))choices=null;
                if(IsHandleCreated&&!IsDisposed)BeginInvoke((Action)(()=>menu.Dispose()));else menu.Dispose();
            };
            menu.Open(this,Parent??this);
        }
        protected override void Dispose(bool disposing)
        {
            if(disposing&&choices!=null){var menu=choices;choices=null;menu.Dispose();}
            base.Dispose(disposing);
        }
#if TEST
        internal MiniPickerPopup PopupForTest(){ShowChoices();return choices;}
        internal bool PickForTest(int index)
        {
            ShowChoices();var menu=choices;
            if(menu==null||!menu.Visible||index<0||index>=menu.Items.Count)return false;
            menu.Items[index].PerformClick();if(menu.Visible)menu.Close();
            return SelectedIndex==index;
        }
#endif
    }

    internal sealed class MiniToast : Form
    {
        [DllImport("user32.dll")]static extern void NotifyWinEvent(uint kind,IntPtr window,int obj,int child);
        readonly Timer timer=new Timer{Interval=16};
        readonly Stopwatch clock=Stopwatch.StartNew();
        long began;
        int baseTop;
        bool animate,warning;
        internal MiniToast()
        {
            SetStyle(ControlStyles.UserPaint|ControlStyles.OptimizedDoubleBuffer,true);
            SetStyle(ControlStyles.Selectable,false);
            ShowInTaskbar=false;FormBorderStyle=FormBorderStyle.None;
            StartPosition=FormStartPosition.Manual;TabStop=false;AccessibleRole=AccessibleRole.Alert;
            timer.Tick+=(s,e)=>UpdateToast();
        }
        protected override bool ShowWithoutActivation{get{return true;}}
        protected override CreateParams CreateParams
        {get{var p=base.CreateParams;p.ExStyle|=0x08000000|0x00000080;return p;}}
        internal void ShowToast(Form owner,string message,bool warn,Rectangle bounds)
        {
            Text=message;AccessibleName=message;warning=warn;animate=MiniMotion.Allowed;
            ApplyAppearance();
            Bounds=bounds;baseTop=Top;began=clock.ElapsedMilliseconds;
            using(var path=MiniColors.Shape(new RectangleF(0,0,Width,Height),(float)(Height*.43)))
            {var old=Region;Region=new Region(path);if(old!=null)old.Dispose();}
            Opacity=animate?0:1;
            if(!Visible)Show(owner);
            Invalidate();timer.Start();
            if(IsHandleCreated)NotifyWinEvent(0x8019,Handle,-4,0);
        }
        internal void ApplyAppearance()
        {
            BackColor=warning?(MiniColors.IsDark?Color.FromArgb(76,52,42):Color.FromArgb(255,242,230)):MiniColors.Current.Toast;
            ForeColor=warning?MiniColors.Warn:MiniColors.Ink;Invalidate();
        }
        void UpdateToast()
        {
            long elapsed=clock.ElapsedMilliseconds-began;
            if(elapsed>=1810){timer.Stop();Hide();return;}
            if(animate)
            {
                double alpha=elapsed<145?MiniMotion.Ease(elapsed/145d):elapsed>1630?Math.Max(0,(1810-elapsed)/180d):1;
                Top=baseTop+(int)Math.Round(5*(1-alpha));
                Opacity=alpha;
            }
        }
        protected override void WndProc(ref Message m)
        {
            if(m.Msg==0x0084){m.Result=new IntPtr(-1);return;}
            base.WndProc(ref m);
        }
        protected override void OnPaint(PaintEventArgs e)
        {
            using(var font=MiniColors.Font(MiniColors.Body,FontStyle.Bold))
                TextRenderer.DrawText(e.Graphics,Text,font,ClientRectangle,ForeColor,
                    TextFormatFlags.HorizontalCenter|TextFormatFlags.VerticalCenter|TextFormatFlags.EndEllipsis|TextFormatFlags.NoPrefix);
        }
        protected override void Dispose(bool d){if(d)timer.Dispose();base.Dispose(d);}
    }
    internal sealed class MiniMeter:Control
    {
        readonly Timer timer=new Timer{Interval=16};
        readonly Stopwatch clock=Stopwatch.StartNew();
        double value,from,target;
        long began;
        bool indeterminate,working,completed;
        internal MiniMeter(){SetStyle(ControlStyles.UserPaint|ControlStyles.OptimizedDoubleBuffer|ControlStyles.ResizeRedraw,true);
            AccessibleName="上传进度";timer.Tick+=(s,e)=>Step();}
        internal void Set(bool active,double? progress=null)
        {
            if(!active&&completed)return;
            if(active)completed=false;
            bool nextIndeterminate=active&&!progress.HasValue;
            double next=active?(progress??0):0;
            if(working==active&&indeterminate==nextIndeterminate&&Math.Abs(next-target)<0.0001)return;
            if(next<target||!active||nextIndeterminate||indeterminate)value=0;
            indeterminate=nextIndeterminate;working=active;from=value;target=next;began=clock.ElapsedMilliseconds;
            AccessibleDescription=progress.HasValue?(Math.Round(progress.Value*100)+"%"):active?"等待实时进度":"待命";
            if(!MiniMotion.Allowed){value=target;timer.Stop();}else if(active)timer.Start();else timer.Stop();
            Invalidate();
        }
        internal bool IsComplete{get{return completed;}}
        internal void Confirmed()
        {
            completed=true;working=false;indeterminate=false;value=1;target=1;began=clock.ElapsedMilliseconds;
            AccessibleDescription="上传与签名已完成";
            if(MiniMotion.Allowed)timer.Start();Invalidate();
        }
        void Step()
        {
            double t=MiniMotion.Ease((clock.ElapsedMilliseconds-began)/(completed?280d:145d));
            if(completed){Invalidate();if(t>=1)timer.Stop();return;}
            value=from+(target-from)*t;Invalidate();if(!indeterminate&&t>=1)timer.Stop();
        }
        protected override void OnPaint(PaintEventArgs e)
        {
            var g=e.Graphics;var size=ClientSize;g.Clear(Parent.BackColor);g.SmoothingMode=SmoothingMode.AntiAlias;
            if(size.Width<2||size.Height<2)return;
            var area=new RectangleF(0,0,size.Width-1,size.Height-1);
            MiniColors.Frame(g,area,5*DeviceDpi/96f,MiniColors.Line);
            if(working&&indeterminate)
            {
                float length=area.Width*.20f;
                float x=MiniMotion.Allowed?(float)((Math.Sin(clock.ElapsedMilliseconds*Math.PI/760-Math.PI/2)+1)/2*(area.Width-length)):0;
                MiniColors.Frame(g,new RectangleF(x,0,length,area.Height),area.Height/2,MiniColors.Green);
            }
            if(completed)MiniColors.Frame(g,area,area.Height/2,MiniColors.Blend(MiniColors.Green,Color.FromArgb(108,196,150),MiniMotion.Allowed?MiniMotion.Ease((clock.ElapsedMilliseconds-began)/280d):1));
            if(working&&!indeterminate&&value>0)
                MiniColors.Frame(g,new RectangleF(0,0,area.Width*(float)Math.Min(target,value),area.Height),area.Height/2,MiniColors.Green);
        }
        protected override void Dispose(bool disposing){if(disposing)timer.Dispose();base.Dispose(disposing);}
    }
}

