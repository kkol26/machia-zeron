//! Windows notification-area access to the main window.

use std::{io, mem::size_of, ptr::null_mut, rc::Rc};

use windows_sys::Win32::{
    Foundation::{ERROR_CLASS_ALREADY_EXISTS, HWND, LPARAM, LRESULT, POINT, RECT, WPARAM},
    System::LibraryLoader::GetModuleHandleW,
    UI::{
        Shell::{
            NIF_ICON, NIF_MESSAGE, NIF_SHOWTIP, NIF_TIP, NIM_ADD, NIM_DELETE, NIM_SETFOCUS,
            NIM_SETVERSION, NIN_SELECT, NOTIFYICON_VERSION_4, NOTIFYICONDATAW,
            NOTIFYICONIDENTIFIER, Shell_NotifyIconGetRect, Shell_NotifyIconW,
        },
        WindowsAndMessaging::{
            AppendMenuW, CreatePopupMenu, CreateWindowExW, DefWindowProcW, DestroyMenu,
            DestroyWindow, GWLP_USERDATA, GetCursorPos, GetSystemMetrics, GetWindowLongPtrW, HICON,
            IMAGE_ICON, LR_SHARED, LoadImageW, MF_STRING, PostMessageW, RegisterClassW,
            RegisterWindowMessageW, SM_CXSMICON, SM_CYSMICON, SetForegroundWindow,
            SetWindowLongPtrW, TPM_NONOTIFY, TPM_RETURNCMD, TPM_RIGHTBUTTON, TrackPopupMenu,
            WM_APP, WM_CONTEXTMENU, WM_NULL, WM_USER, WNDCLASSW, WS_POPUP,
        },
    },
};
use windows_sys::w;
use zgx_desktop::{WindowContext, WindowHandle};

const TRAY_EVENT: u32 = WM_APP + 1;
const ICON_ID: u32 = 1;
const OPEN: u32 = 1;
const QUIT: u32 = 2;
// Shell's NIN_KEYSELECT macro is absent from windows-sys.
const NIN_KEYSELECT: u32 = WM_USER + 1;

pub fn install(cx: &mut WindowContext) {
    let windows = cx.windows.clone();
    let tray = match Tray::new(cx.window.clone(), move || windows.quit()) {
        Ok(tray) => tray,
        Err(error) => {
            eprintln!("zeron-zgx: Windows notification area: {error}");
            return;
        }
    };
    let window = cx.window.clone();
    cx.on_close_requested(move || {
        window.set_visible(false);
        false
    });
    cx.on_closed(move || drop(tray));
}

struct TrayState {
    window: WindowHandle,
    quit: Box<dyn Fn()>,
    icon: HICON,
    taskbar_created: u32,
}

struct Tray {
    hwnd: HWND,
    // The callback window borrows this allocation through GWLP_USERDATA.
    _state: Rc<TrayState>,
}

impl Tray {
    fn new(window: WindowHandle, quit: impl Fn() + 'static) -> io::Result<Self> {
        // SAFETY: called on the desktop event-loop thread. The class and resource
        // strings are static and the shared icon lives with the module.
        unsafe {
            let instance = GetModuleHandleW(std::ptr::null());
            let class = WNDCLASSW {
                lpfnWndProc: Some(window_proc),
                hInstance: instance,
                lpszClassName: w!("MachiaTrayWindow"),
                ..Default::default()
            };
            if RegisterClassW(&class) == 0 {
                let error = io::Error::last_os_error();
                if error.raw_os_error() != Some(ERROR_CLASS_ALREADY_EXISTS as i32) {
                    return Err(error);
                }
            }
            let icon = LoadImageW(
                instance,
                1usize as *const u16, // Resource ID in dist/windows/zeron.rc.
                IMAGE_ICON,
                GetSystemMetrics(SM_CXSMICON),
                GetSystemMetrics(SM_CYSMICON),
                LR_SHARED,
            );
            if icon.is_null() {
                return Err(io::Error::last_os_error());
            }
            let state = Rc::new(TrayState {
                window,
                quit: Box::new(quit),
                icon,
                taskbar_created: RegisterWindowMessageW(w!("TaskbarCreated")),
            });
            // A hidden top-level window receives Explorer's TaskbarCreated broadcast.
            let hwnd = CreateWindowExW(
                0,
                class.lpszClassName,
                w!("Machia tray"),
                WS_POPUP,
                0,
                0,
                0,
                0,
                null_mut(),
                null_mut(),
                instance,
                std::ptr::null(),
            );
            if hwnd.is_null() {
                return Err(io::Error::last_os_error());
            }
            SetWindowLongPtrW(hwnd, GWLP_USERDATA, Rc::as_ptr(&state) as isize);
            let tray = Self {
                hwnd,
                _state: state,
            };
            if !add_icon(hwnd, icon) {
                return Err(io::Error::other(
                    "could not register the tray icon with Explorer",
                ));
            }
            Ok(tray)
        }
    }
}

