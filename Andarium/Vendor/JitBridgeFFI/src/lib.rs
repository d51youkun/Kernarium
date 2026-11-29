// SPDX-License-Identifier: MIT

use std::ffi::{c_char, c_void, CStr, CString};
use std::net::{IpAddr, SocketAddr};
use std::ptr;
use std::time::Duration;

use idevice::core_device_proxy::CoreDeviceProxy;
use idevice::debug_proxy::{DebugProxyClient, DebugserverCommand};
use idevice::dvt::process_control::ProcessControlClient;
use idevice::dvt::remote_server::RemoteServerClient;
use idevice::pairing_file::PairingFile;
use idevice::provider::TcpProvider;
use idevice::remote_pairing::{PairableHost, PairableHostInfo, RpPairingFile, RpPairingSocket};
use idevice::rsd::RsdHandshake;
use idevice::{IdeviceService, ReadWrite, RsdService};
use tokio::net::TcpListener;

pub type JitBridgeReadyCb = Option<
    extern "C" fn(
        ctx: *mut c_void,
        service_id: *const c_char,
        port: u16,
        txt_keys: *const *const c_char,
        txt_vals: *const *const c_char,
        txt_count: usize,
    ),
>;

pub type JitBridgePinCb = Option<extern "C" fn(pin: *const c_char, ctx: *mut c_void)>;
pub type JitBridgeCancelledCb = Option<extern "C" fn(ctx: *mut c_void) -> i32>;

#[repr(C)]
pub struct JitBridgePairResult {
    pub error: *mut c_char,
    pub device_name: *mut c_char,
    pub device_model: *mut c_char,
    pub device_udid: *mut c_char,
    pub pairing_file_path: *mut c_char,
}

impl JitBridgePairResult {
    fn empty() -> Self {
        Self {
            error: ptr::null_mut(),
            device_name: ptr::null_mut(),
            device_model: ptr::null_mut(),
            device_udid: ptr::null_mut(),
            pairing_file_path: ptr::null_mut(),
        }
    }
}

fn cstr(s: impl Into<Vec<u8>>) -> *mut c_char {
    CString::new(s).unwrap_or_default().into_raw()
}

struct Callbacks {
    ready: JitBridgeReadyCb,
    pin: JitBridgePinCb,
    ctx: *mut c_void,
}

unsafe impl Send for Callbacks {}

unsafe fn opt_str(p: *const c_char, default: &str) -> String {
    if p.is_null() {
        return default.to_string();
    }
    match CStr::from_ptr(p).to_str() {
        Ok(s) if !s.is_empty() => s.to_string(),
        _ => default.to_string(),
    }
}

#[no_mangle]
pub unsafe extern "C" fn jit_bridge_pair_host(
    bind_addr: *const c_char,
    port: u16,
    name: *const c_char,
    model: *const c_char,
    out_path: *const c_char,
    ready_cb: JitBridgeReadyCb,
    pin_cb: JitBridgePinCb,
    cancelled_cb: JitBridgeCancelledCb,
    ctx: *mut c_void,
    out: *mut JitBridgePairResult,
) -> i32 {
    if out.is_null() {
        return 2;
    }
    *out = JitBridgePairResult::empty();

    let bind_addr = opt_str(bind_addr, "0.0.0.0");
    let name = opt_str(name, "Andarium");
    let model = opt_str(model, "Mac17,7");
    let out_path = opt_str(out_path, "rp_pairing_file.plist");
    let cbs = Callbacks {
        ready: ready_cb,
        pin: pin_cb,
        ctx,
    };

    let rt = match tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
    {
        Ok(rt) => rt,
        Err(e) => {
            (*out).error = cstr(format!("failed to start runtime: {e}"));
            return 1;
        }
    };

    match rt.block_on(async {
        let pairing = run_pair_host(bind_addr, port, name, model, out_path, cbs);
        tokio::select! {
            result = pairing => result,
            _ = wait_for_cancellation(cancelled_cb, ctx) => Err("Pairing cancelled.".into()),
            _ = tokio::time::sleep(Duration::from_secs(120)) => Err("Pairing timed out.".into()),
        }
    }) {
        Ok((dev_name, dev_model, dev_udid, path)) => {
            (*out).device_name = cstr(dev_name);
            (*out).device_model = cstr(dev_model);
            (*out).device_udid = cstr(dev_udid);
            (*out).pairing_file_path = cstr(path);
            0
        }
        Err(e) => {
            (*out).error = cstr(e);
            1
        }
    }
}

