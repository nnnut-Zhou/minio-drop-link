// The native clipping path, not just the shape of an inner WebView card.
// In each 24-DIP corner: (1 - x/r)^4 + (1 - y/r)^4 = 1.
// Near a straight edge the offset is O(t^4), so curvature also tends to zero.
pub const CORNER_DIP: f64 = 24.0;
const SAMPLES_PER_CORNER: usize = 48;

fn quarter(t: f64) -> (f64, f64) {
    (1.0 - t.cos().max(0.0).sqrt(), 1.0 - t.sin().max(0.0).sqrt())
}

fn perimeter(width: i32, height: i32, radius: i32) -> Vec<(i32, i32)> {
    let radius = f64::from(radius.clamp(1, (width.min(height) / 2).max(1)));
    let mut vertices = Vec::with_capacity(4 * (SAMPLES_PER_CORNER + 1));
    for corner in 0..4 {
        for i in 0..=SAMPLES_PER_CORNER {
            let t = std::f64::consts::FRAC_PI_2 * i as f64 / SAMPLES_PER_CORNER as f64;
            let (x, y) = quarter(t);
            let (x, y) = ((x * radius).round() as i32, (y * radius).round() as i32);
            let point = match corner {
                0 => (x, y),
                1 => (width - y, x),
                2 => (width - x, height - y),
                _ => (y, height - x),
            };
            if vertices.last() != Some(&point) {
                vertices.push(point);
            }
        }
    }
    vertices
}

#[cfg(windows)]
pub mod windows {
    use super::{perimeter, CORNER_DIP};
    use std::sync::atomic::{AtomicBool, Ordering};
    use tauri::{AppHandle, WebviewWindow};
    use windows_sys::Win32::Foundation::{HWND, POINT, RECT};
    use windows_sys::Win32::Graphics::Gdi::{CreatePolygonRgn, DeleteObject, SetWindowRgn, WINDING};
    use windows_sys::Win32::UI::HiDpi::GetDpiForWindow;
    use windows_sys::Win32::UI::WindowsAndMessaging::{GetWindowRect, IsIconic};

    pub struct Outline {
        pending: AtomicBool,
        geometry: std::sync::Mutex<Option<(i32, i32, u32)>>,
    }

    impl Outline {
        pub fn new() -> Self {
            Self {pending: AtomicBool::new(false), geometry: std::sync::Mutex::new(None)}
        }

        pub fn refresh(&self, hwnd: HWND) -> bool {
            let Ok(mut cache) = self.geometry.lock() else { return false; };
            let mut bounds = RECT { left: 0, top: 0, right: 0, bottom: 0 };
            if unsafe { IsIconic(hwnd) } != 0 {
                return cache.is_some();
            }
            if unsafe { GetWindowRect(hwnd, &mut bounds) } == 0 {
                return cache.is_some();
            }
            let width = bounds.right - bounds.left;
            let height = bounds.bottom - bounds.top;
            if width < 3 || height < 3 {
                return cache.is_some();
            }
            let physical_dpi = unsafe { GetDpiForWindow(hwnd) };
            let dpi = if physical_dpi==0 {96} else {physical_dpi};
            let geometry = (width, height, dpi);
            if *cache == Some(geometry) {
                return true;
            }
            let radius = (CORNER_DIP * f64::from(dpi) / 96.0).round() as i32;
            let vertices: Vec<POINT> = perimeter(width, height, radius)
                .into_iter().map(|(x, y)|POINT{x,y}).collect();
            let region = unsafe { CreatePolygonRgn(vertices.as_ptr(), vertices.len() as i32, WINDING) };
            if region.is_null() { return false; }
            // A successful SetWindowRgn transfers ownership to Windows.
            if unsafe { SetWindowRgn(hwnd, region, 1) } == 0 {
                unsafe { DeleteObject(region); }
                return false;
            }
            *cache = Some(geometry);
            true
        }

        pub fn schedule(self: &std::sync::Arc<Self>, app: &AppHandle, view: &WebviewWindow) {
            if self.pending.swap(true, Ordering::Relaxed) { return; }
            let wrapped = self.clone();
            let view = view.clone();
            if app.run_on_main_thread(move || {
                // Hold pending until after the clipping call: it can itself send HWND geometry messages.
                if let Ok(handle) = view.hwnd() {
                    wrapped.refresh(handle.0 as HWND);
                }
                wrapped.pending.store(false, Ordering::Relaxed);
            }).is_err() {
                self.pending.store(false, Ordering::Relaxed);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn quarter_meets_both_edges_with_flat_curvature() {
        let a = quarter(0.0);
        let b = quarter(std::f64::consts::FRAC_PI_2);
        assert!(a.0.abs() < 1e-12 && (a.1 - 1.0).abs() < 1e-12);
        assert!((b.0 - 1.0).abs() < 1e-7 && b.1.abs() < 1e-12);
        let (x, y) = quarter(0.0001);
        assert!(x < 0.4 * (1.0-y).powi(4));
        let (x, y) = quarter(std::f64::consts::FRAC_PI_4);
        assert!((x - y).abs() < 1e-12 && x < 0.17);
    }

    #[test]
    fn perimeter_reaches_each_edge_at_scaled_radius_and_stays_convex() {
        for (w,h,r) in [(430,165,24),(645,930,36),(860,1238,48),(250,35,17)] {
            let pts=perimeter(w,h,r);
            for p in [(0,r),(r,0),(w-r,0),(w,r),(w,h-r),(w-r,h),(r,h),(0,h-r)] {
                assert!(pts.contains(&p),"missing expected straight-to-curve join {p:?}");
            }
            assert!(pts.iter().all(|&(x,y)|(0..=w).contains(&x)&&(0..=h).contains(&y)));
            // Shoelace area is positive and omits positive area at all four corners.
            let twice_area: i64=pts.iter().zip(pts.iter().cycle().skip(1))
                .map(|(&(x,y),&(u,v))| i64::from(x)*i64::from(v)-i64::from(u)*i64::from(y)).sum();
            assert!(twice_area>2*i64::from(w*h-4*r*r)&&twice_area<2*i64::from(w*h));
        }
    }
}
