// Leo v13.1 On-Device Zero-Laptop IndigoHID + UniversalHID C FFI Bridge
// Compiles directly into libidevice_ffi.a for aarch64-apple-ios over 10.7.0.1 loopback!
// Hardened with strict Tokio timeouts so workerQueue can NEVER deadlock, and uses exact
// empty keyboard HID reports (matching pymobiledevice3) instead of resetGestureState.

use std::ptr::null_mut;
use std::time::Duration;

use crate::{
    IdeviceFfiError,
    core_device_proxy::AdapterHandle,
    dvt::remote_server::RemoteServerHandle,
    ffi_err,
    rsd::RsdHandshakeHandle,
    run_sync_local,
};
use idevice::{
    IdeviceError, ReadWrite, RsdService as _,
    dvt::{
        process_control::ProcessControlClient,
        screenshot::ScreenshotClient,
    },
    services::core_device::hid::{
        ButtonState, DigitizerEdge, DigitizerEventType, DigitizerTarget,
        IndigoHidClient, KeyboardUsage, MainKeyboardService, UniversalHidServiceClient,
    },
};

pub struct LeoIndigoHidHandle(pub IndigoHidClient<Box<dyn ReadWrite>>);

pub struct LeoUhidKeyboardHandle {
    pub client: UniversalHidServiceClient<Box<dyn ReadWrite>>,
    pub keyboard: MainKeyboardService,
}

async fn with_timeout<T, F>(ms: u64, label: &str, fut: F) -> Result<T, IdeviceError>
where
    F: std::future::Future<Output = Result<T, IdeviceError>>,
{
    match tokio::time::timeout(Duration::from_millis(ms), fut).await {
        Ok(res) => res,
        Err(_) => Err(IdeviceError::InternalError(format!(
            "leo_hid timeout ({ms}ms) in {label}"
        ))),
    }
}

fn uhid_err<E: std::fmt::Debug>(ctx: &str, err: E) -> IdeviceError {
    IdeviceError::InternalError(format!("uhid {ctx}: {err:?}"))
}