async fn wait_for_cancellation(callback: JitBridgeCancelledCb, ctx: *mut c_void) {
    let Some(callback) = callback else {
        std::future::pending().await
    };
    while callback(ctx) == 0 {
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

async fn run_pair_host(
    bind_addr: String,
    port: u16,
    name: String,
    model: String,
    out_path: String,
    cbs: Callbacks,
) -> Result<(String, String, String, String), String> {
    let ip: IpAddr = bind_addr
        .parse()
        .map_err(|_| "Invalid listener address.".to_string())?;
    let listener = TcpListener::bind(SocketAddr::new(ip, port))
        .await
        .map_err(|e| format!("failed to bind {bind_addr}:{port}: {e}"))?;
    let port = listener
        .local_addr()
        .map_err(|e| format!("no local addr: {e}"))?
        .port();

    let mut pairing_file = RpPairingFile::generate(&name);
    let host_info = PairableHostInfo::generate(&name, &model);
    let service_identifier = pairing_file.identifier.clone();

    emit_ready(&cbs, &service_identifier, port, &host_info);

    let (stream, _peer) = listener
        .accept()
        .await
        .map_err(|e| format!("accept failed: {e}"))?;

    let socket = RpPairingSocket::new_device(stream);
    let mut host = PairableHost::new(socket, host_info);

    let peer = host
        .accept(&mut pairing_file, move |pin| async move {
            if let Some(cb) = cbs.pin {
                if let Ok(c) = CString::new(pin) {
                    cb(c.as_ptr(), cbs.ctx);
                }
            }
        })
        .await
        .map_err(|e| format!("pairing failed: {e}"))?;

    pairing_file
        .write_to_file(&out_path)
        .await
        .map_err(|e| format!("failed to write pairing file: {e}"))?;

    Ok((peer.name, peer.model, peer.remotepairing_udid, out_path))
}

fn emit_ready(cbs: &Callbacks, service_id: &str, port: u16, host_info: &PairableHostInfo) {
    let Some(cb) = cbs.ready else { return };

    let records = host_info.mdns_txt_records(service_id);
    let mut keys: Vec<CString> = Vec::with_capacity(records.len());
    let mut vals: Vec<CString> = Vec::with_capacity(records.len());
    for (k, v) in &records {
        keys.push(CString::new(k.as_str()).unwrap_or_default());
        vals.push(CString::new(v.as_str()).unwrap_or_default());
    }
    let key_ptrs: Vec<*const c_char> = keys.iter().map(|s| s.as_ptr()).collect();
    let val_ptrs: Vec<*const c_char> = vals.iter().map(|s| s.as_ptr()).collect();

    let Ok(id_c) = CString::new(service_id) else {
        return;
    };
    cb(
        cbs.ctx,
        id_c.as_ptr(),
        port,
        key_ptrs.as_ptr(),
        val_ptrs.as_ptr(),
        records.len(),
    );
}

#[repr(C)]
pub struct JitBridgeJitResult {
    pub error: *mut c_char,
    pub pid: u64,
}

impl JitBridgeJitResult {
    fn empty() -> Self {
        Self {
            error: ptr::null_mut(),
            pid: 0,
        }
    }
}

unsafe fn req_str(p: *const c_char) -> Option<String> {
    if p.is_null() {
        return None;
    }
    match CStr::from_ptr(p).to_str() {
        Ok(s) if !s.is_empty() => Some(s.to_string()),
        _ => None,
    }
}

#[no_mangle]
pub unsafe extern "C" fn jit_bridge_enable_jit(
    pairing_file_path: *const c_char,
    device_ip: *const c_char,
    bundle_id: *const c_char,
    out: *mut JitBridgeJitResult,
) -> i32 {
    if out.is_null() {
        return 2;
    }
    *out = JitBridgeJitResult::empty();

    let (Some(pairing_file_path), Some(device_ip), Some(bundle_id)) = (
        req_str(pairing_file_path),
        req_str(device_ip),
        req_str(bundle_id),
    ) else {
        (*out).error = cstr("pairing file path, device IP and bundle ID are required");
        return 2;
    };

    let rt = match tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
    {
        Ok(rt) => rt,
        Err(e) => {
            (*out).error = cstr(format!("failed to start runtime: {e}"));
            return 1;
        }
    };

    match rt.block_on(run_enable_jit(pairing_file_path, device_ip, bundle_id)) {
        Ok(pid) => {
            (*out).pid = pid;
            0
        }
        Err(e) => {
            (*out).error = cstr(e);
            1
        }
    }
}

/// Mirrors idevice's `ffi/examples/enable_jit.c` using the Rust APIs:
/// CoreDeviceProxy tunnel -> software TCP adapter -> RSD handshake ->
/// launch the app suspended via DVT process control -> attach the debug
/// proxy to the new PID and detach, leaving the process traced.
async fn run_enable_jit(
    pairing_file_path: String,
    device_ip: String,
    bundle_id: String,
) -> Result<u64, String> {
    let pairing_file = PairingFile::read_from_file(&pairing_file_path)
        .map_err(|e| format!("failed to read pairing file: {e}"))?;
    let addr: IpAddr = device_ip
        .parse()
        .map_err(|_| "Invalid device IP address.".to_string())?;
    let provider = TcpProvider {
        addr,
        scope_id: None,
        pairing_file,
        label: "AndariumJit".to_string(),
    };

    // CoreDeviceProxy::connect reaches the device through this provider at
    // the lockdown port (62078, LockdownClient::LOCKDOWND_PORT) and upgrades
    // that connection into the device tunnel.
    let proxy = CoreDeviceProxy::connect(&provider)
        .await
        .map_err(|e| format!("failed to connect to CoreDeviceProxy: {e}"))?;
    let rsd_port = proxy.tunnel_info().server_rsd_port;

    let adapter = proxy
        .create_software_tunnel()
        .map_err(|e| format!("failed to create TCP tunnel adapter: {e}"))?;
    let mut adapter = adapter.to_async_handle();

    let rsd_stream = adapter
        .connect(rsd_port)
        .await
        .map_err(|e| format!("failed to connect to RSD port: {e}"))?;
    let mut handshake = RsdHandshake::new(rsd_stream)
        .await
        .map_err(|e| format!("RSD handshake failed: {e}"))?;

    for service in [
        "com.apple.internal.dt.remote.debugproxy",
        "com.apple.instruments.dtservicehub",
    ] {
        if !handshake.services.contains_key(service) {
            return Err(format!("required RSD service not found: {service}"));
        }
    }

    // Launch the app suspended through the DVT remote server.
    let mut remote_server: RemoteServerClient<Box<dyn ReadWrite>> =
        RemoteServerClient::connect_rsd(&mut adapter, &mut handshake)
            .await
            .map_err(|e| format!("failed to connect to DVT remote server: {e}"))?;
    // Consume the server's greeting message, as the idevice tools do.
    remote_server
        .read_message(0)
        .await
        .map_err(|e| format!("failed to read DVT greeting: {e}"))?;

    let pid = {
        let mut process_control = ProcessControlClient::new(&mut remote_server)
            .await
            .map_err(|e| format!("failed to create process control client: {e}"))?;
        process_control
            .launch_app(bundle_id, None, None, true, false)
            .await
            .map_err(|e| format!("failed to launch app: {e}"))?
    };

    // Attach the debugger to the suspended process, then detach so it
    // resumes running with P_TRACED set.
    let mut debug_proxy = DebugProxyClient::connect_rsd(&mut adapter, &mut handshake)
        .await
        .map_err(|e| format!("failed to connect to debug proxy: {e}"))?;
    debug_proxy
        .send_command(DebugserverCommand::new(format!("vAttach;{pid:x}"), Vec::new()))
        .await
        .map_err(|e| format!("failed to attach to process {pid}: {e}"))?;
    debug_proxy
        .send_command(DebugserverCommand::new("D".to_string(), Vec::new()))
        .await
        .map_err(|e| format!("failed to detach from process {pid}: {e}"))?;

    Ok(pid)
}

#[no_mangle]
pub unsafe extern "C" fn jit_bridge_jit_result_free(r: *mut JitBridgeJitResult) {
    if r.is_null() {
        return;
    }
    if !(*r).error.is_null() {
        drop(CString::from_raw((*r).error));
    }
    *r = JitBridgeJitResult::empty();
}

#[no_mangle]
pub unsafe extern "C" fn jit_bridge_pair_result_free(r: *mut JitBridgePairResult) {
    if r.is_null() {
        return;
    }
    for p in [
        (*r).error,
        (*r).device_name,
        (*r).device_model,
        (*r).device_udid,
        (*r).pairing_file_path,
    ] {
        if !p.is_null() {
            drop(CString::from_raw(p));
        }
    }
    *r = JitBridgePairResult::empty();
}

#[cfg(test)]
mod tests {
    use super::*;

    extern "C" fn cancelled(_: *mut c_void) -> i32 {
        1
    }

    #[tokio::test]
    async fn cancellation_is_observed_without_a_peer() {
        assert!(tokio::time::timeout(
            Duration::from_secs(1),
            wait_for_cancellation(Some(cancelled), ptr::null_mut())
        )
        .await
        .is_ok());
    }

    #[tokio::test]
    async fn missing_callback_does_not_cancel() {
        assert!(tokio::time::timeout(
            Duration::from_millis(20),
            wait_for_cancellation(None, ptr::null_mut())
        )
        .await
        .is_err());
    }
}