impl Drop for Tray {
    fn drop(&mut self) {
        // SAFETY: the callback state remains alive until after the window is
        // destroyed. Clear the pointer before calling back into the shell.
        unsafe {
            SetWindowLongPtrW(self.hwnd, GWLP_USERDATA, 0);
            Shell_NotifyIconW(NIM_DELETE, &icon_data(self.hwnd));
            DestroyWindow(self.hwnd);
        }
    }
}

fn icon_data(hwnd: HWND) -> NOTIFYICONDATAW {
    NOTIFYICONDATAW {
        cbSize: size_of::<NOTIFYICONDATAW>() as u32,
        hWnd: hwnd,
        uID: ICON_ID,
        ..Default::default()
    }
}

fn add_icon(hwnd: HWND, icon: HICON) -> bool {
    let mut data = icon_data(hwnd);
    data.uFlags = NIF_ICON | NIF_MESSAGE | NIF_TIP | NIF_SHOWTIP;
    data.uCallbackMessage = TRAY_EVENT;
    data.hIcon = icon;
    for (slot, unit) in data.szTip.iter_mut().zip("Machia".encode_utf16()) {
        *slot = unit;
    }
    // SAFETY: data is initialized and its window and icon are valid on this thread.
    unsafe {
        if Shell_NotifyIconW(NIM_ADD, &data) == 0 {
            return false;
        }
        data.Anonymous.uVersion = NOTIFYICON_VERSION_4;
        if Shell_NotifyIconW(NIM_SETVERSION, &data) == 0 {
            Shell_NotifyIconW(NIM_DELETE, &data);
            return false;
        }
    }
    true
}

fn show(window: &WindowHandle) {
    window.set_visible(true);
    window.set_minimized(false);
    window.request_focus();
}

unsafe extern "system" fn window_proc(
    hwnd: HWND,
    message: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    // SAFETY: userdata is either null or points to the owning Tray's state.
    // The popup menu can dispatch messages, so borrow state again after it closes.
    unsafe {
        let state = GetWindowLongPtrW(hwnd, GWLP_USERDATA) as *const TrayState;
        if let Some(state) = state.as_ref() {
            if state.taskbar_created != 0 && message == state.taskbar_created {
                add_icon(hwnd, state.icon);
                return 0;
            }
            if message == TRAY_EVENT {
                match (lparam as u32) & 0xffff {
                    NIN_SELECT | NIN_KEYSELECT => show(&state.window),
                    WM_CONTEXTMENU => {
                        let command = tray_menu(hwnd);
                        let state = GetWindowLongPtrW(hwnd, GWLP_USERDATA) as *const TrayState;
                        if let Some(state) = state.as_ref() {
                            match command {
                                OPEN => show(&state.window),
                                QUIT => (state.quit)(),
                                _ => {
                                    Shell_NotifyIconW(NIM_SETFOCUS, &icon_data(hwnd));
                                }
                            }
                        }
                    }
                    _ => {}
                }
                return 0;
            }
        }
        DefWindowProcW(hwnd, message, wparam, lparam)
    }
}

fn tray_menu(hwnd: HWND) -> u32 {
    // SAFETY: this runs on the owning thread with a live callback window.
    unsafe {
        let menu = CreatePopupMenu();
        if menu.is_null() {
            return 0;
        }
        let identifier = NOTIFYICONIDENTIFIER {
            cbSize: size_of::<NOTIFYICONIDENTIFIER>() as u32,
            hWnd: hwnd,
            uID: ICON_ID,
            ..Default::default()
        };
        let mut rect = RECT::default();
        let mut point = POINT::default();
        let positioned = if Shell_NotifyIconGetRect(&identifier, &mut rect) >= 0 {
            point = POINT {
                x: rect.left,
                y: rect.top,
            };
            true
        } else {
            GetCursorPos(&mut point) != 0
        };
        let command = if AppendMenuW(menu, MF_STRING, OPEN as usize, w!("Open Machia")) != 0
            && AppendMenuW(menu, MF_STRING, QUIT as usize, w!("Quit Machia")) != 0
            && positioned
        {
            SetForegroundWindow(hwnd);
            let selected = TrackPopupMenu(
                menu,
                TPM_RETURNCMD | TPM_NONOTIFY | TPM_RIGHTBUTTON,
                point.x,
                point.y,
                0,
                hwnd,
                std::ptr::null(),
            );
            PostMessageW(hwnd, WM_NULL, 0, 0);
            selected as u32
        } else {
            0
        };
        DestroyMenu(menu);
        command
    }
}
