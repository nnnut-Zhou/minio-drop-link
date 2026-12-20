// Disposable Win32 only probe. No screen reads/capture APIs, settings writes, or product hooks.
// Build/run instructions in README.txt. This has not been compiled against MSVC here.
#define NOMINMAX
#include <windows.h>
#include <unknwn.h>
#include <dispatcherqueue.h>
#include <dwmapi.h>
#include <d2d1.h>
#include <d2d1effects.h>
#include <windows.graphics.interop.h>
#include <windows.graphics.effects.interop.h>
#include <windows.ui.composition.interop.h>
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Graphics.h>
#include <winrt/Windows.Graphics.Effects.h>
#include <winrt/Windows.System.h>
#include <winrt/Windows.UI.Composition.h>
#include <winrt/Windows.UI.Composition.Desktop.h>
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cwchar>
#include <vector>

namespace c = winrt::Windows::UI::Composition;
namespace g = winrt::Windows::Graphics::Effects;
namespace a = ABI::Windows::Graphics::Effects;
namespace f = winrt::Windows::Foundation;
using winrt::check_hresult;

// GraphicsEffect descriptor consumed by the system CompositionEffectFactory.
// Same public D2D ABI as Microsoft's HelloComposition effect header, no Win2D runtime.
struct Blur : winrt::implements<Blur,g::IGraphicsEffect,g::IGraphicsEffectSource,a::IGraphicsEffectD2D1Interop> {
    explicit Blur(g::IGraphicsEffectSource source) : input(source) {}
    winrt::hstring Name() const { return name; }
    void Name(winrt::hstring const& value) { name=value; }
    STDMETHOD(GetEffectId)(GUID* id) noexcept override { if(!id)return E_POINTER; *id=CLSID_D2D1GaussianBlur; return S_OK; }
    STDMETHOD(GetNamedPropertyMapping)(LPCWSTR prop, UINT* index,a::GRAPHICS_EFFECT_PROPERTY_MAPPING* mapping) noexcept override {
        if(!prop || !index || !mapping) return E_POINTER;
        if(std::wcscmp(prop,L"BlurAmount")==0) *index=D2D1_GAUSSIANBLUR_PROP_STANDARD_DEVIATION;
        else if(std::wcscmp(prop,L"Optimization")==0) *index=D2D1_GAUSSIANBLUR_PROP_OPTIMIZATION;
        else if(std::wcscmp(prop,L"BorderMode")==0) *index=D2D1_GAUSSIANBLUR_PROP_BORDER_MODE;
        else return E_INVALIDARG;
        *mapping=a::GRAPHICS_EFFECT_PROPERTY_MAPPING_DIRECT; return S_OK;
    }
    STDMETHOD(GetPropertyCount)(UINT* count) noexcept override { if(!count)return E_POINTER; *count=3; return S_OK; }
    STDMETHOD(GetProperty)(UINT index,ABI::Windows::Foundation::IPropertyValue** value) noexcept override {
        if(!value) return E_POINTER;
        *value=nullptr;
        try {
            f::IInspectable boxed{nullptr};
            if(index==D2D1_GAUSSIANBLUR_PROP_STANDARD_DEVIATION) boxed=f::PropertyValue::CreateSingle(14.0f);
            else if(index==D2D1_GAUSSIANBLUR_PROP_OPTIMIZATION) boxed=f::PropertyValue::CreateUInt32(D2D1_GAUSSIANBLUR_OPTIMIZATION_BALANCED);
            else if(index==D2D1_GAUSSIANBLUR_PROP_BORDER_MODE) boxed=f::PropertyValue::CreateUInt32(D2D1_BORDER_MODE_HARD);
            else return E_INVALIDARG;
            *value=reinterpret_cast<ABI::Windows::Foundation::IPropertyValue*>(winrt::detach_abi(boxed.as<f::IPropertyValue>()));
            return S_OK;
        } catch(...) { return winrt::to_hresult(); }
    }
    STDMETHOD(GetSourceCount)(UINT* count) noexcept override { if(!count)return E_POINTER; *count=1; return S_OK; }
    STDMETHOD(GetSource)(UINT i,a::IGraphicsEffectSource** value) noexcept override {
        if(!value) return E_POINTER;
        *value=nullptr;
        if(i!=0) return E_INVALIDARG;
        auto reference=input;
        *value=reinterpret_cast<a::IGraphicsEffectSource*>(winrt::detach_abi(reference));
        return S_OK;
    }
private:
    winrt::hstring name{L"ProbeGaussianBlur"};
    g::IGraphicsEffectSource input{nullptr};
};