fn edge_from_u8(raw: u8) -> DigitizerEdge {
    match raw {
        1 => DigitizerEdge::Top,
        2 => DigitizerEdge::Left,
        3 => DigitizerEdge::Bottom,
        4 => DigitizerEdge::Right,
        _ => DigitizerEdge::None,
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn leo_indigo_connect_rsd(
    provider: *mut AdapterHandle,
    handshake: *mut RsdHandshakeHandle,
    handle: *mut *mut LeoIndigoHidHandle,
) -> *mut IdeviceFfiError {
    if provider.is_null() || handshake.is_null() || handle.is_null() {
        return ffi_err!(IdeviceError::FfiInvalidArg);
    }
    let res: Result<IndigoHidClient<Box<dyn ReadWrite>>, IdeviceError> = run_sync_local(async move {
        let provider_ref = unsafe { &mut (*provider).0 };
        let handshake_ref = unsafe { &mut (*handshake).0 };
        with_timeout(
            2400,
            "indigo_connect_rsd",
            IndigoHidClient::connect_rsd(provider_ref, handshake_ref),
        )
        .await
    });
    match res {
        Ok(c) => {
            unsafe { *handle = Box::into_raw(Box::new(LeoIndigoHidHandle(c))) };
            null_mut()
        }
        Err(e) => ffi_err!(e),
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn leo_indigo_free(handle: *mut LeoIndigoHidHandle) {
    if !handle.is_null() {
        let _ = unsafe { Box::from_raw(handle) };
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn leo_indigo_tap(
    handle: *mut LeoIndigoHidHandle,
    x: f64,
    y: f64,
    hold_ms: u32,
) -> *mut IdeviceFfiError {
    if handle.is_null() {
        return ffi_err!(IdeviceError::FfiInvalidArg);
    }
    let cx = x.clamp(0.0, 1.0);
    let cy = y.clamp(0.0, 1.0);
    let hold = hold_ms.clamp(20, 2500) as u64;
    let res: Result<(), IdeviceError> = run_sync_local(async move {
        let client = unsafe { &mut (*handle).0 };
        with_timeout(hold + 2500, "indigo_tap", async {
            client
                .send_digitizer(
                    (cx, cy),
                    None,
                    DigitizerEventType::Start,
                    DigitizerEdge::None,
                    DigitizerTarget::MainScreen,
                )
                .await?;
            tokio::time::sleep(Duration::from_millis(hold)).await;
            client
                .send_digitizer(
                    (cx, cy),
                    None,
                    DigitizerEventType::End,
                    DigitizerEdge::None,
                    DigitizerTarget::MainScreen,
                )
                .await?;
            Ok(())
        })
        .await
    });
    match res {
        Ok(()) => null_mut(),
        Err(e) => ffi_err!(e),
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn leo_indigo_drag(
    handle: *mut LeoIndigoHidHandle,
    x1: f64,
    y1: f64,
    x2: f64,
    y2: f64,
    steps: u32,
    duration_ms: u32,
    edge: u8,
) -> *mut IdeviceFfiError {
    if handle.is_null() {
        return ffi_err!(IdeviceError::FfiInvalidArg);
    }
    let sx = x1.clamp(0.0, 1.0);
    let sy = y1.clamp(0.0, 1.0);
    let ex = x2.clamp(0.0, 1.0);
    let ey = y2.clamp(0.0, 1.0);
    let total_steps = steps.clamp(2, 40);
    let dur = duration_ms.clamp(40, 2000) as u64;
    let step_delay = (dur / (total_steps as u64)).max(6);
    let edge_enum = edge_from_u8(edge);

    let res: Result<(), IdeviceError> = run_sync_local(async move {
        let client = unsafe { &mut (*handle).0 };
        with_timeout(dur + 3500, "indigo_drag", async {
            for i in 0..=total_steps {
                let t = (i as f64) / (total_steps as f64);
                let px = sx + (ex - sx) * t;
                let py = sy + (ey - sy) * t;
                let ev = if i == 0 {
                    DigitizerEventType::Start
                } else {
                    DigitizerEventType::Position
                };
                if i > 0 {
                    tokio::time::sleep(Duration::from_millis(step_delay)).await;
                }
                client
                    .send_digitizer((px, py), None, ev, edge_enum, DigitizerTarget::MainScreen)
                    .await?;
            }
            client
                .send_digitizer(
                    (ex, ey),
                    None,
                    DigitizerEventType::End,
                    edge_enum,
                    DigitizerTarget::MainScreen,
                )
                .await?;
            Ok(())
        })
        .await
    });
    match res {
        Ok(()) => null_mut(),
        Err(e) => ffi_err!(e),
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn leo_indigo_button(
    handle: *mut LeoIndigoHidHandle,
    usage_page: u64,
    usage_code: u64,
    hold_ms: u32,
) -> *mut IdeviceFfiError {
    if handle.is_null() {
        return ffi_err!(IdeviceError::FfiInvalidArg);
    }
    let hold = hold_ms.clamp(30, 1500) as u64;
    let res: Result<(), IdeviceError> = run_sync_local(async move {
        let client = unsafe { &mut (*handle).0 };
        with_timeout(hold + 2500, "indigo_button", async {
            client
                .send_button(usage_page, usage_code, ButtonState::Down)
                .await?;
            tokio::time::sleep(Duration::from_millis(hold)).await;
            client
                .send_button(usage_page, usage_code, ButtonState::Up)
                .await?;
            Ok(())
        })
        .await
    });
    match res {
        Ok(()) => null_mut(),
        Err(e) => ffi_err!(e),
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn leo_uhid_connect_rsd(
    provider: *mut AdapterHandle,
    handshake: *mut RsdHandshakeHandle,
    handle: *mut *mut LeoUhidKeyboardHandle,
) -> *mut IdeviceFfiError {
    if provider.is_null() || handshake.is_null() || handle.is_null() {
        return ffi_err!(IdeviceError::FfiInvalidArg);
    }
    let res: Result<LeoUhidKeyboardHandle, IdeviceError> = run_sync_local(async move {
        let provider_ref = unsafe { &mut (*provider).0 };
        let handshake_ref = unsafe { &mut (*handshake).0 };
        with_timeout(2400, "uhid_connect_rsd", async {
            let mut client =
                UniversalHidServiceClient::connect_rsd(provider_ref, handshake_ref).await?;
            let keyboard = client
                .create_main_keyboard()
                .await
                .map_err(|e| uhid_err("create_main_keyboard", e))?;
            tokio::time::sleep(Duration::from_millis(160)).await;
            Ok(LeoUhidKeyboardHandle { client, keyboard })
        })
        .await
    });
    match res {
        Ok(h) => {
            unsafe { *handle = Box::into_raw(Box::new(h)) };
            null_mut()
        }
        Err(e) => ffi_err!(e),
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn leo_uhid_free(handle: *mut LeoUhidKeyboardHandle) {
    if !handle.is_null() {
        let _ = unsafe { Box::from_raw(handle) };
    }
}

async fn release_keys(h: &mut LeoUhidKeyboardHandle) -> Result<(), IdeviceError> {
    h.client
        .set_main_keyboard_usages(&mut h.keyboard, std::iter::empty::<KeyboardUsage>())
        .await
        .map_err(|e| uhid_err("release_keys", e))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn leo_uhid_paste(
    handle: *mut LeoUhidKeyboardHandle,
    press_enter: bool,
) -> *mut IdeviceFfiError {
    if handle.is_null() {
        return ffi_err!(IdeviceError::FfiInvalidArg);
    }
    let res: Result<(), IdeviceError> = run_sync_local(async move {
        let h = unsafe { &mut *handle };
        with_timeout(2500, "uhid_paste", async {
            let cmd = KeyboardUsage::new(0xE3).map_err(|e| uhid_err("cmd", e))?;
            let key_v = KeyboardUsage::new(0x19).map_err(|e| uhid_err("key_v", e))?;
            h.client
                .set_main_keyboard_usages(&mut h.keyboard, [cmd, key_v])
                .await
                .map_err(|e| uhid_err("paste_down", e))?;
            tokio::time::sleep(Duration::from_millis(45)).await;
            release_keys(h).await?;
            if press_enter {
                tokio::time::sleep(Duration::from_millis(60)).await;
                let ret = KeyboardUsage::new(0x28).map_err(|e| uhid_err("ret", e))?;
                h.client
                    .set_main_keyboard_usages(&mut h.keyboard, [ret])
                    .await
                    .map_err(|e| uhid_err("enter_down", e))?;
                tokio::time::sleep(Duration::from_millis(40)).await;
                release_keys(h).await?;
            }
            Ok(())
        })
        .await
    });
    match res {
        Ok(()) => null_mut(),
        Err(e) => ffi_err!(e),
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn leo_uhid_key(
    handle: *mut LeoUhidKeyboardHandle,
    hid_usage_code: u16,
) -> *mut IdeviceFfiError {
    if handle.is_null() {
        return ffi_err!(IdeviceError::FfiInvalidArg);
    }
    let res: Result<(), IdeviceError> = run_sync_local(async move {
        let h = unsafe { &mut *handle };
        with_timeout(2500, "uhid_key", async {
            let key = KeyboardUsage::new(hid_usage_code).map_err(|e| uhid_err("key", e))?;
            h.client
                .set_main_keyboard_usages(&mut h.keyboard, [key])
                .await
                .map_err(|e| uhid_err("key_down", e))?;
            tokio::time::sleep(Duration::from_millis(45)).await;
            release_keys(h).await?;
            Ok(())
        })
        .await
    });
    match res {
        Ok(()) => null_mut(),
        Err(e) => ffi_err!(e),
    }
}

fn ascii_byte_to_hid(b: u8) -> Option<(u16, bool)> {
    match b {
        b'a'..=b'z' => Some((0x04 + (b - b'a') as u16, false)),
        b'A'..=b'Z' => Some((0x04 + (b - b'A') as u16, true)),
        b'1'..=b'9' => Some((0x1E + (b - b'1') as u16, false)),
        b'0' => Some((0x27, false)),
        b'\n' => Some((0x28, false)),
        b' ' => Some((0x2C, false)),
        b'-' => Some((0x2D, false)),
        b'_' => Some((0x2D, true)),
        b'=' => Some((0x2E, false)),
        b'+' => Some((0x2E, true)),
        b'[' => Some((0x2F, false)),
        b'{' => Some((0x2F, true)),
        b']' => Some((0x30, false)),
        b'}' => Some((0x30, true)),
        b'\\' => Some((0x31, false)),
        b'|' => Some((0x31, true)),
        b';' => Some((0x33, false)),
        b':' => Some((0x33, true)),
        b'\'' => Some((0x34, false)),
        b'"' => Some((0x34, true)),
        b'`' => Some((0x35, false)),
        b'~' => Some((0x35, true)),
        b',' => Some((0x36, false)),
        b'<' => Some((0x36, true)),
        b'.' => Some((0x37, false)),
        b'>' => Some((0x37, true)),
        b'/' => Some((0x38, false)),
        b'?' => Some((0x38, true)),
        b'!' => Some((0x1E, true)),
        b'@' => Some((0x1F, true)),
        b'#' => Some((0x20, true)),
        b'$' => Some((0x21, true)),
        b'%' => Some((0x22, true)),
        b'^' => Some((0x23, true)),
        b'&' => Some((0x24, true)),
        b'*' => Some((0x25, true)),
        b'(' => Some((0x26, true)),
        b')' => Some((0x27, true)),
        _ => None,
    }
}

/// Deterministic fast ASCII HID typing for iOS 16-26 (zero Cmd+V reliance, ~14ms/char, hard timeout).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn leo_uhid_type_ascii(
    handle: *mut LeoUhidKeyboardHandle,
    text_cstr: *const std::os::raw::c_char,
    press_enter: bool,
) -> *mut IdeviceFfiError {
    if handle.is_null() || text_cstr.is_null() {
        return ffi_err!(IdeviceError::FfiInvalidArg);
    }
    let text = match unsafe { std::ffi::CStr::from_ptr(text_cstr) }.to_str() {
        Ok(s) => s.to_owned(),
        Err(_) => return ffi_err!(IdeviceError::FfiInvalidArg),
    };
    let timeout_ms = ((text.len() as u64) * 35 + 3500).min(12_000);
    let res: Result<(), IdeviceError> = run_sync_local(async move {
        let h = unsafe { &mut *handle };
        with_timeout(timeout_ms, "uhid_type_ascii", async {
            let lshift = KeyboardUsage::new(0xE1).map_err(|e| uhid_err("lshift", e))?;
            for b in text.bytes() {
                if let Some((code, shifted)) = ascii_byte_to_hid(b) {
                    let key = KeyboardUsage::new(code).map_err(|e| uhid_err("char", e))?;
                    if shifted {
                        // iOS backboardd requires Shift to be registered ~10ms before the shifted key!
                        h.client
                            .set_main_keyboard_usages(&mut h.keyboard, [lshift])
                            .await
                            .map_err(|e| uhid_err("shift_pre", e))?;
                        tokio::time::sleep(Duration::from_millis(10)).await;
                        h.client
                            .set_main_keyboard_usages(&mut h.keyboard, [lshift, key])
                            .await
                            .map_err(|e| uhid_err("shift_down", e))?;
                        tokio::time::sleep(Duration::from_millis(14)).await;
                    } else {
                        h.client
                            .set_main_keyboard_usages(&mut h.keyboard, [key])
                            .await
                            .map_err(|e| uhid_err("key_down", e))?;
                        tokio::time::sleep(Duration::from_millis(10)).await;
                    }
                    release_keys(h).await?;
                    tokio::time::sleep(Duration::from_millis(10)).await;
                }
            }
            if press_enter {
                tokio::time::sleep(Duration::from_millis(120)).await;
                let ret = KeyboardUsage::new(0x28).map_err(|e| uhid_err("ret", e))?;
                h.client
                    .set_main_keyboard_usages(&mut h.keyboard, [ret])
                    .await
                    .map_err(|e| uhid_err("enter_down", e))?;
                tokio::time::sleep(Duration::from_millis(45)).await;
                release_keys(h).await?;
            }
            Ok(())
        })
        .await
    });
    match res {
        Ok(()) => null_mut(),
        Err(e) => ffi_err!(e),
    }
}

/// Fast repeated HID key press (for clear_text Backspace burst & surgical Left/Right arrow edits!).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn leo_uhid_key_repeat(
    handle: *mut LeoUhidKeyboardHandle,
    hid_usage_code: u16,
    count: u32,
    hold_ms: u32,
    gap_ms: u32,
) -> *mut IdeviceFfiError {
    if handle.is_null() {
        return ffi_err!(IdeviceError::FfiInvalidArg);
    }
    let repeats = count.min(180);
    let hold = hold_ms.clamp(8, 2500) as u64;
    let gap = gap_ms.clamp(8, 200) as u64;
    let timeout_ms = ((repeats as u64) * (hold + gap) + 3000).min(10_000);
    let res: Result<(), IdeviceError> = run_sync_local(async move {
        let h = unsafe { &mut *handle };
        with_timeout(timeout_ms, "uhid_key_repeat", async {
            let key = KeyboardUsage::new(hid_usage_code).map_err(|e| uhid_err("rep_key", e))?;
            for _ in 0..repeats {
                h.client
                    .set_main_keyboard_usages(&mut h.keyboard, [key])
                    .await
                    .map_err(|e| uhid_err("rep_down", e))?;
                tokio::time::sleep(Duration::from_millis(hold)).await;
                release_keys(h).await?;
                tokio::time::sleep(Duration::from_millis(gap)).await;
            }
            Ok(())
        })
        .await
    });
    match res {
        Ok(()) => null_mut(),
        Err(e) => ffi_err!(e),
    }
}


/// Timeout-protected DVT Screenshot over RemoteServerClient (eliminates aliased &mut UB & permanent hangs!).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn leo_dvt_screenshot(
    server: *mut RemoteServerHandle,
    data: *mut *mut u8,
    len: *mut usize,
) -> *mut IdeviceFfiError {
    if server.is_null() || data.is_null() || len.is_null() {
        return ffi_err!(IdeviceError::FfiInvalidArg);
    }
    let res: Result<Vec<u8>, IdeviceError> = run_sync_local(async move {
        let srv = unsafe { &mut (*server).0 };
        with_timeout(4000, "dvt_screenshot", async {
            let mut client = ScreenshotClient::new(srv).await?;
            client.take_screenshot().await
        })
        .await
    });
    match res {
        Ok(bytes) => {
            let mut boxed = bytes.into_boxed_slice();
            unsafe {
                *data = boxed.as_mut_ptr();
                *len = boxed.len();
            }
            std::mem::forget(boxed);
            null_mut()
        }
        Err(e) => ffi_err!(e),
    }
}

/// Timeout-protected DVT ProcessControl Launch over RemoteServerClient (eliminates aliased &mut UB & permanent hangs!).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn leo_dvt_launch_app(
    server: *mut RemoteServerHandle,
    bundle_id: *const std::os::raw::c_char,
    pid: *mut u64,
) -> *mut IdeviceFfiError {
    if server.is_null() || bundle_id.is_null() || pid.is_null() {
        return ffi_err!(IdeviceError::FfiInvalidArg);
    }
    let bid = match unsafe { std::ffi::CStr::from_ptr(bundle_id) }.to_str() {
        Ok(s) => s.to_owned(),
        Err(_) => return ffi_err!(IdeviceError::FfiInvalidArg),
    };
    let res: Result<u64, IdeviceError> = run_sync_local(async move {
        let srv = unsafe { &mut (*server).0 };
        with_timeout(4500, "dvt_launch_app", async {
            let mut client = ProcessControlClient::new(srv).await?;
            client.launch_app(bid, None, None, false, false).await
        })
        .await
    });
    match res {
        Ok(launched_pid) => {
            unsafe { *pid = launched_pid };
            null_mut()
        }
        Err(e) => ffi_err!(e),
    }
}
