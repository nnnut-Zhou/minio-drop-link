using System.Drawing;
using System.Drawing.Drawing2D;
namespace MinioDropLink
{
    public static class BrandArt
    {
        public static void Draw(Graphics g,RectangleF area)
        {
            var state=g.Save();
            try
            {
                g.TranslateTransform(area.Left,area.Top);g.ScaleTransform(area.Width/32f,area.Height/32f);
                g.SmoothingMode=SmoothingMode.AntiAlias;
                using(var shape=new GraphicsPath())
                using(var brush=new SolidBrush(Color.FromArgb(9,106,75)))
                using(var ink=new Pen(Color.White,1.65f))
                {
                    shape.AddArc(.5f,.5f,17,17,180,90);shape.AddArc(14.5f,.5f,17,17,270,90);
                    shape.AddArc(14.5f,14.5f,17,17,0,90);shape.AddArc(.5f,14.5f,17,17,90,90);shape.CloseFigure();
                    g.FillPath(brush,shape);ink.StartCap=ink.EndCap=LineCap.Round;ink.LineJoin=LineJoin.Round;
                    g.DrawLines(ink,new[]{new PointF(10,18),new PointF(10,22),new PointF(22,22),new PointF(22,18)});
                    g.DrawLine(ink,16,18,16,10);g.DrawLines(ink,new[]{new PointF(12.8f,13.2f),new PointF(16,10),new PointF(19.2f,13.2f)});
                }
            }
            finally{g.Restore(state);}
        }
    }
}
