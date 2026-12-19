//! Draw a compact Windows notification-area upload badge without a GUI or fonts.
//! Pixels are straight RGBA in row-major order, as expected by tauri::image::Image.

const BORDER: [u8; 3] = [226, 213, 255];
const SURFACE: [u8; 3] = [51, 32, 97];
const INK: [u8; 3] = [255, 255, 255];

const DIGITS: [[u8; 5]; 10] = [
    [0b111, 0b101, 0b101, 0b101, 0b111],
    [0b010, 0b110, 0b010, 0b010, 0b111],
    [0b111, 0b001, 0b111, 0b100, 0b111],
    [0b111, 0b001, 0b111, 0b001, 0b111],
    [0b101, 0b101, 0b111, 0b001, 0b001],
    [0b111, 0b100, 0b111, 0b001, 0b111],
    [0b111, 0b100, 0b111, 0b101, 0b111],
    [0b111, 0b001, 0b010, 0b010, 0b010],
    [0b111, 0b101, 0b111, 0b101, 0b111],
    [0b111, 0b101, 0b111, 0b001, 0b111],
];
const PLUS: [u8; 5] = [0b000, 0b010, 0b111, 0b010, 0b000];

/// Return a freshly badged copy, or None at zero to signal restoring the original.
/// Unsupported dimensions or a mismatched RGBA buffer also leave the base untouched.
/// Double-digit counts remain exact. Above 99, the icon shows `99+`; the tooltip is always exact.
pub fn badge(base: &[u8], width: u32, height: u32, count: usize) -> Option<Vec<u8>> {
    if count == 0 || !(16..=512).contains(&width) || !(16..=512).contains(&height) {
        return None;
    }
    let (width, height) = (width as usize, height as usize);
    let byte_count = width.checked_mul(height)?.checked_mul(4)?;
    if base.len() != byte_count {
        return None;
    }

    let mut out = base.to_vec();
    let zoom = width.min(height);
    let scaled = |units| (units * zoom + 8) / 16;
    let shown = count.min(99);
    let glyphs = if count > 99 { 3 } else if shown >= 10 { 2 } else { 1 };
    let (badge_w, badge_h) = (scaled(3 + 4 * glyphs), scaled(9));
    let inset = scaled(1);
    let rounding = scaled(3);
    let x0 = width.saturating_sub(inset + badge_w);
    let y0 = height - inset - badge_h;

    let inner_w = badge_w - inset * 2;
    let inner_h = badge_h - inset * 2;
    for y in 0..badge_h {
        for x in 0..badge_w {
            let i = ((y0 + y) * width + x0 + x) * 4;
            let pixel = &mut out[i..i + 4];
            over(pixel, BORDER, rounded_coverage(x, y, badge_w, badge_h, rounding));
            if (inset..badge_w - inset).contains(&x) && (inset..badge_h - inset).contains(&y) {
                over(
                    pixel,
                    SURFACE,
                    rounded_coverage(x - inset, y - inset, inner_w, inner_h, rounding - inset),
                );
            }
        }
    }

    let glyph_w = 4 * glyphs - 1;
    let gx = x0 + (badge_w - scaled(glyph_w)) / 2;
    let gy = y0 + (badge_h - scaled(5)) / 2;
    let mut paint = |rows: [u8; 5], left: usize| {
        for (row, bits) in rows.into_iter().enumerate() {
            for col in 0..3 {
                if bits & (0b100 >> col) == 0 {
                    continue;
                }
                for y in gy + scaled(row)..gy + scaled(row + 1) {
                    for x in gx + scaled(left + col)..gx + scaled(left + col + 1) {
                        let i = (y * width + x) * 4;
                        over(&mut out[i..i + 4], INK, 255);
                    }
                }
            }
        }
    };
    if glyphs >= 2 { paint(DIGITS[shown / 10], 0); }
    paint(DIGITS[shown % 10], if glyphs >= 2 { 4 } else { 0 });
    if glyphs == 3 { paint(PLUS, 8); }
    Some(out)
}

/// Four-by-four subpixel coverage keeps the pill smooth while the font stays pixel-sharp.
fn rounded_coverage(x: usize, y: usize, width: usize, height: usize, radius: usize) -> u8 {
    let (w, h, r) = (width * 8, height * 8, radius * 8);
    let mut inside = 0u16;
    for sy in [1, 3, 5, 7] {
        let py = y * 8 + sy;
        let dy = r.saturating_sub(py).max(py.saturating_sub(h - r));
        for sx in [1, 3, 5, 7] {
            let px = x * 8 + sx;
            let dx = r.saturating_sub(px).max(px.saturating_sub(w - r));
            if dx * dx + dy * dy <= r * r {
                inside += 1;
            }
        }
    }
    ((inside * 255 + 8) / 16) as u8
}

fn over(dst: &mut [u8], color: [u8; 3], alpha: u8) {
    match alpha {
        0 => return,
        255 => {
            dst[..3].copy_from_slice(&color);
            dst[3] = 255;
            return;
        }
        _ => {}
    }
    let fa = u32::from(alpha) * 255;
    let ba = u32::from(dst[3]) * (255 - u32::from(alpha));
    let total = fa + ba;
    for (d, s) in dst[..3].iter_mut().zip(color) {
        *d = ((u32::from(s) * fa + u32::from(*d) * ba + total / 2) / total) as u8;
    }
    dst[3] = ((total + 127) / 255) as u8;
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn zero_bad_dimensions_and_incorrect_byte_count_leave_original_untouched() {
        let base = vec![192; 16 * 16 * 4];
        assert_eq!(badge(&base, 16, 16, 0), None);
        assert_eq!(badge(&base, 0, 16, 1), None);
        assert_eq!(badge(&base, 15, 16, 1), None);
        assert_eq!(badge(&base, 16, 513, 1), None);
        assert_eq!(badge(&base, u32::MAX, u32::MAX, 1), None);
        assert_eq!(badge(&base[1..], 16, 16, 1), None);
        assert!(base.iter().all(|p| *p == 192));
    }

    #[test]
    fn scales_on_the_supported_grid_and_keeps_the_brand_pixels_outside_the_badge() {
        for (w, h) in [(16, 16), (20, 20), (24, 24), (32, 32), (32, 24), (64, 64)] {
            let base: Vec<_> = [49, 27, 211, 177]
                .into_iter()
                .cycle()
                .take(w * h * 4)
                .collect();
            let render = |count| badge(&base, w as u32, h as u32, count).unwrap();
            let one = render(1);
            let overflow = render(usize::MAX);
            assert_eq!(one.len(), base.len());
            assert_eq!(one, render(1));
            assert_ne!(one, render(2));
            assert_ne!(render(9), overflow);
            assert_ne!(render(10), render(11));
            assert_ne!(render(99), overflow);
            assert_eq!(render(100), overflow);
            for y in 0..h / 3 {
                let row = y * w * 4;
                assert_eq!(&overflow[row..row + w * 4], &base[row..row + w * 4]);
            }
            let white = one.chunks_exact(4).filter(|p| *p == [255, 255, 255, 255]).count();
            assert!(white >= 8, "white digit did not render at {w}x{h}");
        }
    }

    #[test]
    fn transparent_edges_keep_clean_antialias_and_solids_are_opaque() {
        let base = [0; 16 * 16 * 4];
        let rendered = badge(&base, 16, 16, 9).unwrap();
        assert!(rendered.chunks_exact(4).any(|px| (1..255).contains(&px[3])));
        assert!(rendered.chunks_exact(4).any(|px| px == [51, 32, 97, 255]));
        assert_eq!(&rendered[..4], [0, 0, 0, 0]);
    }
}