struct Geometry : winrt::implements<Geometry,winrt::Windows::Graphics::IGeometrySource2D,ABI::Windows::Graphics::IGeometrySource2DInterop> {
    explicit Geometry(winrt::com_ptr<ID2D1Geometry> const& value) : path(value) {}
    STDMETHOD(GetGeometry)(ID2D1Geometry** value) noexcept override { if(!value)return E_POINTER; path.copy_to(value); return S_OK; }
    STDMETHOD(TryGetGeometryUsingFactory)(ID2D1Factory*,ID2D1Geometry** value) noexcept override {
        if(!value) return E_POINTER; *value=nullptr; return E_NOTIMPL;
    }
private:
    winrt::com_ptr<ID2D1Geometry> path;
};

static std::vector<D2D1_POINT_2F> outline(float w,float h,float radius) {
    std::vector<D2D1_POINT_2F> result;
    for(int q=0;q<4;++q) for(int i=0;i<=48;++i) {
        double t=1.5707963267948966*i/48.0;
        float x=radius*static_cast<float>(1-std::sqrt(std::max(0.0,std::cos(t))));
        float y=radius*static_cast<float>(1-std::sqrt(std::max(0.0,std::sin(t))));
        if(q==0) result.push_back({x,y});
        if(q==1) result.push_back({w-y,x});
        if(q==2) result.push_back({w-x,h-y});
        if(q==3) result.push_back({y,h-x});
    }
    return result;
}

struct State {
    HWND background{}, overlay{};
    bool shifted{}, fixture{};
    int phase{};
    c::SpriteVisual pane{nullptr};
    c::CompositionBrush opaque{nullptr}, raw{nullptr}, blurred{nullptr};
};

static void paintBackground(HWND window,State const& s) {
    PAINTSTRUCT ps{}; auto dc=BeginPaint(window,&ps);
    RECT r{}; GetClientRect(window,&r);
    if(s.fixture && s.overlay) {
        RECT ob{}; GetWindowRect(s.overlay,&ob);
        POINT split{ob.left+(ob.right-ob.left)*(s.phase==0?3:5)/8,ob.top};
        ScreenToClient(window,&split);
        RECT a=r,b=r; a.right=split.x; b.left=split.x;
        auto black=CreateSolidBrush(RGB(12,12,12)), white=CreateSolidBrush(RGB(244,244,244));
        FillRect(dc,&a,black); FillRect(dc,&b,white);
        DeleteObject(black); DeleteObject(white); EndPaint(window,&ps); return;
    }
    auto base=CreateSolidBrush(s.shifted?RGB(42,139,196):RGB(231,163,102));
    auto fineDark=CreateSolidBrush(s.shifted?RGB(44,52,106):RGB(93,62,57));
    auto fineLight=CreateSolidBrush(s.shifted?RGB(142,215,244):RGB(251,233,167));
    FillRect(dc,&r,base);
    for(LONG x=210;x<r.right-25;x+=10) {
        RECT stripe{x,24,x+10,r.bottom-25};
        FillRect(dc,&stripe,((x-210)/10)%2?fineDark:fineLight);
    }
    DeleteObject(fineLight); DeleteObject(fineDark); DeleteObject(base);
    EndPaint(window,&ps);
}

