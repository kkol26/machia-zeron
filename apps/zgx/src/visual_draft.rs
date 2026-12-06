//! Region captures and sketches become ordinary PNG attachments.

use std::{
    cell::{Cell, RefCell},
    rc::Rc,
    sync::Arc,
};

use base64::Engine as _;
use resvg::tiny_skia as skia;
use zgx::{image::ImageData, scene::Rect};
use zgx_desktop::WindowContext;
use zgx_script::{ScriptHost, Value};

use crate::pasted::{folder, off_thread, write_png};

struct Capture {
    id: u32,
    image: Arc<ImageData>,
}

pub fn install(host: &ScriptHost, cx: &WindowContext) {
    let current = Rc::new(RefCell::new(None::<Capture>));
    let sequence = Rc::new(Cell::new(0u32));
    let ui = cx.ui.downgrade();
    let viewport = cx.viewport.clone();
    #[cfg(windows)]
    let bounds = cx.window_info.bounds.clone();

    let pending = current.clone();
    host.async_action("chat.visual_begin", move |_| {
        let (width, height) = viewport.get();
        let image = ui
            .upgrade()
            .and_then(|ui| ui.snapshot_area(Rect::new(0., 0., width, height), 4096));
        #[cfg(windows)]
        let image = image.or_else(|| windows::capture(bounds.get()));
        let pending = pending.clone();
        let id = sequence.get().wrapping_add(1);
        sequence.set(id);
        let sequence = sequence.clone();
        pending.borrow_mut().take();
        async move {
            let image = image.ok_or("The window could not be captured")?;
            let preview_image = image.clone();
            let png = off_thread(move || preview(&preview_image))
                .await
                .ok_or("The window could not be captured")??;
            if sequence.get() != id {
                return Err("That capture has expired".into());
            }
            pending.replace(Some(Capture { id, image }));
            Ok(Value::record([
                ("id", Value::from(f64::from(id))),
                ("png", Value::from(png.as_str())),
            ]))
        }
    });

    let pending = current.clone();
    host.action("chat.visual_cancel", move |arg| {
        take_capture(&pending, arg.as_f64());
    });

    host.async_action("chat.visual_crop", move |arg| {
        let image = take_capture(&current, arg.field("id").and_then(Value::as_f64));
        async move {
            let image = image.ok_or("That capture has expired")?;
            let rect = ["x", "y", "w", "h"].map(|key| number(&arg, key));
            let [x, y, w, h] = rect;
            save("Selection", move || crop(&image, x, y, w, h)).await
        }
    });

    host.async_action("chat.visual_sketch", |arg| async move {
        let width = number(&arg, "width").round().clamp(1., 2048.) as u32;
        let height = number(&arg, "height").round().clamp(1., 1024.) as u32;
        let strokes: Vec<Vec<_>> = arg
            .field("strokes")
            .map(Value::list)
            .unwrap_or_default()
            .iter()
            .take(128)
            .map(|stroke| {
                stroke
                    .list()
                    .iter()
                    .take(2048)
                    .map(|p| {
                        (
                            number(p, "x").clamp(0., 1.) as f32,
                            number(p, "y").clamp(0., 1.) as f32,
                        )
                    })
                    .collect()
            })
            .collect();
        save("Sketch", move || sketch(width, height, &strokes)).await
    });
}

fn number(arg: &Value, key: &str) -> f64 {
    arg.field(key)
        .and_then(Value::as_f64)
        .filter(|n| n.is_finite())
        .unwrap_or(0.)
}

fn take_capture(pending: &RefCell<Option<Capture>>, id: Option<f64>) -> Option<Arc<ImageData>> {
    let mut pending = pending.borrow_mut();
    if pending
        .as_ref()
        .is_some_and(|capture| Some(f64::from(capture.id)) == id)
    {
        return pending.take().map(|capture| capture.image);
    }
    None
}

fn preview(image: &ImageData) -> Result<String, String> {
    let mut png = Vec::new();
    let mut encoder = png::Encoder::new(&mut png, image.width(), image.height());
    encoder.set_color(png::ColorType::Rgba);
    encoder.set_depth(png::BitDepth::Eight);
    let mut writer = encoder.write_header().map_err(|e| e.to_string())?;
    writer
        .write_image_data(image.pixels())
        .map_err(|e| e.to_string())?;
    writer.finish().map_err(|e| e.to_string())?;
    Ok(base64::engine::general_purpose::STANDARD.encode(png))
}

type Pixels = (u32, u32, Vec<u8>);

async fn save(
    label: &'static str,
    make: impl FnOnce() -> Result<Pixels, String> + Send + 'static,
) -> Result<Value, String> {
    let path = off_thread(move || {
        let (w, h, pixels) = make()?;
        write_png(&folder(), label, w, h, &pixels)
    })
    .await
    .ok_or("The picture could not be saved")??;
    let name = path
        .file_name()
        .and_then(|name| name.to_str())
        .ok_or("The picture has no filename")?;
    Ok(Value::record([
        ("path", Value::from(path.to_string_lossy().as_ref())),
        ("name", Value::from(name)),
    ]))
}

