using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Threading;
using MinioDropLink;

internal static class Smoke
{
    sealed class ProgressLog : IProgress<McProgress>
    {
        public readonly List<McProgress> Items=new List<McProgress>();
        public void Report(McProgress value){Items.Add(value);}
    }
    static void Check(bool condition,string label){if(!condition)throw new Exception(label);}
    static void ExpectFailure(Action action)
    {
        try{action();throw new Exception("expected a safe mc failure");}catch(McFailure){}
    }
    static void ExpectCancel(Action action)
    {
        try{action();throw new Exception("expected cancellation");}catch(OperationCanceledException){}
    }
    static string NewFixture(string path,int bytes)
    {
        using(FileStream f=File.Create(path)){f.SetLength(bytes);}return path;
    }

    [STAThread]
    static int Main(string[] args)
    {
        if(args.Length==3&&args[0]=="--installed-startup")
        {
            WindowsStartup.SetEnabled(args[2],args[1]=="on");
            Check(WindowsStartup.IsEnabled(args[2])==(args[1]=="on"),"unexpected installed startup state");return 0;
        }
        if(args.Length==1&&args[0]=="--seed-installer-preferences")
        {
            Check(Environment.GetEnvironmentVariable("GITHUB_ACTIONS")=="true","requires a disposable CI account");
            StoragePaths.TestRoot=Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),"MinioDropLink");
            var preferences=TemplateStore.Load();preferences.Theme=ThemePreference.Dark;
            preferences.SaveNamed("测试模板",new Profile("https://local.example.invalid","https://signed.example.invalid","synthetic-key","synthetic-secret","sample-bucket",null));
            TemplateStore.Save(preferences);return 0;
        }
        if(args.Length==3&&args[0]=="--worker")
        {
            if(!WorkerIsolation.Install())return 70;
            using(var child=Process.Start(new ProcessStartInfo(args[1],"--linger"){UseShellExecute=false,CreateNoWindow=true}))
            {
                File.WriteAllText(args[2],child.Id.ToString());child.WaitForExit();return 71;
            }
        }
        string temp=Path.Combine(Path.GetTempPath(),"mdl-recovery-qa-"+Guid.NewGuid().ToString("N"));
        try
        {
            StoragePaths.TestRoot=Path.Combine(temp,"protected-state");
            StoragePaths.Sweep();
            if(args.Length==2&&args[0]=="--visual"){VisualMini(temp,args[1]);return 0;}
            if(args.Length==3&&args[0]=="--real")return RealClient(temp,args[1],args[2]);
            FakeClient(temp,args[0]);
            return 0;
        }
        finally{if(Directory.Exists(temp))Directory.Delete(temp,true);}
    }

    static void FakeClient(string temp,string exe)
    {
        string trace=Path.Combine(temp,"trace.txt");
        string objectMark=Path.Combine(temp,"object.txt");
        Environment.SetEnvironmentVariable("MDL_TEST_TRACE",trace);
        Environment.SetEnvironmentVariable("MDL_TEST_OBJECT",objectMark);
        var original=new Profile("http://internal.test:9000","https://public.test","test-access","fake@+%_secret","test-bucket","现场 资料");
        var other=new Profile("https://other-lan.test","https://other-public.test","second-access","second-secret","other-bucket","另一个");
        SettingsStore.Save(original);
        var templates=TemplateStore.Load();
        Check(templates.SelectedTemplate=="默认"&&templates.Find("默认").Profile.Secret==original.Secret,"v0.1 settings migration");
        templates.SaveNamed("另一个模板",other);
        TemplateStore.Save(templates);
        templates=TemplateStore.Load();
        Check(templates.SelectedTemplate=="另一个模板"&&templates.Templates.Count==2,"named template persistence");
        Check(templates.Find("默认").Profile.Access==original.Access&&templates.Find("另一个模板").Profile.Access==other.Access,"independent profiles");
        var ciphertext=File.ReadAllBytes(Path.Combine(StoragePaths.Root,"templates.dat"));
        var raw=System.Text.Encoding.UTF8.GetString(ciphertext);
        Check(!raw.Contains(original.Secret)&&!raw.Contains(other.Secret),"plaintext credentials on disk");

        System.Windows.Forms.Application.EnableVisualStyles();
        int prompts=0;
        using(var a=new MainWindow(true,()=>{prompts++;return null;}))
        {
            a.Show();System.Windows.Forms.Application.DoEvents();
            a.Close();System.Windows.Forms.Application.DoEvents();
            Check(a.Visible&&prompts==1&&TemplateStore.Load().CloseBehavior==ClosePreference.Ask,"dismissed first close did not stay");
            Check(a.TaskCount==0,"new GUI did not start clean");
            a.EnterBackground();System.Windows.Forms.Application.DoEvents();
            Check(!a.Visible&&a.TrayIsVisible,"explicit tray hide failed");
            Check(!a.CanAutoCopy,"background upload or sign retry must not overwrite the clipboard");
            a.ShowFromTray();System.Windows.Forms.Application.DoEvents();
            Check(a.Visible&&!a.TrayIsVisible,"tray restore failed");
            a.ExitFromTray();Check(a.IsDisposed,"explicit tray Exit wasn't a real exit");
        }
        using(var startup=new MainWindow(true,()=>ClosePreference.Exit))
        {
            startup.PrepareQuietStartup();startup.Show();System.Windows.Forms.Application.DoEvents();
            Check(!startup.Visible&&startup.TrayIsVisible&&startup.TaskCount==0,"login startup must stay in tray and not recreate a queue");
            startup.ExitFromTray();
        }
        using(var b=new MainWindow(true,()=>{prompts++;return ClosePreference.Background;}))
        {
            b.Show();b.Close();System.Windows.Forms.Application.DoEvents();
            Check(!b.Visible&&b.TrayIsVisible&&prompts==2&&TemplateStore.Load().CloseBehavior==ClosePreference.Background,
                "first background close preference wasn't remembered");
            b.ShowFromTray();b.Close();
            Check(!b.Visible&&b.TrayIsVisible&&prompts==2,"remembered close should not ask again");
            b.ExitFromTray();Check(b.IsDisposed,"tray Exit followed the background preference");
        }
        templates=TemplateStore.Load();
        templates.CloseBehavior=ClosePreference.Exit;TemplateStore.Save(templates); // Equivalent to changing the global setting.
        using(var reopened=new MainWindow(true,()=>{prompts++;return ClosePreference.Background;}))
        {
            Check(reopened.TaskCount==0,"a restarted GUI should have no tasks");
            reopened.Show();reopened.Close();Check(reopened.IsDisposed&&prompts==2,"settings Exit did not really exit");
        }

        SynchronizationContext.SetSynchronizationContext(null);
        var j=UploadJob.New(NewFixture(Path.Combine(temp,"中文 空格 # 试验.bin"),1048576),original,"默认");
        Check(j.ObjectKey!=UploadJob.New(j.FilePath,original,"默认").ObjectKey,"unique key");
        var runner=new McRunner(exe);
        var frames=new ProgressLog();
        Environment.SetEnvironmentVariable("MDL_FAIL_UPLOAD","1");
        ExpectFailure(()=>runner.Upload(j.FilePath,original,j.ObjectKey,frames,CancellationToken.None).GetAwaiter().GetResult());
        Environment.SetEnvironmentVariable("MDL_FAIL_UPLOAD",null);
        Check(!File.Exists(objectMark),"mock upload failure recorded a success");
        Check(frames.Items.Any(x=>x.Percent==25&&x.Speed=="2.00 MiB/s"&&x.Eta=="1s"),"CR-delimited progress transport");
        Check(frames.Items.Any(x=>x.Percent==100&&x.Eta==""),"terminal progress frame absent");
        Check(McProgress.Parse("error: some host, some key")==null,"non-numeric diagnostic parsed");
        McProgress counted=McProgress.Parse("fixture : 512.00 KiB / 2.00 MiB 4.40 MiB/s");
        Check(counted!=null&&counted.Approximate&&counted.Percent==25&&counted.Speed=="4.40 MiB/s"&&counted.Eta=="","optional native percent/ETA");
        runner.Upload(j.FilePath,original,j.ObjectKey,null,CancellationToken.None).GetAwaiter().GetResult();
        Environment.SetEnvironmentVariable("MDL_WRONG_URL","1");
        ExpectFailure(()=>runner.Sign(j.Snapshot,j.ObjectKey,CancellationToken.None).GetAwaiter().GetResult());
        Environment.SetEnvironmentVariable("MDL_WRONG_URL",null);
        string signed=runner.Sign(j.Snapshot,j.ObjectKey,CancellationToken.None).GetAwaiter().GetResult();
        Check(SignedLink.Valid(signed,original,j.ObjectKey),"signed outcome mismatch");
        var rows=File.ReadAllLines(trace);
        Check(rows.Count(x=>x=="sign|dlout/test-bucket/"+j.ObjectKey)==2&&
              rows.Count(x=>x.StartsWith("cp|"))==2&&rows.All(x=>!x.Contains("other-bucket"))&&
              rows[0].Contains("中文 空格 # 试验.bin"),"sign-only retry used wrong routing");
        Check(!File.Exists(Path.Combine(StoragePaths.Root,"workspace-v2.dat")),"an upload queue was persisted");
        using(var c=new CancellationTokenSource())
        {
            Environment.SetEnvironmentVariable("MDL_WAIT","1");c.CancelAfter(1300);
            ExpectCancel(()=>runner.Upload(j.FilePath,original,j.ObjectKey,null,c.Token).GetAwaiter().GetResult());
            Environment.SetEnvironmentVariable("MDL_WAIT",null);
        }
        Check(Directory.GetDirectories(StoragePaths.Sessions).Length==0,"mc temporary sessions were not cleaned");

        string marker=Path.Combine(temp,"pid.txt");
        string self=typeof(Smoke).Assembly.Location;
        using(var worker=Process.Start(new ProcessStartInfo(self,"--worker "+McRunner.Quote(exe)+" "+McRunner.Quote(marker))
            {UseShellExecute=false,CreateNoWindow=true}))
        {
            for(int i=0;i<80&&(!File.Exists(marker)||new FileInfo(marker).Length==0)&&!worker.HasExited;i++)Thread.Sleep(100);
            Check(!worker.HasExited&&File.Exists(marker),"Windows job child wasn't started");
            using(var child=Process.GetProcessById(Int32.Parse(File.ReadAllText(marker))))
            {
                worker.Kill();Check(worker.WaitForExit(5000)&&child.WaitForExit(5000),"orphan mc remained after abrupt GUI death");
            }
        }
        Console.WriteLine("PASS: DPAPI named templates/migration, WinForms hide/show, first-close dismissal and remembered choice, true tray exit, empty jobs on reopen, numeric mc progress, failed upload, sign-only retry, cancellation and Windows child cleanup.");
    }

    static void VisualMini(string temp,string output)
    {
        System.Windows.Forms.Application.EnableVisualStyles();
        System.Windows.Forms.Application.SetCompatibleTextRenderingDefault(false);
        bool systemDark=false;
        MainWindow.TestSystemDark=()=>systemDark;
        Directory.CreateDirectory(output);
        using(var first=new MainWindow(true,()=>ClosePreference.Exit))
        {
            first.Show();PumpMini();
            Check(!first.TestDark&&TemplateStore.Load().Theme==ThemePreference.System,"legacy theme must follow the system");
            Check(first.TestSetupOnly&&!first.TestQueueVisible,"first launch was not clear or compact");
            CaptureMini(first,Path.Combine(output,"13-mini-first-run.png"));
            first.TestOpenUpload();PumpMini();Check(first.TestSettingsVisible,"first upload did not lead to settings");
            systemDark=true;first.TestThemeBroadcast();PumpMini();Check(first.TestDark,"system appearance notification did not switch the palette");
            CaptureMini(first,Path.Combine(output,"15-dark-follow-settings.png"));
            first.TestTheme(ThemePreference.Light);PumpMini();Check(!first.TestDark,"explicit light must override dark OS mode");
            first.TestTheme(ThemePreference.System);systemDark=false;first.TestThemeBroadcast();PumpMini();Check(!first.TestDark,"system light notification did not switch back");
        }
        var book=TemplateStore.Load();
        book.SaveNamed("示例模板",new Profile("https://lan.example.invalid","https://downloads.example.invalid","example-key","not-a-real-secret","field-media","surveys/2026"));
        TemplateStore.Save(book);
        Directory.CreateDirectory(output);
        using(var window=new MainWindow(true,()=>ClosePreference.Exit))
        {
            window.Show();PumpMini();
            Check(window.ClientSize.Width<=550&&window.Height<=240,"idle window should have no reserved queue or progress area");
            Check(window.TestIconOnly&&!window.TestQueueVisible&&!window.TestLiveVisible,"idle view contains visible upload text, list, or progress");
            Check(window.TestDestination.Contains("field-media/surveys/2026"),"hidden settings do not identify destination");
            Check(window.TestAlignedMain(),"main cards/actions lost their shared grid");
            Console.WriteLine(window.TestLayoutDescription);
            CaptureMini(window,Path.Combine(output,"01-mini-home.png"));
            MiniMotion.TestAnimate=false;window.TestCloseHover(true);PumpMini();
            CaptureMini(window,Path.Combine(output,"26-close-red-hover.png"));
            window.TestCloseHover(false);MiniMotion.TestAnimate=null;
            window.TestDropHighlight(true);PumpMini();
            CaptureMini(window,Path.Combine(output,"07-mini-drag-hover.png"));
            window.TestDropHighlight(false);PumpMini();
            MiniMotion.TestAnimate=true;
            var motion=new List<double>();var timing=Stopwatch.StartNew();
            window.TestSlideFrame=position=>motion.Add(position);
            window.TestToggleSettings(true);
            while(!window.TestSettingsVisible&&timing.ElapsedMilliseconds<2500)
            {
                System.Windows.Forms.Application.DoEvents();Thread.Sleep(3);
            }
            long milliseconds=timing.ElapsedMilliseconds;
            window.TestSlideFrame=null;
            Check(motion.Count(x=>x>0&&x<1)>=3,"insufficient genuine timer frames during the uninstrumented paint");
            Check(motion.Zip(motion.Skip(1),(left,right)=>right>=left).All(x=>x),"settings slide reversed unexpectedly");
            Check(milliseconds>=150&&milliseconds<1000,"settings took an unexpected time");
            Console.WriteLine("PASS: "+motion.Count+" native settings animation ticks, "+milliseconds+" ms (without screenshot interference).");
            Check(window.TestSettingsVisible,"settings panel did not fully open");
            Check(window.TestAlignedDrawer(),"settings inputs/actions lost their shared grid");
            Check(window.TestFieldInset,"native edit is not centered or overruns its frame");
            window.TestFocusEdit();PumpMini();
            string caret=window.TestCaretEvidence();
            Console.WriteLine(caret);
            Check(!caret.StartsWith("FAIL:"),"native caret did not fit its input row");
            CaptureMini(window,Path.Combine(output,"27-settings-caret.png"));
            CaptureMini(window,Path.Combine(output,"02-mini-settings.png"));
            MiniMotion.TestAnimate=false;
            window.TestToggleSettings(false);
            Check(!window.TestSettingsVisible,"reduced motion must close without a transition");
            MiniMotion.TestAnimate=null;PumpMini();
            Check(!window.TestSettingsVisible,"settings panel did not close");
            var fixture=NewFixture(Path.Combine(temp,"样例航拍.mp4"),10*1024*1024);
            var longName=NewFixture(Path.Combine(temp,"城南调查区 住宅周边正射影像 地块北侧 低空航拍拼接与校对 第二批成果_2026_12_18.zip"),16384);
            var next=NewFixture(Path.Combine(temp,"补充拍摄点位清单.csv"),32768);
            window.PreviewUpload(fixture,longName,next);PumpMini();
            Check(window.Height<400,"batch window reserved blank space");
            Check(window.TaskCount==3&&window.TestQueueVisible&&window.TestLiveVisible,"preview queue lacks live upload rows");
            Check(window.TestThreeCompleteRows,"three preview rows should fit without clipping");
            CaptureMini(window,Path.Combine(output,"03-mini-upload.png"));
            window.PreviewSuccess();PumpMini();
            Check(window.TestRowCopy&&!window.TestLiveVisible,"copy must appear only on the completed row; hide transfer meter");
            CaptureMini(window,Path.Combine(output,"04-mini-complete.png"));
            window.PreviewToast();PumpMini();Check(window.TestToast,"copy feedback must float without a permanent label");
            CaptureMini(window,Path.Combine(output,"12-mini-copy-toast.png"),window.PreviewToastWindow);
            PumpMini();PumpMini();PumpMini();PumpMini();Check(!window.TestToast,"copy toast did not fade away");
            window.PreviewProblem();PumpMini();
            Check(window.TestRowRetry&&!window.TestRowCopy&&!window.TestLiveVisible,"a signing failure should only offer sign retry");
            CaptureMini(window,Path.Combine(output,"05-mini-error.png"));
            var closeImage=Path.Combine(output,"06-mini-close.png");
            window.PreviewCloseDialog(dialog=>CaptureMini(dialog,closeImage));
            Check(File.Exists(closeImage),"native first-close dialog was not captured");
            VerifyTrayMenu(window,output,"light",100);
        }
        foreach(float scale in new[]{1.25f,1.5f,2f})
        {
            using(var scaled=new MainWindow(true,()=>ClosePreference.Exit))
            {
                scaled.TestVirtualDpi=(int)(96*scale);scaled.Scale(new System.Drawing.SizeF(scale,scale));scaled.Show();PumpMini();
                Console.WriteLine("Simulated scale "+scale+": "+scaled.TestLayoutDescription);
                Check(scaled.TestAlignedMain(),"main grid did not survive "+scale+"x simulated layout scale");
                CaptureMini(scaled,Path.Combine(output,scale<1.4f?"10-mini-125-home.png":scale<1.7f?"11-mini-150-home.png":"29-mini-200-home.png"));
                MiniMotion.TestAnimate=false;scaled.TestToggleSettings(true);PumpMini();
                Check(scaled.TestAlignedDrawer(),"settings grid did not survive "+scale+"x simulated layout scale");
                CaptureMini(scaled,Path.Combine(output,scale<1.4f?"08-mini-125-layout.png":scale<1.7f?"09-mini-150-layout.png":"30-mini-200-settings.png"));
                if(scale==2f)Check(scaled.TestFieldInset,"native edit overruns its field at simulated 200%");
                MiniMotion.TestAnimate=null;
            }
        }
        var leftMonitor=new System.Drawing.Rectangle(-1200,60,780,360);
        var clamped=MainWindow.FitInWorkArea(new System.Drawing.Rectangle(-600,300,60,100),leftMonitor,new System.Drawing.Size(896,1104));
        Check(leftMonitor.Contains(clamped)&&clamped.Height==leftMonitor.Height&&clamped.Width==leftMonitor.Width,"negative-origin monitor work-area clamp failed");
        using(var small=new MainWindow(true,()=>ClosePreference.Exit))
        {
            small.TestWorkArea=new System.Drawing.Rectangle(30,40,772,370);
            small.Show();PumpMini();MiniMotion.TestAnimate=false;small.TestToggleSettings(true);PumpMini();
            Check(small.TestWorkArea.Value.Contains(small.Bounds),"settings crossed the constrained work area");
            CaptureMini(small,Path.Combine(output,"24-small-work-area.png"));
            Check(small.TestScrollSave(),"settings Save not reachable in constrained window");
            CaptureMini(small,Path.Combine(output,"25-small-work-area-save.png"));
            MiniMotion.TestAnimate=null;
        }
        VerifyResponsiveQueue(temp,output);
        VerifyDark(temp,output);
        VerifyUnifiedPickers(output);
        foreach(var theme in new[]{ThemePreference.Light,ThemePreference.Dark})
        foreach(int scale in new[]{125,150})
        using(var trayWindow=new MainWindow(true,()=>ClosePreference.Exit))
        {
            trayWindow.Show();trayWindow.TestTheme(theme);PumpMini();
            VerifyTrayMenu(trayWindow,output,theme==ThemePreference.Dark?"dark":"light",scale);
        }
        using(var trayWindow=new MainWindow(true,()=>ClosePreference.Background))
        {
            trayWindow.Show();PumpMini();trayWindow.TestShowTrayContext();PumpMini();
            trayWindow.TestTrayContext.TestKey(System.Windows.Forms.Keys.Down);
            Check(trayWindow.TestTrayContext.Items[0].Selected,"Down did not select the native Exit row");
            trayWindow.TestTrayContext.TestKey(System.Windows.Forms.Keys.Enter);PumpMini();
            Check(trayWindow.IsDisposed,"Enter on the tray menu did not really exit");
            Console.WriteLine("PASS: native tray menu Down, Escape and Enter navigation.");
        }
        MainWindow.TestSystemDark=null;
        Console.WriteLine("PASS: aligned peer controls and surfaces, long filenames and multi-row queue, retry/close dialog, 125%, 150% and 200% simulated layout scale.");
        Console.WriteLine("PASS: compact real WinForms layout, target summary, settings drawer open/close and rendered upload/success states (synthetic job).");
    }

    static void VerifyUnifiedPickers(string output)
    {
        var anchorAtEdge=new System.Drawing.Rectangle(-350,320,142,31);
        var screen=new System.Drawing.Rectangle(-700,40,400,310);
        var atEdge=MiniPickerPopup.PlacePopup(anchorAtEdge,new System.Drawing.Size(142,108),screen,4);
        Check(atEdge.X==-442&&atEdge.Y==208,"picker must open above and clamp left on negative-origin monitors");
        foreach(var theme in new[]{ThemePreference.Light,ThemePreference.Dark})
        foreach(int percent in new[]{100,150})
        using(var window=new MainWindow(true,()=>ClosePreference.Exit))
        {
            window.TestVirtualDpi=96*percent/100;
            if(percent!=100)window.Scale(new System.Drawing.SizeF(1.5f,1.5f));
            window.Show();window.TestTheme(theme);PumpMini();
            Check(!window.Region.IsVisible(0,0)&&window.Region.IsVisible(window.ClientSize.Width/2,3),"normal window not clipped to rounded perimeter");
            string prefix=(theme==ThemePreference.Dark?"dark":"light")+"-"+percent;
            SavePicker(window,3,output,prefix+"-target");
            MiniMotion.TestAnimate=false;window.TestToggleSettings(true);PumpMini();
            Check(!window.Region.IsVisible(0,0)&&window.Region.IsVisible(window.ClientSize.Width/2,3),"settings window lost rounded perimeter");
            for(int index=0;index<3;index++)SavePicker(window,index,output,prefix+"-setting-"+index);
            MiniMotion.TestAnimate=null;
        }
        Console.WriteLine("PASS: round window and four cohesive native lists, Light/Dark, 100% and simulated 150%, keyboard Escape and negative-origin popup clamping.");
    }

    static void SavePicker(MainWindow window,int index,string output,string name)
    {
        var popup=window.TestPicker(index);PumpMini();
        Check(popup!=null&&popup.Visible&&popup.Items.Count>=2,"expected a visible common picker: "+name);
        Check(popup.Region!=null&&!popup.Region.IsVisible(0,0),"picker lost rounded perimeter "+name);
        var anchor=window.TestPickerAnchor(index);
        var actual=popup.RectangleToScreen(popup.ClientRectangle);
        var work=System.Windows.Forms.Screen.FromRectangle(anchor).WorkingArea;
        Check(work.Contains(actual),"picker left the working area "+name+": "+actual);
        Check(Math.Abs(actual.Width-anchor.Width)<=2,"picker surface width doesn't match the field "+name+": "+actual.Width+" vs "+anchor.Width);
        popup.TestKey(System.Windows.Forms.Keys.Down);PumpMini();
        Check(popup.Items.Cast<System.Windows.Forms.ToolStripItem>().Any(x=>x.Selected),"native picker must navigate with Down");
        CaptureExpandedPicker(window,popup,Path.Combine(output,"surface-"+name+".png"));
        popup.TestKey(System.Windows.Forms.Keys.Escape);PumpMini();
        Check(!popup.Visible&&!window.IsDisposed,"Escape should close the picker only");
    }

    static void CaptureExpandedPicker(MainWindow window,MiniPickerPopup popup,string path)
    {
        var a=window.RectangleToScreen(window.ClientRectangle);
        var b=popup.RectangleToScreen(popup.ClientRectangle);
        var bounds=System.Drawing.Rectangle.Inflate(System.Drawing.Rectangle.Union(a,b),12,12);
        using(var composite=new System.Drawing.Bitmap(bounds.Width,bounds.Height))
        using(var g=System.Drawing.Graphics.FromImage(composite))
        {
            g.Clear(MiniColors.IsDark?System.Drawing.Color.FromArgb(52,66,80):System.Drawing.Color.FromArgb(205,218,224));
            foreach(System.Windows.Forms.Control c in new System.Windows.Forms.Control[]{window,popup})
            {
                var r=c.RectangleToScreen(c.ClientRectangle);
                var origin=new System.Drawing.Point(r.Left-bounds.Left,r.Top-bounds.Top);
                using(var layer=new System.Drawing.Bitmap(r.Width,r.Height))
                using(var clip=c.Region.Clone())
                {
                    c.DrawToBitmap(layer,new System.Drawing.Rectangle(0,0,r.Width,r.Height));
                    clip.Translate(origin.X,origin.Y);g.SetClip(clip,System.Drawing.Drawing2D.CombineMode.Replace);g.DrawImageUnscaled(layer,origin);
                }
            }
            composite.Save(path,System.Drawing.Imaging.ImageFormat.Png);
        }
    }

    static void VerifyResponsiveQueue(string temp,string output)
    {
        var sample=NewFixture(Path.Combine(temp,"队列按钮缩放验证.bin"),16384);
        using(var window=new MainWindow(true,()=>ClosePreference.Exit))
        {
            window.Show();PumpMini();
            window.PreviewUpload(sample);PumpMini();
            Check(window.TestQueueActionGeometry(false),"active row must not expose a copy/retry hit target");
            window.PreviewSuccess();PumpMini();
            foreach(int dpi in new[]{96,120,144,192,96})
            {
                window.TestPreviewDpi(dpi);PumpMini();
                Check(window.TestQueueActionGeometry(true),"copy icon hit area drifted after layout scale "+dpi);
            }
            window.PreviewProblem();PumpMini();
            Check(window.TestQueueActionGeometry(true)&&window.TestRowRetry,"retry must use the same hit target");
        }
        Console.WriteLine("PASS: existing queue keeps native row heights and exact copy/retry hit areas during simulated 100/125/150/200/100% layout changes.");
    }

    static void VerifyDark(string temp,string output)
    {
        using(var window=new MainWindow(true,()=>ClosePreference.Exit))
        {
            window.Show();PumpMini();MiniMotion.TestAnimate=false;window.TestToggleSettings(true);PumpMini();
            Check(window.TestThemeMenu(ThemePreference.Dark),"dark theme menu selection failed");
            window.TestToggleSettings(false);MiniMotion.TestAnimate=null;PumpMini();
            Check(window.TestDark&&TemplateStore.Load().Theme==ThemePreference.Dark,"explicit dark was not persisted");
            CaptureMini(window,Path.Combine(output,"16-dark-home.png"));
            MiniMotion.TestAnimate=false;window.TestToggleSettings(true);PumpMini();
            Check(window.TestAlignedDrawer(),"dark theme disrupted settings");
            CaptureMini(window,Path.Combine(output,"17-dark-settings.png"));
            window.TestToggleSettings(false);PumpMini();
            MiniMotion.TestAnimate=null;
            var sample=NewFixture(Path.Combine(temp,"深色预览 样例航拍.mp4"),10*1024*1024);
            var next=NewFixture(Path.Combine(temp,"待处理的长文件名 历年样例拼接与校对.zip"),131072);
            window.PreviewUpload(sample,next);PumpMini();
            Check(window.TestLiveVisible&&window.TestAlignedMain(),"dark upload panel not visible");
            CaptureMini(window,Path.Combine(output,"18-dark-upload.png"));
            window.PreviewSuccess();window.PreviewToast();PumpMini();
            Check(window.TestToast&&window.TestRowCopy,"dark clipboard confirmation not visible");
            CaptureMini(window,Path.Combine(output,"19-dark-copy.png"),window.PreviewToastWindow);
            window.PreviewProblem();PumpMini();
            Check(window.TestRowRetry,"dark error does not expose signing-only retry");
            CaptureMini(window,Path.Combine(output,"20-dark-error.png"));
            var dialogPath=Path.Combine(output,"21-dark-close.png");
            window.PreviewCloseDialog(dialog=>CaptureMini(dialog,dialogPath));
            Check(File.Exists(dialogPath),"dark confirmation dialog was not rendered");
            VerifyTrayMenu(window,output,"dark",100);
        }
        using(var reopened=new MainWindow(true,()=>ClosePreference.Exit))
        {
            reopened.TestVirtualDpi=144;reopened.Scale(new System.Drawing.SizeF(1.5f,1.5f));reopened.Show();PumpMini();
            Check(reopened.TestDark&&reopened.TestAlignedMain(),"persisted dark or simulated 150% scaling failed");
            CaptureMini(reopened,Path.Combine(output,"22-dark-150-home.png"));
            MiniMotion.TestAnimate=false;reopened.TestToggleSettings(true);PumpMini();
            Check(reopened.TestAlignedDrawer(),"dark 150% settings layout failed");
            CaptureMini(reopened,Path.Combine(output,"23-dark-150-settings.png"));
            MiniMotion.TestAnimate=null;
            reopened.TestTheme(ThemePreference.Light);PumpMini();Check(!reopened.TestDark,"explicit light failed after dark restart");
        }
        using(var light=new MainWindow(true,()=>ClosePreference.Exit))
        {light.Show();PumpMini();Check(!light.TestDark&&TemplateStore.Load().Theme==ThemePreference.Light,"light was not persisted");}
        Console.WriteLine("PASS: persisted System/Light/Dark, simulated Windows theme notification, native dark states, and aligned 150% layout.");
    }

    static void VerifyTrayMenu(MainWindow window,string output,string theme,int scale)
    {
        var menu=window.TestTrayContext;
        var current=menu.Renderer;
        var palette=MiniColors.Current;
        if(scale!=100)
        {
            // This changes the actual native menu font and raster size, not the monitor DPI.
            menu.Font=MiniColors.Font(MiniColors.Body*scale/100f);
        }
        System.Windows.Forms.Cursor.Position=window.PointToScreen(new System.Drawing.Point(0,0));
        menu.MinimumSize=new System.Drawing.Size(116,0);
        menu.Renderer=new System.Windows.Forms.ToolStripProfessionalRenderer(new MiniMenuPalette());
        window.TestShowTrayContext();PumpMini();
        Check(menu.Visible&&menu.Items.Count==1&&menu.Items[0].Text=="退出","unexpected app-owned tray menu");
        var name="tray-"+theme+"-"+scale;
        CaptureTrayInk(menu,output,name+"-before",palette.Ink,palette.Card,false);
        menu.Close();
        menu.MinimumSize=System.Drawing.Size.Empty;
        menu.Renderer=current;
        window.TestShowTrayContext();PumpMini();
        CaptureTrayInk(menu,output,name+"-after",palette.Ink,palette.Card,true);
        menu.TestKey(System.Windows.Forms.Keys.Down);PumpMini();
        Check(menu.Items[0].Selected,"keyboard Down did not focus the real Exit item");
        CaptureTrayInk(menu,output,name+"-keyboard",palette.Ink,palette.Mint,true);
        menu.TestKey(System.Windows.Forms.Keys.Escape);PumpMini();
        Check(!menu.Visible&&!window.IsDisposed,"Escape must close only the native menu");
        window.TestShowTrayContext();PumpMini();
        var row=menu.Items[0].Bounds;
        System.Windows.Forms.Cursor.Position=menu.PointToScreen(new System.Drawing.Point(row.Left+row.Width/2,row.Top+row.Height/2));
        PumpMini();
        Check(menu.Items[0].Selected,"cursor hover did not highlight the real Exit item");
        CaptureTrayInk(menu,output,name+"-hover",palette.Ink,palette.Mint,true);
        menu.Close();PumpMini();
    }

    static int ColorDistance(System.Drawing.Color a,System.Drawing.Color b)
    {
        return Math.Abs(a.R-b.R)+Math.Abs(a.G-b.G)+Math.Abs(a.B-b.B);
    }

    static void CaptureTrayInk(MiniTrayMenu menu,string output,string name,System.Drawing.Color ink,System.Drawing.Color background,bool centered)
    {
        using(var bitmap=new System.Drawing.Bitmap(menu.Width,menu.Height))
        {
            var row=menu.Items[0].Bounds;
            bool desktop=false;
            try
            {
                using(var g=System.Drawing.Graphics.FromImage(bitmap))
                    g.CopyFromScreen(menu.PointToScreen(System.Drawing.Point.Empty),System.Drawing.Point.Empty,bitmap.Size);
                desktop=ColorDistance(bitmap.GetPixel(row.Left+row.Width/2,row.Top+row.Height/2),background)<=36;
            }
            catch(System.ComponentModel.Win32Exception){}
            if(!desktop)menu.DrawToBitmap(bitmap,new System.Drawing.Rectangle(0,0,bitmap.Width,bitmap.Height));
            int top=bitmap.Height,bottom=-1;
            int tolerance=ColorDistance(ink,background)*45/100;
            for(int y=Math.Max(2,row.Top);y<Math.Min(bitmap.Height-2,row.Bottom);y++)
            for(int x=Math.Max(5,row.Left+3);x<Math.Min(bitmap.Width-2,row.Left+row.Width/2);x++)
            {
                if(ColorDistance(bitmap.GetPixel(x,y),ink)>tolerance)continue;
                top=Math.Min(top,y);bottom=Math.Max(bottom,y);
            }
            Check(bottom-top>=7,"could not isolate visible Exit glyphs in "+name);
            int above=top,below=bitmap.Height-1-bottom;
            int rowAbove=top-row.Top,rowBelow=row.Bottom-1-bottom;
            Console.WriteLine("{0}: {1} pixels above/below popup text {2}/{3}; row {4}/{5}; ink y={6}..{7}",
                name,desktop?"screen":"native paint",above,below,rowAbove,rowBelow,top,bottom);
            bitmap.Save(Path.Combine(output,name+".png"),System.Drawing.Imaging.ImageFormat.Png);
            if(centered&&background==MiniColors.Current.Mint)
            {
                int y=row.Top+row.Height/2;
                int left=Enumerable.Range(0,bitmap.Width).First(x=>ColorDistance(bitmap.GetPixel(x,y),background)<=14);
                int right=bitmap.Width-1-Enumerable.Range(0,bitmap.Width).Last(x=>ColorDistance(bitmap.GetPixel(x,y),background)<=14);
                Console.WriteLine("{0}: highlight pixels from left/right edge {1}/{2}",name,left,right);
                Check(Math.Abs(left-right)<=3,"highlight does not span the full tray item: "+name);
            }
            Check(!centered||(Math.Abs(above-below)<=2&&Math.Abs(rowAbove-rowBelow)<=2),
                "visible tray glyphs are not vertically centered: "+name);
        }
    }

    static void PumpMini()
    {
        var t=Stopwatch.StartNew();
        while(t.ElapsedMilliseconds<410){System.Windows.Forms.Application.DoEvents();Thread.Sleep(12);}
    }
    static void CaptureMini(System.Windows.Forms.Control window,string path,System.Windows.Forms.Form floating=null)
    {
        using(var bitmap=new System.Drawing.Bitmap(window.Width,window.Height))
        {
            window.DrawToBitmap(bitmap,new System.Drawing.Rectangle(0,0,bitmap.Width,bitmap.Height));
            Check(bitmap.GetPixel(Math.Min(16,bitmap.Width-1),Math.Min(16,bitmap.Height-1)).ToArgb()!=0,"window bitmap was empty");
            if(floating!=null)
            {
                var point=window.PointToClient(floating.Location);
                using(var layer=new System.Drawing.Bitmap(floating.Width,floating.Height))
                using(var g=System.Drawing.Graphics.FromImage(bitmap))
                using(var clip=floating.Region.Clone())
                {
                    floating.DrawToBitmap(layer,new System.Drawing.Rectangle(0,0,layer.Width,layer.Height));
                    clip.Translate(point.X,point.Y);g.SetClip(clip,System.Drawing.Drawing2D.CombineMode.Replace);g.DrawImageUnscaled(layer,point);
                }
            }
            bitmap.Save(path,System.Drawing.Imaging.ImageFormat.Png);
        }
    }

    static int RealClient(string temp,string exe,string endpoint)
    {
        var p=new Profile(endpoint,"https://public.test","fixture-key","fixture-secret","test-bucket","fixture");
        string file=NewFixture(Path.Combine(temp,"合成 源.bin"),10*1024*1024);
        var job=UploadJob.New(file,p,"fixture");
        var client=new McRunner(exe);
        var output=new ProgressLog();
        client.Upload(file,p,job.ObjectKey,output,CancellationToken.None).GetAwaiter().GetResult();
        Check(output.Items.Any(q=>q.Percent>0&&q.Percent<100&&!String.IsNullOrEmpty(q.Speed)),"real pinned mc emitted no intermediate progress/speed");
        Check(output.Items.Any(q=>q.Approximate&&q.Percent>0&&q.Percent<100),"real pinned mc counters without native percent were not parsed");
        Console.WriteLine("PASS: pinned Windows mc on loopback with throttled synthetic upload, live counters and speed through redirected stdout.");
        return 0;
    }
}