static LRESULT CALLBACK proc(HWND hwnd,UINT msg,WPARAM key,LPARAM arg) {
    if(msg==WM_NCCREATE) {
        auto cs=reinterpret_cast<CREATESTRUCTW*>(arg);
        SetWindowLongPtrW(hwnd,GWLP_USERDATA,reinterpret_cast<LONG_PTR>(cs->lpCreateParams));
    }
    auto s=reinterpret_cast<State*>(GetWindowLongPtrW(hwnd,GWLP_USERDATA));
    if(s && msg==WM_PAINT && hwnd==s->background) { paintBackground(hwnd,*s); return 0; }
    if(s && s->fixture && hwnd==s->overlay && (msg==WM_APP+0x31 || msg==WM_APP+0x32)) {
        try {
            if(msg==WM_APP+0x31 && key<=1) {
                s->phase=static_cast<int>(key);
                return RedrawWindow(s->background,nullptr,nullptr,RDW_INVALIDATE|RDW_UPDATENOW)?1:0;
            }
            if(msg==WM_APP+0x32 && s->pane) {
                if(key==1) s->pane.Brush(s->opaque);
                else if(key==2) s->pane.Brush(s->raw);
                else if(key==3) s->pane.Brush(s->blurred);
                else return 0;
                return 1;
            }
        } catch(...) { return 0; }
        return 0;
    }
    if(s && msg==WM_KEYDOWN && hwnd!=s->background) {
        if(key==VK_ESCAPE) { PostQuitMessage(0); return 0; }
        try {
            if(key=='1') s->pane.Brush(s->opaque);
            if(key=='2') s->pane.Brush(s->raw);
            if(key=='3') s->pane.Brush(s->blurred);
            if(key==VK_SPACE) { s->shifted=!s->shifted; InvalidateRect(s->background,nullptr,FALSE); }
        } catch(...) { PostQuitMessage(2); }
        return 0;
    }
    if(s && msg==WM_CLOSE) { PostQuitMessage(0); return 0; }
    return DefWindowProcW(hwnd,msg,key,arg);
}