fn crop(image: &ImageData, x: f64, y: f64, w: f64, h: f64) -> Result<Pixels, String> {
    let (width, height) = (image.width() as usize, image.height() as usize);
    let left = (x.clamp(0., 1.) * width as f64).floor() as usize;
    let top = (y.clamp(0., 1.) * height as f64).floor() as usize;
    let right = ((x + w).clamp(0., 1.) * width as f64).ceil() as usize;
    let bottom = ((y + h).clamp(0., 1.) * height as f64).ceil() as usize;
    if w <= 0. || h <= 0. || left >= right || top >= bottom {
        return Err("The selected area is empty".into());
    }
    let mut pixels = Vec::with_capacity((right - left) * (bottom - top) * 4);
    for row in top..bottom {
        pixels.extend_from_slice(
            &image.pixels()[(row * width + left) * 4..(row * width + right) * 4],
        );
    }
    Ok(((right - left) as u32, (bottom - top) as u32, pixels))
}

fn sketch(w: u32, h: u32, strokes: &[Vec<(f32, f32)>]) -> Result<Pixels, String> {
    let mut canvas = skia::Pixmap::new(w, h).ok_or("The sketch could not be drawn")?;
    canvas.fill(skia::Color::from_rgba8(255, 255, 255, 255));
    let mut ink = skia::Paint::default();
    ink.set_color_rgba8(33, 40, 55, 255);
    ink.anti_alias = true;
    let pen = skia::Stroke {
        width: 3.,
        line_cap: skia::LineCap::Round,
        line_join: skia::LineJoin::Round,
        ..Default::default()
    };
    for points in strokes {
        let Some(&(x, y)) = points.first() else {
            continue;
        };
        let x = x * w as f32;
        let y = y * h as f32;
        if let Some(dot) = skia::PathBuilder::from_circle(x, y, 1.5) {
            canvas.fill_path(
                &dot,
                &ink,
                skia::FillRule::Winding,
                skia::Transform::identity(),
                None,
            );
        }
        let mut path = skia::PathBuilder::new();
        path.move_to(x, y);
        for &(x, y) in &points[1..] {
            path.line_to(x * w as f32, y * h as f32);
        }
        if let Some(path) = path.finish() {
            canvas.stroke_path(&path, &ink, &pen, skia::Transform::identity(), None);
        }
    }
    Ok((w, h, canvas.take()))
}

#[cfg(windows)]
mod windows {
    use super::*;
    use std::{ffi::c_void, ptr::null_mut};
    use windows_sys::Win32::{
        Foundation::RECT,
        Graphics::Gdi::{
            BI_RGB, BITMAPINFO, BITMAPINFOHEADER, CreateCompatibleDC, CreateDIBSection,
            DIB_RGB_COLORS, DeleteDC, DeleteObject, GdiFlush, SelectObject,
        },
        Storage::Xps::{PW_CLIENTONLY, PrintWindow},
        UI::WindowsAndMessaging::{
            GetClientRect, GetForegroundWindow, GetWindowRect, GetWindowThreadProcessId,
        },
    };
    use zgx_desktop::WindowBounds;

    pub(super) fn capture(bounds: WindowBounds) -> Option<Arc<ImageData>> {
        // Capture this app's focused window by handle. The window's client
        // coordinates exclude the frame, and PrintWindow excludes windows above it.
        const PW_RENDERFULLCONTENT: u32 = 2;
        unsafe {
            let hwnd = GetForegroundWindow();
            let mut process = 0;
            let mut client = RECT::default();
            let mut outer = RECT::default();
            if hwnd.is_null()
                || GetWindowThreadProcessId(hwnd, &mut process) == 0
                || process != std::process::id()
                || GetClientRect(hwnd, &mut client) == 0
                || GetWindowRect(hwnd, &mut outer) == 0
                || bounds.position != Some((outer.left, outer.top))
                || bounds.size != (client.right as u32, client.bottom as u32)
            {
                return None;
            }

            let (w, h) = (client.right, client.bottom);
            let area = w.checked_mul(h)?;
            if w <= 0 || h <= 0 || area > 24_000_000 {
                return None;
            }
            let dc = CreateCompatibleDC(null_mut());
            if dc.is_null() {
                return None;
            }
            let mut info = BITMAPINFO::default();
            info.bmiHeader = BITMAPINFOHEADER {
                biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
                biWidth: w,
                biHeight: -h,
                biPlanes: 1,
                biBitCount: 32,
                biCompression: BI_RGB,
                ..Default::default()
            };
            let mut data: *mut c_void = null_mut();
            let bitmap = CreateDIBSection(dc, &info, DIB_RGB_COLORS, &mut data, null_mut(), 0);
            let mut pixels = None;
            if !bitmap.is_null() && !data.is_null() {
                let old = SelectObject(dc, bitmap);
                if !old.is_null() {
                    if PrintWindow(hwnd, dc, PW_CLIENTONLY | PW_RENDERFULLCONTENT) != 0 {
                        GdiFlush();
                        let bgra = std::slice::from_raw_parts(data.cast::<u8>(), area as usize * 4);
                        // Drivers may return a blank surface even after reporting success.
                        if bgra.chunks_exact(4).any(|pixel| pixel[..3] != bgra[..3]) {
                            let mut rgba = bgra.to_vec();
                            for pixel in rgba.chunks_exact_mut(4) {
                                pixel.swap(0, 2);
                                pixel[3] = 255;
                            }
                            pixels = Some(rgba);
                        }
                    }
                    SelectObject(dc, old);
                }
                DeleteObject(bitmap);
            }
            DeleteDC(dc);
            ImageData::new(w as u32, h as u32, pixels?)
                .ok()
                .map(Arc::new)
        }
    }
}
