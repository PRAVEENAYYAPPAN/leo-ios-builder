// Leo v13.0 On-Device Zero-Laptop IndigoHID + UniversalHID C FFI Bridge
// Compiles directly into libidevice_ffi.a for aarch64-apple-ios over 10.7.0.1 loopback!

use std::ptr::null_mut;
use std::time::Duration;

use crate::{
    IdeviceFfiError,
    core_device_proxy::AdapterHandle,
    ffi_err,
    rsd::RsdHandshakeHandle,
    run_sync_local,
};
use idevice::{
    IdeviceError, ReadWrite, RsdService as _,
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
        IndigoHidClient::connect_rsd(provider_ref, handshake_ref).await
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
    let step_delay = (duration_ms.clamp(40, 2000) / total_steps).max(6) as u64;
    let edge_enum = edge_from_u8(edge);

    let res: Result<(), IdeviceError> = run_sync_local(async move {
        let client = unsafe { &mut (*handle).0 };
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
        client
            .send_button(usage_page, usage_code, ButtonState::Down)
            .await?;
        tokio::time::sleep(Duration::from_millis(hold)).await;
        client
            .send_button(usage_page, usage_code, ButtonState::Up)
            .await?;
        Ok(())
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
        let mut client = UniversalHidServiceClient::connect_rsd(provider_ref, handshake_ref).await?;
        let keyboard = client
            .create_main_keyboard()
            .await
            .map_err(|_| IdeviceError::FfiInvalidArg)?;
        tokio::time::sleep(Duration::from_millis(180)).await;
        Ok(LeoUhidKeyboardHandle { client, keyboard })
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
        let cmd = KeyboardUsage::new(0xE3).map_err(|_| IdeviceError::FfiInvalidArg)?;
        let key_v = KeyboardUsage::new(0x19).map_err(|_| IdeviceError::FfiInvalidArg)?;
        h.client
            .set_main_keyboard_usages(&mut h.keyboard, [cmd, key_v])
            .await
            .map_err(|_| IdeviceError::FfiInvalidArg)?;
        tokio::time::sleep(Duration::from_millis(45)).await;
        h.client
            .reset_main_keyboard(&mut h.keyboard)
            .await
            .map_err(|_| IdeviceError::FfiInvalidArg)?;
        if press_enter {
            tokio::time::sleep(Duration::from_millis(60)).await;
            let ret = KeyboardUsage::new(0x28).map_err(|_| IdeviceError::FfiInvalidArg)?;
            h.client
                .set_main_keyboard_usages(&mut h.keyboard, [ret])
                .await
                .map_err(|_| IdeviceError::FfiInvalidArg)?;
            tokio::time::sleep(Duration::from_millis(40)).await;
            h.client
                .reset_main_keyboard(&mut h.keyboard)
                .await
                .map_err(|_| IdeviceError::FfiInvalidArg)?;
        }
        Ok(())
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
        let key = KeyboardUsage::new(hid_usage_code).map_err(|_| IdeviceError::FfiInvalidArg)?;
        h.client
            .set_main_keyboard_usages(&mut h.keyboard, [key])
            .await
            .map_err(|_| IdeviceError::FfiInvalidArg)?;
        tokio::time::sleep(Duration::from_millis(45)).await;
        h.client
            .reset_main_keyboard(&mut h.keyboard)
            .await
            .map_err(|_| IdeviceError::FfiInvalidArg)?;
        Ok(())
    });
    match res {
        Ok(()) => null_mut(),
        Err(e) => ffi_err!(e),
    }
}