int wmain(int argc,wchar_t** argv) try {
    bool redirected=false, fixture=false;
    for(int i=1;i<argc;++i) {
        if(std::wcscmp(argv[i],L"--redirection")==0) redirected=true;
        else if(std::wcscmp(argv[i],L"--fixture")==0) fixture=true;
        else return 4;
    }
    SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    winrt::init_apartment(winrt::apartment_type::single_threaded);
    DispatcherQueueOptions options{sizeof(options),DQTYPE_THREAD_CURRENT,DQTAT_COM_NONE};
    winrt::Windows::System::DispatcherQueueController queue{nullptr};
    check_hresult(CreateDispatcherQueueController(options,reinterpret_cast<ABI::Windows::System::IDispatcherQueueController**>(winrt::put_abi(queue))));
    auto instance=GetModuleHandleW(nullptr);
    WNDCLASSW cls{}; cls.lpfnWndProc=proc; cls.hInstance=instance; cls.lpszClassName=L"MdlDisposableHostBrushProbe";
    cls.hCursor=LoadCursorW(nullptr,IDC_ARROW);
    if(!RegisterClassW(&cls)) winrt::throw_last_error();
    State s{}; s.fixture=fixture;
    // Only the explicit synthetic capture uses a topmost, non-activating
    // owned pair. It cannot set styles on any window outside this process.
    const DWORD probeStyles=fixture ? WS_EX_TOPMOST|WS_EX_NOACTIVATE : 0;
    const DWORD backgroundStyles=WS_EX_TOOLWINDOW|probeStyles;
    s.background=CreateWindowExW(backgroundStyles,cls.lpszClassName,L"Synthetic backdrop",WS_POPUP,70,75,580,350,nullptr,nullptr,instance,&s);
    if(!s.background) winrt::throw_last_error();
    cls.lpszClassName=L"MdlDisposableHostBrushOverlay";
    if(!RegisterClassW(&cls)) winrt::throw_last_error();
    const DWORD overlayStyles=backgroundStyles|(redirected ? 0 : WS_EX_NOREDIRECTIONBITMAP);
    HWND pane=CreateWindowExW(overlayStyles,
        cls.lpszClassName,L"HostBrush probe: 1 solid / 2 raw / 3 blur / Space background / Esc quit",WS_POPUP,
        130,145,432,196,fixture ? s.background : nullptr,nullptr,instance,&s);
    if(!pane){DestroyWindow(s.background);winrt::throw_last_error();}
    s.overlay=pane;
    const BOOL yes=TRUE;
    check_hresult(DwmSetWindowAttribute(pane,DWMWA_USE_HOSTBACKDROPBRUSH,&yes,sizeof(yes)));
    const DWM_SYSTEMBACKDROP_TYPE noBackdrop=DWMSBT_NONE;
    // Genuine host-visual path is the only effect in this probe, never DWM whole-window Acrylic.
    HRESULT noneResult=DwmSetWindowAttribute(pane,DWMWA_SYSTEMBACKDROP_TYPE,&noBackdrop,sizeof(noBackdrop));
    if(noneResult!=E_INVALIDARG) check_hresult(noneResult); // attribute was introduced after Win11 22000
    const DWM_WINDOW_CORNER_PREFERENCE noCorner=DWMWCP_DONOTROUND;
    const COLORREF noBorder=DWMWA_COLOR_NONE;
    check_hresult(DwmSetWindowAttribute(pane,DWMWA_WINDOW_CORNER_PREFERENCE,&noCorner,sizeof(noCorner)));
    check_hresult(DwmSetWindowAttribute(pane,DWMWA_BORDER_COLOR,&noBorder,sizeof(noBorder)));
    RECT bounds{}; GetClientRect(pane,&bounds);
    float w=static_cast<float>(bounds.right),h=static_cast<float>(bounds.bottom);
    auto points=outline(w,h,24.0f*static_cast<float>(GetDpiForWindow(pane))/96.0f);
    std::vector<POINT> hit;
    for(auto pt:points) hit.push_back({std::lround(pt.x),std::lround(pt.y)});
    auto region=CreatePolygonRgn(hit.data(),static_cast<int>(hit.size()),WINDING);
    if(!region) winrt::throw_last_error();
    if(!SetWindowRgn(pane,region,TRUE)){DeleteObject(region);winrt::throw_last_error();}
    c::Compositor compositor;
    c::Desktop::DesktopWindowTarget target{nullptr};
    auto interop=compositor.as<ABI::Windows::UI::Composition::Desktop::ICompositorDesktopInterop>();
    check_hresult(interop->CreateDesktopWindowTarget(pane,false,
        reinterpret_cast<ABI::Windows::UI::Composition::Desktop::IDesktopWindowTarget**>(winrt::put_abi(target))));
    winrt::com_ptr<ID2D1Factory> factory;
    check_hresult(D2D1CreateFactory(D2D1_FACTORY_TYPE_SINGLE_THREADED,factory.put()));
    winrt::com_ptr<ID2D1PathGeometry> path; check_hresult(factory->CreatePathGeometry(path.put()));
    winrt::com_ptr<ID2D1GeometrySink> sink; check_hresult(path->Open(sink.put()));
    sink->SetFillMode(D2D1_FILL_MODE_WINDING); sink->BeginFigure(points.front(),D2D1_FIGURE_BEGIN_FILLED);
    sink->AddLines(points.data()+1,static_cast<UINT>(points.size()-1)); sink->EndFigure(D2D1_FIGURE_END_CLOSED);
    check_hresult(sink->Close());
    auto geometry=compositor.CreatePathGeometry(); geometry.Path(c::CompositionPath(winrt::make<Geometry>(path)));
    auto root=compositor.CreateContainerVisual(); target.Root(root);
    s.pane=compositor.CreateSpriteVisual(); s.pane.Size({w,h}); s.pane.Clip(compositor.CreateGeometricClip(geometry));
    root.Children().InsertAtTop(s.pane);
    s.opaque=compositor.CreateColorBrush({255,247,245,241});
    s.raw=compositor.CreateHostBackdropBrush();
    auto effect=compositor.CreateEffectFactory(winrt::make<Blur>(c::CompositionEffectSourceParameter(L"desktop"))).CreateBrush();
    effect.SetSourceParameter(L"desktop",s.raw); s.blurred=effect;
    s.pane.Brush(s.blurred);
    std::puts("Probe initialized. 1 solid, 2 host sample, 3 host + Gaussian, Space changes synthetic background, Esc closes. No capture API.");
    ShowWindow(s.background,SW_SHOWNOACTIVATE); UpdateWindow(s.background);
    if(fixture) ShowWindow(pane,SW_SHOWNOACTIVATE);
    else { ShowWindow(pane,SW_SHOW); SetForegroundWindow(pane); }
    MSG m{}; int hr=0;
    while((hr=GetMessageW(&m,nullptr,0,0))>0) { TranslateMessage(&m); DispatchMessageW(&m); }
    target.Root(nullptr);
    DestroyWindow(pane); DestroyWindow(s.background);
    return hr<0?3:static_cast<int>(m.wParam);
} catch(winrt::hresult_error const& e) {
    std::fwprintf(stderr,L"Native probe failed: HRESULT 0x%08X\n",static_cast<unsigned>(e.code().value)); return 2;
}
