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
        internal static readonly Color Paper=Color.FromArgb(245,248,246), Card=Color.White, Ink=Color.FromArgb(17,42,35),
            Muted=Color.FromArgb(75,98,90), Line=Color.FromArgb(219,231,225), Mint=Color.FromArgb(230,246,237),
            Green=Color.FromArgb(9,106,75), Deep=Color.FromArgb(3,74,52), Warn=Color.FromArgb(163,69,25);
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
            else {g.DrawLines(p,new[]{new Point(5,14),new Point(5,19),new Point(19,19),new Point(19,14)});
                g.DrawLine(p,12,14,12,5);g.DrawLines(p,new[]{new Point(8,9),new Point(12,5),new Point(16,9)});}
            }
            g.Restore(s);
        }
    }

    internal static class MiniBrand
    {
        [DllImport("user32.dll")] static extern bool DestroyIcon(IntPtr icon);
        internal static Icon TrayIcon()
        {
            try
            {
                using(var bitmap=new Bitmap(32,32))
                using(var g=Graphics.FromImage(bitmap))
                {
                    g.SmoothingMode=SmoothingMode.AntiAlias;
                    MiniColors.Frame(g,new RectangleF(1,1,30,30),9,MiniColors.Green);
                    MiniColors.Icon(g,6,6,20,"upload",Color.White);
                    IntPtr pointer=bitmap.GetHicon();
                    try{return (Icon)Icon.FromHandle(pointer).Clone();}
                    finally{DestroyIcon(pointer);}
                }
            }
            catch{return (Icon)SystemIcons.Application.Clone();}
        }
    }

    internal sealed class MiniMenuPalette:ProfessionalColorTable
    {
        public override Color MenuBorder {get{return MiniColors.Line;}}
        public override Color MenuItemBorder {get{return MiniColors.Line;}}
        public override Color MenuItemSelected {get{return MiniColors.Mint;}}
        public override Color ToolStripDropDownBackground {get{return MiniColors.Card;}}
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
        internal bool Field;
        internal MiniSurface(){SetStyle(ControlStyles.UserPaint|ControlStyles.OptimizedDoubleBuffer|ControlStyles.ResizeRedraw,true);BackColor=MiniColors.Card;}
        protected override void OnPaintBackground(PaintEventArgs e)
        {
            var g=e.Graphics;g.Clear(Parent==null?MiniColors.Paper:Parent.BackColor);
            if(Width<3||Height<3)return;
            g.SmoothingMode=SmoothingMode.AntiAlias;
            MiniColors.Frame(g,new RectangleF(1,1,Width-3,Height-3),Radius*MiniColors.Scale(g),BackColor,Field&&ContainsFocus?MiniColors.Green:MiniColors.Line);
        }
    }

    internal sealed class MiniButton : Button
    {
        internal bool Primary,Dashed,Hot;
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
            var g=e.Graphics;var r=ClientRectangle;float s=MiniColors.Scale(g);g.SmoothingMode=SmoothingMode.AntiAlias;
            g.Clear(Parent==null?MiniColors.Paper:Parent.BackColor);
            if(r.Width<4||r.Height<4)return;
            Color fill=Primary?MiniColors.Blend(MiniColors.Green,MiniColors.Deep,glow):MiniColors.Blend(Dashed?MiniColors.Mint:MiniColors.Card,Color.FromArgb(209,239,224),glow);
            if(!Enabled)fill=MiniColors.Paper;
            else if(down)fill=MiniColors.Blend(fill,MiniColors.Deep,0.14);
            Color text=Enabled?(Primary?Color.White:MiniColors.Ink):MiniColors.Muted;
            var box=new RectangleF(1,1,r.Width-3,r.Height-3);
            MiniColors.Frame(g,box,(Dashed?MiniColors.CardRadius:MiniColors.Radius)*s,fill,Primary&&Enabled?(Color?)null:MiniColors.Line);
            if(Dashed)
            {
                using(var path=MiniColors.Shape(box,MiniColors.CardRadius*s))
                using(var pen=new Pen(MiniColors.Blend(Color.FromArgb(177,218,198),MiniColors.Green,glow),1.1f*s))
                {pen.DashStyle=DashStyle.Dash;g.DrawPath(pen,path);}
                int center=r.Width/2, icon=(int)(25*s);
                int top=Math.Max(0,(r.Height-(int)(102*s))/2);
                MiniColors.Frame(g,new RectangleF(center-19*s,top+12*s,38*s,38*s),12*s,Color.White);
                MiniColors.Icon(g,center-icon/2,top+(int)(18*s),icon,"upload",MiniColors.Green);
                using(var title=MiniColors.Font(MiniColors.Hero,FontStyle.Bold))
                using(var hint=MiniColors.Font(MiniColors.Caption))
                {
                    TextRenderer.DrawText(g,Text,title,new Rectangle(4,top+(int)(55*s),r.Width-8,(int)(25*s)),text,TextFormatFlags.HorizontalCenter|TextFormatFlags.VerticalCenter|TextFormatFlags.EndEllipsis);
                    TextRenderer.DrawText(g,Subtitle,hint,new Rectangle(4,top+(int)(82*s),r.Width-8,(int)(18*s)),MiniColors.Muted,TextFormatFlags.HorizontalCenter|TextFormatFlags.VerticalCenter|TextFormatFlags.EndEllipsis);
                }
            }
            else if(Glyph!=null)MiniColors.Icon(g,(r.Width-(int)(18*s))/2,(r.Height-(int)(18*s))/2,18*s,Glyph,text);
            else TextRenderer.DrawText(g,Text,Font,r,text,TextFormatFlags.HorizontalCenter|TextFormatFlags.VerticalCenter|TextFormatFlags.EndEllipsis);
            if(Focused&&ShowFocusCues){var inner=Rectangle.Inflate(r,-(int)(5*s),-(int)(5*s));ControlPaint.DrawFocusRectangle(g,inner,text,fill);}
        }
        protected override void Dispose(bool disposing){if(disposing)timer.Dispose();base.Dispose(disposing);}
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
            MiniColors.Frame(g,area,5*MiniColors.Scale(g),MiniColors.Line);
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

