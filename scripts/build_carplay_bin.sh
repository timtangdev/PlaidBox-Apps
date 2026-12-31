#!/usr/bin/env bash
# Build PlaidBox Pure-Software Native CarPlay Daemon (`carplay-d`)
# Target: 100% static x86_64-unknown-linux-musl ELF (zero glibc, zero C audio/video/dbus libs)
# Usage: bash scripts/build_carplay_bin.sh [output_path]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
CARS_COMMIT="${CARS_COMMIT:-beb904f90407efe534ef7c57cdb913b3c257728a}"

if [ "${1:-}" != "--internal" ] && [ "${1:-}" != "--patch-only" ]; then
    OUT_BIN="${1:-$REPO_ROOT/apps/carplay.native/bin/carplay-d}"
    OUT_ABS="$(mkdir -p "$(dirname "$OUT_BIN")" && cd "$(dirname "$OUT_BIN")" && pwd)/$(basename "$OUT_BIN")"
    if [ -x "$OUT_ABS" ] && [ "${FORCE_REBUILD:-0}" != "1" ]; then
        echo "carplay-d binary already present: $OUT_ABS ($(ls -lh "$OUT_ABS" | awk '{print $5}'))"
        exit 0
    fi
fi

# Determine whether to compile natively (Linux x86_64) or inside Docker container `tesla-builder` (macOS)
BUILD_IN_DOCKER=0
if [ "${1:-}" != "--internal" ] && [ "${1:-}" != "--patch-only" ] && ( [ "$(uname -s)" != "Linux" ] || [ "$(uname -m)" != "x86_64" ] ); then
    if command -v docker >/dev/null 2>&1 && docker ps --format '{{.Names}}' | grep -qx "tesla-builder"; then
        BUILD_IN_DOCKER=1
    else
        echo "ERROR: Linux x86_64 host or running 'tesla-builder' Docker container required." >&2
        exit 1
    fi
fi

apply_patches() {
    local CARS_DIR="$1"
    cd "$CARS_DIR"
    git checkout -- Cargo.toml crates/cars-platform crates/cars-session crates/cars-usb 2>/dev/null || true

    # 1. Replace `cars-media` with a pure-Rust zero-C stub (all H.264/HEVC decoding runs in Tesla Chromium WebCodecs)
    cat > crates/cars-media/Cargo.toml <<'EOF'
[package]
name = "cars-media"
version.workspace = true
edition.workspace = true
license.workspace = true

[dependencies]
cars-airplay.workspace = true
cars-core.workspace = true
cars-plist.workspace = true
thiserror.workspace = true

[lints]
workspace = true
EOF

    cat > crates/cars-media/src/lib.rs <<'EOF'
use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use cars_airplay::MediaSink;
use cars_core::{Closeable, Diag};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum ScreenKind {
    Main,
    Cluster,
}

#[derive(Debug, thiserror::Error)]
#[error("{0}")]
pub struct MediaError(pub String);

#[derive(Clone, Debug, Default)]
pub struct VideoFrame;

pub trait VideoOutput: Send + Sync {
    fn present(&self, screen: ScreenKind, frame: VideoFrame);
    fn active(&self, screen: ScreenKind, active: bool);
}

pub trait PcmLine: Send + Sync {}
pub trait PcmLineFactory: Send + Sync {}

pub mod lines {
    use super::PcmLineFactory;
    pub struct NullLineFactory;
    impl PcmLineFactory for NullLineFactory {}
}

pub struct CarPlayMediaSink {
    recovery: Mutex<HashMap<i32, Arc<dyn Fn() + Send + Sync>>>,
    last_keyframe: Mutex<HashMap<ScreenKind, Instant>>,
}

impl CarPlayMediaSink {
    pub fn new(
        _output: Arc<dyn VideoOutput>,
        _lines: Arc<dyn PcmLineFactory>,
        _audio_in: Option<()>,
        _diag: Diag,
    ) -> Result<Arc<Self>, MediaError> {
        Ok(Arc::new(Self {
            recovery: Mutex::new(HashMap::new()),
            last_keyframe: Mutex::new(HashMap::new()),
        }))
    }

    pub fn keyframe(&self, screen: ScreenKind) {
        let now = Instant::now();
        if let Ok(mut last) = self.last_keyframe.lock() {
            if last.get(&screen).is_some_and(|t| now.duration_since(*t) < Duration::from_secs(1)) {
                return;
            }
            last.insert(screen, now);
        }
        let stream_type = match screen {
            ScreenKind::Main => 110,
            ScreenKind::Cluster => 111,
        };
        let handler = self
            .recovery
            .lock()
            .ok()
            .and_then(|map| map.get(&stream_type).cloned());
        if let Some(h) = handler {
            h();
        }
    }
}

impl MediaSink for CarPlayMediaSink {
    fn set_video_recovery_handler(&self, stream_type: i32, handler: Option<Arc<dyn Fn() + Send + Sync>>) {
        if let Ok(mut map) = self.recovery.lock() {
            match handler {
                Some(h) => {
                    map.insert(stream_type, h);
                }
                None => {
                    map.remove(&stream_type);
                }
            }
        }
    }
}

impl Closeable for CarPlayMediaSink {
    fn close(&self) {
        if let Ok(mut map) = self.recovery.lock() {
            map.clear();
        }
    }
}

pub mod ducking {
    use cars_plist::Dict;
    pub trait AudioDuckSink: Send + Sync {
        fn on_audio_duck(&self, ducked: bool, params: &Dict);
    }
}

pub mod video {
    pub mod screens {
        pub fn supports_hevc() -> bool {
            true
        }
    }
}
EOF

    # 2. Replace `cars-platform` Linux `bluer` (libdbus-sys) with a pure-Rust stub,
    #    and apply PlaidBox USB/Lockdown/NCM/CarPlay hardening patches to `cars-usb` and `cars-session`.
    python3 - <<'PY'
from pathlib import Path

def replace_once(path_str: str, old: str, new: str, label: str) -> None:
    p = Path(path_str)
    txt = p.read_text()
    assert old in txt, f"{path_str}: pattern not found for {label}"
    p.write_text(txt.replace(old, new, 1))

p = Path("crates/cars-platform/Cargo.toml")
txt = p.read_text()
txt = txt.replace("bluer.workspace = true\n", "")
txt = txt.replace("futures-core.workspace = true\n", "")
txt = txt.replace("tokio.workspace = true\n", "")
p.write_text(txt)

# 2a. Make CarPlayConfig honour config.microphone & disable_audio_output when audio bypass is active
cfg_p = Path("crates/cars-session/src/carplay/config.rs")
ctxt = cfg_p.read_text()
old = """            microphone: true,
            // Without Opus the wireless iPhone opens no audio stream at all and plays on its own speaker.
            microphone_opus: true,"""
new = """            disable_audio_output: !config.microphone && !config.buffered_music,
            microphone: config.microphone,
            microphone_opus: config.microphone,"""
if old in ctxt:
    ctxt = ctxt.replace(old, new, 1)
    ctxt = ctxt.replace(
        "assert!(air_play.microphone && air_play.microphone_opus);",
        "assert_eq!((air_play.microphone, air_play.microphone_opus), (config.microphone, config.microphone));",
        1,
    )
    cfg_p.write_text(ctxt)

# 2b. Patch cars-usb Lockdown X.509 certificate validity (backdate notBefore by 24h for MCU/iPhone clock skew + positive serial 1)
replace_once(
    "crates/cars-usb/src/lockdown/pair_record.rs",
    """    let tbs = sequence(&[
        &explicit(0, &integer(&[2])),
        &integer(&[]),
        &sha256_with_rsa,
        issuer,
        &sequence(&[&certificate_time(now_millis)?, &certificate_time(not_after_millis)?]),""",
    """    let not_before_millis = now_millis.saturating_sub(86_400_000);
    let tbs = sequence(&[
        &explicit(0, &integer(&[2])),
        &integer(&[1]),
        &sha256_with_rsa,
        issuer,
        &sequence(&[&certificate_time(not_before_millis)?, &certificate_time(not_after_millis)?]),""",
    "pair_record.rs certificate()",
)
replace_once(
    "crates/cars-usb/src/lockdown/pair_record.rs",
    """            assert_eq!(certificate.raw_serial(), &[0]);""",
    """            assert_eq!(certificate.raw_serial(), &[1]);""",
    "pair_record.rs test positive serial 1",
)
replace_once(
    "crates/cars-usb/src/lockdown/pair_record.rs",
    """            assert_eq!(lifetime, CERTIFICATE_LIFETIME_SECONDS as i64);
            let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_secs() as i64;
            assert!((validity.not_before.timestamp() - now).abs() < 600);""",
    """            assert_eq!(lifetime, CERTIFICATE_LIFETIME_SECONDS as i64 + 86_400);
            let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_secs() as i64;
            assert!((validity.not_before.timestamp() - (now - 86_400)).abs() < 600);""",
    "pair_record.rs test 24h backdated validity",
)

# 2c. Support binary plists (bplist00) alongside XML in LockdownPlistChannel (used by insecure_notification_proxy on iOS)
replace_once(
    "crates/cars-usb/src/lockdown/plist_channel.rs",
    """        let xml = self.read_fully(length, deadline_nanos)?;
        parse_xml(&xml)""",
    """        let payload = self.read_fully(length, deadline_nanos)?;
        if payload.starts_with(b"bplist00") {
            let decoded = cars_plist::bplist::decode(&payload)
                .map_err(|error| UsbError::Protocol(format!("Invalid Lockdown binary plist: {error}")))?;
            match decoded {
                cars_plist::Value::Dict(dict) => LockdownPlistDict::from_plist(&dict),
                _ => Err(UsbError::Protocol("Lockdown binary plist root was not a dictionary".into())),
            }
        } else {
            parse_xml(&payload)
        }""",
    "plist_channel.rs receive_locked bplist",
)

# 2d. Add IphoneCarPlayConfiguration::find_usbmux_only & usbmux_only_candidates for pre-0x52 Lockdown preflight (Config 4 / Config 3)
replace_once(
    "crates/cars-usb/src/iphone/configuration.rs",
    """    /// Only CarPlay mode adds Apple Ethernet; iOS 17+ offers USBMUX and NCM without it.""",
    """    /// Selects the highest-value configuration exposing USBMUX (ff.fe.02), e.g. Config 4 or Config 3,
    /// even before CDC-NCM is present (untrusted / USB-restricted / initial 4-config iPhones).
    pub fn find_usbmux_only(configurations: &[UsbConfigurationDesc]) -> Option<&UsbConfigurationDesc> {
        let candidates = Self::usbmux_only_candidates(configurations);
        let chosen = candidates.first().copied();
        let available: Vec<u8> = configurations.iter().map(|it| it.value).collect();
        tracing::info!(
            target: TAG,
            "usbmux-only config chosen={} available={:?} detail={}",
            chosen.map_or("null".to_string(), |it| it.value.to_string()),
            available,
            chosen.map_or("null".to_string(), Self::describe),
        );
        chosen
    }

    /// All configurations exposing USBMUX (ff.fe.02), ordered by descending configuration value
    /// (preferring configurations whose USBMUX interface also exposes a bulk endpoint pair).
    pub fn usbmux_only_candidates(configurations: &[UsbConfigurationDesc]) -> Vec<&UsbConfigurationDesc> {
        let mut with_endpoints: Vec<&UsbConfigurationDesc> = configurations
            .iter()
            .filter(|it| Self::usb_mux_interface(it).is_some_and(|mux| Self::usb_mux_endpoints(mux).is_some()))
            .collect();
        with_endpoints.sort_by(|a, b| b.value.cmp(&a.value));
        if !with_endpoints.is_empty() {
            return with_endpoints;
        }
        let mut fallback: Vec<&UsbConfigurationDesc> = configurations
            .iter()
            .filter(|it| Self::usb_mux_interface(it).is_some())
            .collect();
        fallback.sort_by(|a, b| b.value.cmp(&a.value));
        fallback
    }

    /// Only CarPlay mode adds Apple Ethernet; iOS 17+ offers USBMUX and NCM without it.""",
    "configuration.rs find_usbmux_only",
)

replace_once(
    "crates/cars-usb/src/iphone/configuration.rs",
    """        let unreadable = UsbConfigurationSelection::select(6, &[0], || false, || None, |_| true, || Ok(()))
            .unwrap()
            .unwrap();
        assert!(!unreadable.wrong_configuration());
    }
}""",
    """        let unreadable = UsbConfigurationSelection::select(6, &[0], || false, || None, |_| true, || Ok(()))
            .unwrap()
            .unwrap();
        assert!(!unreadable.wrong_configuration());
    }

    #[test]
    fn find_usbmux_only_selects_highest_value_usbmux_configuration() {
        let ptp = configuration(1, vec![interface(0, 0x06, 0x01, 0x01, vec![])]);
        let audio = configuration(2, vec![interface(0, 0x01, 0x01, 0x00, vec![])]);
        let cfg3 = configuration(3, vec![interface(0, 0x06, 0x01, 0x01, vec![]), usbmux(1)]);
        let cfg4 = configuration(
            4,
            vec![interface(0, 0x06, 0x01, 0x01, vec![]), usbmux(1), apple_ethernet(2)],
        );
        let four_configs = vec![ptp.clone(), audio.clone(), cfg3.clone(), cfg4.clone()];
        assert!(IphoneCarPlayConfiguration::find(&four_configs).is_none());
        assert_eq!(4, IphoneCarPlayConfiguration::find_usbmux_only(&four_configs).unwrap().value);
        let cands: Vec<u8> = IphoneCarPlayConfiguration::usbmux_only_candidates(&four_configs)
            .into_iter()
            .map(|c| c.value)
            .collect();
        assert_eq!(vec![4, 3], cands);
        assert_eq!(
            3,
            IphoneCarPlayConfiguration::find_usbmux_only(&[ptp.clone(), audio.clone(), cfg3])
                .unwrap()
                .value
        );
        assert!(IphoneCarPlayConfiguration::find_usbmux_only(&[ptp, audio]).is_none());
    }
}""",
    "configuration.rs find_usbmux_only test",
)

# 2e. Patch IphoneUsbPipe (cars-usb/src/iphone/pipe.rs): USB CLEAR_FEATURE(ENDPOINT_HALT) on bulk IN/OUT stalls
replace_once(
    "crates/cars-usb/src/iphone/pipe.rs",
    """use crate::{UsbEndpointDesc, UsbError, UsbInterfaceHandle, UsbPipe};

use super::configuration::{endpoint_direction, endpoint_type};

pub const USBMUX_READ_CHUNK_BYTES: usize = 65_536;""",
    """use crate::{UsbDeviceHandle, UsbEndpointDesc, UsbError, UsbInterfaceHandle, UsbPipe};

use super::configuration::{TAG, endpoint_direction, endpoint_type};

pub const USBMUX_READ_CHUNK_BYTES: usize = 65_536;
const USB_RECIP_ENDPOINT_OUT: u8 = 0x02;
const USB_REQUEST_CLEAR_FEATURE: u8 = 0x01;
const USB_FEATURE_ENDPOINT_HALT: u16 = 0x0000;
const USB_HALT_CLEAR_TIMEOUT_MILLIS: u64 = 200;
const MAX_CONSECUTIVE_READ_STALLS: u32 = 4;""",
    "pipe.rs imports and consts",
)

replace_once(
    "crates/cars-usb/src/iphone/pipe.rs",
    """#[derive(Default)]
struct PipeState {
    closed: bool,
    failure: Option<String>,
}

/// A blocking, full-duplex USBMUX pipe over the claimed USBMUX interface (port of Iap2UsbSession).
/// A None `read` result means only that its timeout elapsed. The pipe does not parse frames.
pub struct IphoneUsbPipe {
    interface: Arc<dyn UsbInterfaceHandle>,
    out_endpoint: UsbEndpointDesc,
    in_endpoint: UsbEndpointDesc,
    state: Mutex<PipeState>,
    read_lock: Mutex<()>,
    write_lock: Mutex<()>,
}

impl IphoneUsbPipe {
    pub fn new(
        interface: Arc<dyn UsbInterfaceHandle>,
        out_endpoint: UsbEndpointDesc,
        in_endpoint: UsbEndpointDesc,
    ) -> Self {
        Self {
            interface,
            out_endpoint,
            in_endpoint,
            state: Mutex::new(PipeState::default()),
            read_lock: Mutex::new(()),
            write_lock: Mutex::new(()),
        }
    }""",
    """#[derive(Default)]
struct PipeState {
    closed: bool,
    failure: Option<String>,
    consecutive_read_stalls: u32,
}

/// A blocking, full-duplex USBMUX pipe over the claimed USBMUX interface (port of Iap2UsbSession).
/// A None `read` result means only that its timeout elapsed. The pipe does not parse frames.
pub struct IphoneUsbPipe {
    interface: Arc<dyn UsbInterfaceHandle>,
    device: Option<Arc<dyn UsbDeviceHandle>>,
    out_endpoint: UsbEndpointDesc,
    in_endpoint: UsbEndpointDesc,
    state: Mutex<PipeState>,
    read_lock: Mutex<()>,
    write_lock: Mutex<()>,
}

impl IphoneUsbPipe {
    pub fn new(
        interface: Arc<dyn UsbInterfaceHandle>,
        out_endpoint: UsbEndpointDesc,
        in_endpoint: UsbEndpointDesc,
    ) -> Self {
        Self {
            interface,
            device: None,
            out_endpoint,
            in_endpoint,
            state: Mutex::new(PipeState::default()),
            read_lock: Mutex::new(()),
            write_lock: Mutex::new(()),
        }
    }

    pub fn with_device(
        interface: Arc<dyn UsbInterfaceHandle>,
        device: Arc<dyn UsbDeviceHandle>,
        out_endpoint: UsbEndpointDesc,
        in_endpoint: UsbEndpointDesc,
    ) -> Self {
        Self {
            interface,
            device: Some(device),
            out_endpoint,
            in_endpoint,
            state: Mutex::new(PipeState::default()),
            read_lock: Mutex::new(()),
            write_lock: Mutex::new(()),
        }
    }

    fn clear_endpoint_halt(&self, endpoint: u8) -> bool {
        let Some(device) = &self.device else {
            return false;
        };
        device
            .control_out(
                USB_RECIP_ENDPOINT_OUT,
                USB_REQUEST_CLEAR_FEATURE,
                USB_FEATURE_ENDPOINT_HALT,
                u16::from(endpoint),
                &[],
                USB_HALT_CLEAR_TIMEOUT_MILLIS,
            )
            .is_ok()
    }""",
    "pipe.rs with_device and clear_endpoint_halt",
)

replace_once(
    "crates/cars-usb/src/iphone/pipe.rs",
    """        self.interface
            .bulk_out(self.out_endpoint.address, data, timeout_millis)
            .map_err(|error| match error {
                UsbError::TimedOut(_) => error,
                other => UsbError::DeviceUnavailable(format!("USBMUX write of {} bytes failed: {other}", data.len())),
            })
    }

    fn read(&self, timeout_millis: u64) -> Result<Option<Vec<u8>>, UsbError> {
        let _guard = self.read_lock.lock();
        self.check_open()?;
        if timeout_millis == 0 {
            return Err(UsbError::InvalidArgument("timeoutMillis must be positive".to_string()));
        }
        match self
            .interface
            .bulk_in(self.in_endpoint.address, USBMUX_READ_CHUNK_BYTES, timeout_millis)
        {
            Ok(data) => Ok(data),
            Err(error) => Err(self.fail_session(format!("USBMUX read failed: {error}"))),
        }
    }""",
    """        match self.interface.bulk_out(self.out_endpoint.address, data, timeout_millis) {
            Ok(()) => Ok(()),
            Err(UsbError::TimedOut(msg)) => Err(UsbError::TimedOut(msg)),
            Err(UsbError::Protocol(first_err)) if self.device.is_some() => {
                let cleared = self.clear_endpoint_halt(self.out_endpoint.address);
                tracing::warn!(
                    target: TAG,
                    "usbmux bulk-out stall ep=0x{:x} clear_halt={} err={}",
                    self.out_endpoint.address,
                    cleared,
                    first_err
                );
                self.interface
                    .bulk_out(self.out_endpoint.address, data, timeout_millis)
                    .map_err(|error| match error {
                        UsbError::TimedOut(_) => error,
                        other => UsbError::DeviceUnavailable(format!(
                            "USBMUX write of {} bytes failed after clear-halt: {other}",
                            data.len()
                        )),
                    })
            }
            Err(other) => Err(UsbError::DeviceUnavailable(format!(
                "USBMUX write of {} bytes failed: {other}",
                data.len()
            ))),
        }
    }

    fn read(&self, timeout_millis: u64) -> Result<Option<Vec<u8>>, UsbError> {
        let _guard = self.read_lock.lock();
        self.check_open()?;
        if timeout_millis == 0 {
            return Err(UsbError::InvalidArgument("timeoutMillis must be positive".to_string()));
        }
        match self
            .interface
            .bulk_in(self.in_endpoint.address, USBMUX_READ_CHUNK_BYTES, timeout_millis)
        {
            Ok(data) => {
                self.state.lock().consecutive_read_stalls = 0;
                Ok(data)
            }
            Err(UsbError::Protocol(message)) if self.device.is_some() => {
                let stalls = {
                    let mut state = self.state.lock();
                    state.consecutive_read_stalls += 1;
                    state.consecutive_read_stalls
                };
                let cleared = self.clear_endpoint_halt(self.in_endpoint.address);
                tracing::warn!(
                    target: TAG,
                    "usbmux bulk-in stall ep=0x{:x} count={} clear_halt={} err={}",
                    self.in_endpoint.address,
                    stalls,
                    cleared,
                    message
                );
                if stalls <= MAX_CONSECUTIVE_READ_STALLS {
                    Ok(None)
                } else {
                    Err(self.fail_session(format!("USBMUX read failed after repeated stalls: {message}")))
                }
            }
            Err(error) => Err(self.fail_session(format!("USBMUX read failed: {error}"))),
        }
    }""",
    "pipe.rs clear-halt recovery",
)

# 2e2. ZLP for bulk OUT writes whose length is an exact multiple of wMaxPacketSize:
#      Linux usbfs/nusb submits bulk OUT URBs without URB_ZERO_PACKET, so the iPhone's USB
#      mux never sees a short packet ending the transfer. Lockdown Pair is exactly
#      16 (mux hdr) + 20 (TCP hdr) + 4572 (4-byte length + 4568-byte XML) = 4608 = 9 * 512.
replace_once(
    "crates/cars-usb/src/iphone/pipe.rs",
    """            Err(other) => Err(UsbError::DeviceUnavailable(format!(
                "USBMUX write of {} bytes failed: {other}",
                data.len()
            ))),
        }
    }

    fn read(&self, timeout_millis: u64) -> Result<Option<Vec<u8>>, UsbError> {""",
    """            Err(other) => Err(UsbError::DeviceUnavailable(format!(
                "USBMUX write of {} bytes failed: {other}",
                data.len()
            ))),
        }?;
        let packet_size = usize::from(self.out_endpoint.max_packet_size.max(1));
        if data.len() % packet_size == 0 {
            // Terminate with an explicit zero-length packet so the device USB core completes
            // the bulk OUT transfer (usbfs/nusb never sets URB_ZERO_PACKET).
            tracing::info!(
                target: TAG,
                "usbmux bulk-out ZLP after {} bytes (max_packet={})",
                data.len(),
                packet_size
            );
            self.interface
                .bulk_out(self.out_endpoint.address, &[], timeout_millis)
                .map_err(|error| match error {
                    UsbError::TimedOut(_) => error,
                    other => UsbError::DeviceUnavailable(format!(
                        "USBMUX zero-length packet after {} bytes failed: {other}",
                        data.len()
                    )),
                })?;
        }
        Ok(())
    }

    fn read(&self, timeout_millis: u64) -> Result<Option<Vec<u8>>, UsbError> {""",
    "pipe.rs bulk-out ZLP for max-packet-multiple transfers",
)

replace_once(
    "crates/cars-usb/src/iphone/pipe.rs",
    """    #[test]
    fn endpoints_are_described_like_the_kotlin_log() {
        let endpoint = UsbEndpointDesc {
            address: 0x85,
            attributes: 0x02,
            max_packet_size: 512,
        };
        assert_eq!(
            "0x85(direction=128,type=2,maxPacket=512)",
            describe_usb_endpoint(&endpoint)
        );
    }
}""",
    """    #[test]
    fn endpoints_are_described_like_the_kotlin_log() {
        let endpoint = UsbEndpointDesc {
            address: 0x85,
            attributes: 0x02,
            max_packet_size: 512,
        };
        assert_eq!(
            "0x85(direction=128,type=2,maxPacket=512)",
            describe_usb_endpoint(&endpoint)
        );
    }

    #[derive(Default)]
    struct HaltRecordingDevice {
        control_outs: Mutex<Vec<(u8, u8, u16, u16)>>,
    }

    impl UsbDeviceHandle for HaltRecordingDevice {
        fn info(&self) -> crate::UsbDeviceInfo {
            crate::UsbDeviceInfo {
                key: "1-1".into(),
                vendor_id: 0x05ac,
                product_id: 0x12a8,
                serial: None,
                device_class: 0,
            }
        }
        fn configurations(&self) -> Result<Vec<crate::UsbConfigurationDesc>, UsbError> {
            Ok(Vec::new())
        }
        fn active_configuration(&self) -> Result<u8, UsbError> {
            Ok(4)
        }
        fn set_configuration(&self, _value: u8) -> Result<(), UsbError> {
            Ok(())
        }
        fn control_in(&self, _: u8, _: u8, _: u16, _: u16, _: usize, _: u64) -> Result<Vec<u8>, UsbError> {
            Ok(Vec::new())
        }
        fn control_out(
            &self,
            request_type: u8,
            request: u8,
            value: u16,
            index: u16,
            _data: &[u8],
            _timeout_millis: u64,
        ) -> Result<(), UsbError> {
            self.control_outs.lock().push((request_type, request, value, index));
            Ok(())
        }
        fn claim_interface(&self, _number: u8) -> Result<Arc<dyn UsbInterfaceHandle>, UsbError> {
            Err(UsbError::Unsupported("unused".into()))
        }
        fn close(&self) {}
    }

    #[derive(Default)]
    struct StallInterface {
        reads: Mutex<VecDeque<Result<Option<Vec<u8>>, UsbError>>>,
        write_results: Mutex<VecDeque<Result<(), UsbError>>>,
    }

    impl UsbInterfaceHandle for StallInterface {
        fn set_alt_setting(&self, _: u8) -> Result<(), UsbError> {
            Ok(())
        }
        fn bulk_out(&self, _: u8, _: &[u8], _: u64) -> Result<(), UsbError> {
            self.write_results.lock().pop_front().unwrap_or(Ok(()))
        }
        fn bulk_in(&self, _: u8, _: usize, _: u64) -> Result<Option<Vec<u8>>, UsbError> {
            self.reads.lock().pop_front().unwrap_or(Ok(None))
        }
        fn interrupt_in(&self, _: u8, _: usize, _: u64) -> Result<Option<Vec<u8>>, UsbError> {
            Ok(None)
        }
        fn release(&self) {}
    }

    #[test]
    fn bulk_in_and_out_stalls_issue_clear_feature_endpoint_halt_and_recover() {
        let iface = Arc::new(StallInterface::default());
        let dev = Arc::new(HaltRecordingDevice::default());
        iface
            .reads
            .lock()
            .push_back(Err(UsbError::Protocol("Stall".into())));
        iface.reads.lock().push_back(Ok(Some(vec![0xaa, 0xbb])));
        iface
            .write_results
            .lock()
            .push_back(Err(UsbError::Protocol("Stall".into())));
        iface.write_results.lock().push_back(Ok(()));

        let pipe = IphoneUsbPipe::with_device(
            iface,
            dev.clone(),
            UsbEndpointDesc { address: 0x04, attributes: 0x02, max_packet_size: 512 },
            UsbEndpointDesc { address: 0x85, attributes: 0x02, max_packet_size: 512 },
        );
        assert_eq!(None, pipe.read(500).unwrap());
        assert_eq!(Some(vec![0xaa, 0xbb]), pipe.read(500).unwrap());
        pipe.write(&[1, 2, 3], 500).unwrap();
        assert_eq!(
            vec![(0x02, 0x01, 0x0000, 0x85), (0x02, 0x01, 0x0000, 0x04)],
            *dev.control_outs.lock()
        );
    }
}""",
    "pipe.rs stall clear-halt test",
)

# 2f. Patch NcmUsbBridge (cars-usb/src/ncm/bridge.rs): USB CLEAR_FEATURE(ENDPOINT_HALT) on bulk IN/OUT stalls
replace_once(
    "crates/cars-usb/src/ncm/bridge.rs",
    """const USB_ENGLISH_US: u16 = 0x0409;
const USB_CONTROL_TIMEOUT_MILLIS: u64 = 1_000;""",
    """const USB_ENGLISH_US: u16 = 0x0409;
const USB_CONTROL_TIMEOUT_MILLIS: u64 = 1_000;
const USB_RECIP_ENDPOINT_OUT: u8 = 0x02;
const USB_REQUEST_CLEAR_FEATURE: u8 = 0x01;
const USB_FEATURE_ENDPOINT_HALT: u16 = 0x0000;
const USB_HALT_CLEAR_TIMEOUT_MILLIS: u64 = 200;""",
    "ncm/bridge.rs clear-halt consts",
)

replace_once(
    "crates/cars-usb/src/ncm/bridge.rs",
    """pub struct NcmUsbBridge {
    data: Arc<dyn UsbInterfaceHandle>,
    out_endpoint: u8,
    in_endpoint: u8,
    claimed: Vec<Arc<dyn UsbInterfaceHandle>>,""",
    """pub struct NcmUsbBridge {
    data: Arc<dyn UsbInterfaceHandle>,
    device: Option<Arc<dyn UsbDeviceHandle>>,
    out_endpoint: u8,
    in_endpoint: u8,
    claimed: Vec<Arc<dyn UsbInterfaceHandle>>,""",
    "ncm/bridge.rs device field",
)

replace_once(
    "crates/cars-usb/src/ncm/bridge.rs",
    """    pub(crate) fn new(
        data: Arc<dyn UsbInterfaceHandle>,
        out_endpoint: UsbEndpointDesc,
        in_endpoint: UsbEndpointDesc,
        status: Option<(Arc<dyn UsbInterfaceHandle>, UsbEndpointDesc)>,
        claimed: Vec<Arc<dyn UsbInterfaceHandle>>,
        descriptor_host_mac: Option<[u8; 6]>,
        diag: Diag,
    ) -> Arc<Self> {
        let usb_packet_size = if in_endpoint.max_packet_size > 0 {
            usize::from(in_endpoint.max_packet_size)
        } else {
            USB_PACKET_SIZE
        };
        let status_running = Arc::new(AtomicBool::new(status.is_some()));
        let status_thread = status.and_then(|(interface, endpoint)| {
            let running = status_running.clone();
            std::thread::Builder::new()
                .name("ncm-status-in".to_string())
                .spawn(move || drain_status(interface, endpoint, running))
                .ok()
        });
        Arc::new(Self {
            data,
            out_endpoint: out_endpoint.address,
            in_endpoint: in_endpoint.address,
            claimed,
            descriptor_mac: descriptor_host_mac,
            diag,
            usb_packet_size,
            state: Mutex::new(StateLock::default()),
            read: Mutex::new(ReadState::default()),
            write: Mutex::new(WriteState::default()),
            link_opened_at_nanos: AtomicU64::new(0),
            traffic: NcmTrafficCounter::new(),
            status_running,
            status_thread: Mutex::new(status_thread),
        })
    }

    /// Claims and activates the NCM control/data interfaces. The device handle stays open on failure.
    pub fn open(
        device: Arc<dyn UsbDeviceHandle>,
        configuration: &UsbConfigurationDesc,
        function: &NcmFunction,
        diag: Diag,
    ) -> Result<Arc<Self>, UsbError> {
        let mut claimed: Vec<Arc<dyn UsbInterfaceHandle>> = Vec::with_capacity(2);
        match Self::claim_function(&*device, configuration, function, &mut claimed) {
            Ok((data, status, descriptor_host_mac)) => Ok(Self::new(
                data,
                function.bulk_out,
                function.bulk_in,
                status,
                claimed,
                descriptor_host_mac,
                diag,
            )),""",
    """    #[cfg(test)]
    pub(crate) fn new(
        data: Arc<dyn UsbInterfaceHandle>,
        out_endpoint: UsbEndpointDesc,
        in_endpoint: UsbEndpointDesc,
        status: Option<(Arc<dyn UsbInterfaceHandle>, UsbEndpointDesc)>,
        claimed: Vec<Arc<dyn UsbInterfaceHandle>>,
        descriptor_host_mac: Option<[u8; 6]>,
        diag: Diag,
    ) -> Arc<Self> {
        Self::new_with_device(
            data,
            None,
            out_endpoint,
            in_endpoint,
            status,
            claimed,
            descriptor_host_mac,
            diag,
        )
    }

    fn new_with_device(
        data: Arc<dyn UsbInterfaceHandle>,
        device: Option<Arc<dyn UsbDeviceHandle>>,
        out_endpoint: UsbEndpointDesc,
        in_endpoint: UsbEndpointDesc,
        status: Option<(Arc<dyn UsbInterfaceHandle>, UsbEndpointDesc)>,
        claimed: Vec<Arc<dyn UsbInterfaceHandle>>,
        descriptor_host_mac: Option<[u8; 6]>,
        diag: Diag,
    ) -> Arc<Self> {
        let usb_packet_size = if in_endpoint.max_packet_size > 0 {
            usize::from(in_endpoint.max_packet_size)
        } else {
            USB_PACKET_SIZE
        };
        let status_running = Arc::new(AtomicBool::new(status.is_some()));
        let status_thread = status.and_then(|(interface, endpoint)| {
            let running = status_running.clone();
            std::thread::Builder::new()
                .name("ncm-status-in".to_string())
                .spawn(move || drain_status(interface, endpoint, running))
                .ok()
        });
        Arc::new(Self {
            data,
            device,
            out_endpoint: out_endpoint.address,
            in_endpoint: in_endpoint.address,
            claimed,
            descriptor_mac: descriptor_host_mac,
            diag,
            usb_packet_size,
            state: Mutex::new(StateLock::default()),
            read: Mutex::new(ReadState::default()),
            write: Mutex::new(WriteState::default()),
            link_opened_at_nanos: AtomicU64::new(0),
            traffic: NcmTrafficCounter::new(),
            status_running,
            status_thread: Mutex::new(status_thread),
        })
    }

    fn clear_endpoint_halt(&self, endpoint: u8) {
        if let Some(device) = &self.device {
            let _ = device.control_out(
                USB_RECIP_ENDPOINT_OUT,
                USB_REQUEST_CLEAR_FEATURE,
                USB_FEATURE_ENDPOINT_HALT,
                u16::from(endpoint),
                &[],
                USB_HALT_CLEAR_TIMEOUT_MILLIS,
            );
        }
    }

    /// Claims and activates the NCM control/data interfaces. The device handle stays open on failure.
    pub fn open(
        device: Arc<dyn UsbDeviceHandle>,
        configuration: &UsbConfigurationDesc,
        function: &NcmFunction,
        diag: Diag,
    ) -> Result<Arc<Self>, UsbError> {
        let mut claimed: Vec<Arc<dyn UsbInterfaceHandle>> = Vec::with_capacity(2);
        match Self::claim_function(&*device, configuration, function, &mut claimed) {
            Ok((data, status, descriptor_host_mac)) => Ok(Self::new_with_device(
                data,
                Some(device),
                function.bulk_out,
                function.bulk_in,
                status,
                claimed,
                descriptor_host_mac,
                diag,
            )),""",
    "ncm/bridge.rs new_with_device and clear_endpoint_halt",
)

replace_once(
    "crates/cars-usb/src/ncm/bridge.rs",
    """            Err(UsbError::Protocol(message)) => {
                self.check_open()?;
                self.recover_from_read_error(read, &message)?;
                Ok(None)
            }""",
    """            Err(UsbError::Protocol(message)) => {
                self.check_open()?;
                self.clear_endpoint_halt(self.in_endpoint);
                self.recover_from_read_error(read, &message)?;
                Ok(None)
            }""",
    "ncm/bridge.rs read_chunk clear-halt",
)

replace_once(
    "crates/cars-usb/src/ncm/bridge.rs",
    """            Err(UsbError::TimedOut(_) | UsbError::Protocol(_) | UsbError::ShortWrite { transferred: 0, .. }) => {
                if !write.bulk_out_accepted {
                    write.not_ready_frames += 1;
                }
                if !write.logged_write_timeout {
                    write.logged_write_timeout = true;
                    info!(target: TAG, "ncm bulk-out not ready; retaining bridge for retry");
                }
                return Ok(());
            }""",
    """            Err(error @ (UsbError::TimedOut(_) | UsbError::Protocol(_) | UsbError::ShortWrite { transferred: 0, .. })) => {
                if matches!(error, UsbError::Protocol(_)) {
                    self.clear_endpoint_halt(self.out_endpoint);
                }
                if !write.bulk_out_accepted {
                    write.not_ready_frames += 1;
                }
                if !write.logged_write_timeout {
                    write.logged_write_timeout = true;
                    info!(target: TAG, "ncm bulk-out not ready; retaining bridge for retry");
                }
                return Ok(());
            }""",
    "ncm/bridge.rs send clear-halt",
)

replace_once(
    "crates/cars-usb/src/ncm/bridge.rs",
    """    #[test]
    fn a_malformed_host_mac_string_is_ignored() {
        let interface = Arc::new(FakeInterface::default());
        let mut device = fake_device(&interface, &[]);
        Arc::get_mut(&mut device).unwrap().string_descriptor = string_descriptor("02AABBCCDD");
        assert_eq!(None, read_ncm_host_mac(&*device, &iphone_raw_configuration(), 1));
    }
}""",
    """    #[test]
    fn a_malformed_host_mac_string_is_ignored() {
        let interface = Arc::new(FakeInterface::default());
        let mut device = fake_device(&interface, &[]);
        Arc::get_mut(&mut device).unwrap().string_descriptor = string_descriptor("02AABBCCDD");
        assert_eq!(None, read_ncm_host_mac(&*device, &iphone_raw_configuration(), 1));
    }

    struct TrackingHaltDevice {
        interface: Arc<FakeInterface>,
        control_outs: Mutex<Vec<(u8, u8, u16, u16)>>,
    }

    impl UsbDeviceHandle for TrackingHaltDevice {
        fn info(&self) -> crate::UsbDeviceInfo {
            crate::UsbDeviceInfo {
                key: "fake".into(),
                vendor_id: 0x05ac,
                product_id: 0x12a8,
                serial: None,
                device_class: 0,
            }
        }
        fn configurations(&self) -> Result<Vec<UsbConfigurationDesc>, UsbError> {
            Ok(Vec::new())
        }
        fn active_configuration(&self) -> Result<u8, UsbError> {
            Ok(5)
        }
        fn set_configuration(&self, _: u8) -> Result<(), UsbError> {
            Ok(())
        }
        fn control_in(&self, _: u8, _: u8, _: u16, _: u16, _: usize, _: u64) -> Result<Vec<u8>, UsbError> {
            Ok(string_descriptor("02AABBCCDDEE"))
        }
        fn control_out(&self, rt: u8, req: u8, val: u16, idx: u16, _: &[u8], _: u64) -> Result<(), UsbError> {
            self.control_outs.lock().push((rt, req, val, idx));
            Ok(())
        }
        fn claim_interface(&self, _: u8) -> Result<Arc<dyn UsbInterfaceHandle>, UsbError> {
            Ok(self.interface.clone())
        }
        fn close(&self) {}
    }

    #[test]
    fn ncm_bulk_in_and_out_stalls_issue_clear_feature_endpoint_halt() {
        let interface = Arc::new(FakeInterface::default());
        let device = Arc::new(TrackingHaltDevice {
            interface: interface.clone(),
            control_outs: Mutex::new(Vec::new()),
        });
        let (diag, _) = diagnostics_sink();
        let mut func = iphone_function();
        func.status_in = None;
        let bridge = NcmUsbBridge::open(device.clone(), &iphone_configuration(), &func, diag).unwrap();
        interface
            .write_errors
            .lock()
            .push_back(UsbError::Protocol("Stall".into()));
        interface
            .read_errors
            .lock()
            .push_back("Stall".to_string());
        let frame = vec![0x11u8; 64];
        bridge.send(&frame, 500).unwrap();
        assert_eq!(None, bridge.recv(50).unwrap());
        assert_eq!(
            vec![(0x02, 0x01, 0x0000, 0x06), (0x02, 0x01, 0x0000, 0x86)],
            *device.control_outs.lock()
        );
        bridge.close();
    }
}""",
    "ncm/bridge.rs clear-halt test",
)

# 2g. Harden cars-usb LockdownPairingClient (pairing.rs):
#     - hybrid com.apple.mobile.insecure_notification_proxy (request_pair + request_host_buid)
#     - gentle non-disruptive fallback polling (~4s) with StartSession/ValidatePair probes
#     - never abort on PasswordProtected, PairingDialogResponsePending, TimedOut, or transient EOF/ConnectionReset
#     - fail fast on UserDeniedPairing or USB disconnect
#     - ValidatePair / StartSession verification before returning
#     - multi-phone PendingPairCache keyed by (device_public_key, host_id, system_buid)
replace_once(
    "crates/cars-usb/src/lockdown/pairing.rs",
    """use std::sync::Arc;
use std::time::Duration;

use cars_core::time::{deadline_after_millis, nano_time, remaining_millis};

use super::pair_record::LockdownPairRecordGenerator;
use super::plist_channel::{LockdownPlistChannel, LockdownPlistDict, LockdownPlistValue};
use crate::{DeviceConnector, LockdownPairRecord, UsbError};

pub(crate) const LOCKDOWN_PORT: u16 = 62078;
const RETRY_INTERVAL_MILLIS: u64 = 1_000;
const RETRY_CHECK_MILLIS: u64 = 100;
const MAXIMUM_STEP_TIMEOUT_MILLIS: u64 = 5_000;
const MAXIMUM_TOTAL_TIMEOUT_MILLIS: u64 = 5 * 60_000;""",
    """use std::collections::HashMap;
use std::io::ErrorKind;
use std::sync::Arc;
use std::time::Duration;

use cars_core::time::{deadline_after_millis, nano_time, remaining_millis};

use super::pair_record::LockdownPairRecordGenerator;
use super::plist_channel::{LockdownPlistChannel, LockdownPlistDict, LockdownPlistValue};
use crate::{DeviceConnector, LockdownPairRecord, UsbError};

pub(crate) const LOCKDOWN_PORT: u16 = 62078;
const INSECURE_NOTIFICATION_PROXY_SERVICE: &str = "com.apple.mobile.insecure_notification_proxy";
const NOTIF_REQUEST_PAIR: &str = "com.apple.mobile.lockdown.request_pair";
const NOTIF_REQUEST_HOST_BUID: &str = "com.apple.mobile.lockdown.request_host_buid";
const RETRY_INTERVAL_MILLIS: u64 = 1_800;
const NOTIF_POLL_SLICE_MILLIS: u64 = 250;
const RETRY_CHECK_MILLIS: u64 = 100;
const MAXIMUM_STEP_TIMEOUT_MILLIS: u64 = 30_000;
const MAXIMUM_TOTAL_TIMEOUT_MILLIS: u64 = 5 * 60_000;
const MAX_PENDING_CACHE_ENTRIES: usize = 16;
const PENDING_CACHE_TTL_NANOS: u64 = 10 * 60 * 1_000_000_000;
const MAX_TRANSIENT_REMOTE_ERRORS: u32 = 6;
const MAX_NOTIF_PROXY_OPEN_ATTEMPTS: u32 = 3;

type PendingPairKey = (Vec<u8>, String, String);

struct PendingPairEntry {
    inserted_nanos: u64,
    record: LockdownPairRecord,
}

#[derive(Default)]
struct PendingPairCacheStore {
    entries: parking_lot::Mutex<HashMap<PendingPairKey, PendingPairEntry>>,
}

impl PendingPairCacheStore {
    fn global() -> &'static Arc<Self> {
        static CACHE: std::sync::OnceLock<Arc<PendingPairCacheStore>> = std::sync::OnceLock::new();
        CACHE.get_or_init(|| Arc::new(PendingPairCacheStore::default()))
    }

    fn get(&self, key: &PendingPairKey) -> Option<LockdownPairRecord> {
        self.get_at(key, nano_time())
    }

    fn get_at(&self, key: &PendingPairKey, now_nanos: u64) -> Option<LockdownPairRecord> {
        let mut map = self.entries.lock();
        if let Some(entry) = map.get(key) {
            if now_nanos.saturating_sub(entry.inserted_nanos) <= PENDING_CACHE_TTL_NANOS {
                return Some(entry.record.clone());
            }
            map.remove(key);
        }
        None
    }

    fn insert(&self, key: PendingPairKey, record: LockdownPairRecord) {
        self.insert_at(key, record, nano_time());
    }

    fn insert_at(&self, key: PendingPairKey, record: LockdownPairRecord, now_nanos: u64) {
        let mut map = self.entries.lock();
        map.retain(|_, entry| now_nanos.saturating_sub(entry.inserted_nanos) <= PENDING_CACHE_TTL_NANOS);
        if map.len() >= MAX_PENDING_CACHE_ENTRIES && !map.contains_key(&key) {
            if let Some(oldest_key) = map
                .iter()
                .min_by_key(|(_, entry)| entry.inserted_nanos)
                .map(|(k, _)| k.clone())
            {
                map.remove(&oldest_key);
            }
        }
        map.insert(
            key,
            PendingPairEntry {
                inserted_nanos: now_nanos,
                record,
            },
        );
    }

    fn remove(&self, key: &PendingPairKey) {
        self.entries.lock().remove(key);
    }
}

/// Outcome of probing Lockdown with a candidate or saved pair record.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum PairProbeOutcome {
    Valid,
    PasswordProtected,
    Rejected(String),
    Unavailable(String),
}

/// Probes whether `record` is currently accepted by lockdownd (`StartSession`, falling back to
/// `ValidatePair` if `StartSession` is unsupported). When `EnableSessionSSL` is true, lockdownd
/// upgrades the socket to TLS immediately so no plaintext `StopSession` is written.
pub fn probe_pair_record(
    connector: &Arc<dyn DeviceConnector>,
    label: &str,
    record: &LockdownPairRecord,
    timeout_millis: u64,
) -> PairProbeOutcome {
    let step_ms = timeout_millis.clamp(1, 5_000);
    let conn = match connector.connect(LOCKDOWN_PORT, step_ms) {
        Ok(c) => c,
        Err(e) => return PairProbeOutcome::Unavailable(e.to_string()),
    };
    let ch = LockdownPlistChannel::new(conn);
    let req = LockdownPlistDict::new()
        .with("Label", LockdownPlistValue::text(label))
        .with("Request", LockdownPlistValue::text("StartSession"))
        .with("HostID", LockdownPlistValue::text(record.host_id()))
        .with("SystemBUID", LockdownPlistValue::text(record.system_buid()));
    match ch.request(&req, step_ms) {
        Ok(resp) => match error_code_or_none(&resp) {
            Ok(None) => {
                let ssl_on = resp
                    .get("EnableSessionSSL")
                    .and_then(LockdownPlistValue::as_boolean)
                    .unwrap_or(false);
                if ssl_on {
                    drop(ch);
                    return PairProbeOutcome::Valid;
                }
                if let Some(sid) = resp.get("SessionID").and_then(LockdownPlistValue::as_text) {
                    let stop = LockdownPlistDict::new()
                        .with("Label", LockdownPlistValue::text(label))
                        .with("Request", LockdownPlistValue::text("StopSession"))
                        .with("SessionID", LockdownPlistValue::text(sid));
                    let _ = ch.request(&stop, 1_000);
                }
            }
            Ok(Some(code)) => match code.as_str() {
                "PasswordProtected" => return PairProbeOutcome::PasswordProtected,
                "InvalidHostID" | "InvalidPairRecord" => return PairProbeOutcome::Rejected(code),
                "InvalidRequest" => {}
                other => return PairProbeOutcome::Unavailable(other.to_owned()),
            },
            Err(e) => return PairProbeOutcome::Unavailable(e.to_string()),
        },
        Err(e) => return PairProbeOutcome::Unavailable(e.to_string()),
    }
    drop(ch);

    // Fallback: ValidatePair
    let Ok(conn2) = connector.connect(LOCKDOWN_PORT, step_ms) else {
        return PairProbeOutcome::Unavailable("ValidatePair connect failed".into());
    };
    let ch2 = LockdownPlistChannel::new(conn2);
    let Ok(vp) = validate_pair_request(label, record) else {
        return PairProbeOutcome::Unavailable("ValidatePair encode failed".into());
    };
    match ch2.request(&vp, step_ms) {
        Ok(resp) => match error_code_or_none(&resp) {
            Ok(None) => PairProbeOutcome::Valid,
            Ok(Some(code)) if code == "PasswordProtected" => PairProbeOutcome::PasswordProtected,
            Ok(Some(code)) if code == "InvalidHostID" || code == "InvalidPairRecord" => {
                PairProbeOutcome::Rejected(code)
            }
            Ok(Some(code)) => PairProbeOutcome::Unavailable(code),
            Err(e) => PairProbeOutcome::Unavailable(e.to_string()),
        },
        Err(e) => PairProbeOutcome::Unavailable(e.to_string()),
    }
}

fn validate_pair_request(label: &str, pair_record: &LockdownPairRecord) -> Result<LockdownPlistDict, UsbError> {
    Ok(LockdownPlistDict::new()
        .with("Label", LockdownPlistValue::text(label))
        .with("Request", LockdownPlistValue::text("ValidatePair"))
        .with(
            "PairRecord",
            LockdownPlistValue::Dictionary(LockdownPlistDict::from_plist(
                &pair_record.to_pair_request_dictionary(),
            )?),
        ))
}

enum NotifWaitResult {
    RequestPair,
    RequestHostBuid,
    Elapsed,
    Closed,
}

struct InsecureNotificationProxy {
    channel: LockdownPlistChannel,
}

impl InsecureNotificationProxy {
    fn open(
        connector: &Arc<dyn DeviceConnector>,
        label: &str,
        deadline: &Deadline,
        is_cancelled: &dyn Fn() -> bool,
    ) -> Option<Self> {
        if is_cancelled() {
            return None;
        }
        let Ok(rem) = deadline.remaining_millis() else {
            return None;
        };
        let step_ms = 3_000u64.min(rem);
        let Ok(lockdown_conn) = connector.connect(LOCKDOWN_PORT, step_ms) else {
            return None;
        };
        let lockdown = LockdownPlistChannel::new(lockdown_conn);
        let resp = lockdown
            .request(
                &LockdownPlistDict::new()
                    .with("Label", LockdownPlistValue::text(label))
                    .with("Request", LockdownPlistValue::text("StartService"))
                    .with(
                        "Service",
                        LockdownPlistValue::text(INSECURE_NOTIFICATION_PROXY_SERVICE),
                    ),
                step_ms,
            )
            .ok()?;
        if error_code_or_none(&resp).ok()?.is_some() {
            return None;
        }
        let port = resp
            .get("Port")
            .and_then(LockdownPlistValue::as_integer)
            .and_then(|p| u16::try_from(p).ok())
            .filter(|p| *p != 0)?;
        drop(lockdown);

        let Ok(rem) = deadline.remaining_millis() else {
            return None;
        };
        let service_conn = connector.connect(port, 3_000u64.min(rem)).ok()?;
        let channel = LockdownPlistChannel::new(service_conn);
        let proxy = Self { channel };
        if proxy
            .observe_notifications(&[NOTIF_REQUEST_PAIR, NOTIF_REQUEST_HOST_BUID])
            .is_err()
        {
            return None;
        }
        tracing::info!("lockdown insecure_notification_proxy subscribed on port={port}");
        Some(proxy)
    }

    fn observe_notifications(&self, names: &[&str]) -> Result<(), UsbError> {
        for &name in names {
            self.channel.send(
                &LockdownPlistDict::new()
                    .with("Command", LockdownPlistValue::text("ObserveNotification"))
                    .with("Name", LockdownPlistValue::text(name)),
            )?;
        }
        Ok(())
    }

    fn wait_event(
        &self,
        max_wait_millis: u64,
        deadline: &Deadline,
        is_cancelled: &dyn Fn() -> bool,
    ) -> Result<NotifWaitResult, UsbError> {
        let wait_deadline = deadline_after_millis(max_wait_millis);
        loop {
            check_cancelled(is_cancelled)?;
            let overall_rem = deadline.remaining_millis()?;
            let slice_rem = remaining_millis(wait_deadline);
            if slice_rem == 0 {
                return Ok(NotifWaitResult::Elapsed);
            }
            let slice = NOTIF_POLL_SLICE_MILLIS.min(slice_rem).min(overall_rem).max(1);
            match self.channel.receive(slice) {
                Ok(msg) => {
                    let cmd = msg.get("Command").and_then(LockdownPlistValue::as_text).unwrap_or("");
                    let name = msg.get("Name").and_then(LockdownPlistValue::as_text).unwrap_or("");
                    tracing::info!("lockdown notification_proxy rx cmd={cmd} name={name}");
                    if name == NOTIF_REQUEST_PAIR {
                        return Ok(NotifWaitResult::RequestPair);
                    }
                    if name == NOTIF_REQUEST_HOST_BUID {
                        return Ok(NotifWaitResult::RequestHostBuid);
                    }
                }
                Err(UsbError::TimedOut(_)) => continue,
                Err(UsbError::DeviceUnavailable(msg)) => return Err(UsbError::DeviceUnavailable(msg)),
                Err(_) => return Ok(NotifWaitResult::Closed),
            }
        }
    }
}

fn is_transient_pairing_error(error: &UsbError) -> bool {
    match error {
        UsbError::TimedOut(_) => true,
        UsbError::Io(io_err) => matches!(
            io_err.kind(),
            ErrorKind::UnexpectedEof
                | ErrorKind::ConnectionReset
                | ErrorKind::ConnectionAborted
                | ErrorKind::BrokenPipe
                | ErrorKind::TimedOut
                | ErrorKind::WouldBlock
                | ErrorKind::Interrupted
        ),
        UsbError::Protocol(msg) => {
            let lower = msg.to_ascii_lowercase();
            lower.contains("ended")
                || lower.contains("eof")
                || lower.contains("reset")
                || lower.contains("closed")
                || lower.contains("timed out")
        }
        _ => false,
    }
}""",
    "pairing.rs header, cache, probe, verify, notification proxy",
)

replace_once(
    "crates/cars-usb/src/lockdown/pairing.rs",
    """pub struct LockdownPairingClient {
    connector: Arc<dyn DeviceConnector>,
}

impl LockdownPairingClient {
    pub fn new(connector: Arc<dyn DeviceConnector>) -> Self {
        Self { connector }
    }""",
    """pub struct LockdownPairingClient {
    connector: Arc<dyn DeviceConnector>,
    cache: Arc<PendingPairCacheStore>,
    retry_interval_millis: u64,
    diag: Option<cars_core::Diag>,
}

impl LockdownPairingClient {
    pub fn new(connector: Arc<dyn DeviceConnector>) -> Self {
        Self {
            connector,
            cache: PendingPairCacheStore::global().clone(),
            retry_interval_millis: RETRY_INTERVAL_MILLIS,
            diag: None,
        }
    }

    pub fn with_diag(connector: Arc<dyn DeviceConnector>, diag: cars_core::Diag) -> Self {
        Self {
            connector,
            cache: PendingPairCacheStore::global().clone(),
            retry_interval_millis: RETRY_INTERVAL_MILLIS,
            diag: Some(diag),
        }
    }

    #[cfg(test)]
    fn with_isolated_cache(connector: Arc<dyn DeviceConnector>, retry_interval_millis: u64) -> Self {
        Self::with_cache(connector, Arc::new(PendingPairCacheStore::default()), retry_interval_millis)
    }

    #[cfg(test)]
    fn with_cache(
        connector: Arc<dyn DeviceConnector>,
        cache: Arc<PendingPairCacheStore>,
        retry_interval_millis: u64,
    ) -> Self {
        Self {
            connector,
            cache,
            retry_interval_millis,
            diag: None,
        }
    }

    fn emit_diag_once(&self, last_tag: &mut String, tag: &str, msg: &str) {
        if last_tag.as_str() != tag {
            *last_tag = tag.to_owned();
            tracing::info!("{msg}");
            if let Some(d) = &self.diag {
                d(msg);
            }
        }
    }""",
    "pairing.rs struct fields",
)

replace_once(
    "crates/cars-usb/src/lockdown/pairing.rs",
    """        let deadline = Deadline::new(total_timeout_millis);
        let mut pair_record: Option<LockdownPairRecord> = None;
        let mut attempt = 0u32;
        loop {
            check_cancelled(is_cancelled)?;
            attempt += 1;
            let connection = self.connector.connect(LOCKDOWN_PORT, step_timeout_millis(&deadline)?)?;
            let channel = LockdownPlistChannel::new(connection);
            set_untrusted_host_buid(&channel, label, system_buid, &deadline, is_cancelled)?;
            let record = match &pair_record {
                Some(record) => record.clone(),
                None => {
                    let record = generate_pair_record(&channel, label, host_id, system_buid, &deadline, is_cancelled)?;
                    tracing::info!(
                        "lockdown pair prepared hostId=uuid systemBuid=uuid deviceKey={} deviceCert={} hostCert={} rootCert={}",
                        record.device_public_key_pem().len(),
                        record.device_certificate_pem().len(),
                        record.host_certificate_pem().len(),
                        record.root_certificate_pem().len()
                    );
                    pair_record = Some(record.clone());
                    record
                }
            };
            tracing::info!("lockdown pair attempt={attempt}");
            let response = channel.request(&pair_request(label, &record)?, step_timeout_millis(&deadline)?)?;
            check_cancelled(is_cancelled)?;
            match error_code_or_none(&response)? {
                None => {
                    return Ok(PairedRecord {
                        pair_record: record,
                        escrow_bag: optional_data(response.get("EscrowBag"))?,
                    });
                }
                Some(code) => match code.as_str() {
                    "PairingDialogResponsePending" => {}
                    "UserDeniedPairing" => return Err(LockdownPairingError::UserDeniedPairing.into()),
                    "PasswordProtected" => return Err(LockdownPairingError::PasswordProtected.into()),
                    _ => return Err(LockdownPairingError::RemoteError { code }.into()),
                },
            }
            drop(channel);
            tracing::info!("lockdown trust pending; reconnecting before retry");
            wait_for_retry(&deadline, is_cancelled)?;
        }""",
    """        let deadline = Deadline::new(total_timeout_millis);
        let mut pair_record: Option<LockdownPairRecord> = None;
        let mut cache_key: Option<PendingPairKey> = None;
        let mut reused_cached = false;
        let mut regenerated_once = false;
        let mut last_was_password_protected = false;
        let mut notif_proxy: Option<InsecureNotificationProxy> = None;
        let mut notif_open_attempts = 0u32;
        let mut transient_remote_errors = 0u32;
        let mut last_diag_tag = String::new();
        let mut attempt = 0u32;

        let map_timeout = |err: UsbError, was_locked: bool| -> UsbError {
            if was_locked && matches!(err, UsbError::Pairing(LockdownPairingError::TimedOut)) {
                LockdownPairingError::PasswordProtected.into()
            } else {
                err
            }
        };

        loop {
            check_cancelled(is_cancelled)?;
            if let Err(err) = deadline.remaining_millis() {
                return Err(map_timeout(err, last_was_password_protected));
            }
            attempt += 1;

            let step_ms = step_timeout_millis(&deadline)
                .map_err(|e| map_timeout(e, last_was_password_protected))?;
            let connection = match self.connector.connect(LOCKDOWN_PORT, step_ms) {
                Ok(c) => c,
                Err(e) if is_transient_pairing_error(&e) => {
                    tracing::info!("lockdown connect transient error attempt={attempt}: {e}");
                    wait_for_retry_interval(self.retry_interval_millis, &deadline, is_cancelled)
                        .map_err(|err| map_timeout(err, last_was_password_protected))?;
                    continue;
                }
                Err(e) => return Err(e),
            };
            let channel = LockdownPlistChannel::new(connection);

            match set_untrusted_host_buid(&channel, label, system_buid, &deadline, is_cancelled) {
                Ok(()) => {}
                Err(UsbError::Pairing(LockdownPairingError::RemoteError { code }))
                    if code == "PasswordProtected" =>
                {
                    last_was_password_protected = true;
                    self.emit_diag_once(
                        &mut last_diag_tag,
                        "locked",
                        "lockdown pair iPhone locked (PasswordProtected); awaiting unlock",
                    );
                    drop(channel);
                    wait_for_retry_interval(self.retry_interval_millis, &deadline, is_cancelled)
                        .map_err(|err| map_timeout(err, last_was_password_protected))?;
                    continue;
                }
                Err(e) if is_transient_pairing_error(&e) => {
                    tracing::info!("lockdown SetValue transient error attempt={attempt}: {e}");
                    drop(channel);
                    wait_for_retry_interval(self.retry_interval_millis, &deadline, is_cancelled)
                        .map_err(|err| map_timeout(err, last_was_password_protected))?;
                    continue;
                }
                Err(e) => return Err(map_timeout(e, last_was_password_protected)),
            }

            let record = match &pair_record {
                Some(record) => record.clone(),
                None => {
                    let generated = generate_or_reuse_pair_record(
                        &self.cache,
                        &channel,
                        label,
                        host_id,
                        system_buid,
                        &deadline,
                        is_cancelled,
                    );
                    let (record, key, from_cache) = match generated {
                        Ok(tuple) => tuple,
                        Err(UsbError::Pairing(LockdownPairingError::RemoteError { code }))
                            if code == "PasswordProtected" =>
                        {
                            last_was_password_protected = true;
                            self.emit_diag_once(
                                &mut last_diag_tag,
                                "locked",
                                "lockdown pair iPhone locked (PasswordProtected); awaiting unlock",
                            );
                            drop(channel);
                            wait_for_retry_interval(self.retry_interval_millis, &deadline, is_cancelled)
                                .map_err(|err| map_timeout(err, last_was_password_protected))?;
                            continue;
                        }
                        Err(e) if is_transient_pairing_error(&e) => {
                            tracing::info!("lockdown GetValue transient error attempt={attempt}: {e}");
                            drop(channel);
                            wait_for_retry_interval(self.retry_interval_millis, &deadline, is_cancelled)
                                .map_err(|err| map_timeout(err, last_was_password_protected))?;
                            continue;
                        }
                        Err(e) => return Err(map_timeout(e, last_was_password_protected)),
                    };
                    reused_cached = from_cache;
                    cache_key = Some(key);
                    tracing::info!(
                        "lockdown pair prepared reused={} deviceKey={} deviceCert={} hostCert={} rootCert={}",
                        from_cache,
                        record.device_public_key_pem().len(),
                        record.device_certificate_pem().len(),
                        record.host_certificate_pem().len(),
                        record.root_certificate_pem().len()
                    );
                    pair_record = Some(record.clone());
                    if from_cache {
                        let probe_ms = step_timeout_millis(&deadline)
                            .map_err(|e| map_timeout(e, last_was_password_protected))?
                            .min(4_000);
                        if matches!(
                            probe_pair_record(&self.connector, label, &record, probe_ms),
                            PairProbeOutcome::Valid
                        ) {
                            check_cancelled(is_cancelled)?;
                            self.emit_diag_once(
                                &mut last_diag_tag,
                                "cached-ok",
                                "lockdown cached pending pair record already accepted by iPhone",
                            );
                            if let Some(key) = &cache_key {
                                self.cache.remove(key);
                            }
                            return Ok(PairedRecord {
                                pair_record: record,
                                escrow_bag: None,
                            });
                        }
                    }
                    record
                }
            };

            // Subscribe insecure_notification_proxy BEFORE sending Pair so a quick Trust tap
            // cannot fire request_pair before ObserveNotification is registered.
            if notif_proxy.is_none()
                && notif_open_attempts < MAX_NOTIF_PROXY_OPEN_ATTEMPTS
                && !last_was_password_protected
            {
                notif_open_attempts += 1;
                notif_proxy = InsecureNotificationProxy::open(&self.connector, label, &deadline, is_cancelled);
                if notif_proxy.is_some() {
                    self.emit_diag_once(
                        &mut last_diag_tag,
                        "notif-sub",
                        "lockdown insecure_notification_proxy subscribed before Pair",
                    );
                }
            }

            tracing::info!("lockdown pair attempt={attempt}");
            let step_ms = step_timeout_millis(&deadline)
                .map_err(|e| map_timeout(e, last_was_password_protected))?;
            let pair_res = channel.request(&pair_request(label, &record)?, step_ms);
            check_cancelled(is_cancelled)?;
            drop(channel);

            match pair_res {
                Ok(response) => match error_code_or_none(&response)? {
                    None => {
                        let escrow_bag = optional_data(response.get("EscrowBag"))?;
                        check_cancelled(is_cancelled)?;
                        if let Some(key) = &cache_key {
                            self.cache.remove(key);
                        }
                        self.emit_diag_once(
                            &mut last_diag_tag,
                            "paired",
                            &format!(
                                "lockdown pair succeeded attempt={attempt} escrowBag={}",
                                escrow_bag.is_some()
                            ),
                        );
                        return Ok(PairedRecord {
                            pair_record: record,
                            escrow_bag,
                        });
                    }
                    Some(code) => match code.as_str() {
                        "PairingDialogResponsePending" => {
                            last_was_password_protected = false;
                            transient_remote_errors = 0;
                            self.emit_diag_once(
                                &mut last_diag_tag,
                                "pending",
                                "lockdown pair awaiting user Trust tap (PairingDialogResponsePending)",
                            );
                        }
                        // On iOS 16/17/18/26 with ExtendedPairingErrors=true, once the user taps
                        // "Trust" and enters the 6-digit passcode sheet to unlock SEP EscrowBag,
                        // lockdownd returns EscrowLocked / PasscodeRequired / MCChallengeRequired.
                        // Never abort or close USBMUX during passcode entry!
                        "EscrowLocked" | "PasscodeRequired" | "MCChallengeRequired" => {
                            last_was_password_protected = false;
                            transient_remote_errors = 0;
                            self.emit_diag_once(
                                &mut last_diag_tag,
                                &code,
                                &format!("lockdown pair Trust tapped; awaiting iPhone passcode entry ({code})"),
                            );
                        }
                        "PasswordProtected" => {
                            last_was_password_protected = true;
                            transient_remote_errors = 0;
                            self.emit_diag_once(
                                &mut last_diag_tag,
                                "locked",
                                "lockdown pair iPhone locked (PasswordProtected); awaiting unlock",
                            );
                        }
                        "SavePairRecordFailed" | "SessionActive" => {
                            transient_remote_errors += 1;
                            self.emit_diag_once(
                                &mut last_diag_tag,
                                &code,
                                &format!("lockdown pair transient remote busy ({code}) retry={transient_remote_errors}/{MAX_TRANSIENT_REMOTE_ERRORS}"),
                            );
                            if transient_remote_errors > MAX_TRANSIENT_REMOTE_ERRORS {
                                return Err(LockdownPairingError::RemoteError { code }.into());
                            }
                        }
                        "UserDeniedPairing" => {
                            if let Some(key) = &cache_key {
                                self.cache.remove(key);
                            }
                            self.emit_diag_once(
                                &mut last_diag_tag,
                                "denied",
                                "lockdown pair user tapped Don't Trust (UserDeniedPairing)",
                            );
                            return Err(LockdownPairingError::UserDeniedPairing.into());
                        }
                        "InvalidPairRecord" | "InvalidHostID" => {
                            if let Some(key) = &cache_key {
                                self.cache.remove(key);
                            }
                            if (reused_cached || attempt > 1) && !regenerated_once {
                                pair_record = None;
                                reused_cached = false;
                                regenerated_once = true;
                                self.emit_diag_once(
                                    &mut last_diag_tag,
                                    "regen",
                                    &format!("lockdown pair saw {code}; clearing cache and regenerating once"),
                                );
                                continue;
                            } else {
                                return Err(LockdownPairingError::RemoteError { code }.into());
                            }
                        }
                        _ => {
                            self.emit_diag_once(
                                &mut last_diag_tag,
                                &code,
                                &format!("lockdown pair remote error ({code})"),
                            );
                            return Err(LockdownPairingError::RemoteError { code }.into());
                        }
                    },
                },
                Err(e) if is_transient_pairing_error(&e) => {
                    tracing::info!("lockdown pair attempt={attempt} transient error (passcode/reset): {e}");
                }
                Err(e) => return Err(e),
            }

            // Wait for either instant request_pair notification (<50ms) OR one gentle retry_interval (1.8s),
            // then directly resend Pair (since iOS lockdownd only commits the pair record upon receiving
            // Pair after Trust + passcode approval — StartSession/ValidatePair cannot commit it).
            let cycle_deadline = deadline_after_millis(self.retry_interval_millis);
            let mut should_send_pair = false;
            while !should_send_pair {
                let cycle_rem = remaining_millis(cycle_deadline);
                if cycle_rem == 0 {
                    break;
                }
                if let Some(proxy) = &notif_proxy {
                    match proxy.wait_event(cycle_rem, &deadline, is_cancelled) {
                        Ok(NotifWaitResult::RequestPair) => {
                            self.emit_diag_once(
                                &mut last_diag_tag,
                                "notif-pair",
                                "lockdown notification_proxy received request_pair; sending Pair now",
                            );
                            should_send_pair = true;
                        }
                        Ok(NotifWaitResult::RequestHostBuid) => {
                            if let Ok(rem) = deadline.remaining_millis()
                                && let Ok(conn) = self.connector.connect(LOCKDOWN_PORT, 3_000u64.min(rem))
                            {
                                let ch = LockdownPlistChannel::new(conn);
                                let _ = set_untrusted_host_buid(&ch, label, system_buid, &deadline, is_cancelled);
                            }
                        }
                        Ok(NotifWaitResult::Closed) => {
                            notif_proxy = None;
                            let rem_sleep = remaining_millis(cycle_deadline);
                            if rem_sleep > 0 {
                                wait_for_retry_interval(rem_sleep, &deadline, is_cancelled)
                                    .map_err(|err| map_timeout(err, last_was_password_protected))?;
                            }
                            should_send_pair = true;
                        }
                        Ok(NotifWaitResult::Elapsed) => {
                            should_send_pair = true;
                        }
                        Err(e) => return Err(map_timeout(e, last_was_password_protected)),
                    }
                } else {
                    tracing::info!("lockdown trust pending; reconnecting before retry");
                    wait_for_retry_interval(cycle_rem, &deadline, is_cancelled)
                        .map_err(|err| map_timeout(err, last_was_password_protected))?;
                    should_send_pair = true;
                }
            }
        }""",
    "pairing.rs pair() loop",
)

replace_once(
    "crates/cars-usb/src/lockdown/pairing.rs",
    """fn generate_pair_record(
    channel: &LockdownPlistChannel,
    label: &str,
    host_id: &str,
    system_buid: &str,
    deadline: &Deadline,
    is_cancelled: &dyn Fn() -> bool,
) -> Result<LockdownPairRecord, UsbError> {
    let device_public_key = match get_value(channel, label, "DevicePublicKey", deadline, is_cancelled)? {
        LockdownPlistValue::Data(bytes) => bytes,
        _ => return Err(invalid_response("DevicePublicKey was not data")),
    };
    let wifi_address = match get_value(channel, label, "WiFiAddress", deadline, is_cancelled)? {
        LockdownPlistValue::Text(text) => text,
        _ => return Err(invalid_response("WiFiAddress was not text")),
    };
    LockdownPairRecordGenerator::generate(&device_public_key, &wifi_address, host_id, system_buid)
}""",
    """fn generate_or_reuse_pair_record(
    cache: &PendingPairCacheStore,
    channel: &LockdownPlistChannel,
    label: &str,
    host_id: &str,
    system_buid: &str,
    deadline: &Deadline,
    is_cancelled: &dyn Fn() -> bool,
) -> Result<(LockdownPairRecord, PendingPairKey, bool), UsbError> {
    let device_public_key = match get_value(channel, label, "DevicePublicKey", deadline, is_cancelled)? {
        LockdownPlistValue::Data(bytes) => bytes,
        _ => return Err(invalid_response("DevicePublicKey was not data")),
    };
    let key: PendingPairKey = (device_public_key.clone(), host_id.to_owned(), system_buid.to_owned());
    if let Some(cached) = cache.get(&key) {
        return Ok((cached, key, true));
    }
    let wifi_address = match get_value(channel, label, "WiFiAddress", deadline, is_cancelled)? {
        LockdownPlistValue::Text(text) => text,
        _ => return Err(invalid_response("WiFiAddress was not text")),
    };
    let generated = LockdownPairRecordGenerator::generate(&device_public_key, &wifi_address, host_id, system_buid)?;
    cache.insert(key.clone(), generated.clone());
    Ok((generated, key, false))
}""",
    "pairing.rs generate_or_reuse_pair_record",
)

replace_once(
    "crates/cars-usb/src/lockdown/pairing.rs",
    """fn wait_for_retry(deadline: &Deadline, is_cancelled: &dyn Fn() -> bool) -> Result<(), UsbError> {
    let mut remaining = RETRY_INTERVAL_MILLIS;""",
    """fn wait_for_retry_interval(
    interval_millis: u64,
    deadline: &Deadline,
    is_cancelled: &dyn Fn() -> bool,
) -> Result<(), UsbError> {
    let mut remaining = interval_millis;""",
    "pairing.rs wait_for_retry_interval",
)

# Update pairing.rs tests for isolated cache + new retry semantics, and add comprehensive new tests
replace_once(
    "crates/cars-usb/src/lockdown/pairing.rs",
    """    fn pair_with(connector: &Arc<ScriptedConnector>, total_timeout_millis: u64) -> Result<PairedRecord, UsbError> {
        let connector: Arc<dyn DeviceConnector> = connector.clone();
        LockdownPairingClient::new(connector).pair("carplay", "HOST-ID", "SYSTEM-BUID", total_timeout_millis, &never)
    }""",
    """    fn pair_with(connector: &Arc<ScriptedConnector>, total_timeout_millis: u64) -> Result<PairedRecord, UsbError> {
        let connector: Arc<dyn DeviceConnector> = connector.clone();
        LockdownPairingClient::with_isolated_cache(connector, 1_000)
            .pair("carplay", "HOST-ID", "SYSTEM-BUID", total_timeout_millis, &never)
    }""",
    "pairing.rs test pair_with isolated cache",
)

replace_once(
    "crates/cars-usb/src/lockdown/pairing.rs",
    """        let (connector, log) = pairing_connector(pair_handler(move |attempt| {
            if attempt == 1 {
                error_reply("PairingDialogResponsePending")
            } else {
                dict(vec![("EscrowBag", LockdownPlistValue::Data(reply_escrow.clone()))])
            }
        }));
        let started = Instant::now();
        let paired = pair_with(&connector, 30_000).unwrap();
        assert!(started.elapsed() >= Duration::from_millis(900));
        assert_eq!(paired.escrow_bag(), Some(escrow.as_slice()));
        assert_eq!(paired.pair_record().host_id(), "HOST-ID");
        assert_eq!(paired.pair_record().system_buid(), "SYSTEM-BUID");
        assert_eq!(paired.pair_record().device_public_key_pem(), device_public_key_pem());
        assert_eq!(format!("{paired:?}"), "PairedRecord(redacted)");
        assert_eq!(connector.ports(), vec![LOCKDOWN_PORT, LOCKDOWN_PORT]);
        connector.join();

        let log = log.lock();
        assert_eq!(
            names(&log, 1),
            ["SetValue", "GetValue:DevicePublicKey", "GetValue:WiFiAddress", "Pair"]
        );
        assert_eq!(names(&log, 2), ["SetValue", "Pair"]);""",
    """        let pair_calls = Arc::new(AtomicUsize::new(0));
        let pair_calls_ref = Arc::clone(&pair_calls);
        let (connector, log) = pairing_connector(Arc::new(move |_attempt, request| {
            if request_name(request) == "Pair" {
                if pair_calls_ref.fetch_add(1, Ordering::SeqCst) == 0 {
                    error_reply("PairingDialogResponsePending")
                } else {
                    dict(vec![("EscrowBag", LockdownPlistValue::Data(reply_escrow.clone()))])
                }
            } else {
                standard_reply(request, dict(Vec::new()))
            }
        }));
        let started = Instant::now();
        let paired = pair_with(&connector, 30_000).unwrap();
        assert!(started.elapsed() >= Duration::from_millis(900));
        assert_eq!(paired.escrow_bag(), Some(escrow.as_slice()));
        assert_eq!(paired.pair_record().host_id(), "HOST-ID");
        assert_eq!(paired.pair_record().system_buid(), "SYSTEM-BUID");
        assert_eq!(paired.pair_record().device_public_key_pem(), device_public_key_pem());
        assert_eq!(format!("{paired:?}"), "PairedRecord(redacted)");
        assert!(connector.ports().iter().all(|&p| p == LOCKDOWN_PORT));
        connector.join();

        let log = log.lock();
        assert_eq!(
            names(&log, 1),
            ["SetValue", "GetValue:DevicePublicKey", "GetValue:WiFiAddress", "Pair"]
        );""",
    "pairing.rs test pairing_succeeds_after_one_pending_dialog",
)

replace_once(
    "crates/cars-usb/src/lockdown/pairing.rs",
    """        let pair = &log[3].1;""",
    """        let pair = &log
            .iter()
            .find(|(_, request)| request_name(request) == "Pair")
            .expect("first Pair request")
            .1;""",
    "pairing.rs test find first Pair request after pre-pair notification proxy",
)

replace_once(
    "crates/cars-usb/src/lockdown/pairing.rs",
    """        let first_pair_record = pair.get("PairRecord").cloned();
        let second_pair_record = log
            .iter()
            .filter(|(attempt, request)| *attempt == 2 && request_name(request) == "Pair")
            .map(|(_, request)| request.get("PairRecord").cloned())
            .next()
            .unwrap();
        assert_eq!(first_pair_record, second_pair_record);
    }

    #[test]
    fn pairing_without_an_escrow_bag_returns_none() {
        let (connector, _log) = pairing_connector(pair_handler(|_| dict(vec![("Request", text("Pair"))])));
        let paired = pair_with(&connector, 30_000).unwrap();
        assert_eq!(paired.escrow_bag(), None);
        assert_eq!(connector.ports().len(), 1);
    }

    #[test]
    fn password_protected_is_a_typed_error() {
        let (connector, _log) = pairing_connector(pair_handler(|_| error_reply("PasswordProtected")));
        assert_eq!(
            pairing_error(pair_with(&connector, 30_000)),
            LockdownPairingError::PasswordProtected
        );
        assert_eq!(connector.ports().len(), 1);
    }""",
    """        let first_pair_record = pair.get("PairRecord").cloned();
        let second_pair_record = log
            .iter()
            .filter(|(_, request)| request_name(request) == "Pair")
            .nth(1)
            .map(|(_, request)| request.get("PairRecord").cloned())
            .unwrap();
        assert_eq!(first_pair_record, second_pair_record);
    }

    #[test]
    fn pairing_without_an_escrow_bag_returns_none() {
        let (connector, _log) = pairing_connector(pair_handler(|_| dict(vec![("Request", text("Pair"))])));
        let paired = pair_with(&connector, 30_000).unwrap();
        assert_eq!(paired.escrow_bag(), None);
        assert!(connector.ports().iter().all(|&p| p == LOCKDOWN_PORT));
    }

    #[test]
    fn password_protected_is_a_typed_error() {
        let (connector, _log) = pairing_connector(pair_handler(|_| error_reply("PasswordProtected")));
        assert_eq!(
            pairing_error(pair_with(&connector, 1_500)),
            LockdownPairingError::PasswordProtected
        );
        assert!(connector.ports().len() >= 2);
    }""",
    "pairing.rs test second_pair_record and password_protected timeout",
)

replace_once(
    "crates/cars-usb/src/lockdown/pairing.rs",
    """        for ((label, host_id, system_buid, timeout), message) in cases {
            match client.pair(label, host_id, system_buid, timeout, &never) {
                Err(UsbError::InvalidArgument(actual)) => assert_eq!(actual, message),
                other => panic!("expected InvalidArgument({message}), got {other:?}"),
            }
        }
        assert!(connector.ports().is_empty());
    }
}""",
    """        for ((label, host_id, system_buid, timeout), message) in cases {
            match client.pair(label, host_id, system_buid, timeout, &never) {
                Err(UsbError::InvalidArgument(actual)) => assert_eq!(actual, message),
                other => panic!("expected InvalidArgument({message}), got {other:?}"),
            }
        }
        assert!(connector.ports().is_empty());
    }

    #[test]
    fn insecure_notification_proxy_request_pair_with_passcode_delay_and_validate_pair() {
        const NOTIF_PORT: u16 = 52_100;
        let observed = Arc::new(Mutex::new(Vec::<String>::new()));
        let observed_ref = Arc::clone(&observed);
        let pair_calls = Arc::new(AtomicUsize::new(0));
        let pair_calls_ref = Arc::clone(&pair_calls);
        let validate_calls = Arc::new(AtomicUsize::new(0));
        let validate_calls_ref = Arc::clone(&validate_calls);
        let paired_done = Arc::new(AtomicBool::new(false));
        let paired_done_ref = Arc::clone(&paired_done);

        let connector = ScriptedConnector::new(move |port, channel| {
            if port == NOTIF_PORT {
                // Read both ObserveNotification commands
                for _ in 0..2 {
                    if let Ok(msg) = channel.receive(5_000) {
                        if let Some(name) = msg.get("Name").and_then(LockdownPlistValue::as_text) {
                            observed_ref.lock().push(name.to_owned());
                        }
                    }
                }
                // Simulate user entering 6-digit passcode on iOS 16/17/18 (~600ms delay)
                std::thread::sleep(Duration::from_millis(600));
                let _ = channel.send(&dict(vec![
                    ("Command", text("RelayNotification")),
                    ("Name", text(NOTIF_REQUEST_PAIR)),
                ]));
                std::thread::sleep(Duration::from_millis(500));
                return;
            }
            loop {
                let Ok(request) = channel.receive(10_000) else { return };
                let reply = match request_name(&request).as_str() {
                    "SetValue" => dict(vec![("Request", text("SetValue"))]),
                    "GetValue" => {
                        let value = match request.get("Key").and_then(LockdownPlistValue::as_text) {
                            Some("DevicePublicKey") => LockdownPlistValue::Data(device_public_key_pem().to_vec()),
                            Some("WiFiAddress") => text("aa:bb:cc:dd:ee:ff"),
                            _ => return,
                        };
                        dict(vec![("Request", text("GetValue")), ("Value", value)])
                    }
                    "StartService"
                        if request.get("Service").and_then(LockdownPlistValue::as_text)
                            == Some(INSECURE_NOTIFICATION_PROXY_SERVICE) =>
                    {
                        dict(vec![
                            ("Request", text("StartService")),
                            ("Port", LockdownPlistValue::Integer(i64::from(NOTIF_PORT))),
                        ])
                    }
                    "Pair" => {
                        let n = pair_calls_ref.fetch_add(1, Ordering::SeqCst);
                        if n == 0 {
                            error_reply("PairingDialogResponsePending")
                        } else {
                            paired_done_ref.store(true, Ordering::SeqCst);
                            dict(vec![("EscrowBag", LockdownPlistValue::Data(vec![1, 2, 3]))])
                        }
                    }
                    "ValidatePair" => {
                        validate_calls_ref.fetch_add(1, Ordering::SeqCst);
                        if paired_done_ref.load(Ordering::SeqCst) {
                            dict(vec![("Request", text("ValidatePair"))])
                        } else {
                            error_reply("InvalidPairRecord")
                        }
                    }
                    "StartSession" => {
                        if paired_done_ref.load(Ordering::SeqCst) {
                            dict(vec![
                                ("Request", text("StartSession")),
                                ("SessionID", text("sid-1")),
                                ("EnableSessionSSL", LockdownPlistValue::Boolean(true)),
                            ])
                        } else {
                            error_reply("InvalidHostID")
                        }
                    }
                    "StopSession" => dict(vec![("Request", text("StopSession"))]),
                    _ => error_reply("InvalidRequest"),
                };
                if channel.send(&reply).is_err() {
                    return;
                }
            }
        });

        let started = Instant::now();
        let connector_dyn: Arc<dyn DeviceConnector> = connector.clone();
        let paired = LockdownPairingClient::with_isolated_cache(connector_dyn, 4_000)
            .pair("carplay", "HOST-NOTIF", "BUID-NOTIF", 15_000, &never)
            .unwrap();
        // Notification woke us right after 600ms instead of waiting the full 4s poll interval!
        assert!(started.elapsed() < Duration::from_millis(3_000), "elapsed={:?}", started.elapsed());
        assert_eq!(paired.escrow_bag(), Some(&[1u8, 2, 3][..]));
        assert_eq!(pair_calls.load(Ordering::SeqCst), 2);
        // Pair success must return immediately without invoking deprecated ValidatePair
        assert_eq!(validate_calls.load(Ordering::SeqCst), 0);
        let obs = observed.lock().clone();
        assert_eq!(obs, vec![NOTIF_REQUEST_PAIR.to_owned(), NOTIF_REQUEST_HOST_BUID.to_owned()]);
    }

    #[test]
    fn escrow_locked_and_passcode_required_after_trust_tap_keep_polling_pair_and_succeed() {
        const NOTIF_PORT: u16 = 52_101;
        let pair_calls = Arc::new(AtomicUsize::new(0));
        let pair_calls_ref = Arc::clone(&pair_calls);
        let seen_certs = Arc::new(Mutex::new(Vec::<Vec<u8>>::new()));
        let seen_ref = Arc::clone(&seen_certs);

        let connector = ScriptedConnector::new(move |port, channel| {
            if port == NOTIF_PORT {
                for _ in 0..2 {
                    let _ = channel.receive(5_000);
                }
                // User taps Trust quickly -> iOS fires request_pair once, then shows 6-digit passcode sheet
                std::thread::sleep(Duration::from_millis(80));
                let _ = channel.send(&dict(vec![
                    ("Command", text("RelayNotification")),
                    ("Name", text(NOTIF_REQUEST_PAIR)),
                ]));
                // No second notification is emitted after the 6th digit is entered!
                std::thread::sleep(Duration::from_millis(900));
                return;
            }
            loop {
                let Ok(req) = channel.receive(10_000) else { return };
                let reply = match request_name(&req).as_str() {
                    "SetValue" => dict(vec![("Request", text("SetValue"))]),
                    "GetValue" => {
                        let val = match req.get("Key").and_then(LockdownPlistValue::as_text) {
                            Some("DevicePublicKey") => LockdownPlistValue::Data(device_public_key_pem().to_vec()),
                            Some("WiFiAddress") => text("aa:bb:cc:dd:ee:ff"),
                            _ => return,
                        };
                        dict(vec![("Request", text("GetValue")), ("Value", val)])
                    }
                    "StartService"
                        if req.get("Service").and_then(LockdownPlistValue::as_text)
                            == Some(INSECURE_NOTIFICATION_PROXY_SERVICE) =>
                    {
                        dict(vec![
                            ("Request", text("StartService")),
                            ("Port", LockdownPlistValue::Integer(i64::from(NOTIF_PORT))),
                        ])
                    }
                    "Pair" => {
                        if let Some(cert) = req
                            .get("PairRecord")
                            .and_then(LockdownPlistValue::as_dictionary)
                            .and_then(|d| d.get("HostCertificate"))
                            .and_then(LockdownPlistValue::as_data)
                        {
                            seen_ref.lock().push(cert.to_vec());
                        }
                        match pair_calls_ref.fetch_add(1, Ordering::SeqCst) {
                            0 => error_reply("PairingDialogResponsePending"),
                            1 => error_reply("EscrowLocked"),
                            2 => error_reply("PasscodeRequired"),
                            _ => dict(vec![("EscrowBag", LockdownPlistValue::Data(vec![9, 8, 7]))]),
                        }
                    }
                    _ => error_reply("InvalidRequest"),
                };
                if channel.send(&reply).is_err() {
                    return;
                }
            }
        });

        let started = Instant::now();
        let conn_dyn: Arc<dyn DeviceConnector> = connector.clone();
        let paired = LockdownPairingClient::with_isolated_cache(conn_dyn, 120)
            .pair("carplay", "HOST-ESCROW", "BUID-ESCROW", 10_000, &never)
            .unwrap();
        assert_eq!(paired.escrow_bag(), Some(&[9u8, 8, 7][..]));
        assert_eq!(pair_calls.load(Ordering::SeqCst), 4);
        assert!(started.elapsed() < Duration::from_secs(2), "elapsed={:?}", started.elapsed());
        let certs = seen_certs.lock();
        assert_eq!(certs.len(), 4);
        assert!(certs.iter().all(|c| c == &certs[0]), "must keep same HostCertificate across EscrowLocked/PasscodeRequired");
    }

    #[test]
    fn pair_success_returns_immediately_even_when_validate_pair_is_rejected() {
        let pair_calls = Arc::new(AtomicUsize::new(0));
        let pair_calls_ref = Arc::clone(&pair_calls);
        let validate_calls = Arc::new(AtomicUsize::new(0));
        let validate_calls_ref = Arc::clone(&validate_calls);
        let (connector, _) = pairing_connector(Arc::new(move |_, req| match request_name(req).as_str() {
            "Pair" => {
                pair_calls_ref.fetch_add(1, Ordering::SeqCst);
                dict(vec![("EscrowBag", LockdownPlistValue::Data(vec![4, 5, 6]))])
            }
            "ValidatePair" => {
                validate_calls_ref.fetch_add(1, Ordering::SeqCst);
                error_reply("InvalidPairRecord")
            }
            "StartSession" => error_reply("InvalidRequest"),
            _ => standard_reply(req, dict(Vec::new())),
        }));
        let conn_dyn: Arc<dyn DeviceConnector> = connector.clone();
        let paired = LockdownPairingClient::with_isolated_cache(conn_dyn, 100)
            .pair("carplay", "HOST-NOVAL", "BUID-NOVAL", 10_000, &never)
            .unwrap();
        assert_eq!(paired.escrow_bag(), Some(&[4u8, 5, 6][..]));
        assert_eq!(pair_calls.load(Ordering::SeqCst), 1);
        assert_eq!(validate_calls.load(Ordering::SeqCst), 0);
    }

    #[test]
    fn password_protected_retries_until_unlock_and_succeeds() {
        let pair_calls = Arc::new(AtomicUsize::new(0));
        let pair_calls_ref = Arc::clone(&pair_calls);
        let (connector, _log) = pairing_connector(Arc::new(move |_, request| {
            if request_name(request) == "Pair" {
                let n = pair_calls_ref.fetch_add(1, Ordering::SeqCst);
                if n < 2 {
                    error_reply("PasswordProtected")
                } else {
                    dict(vec![("Request", text("Pair"))])
                }
            } else {
                standard_reply(request, dict(Vec::new()))
            }
        }));
        let connector_dyn: Arc<dyn DeviceConnector> = connector.clone();
        let paired = LockdownPairingClient::with_isolated_cache(connector_dyn, 150)
            .pair("carplay", "HOST-UNLOCK", "BUID-UNLOCK", 10_000, &never)
            .unwrap();
        assert_eq!(paired.pair_record().host_id(), "HOST-UNLOCK");
        assert_eq!(pair_calls.load(Ordering::SeqCst), 3);
    }

    #[test]
    fn pending_pair_cache_supports_multiple_phones_and_clears_on_denied_or_invalid() {
        let cache = Arc::new(PendingPairCacheStore::default());
        let key_a: PendingPairKey = (b"pub-a".to_vec(), "H1".into(), "B1".into());
        let key_b: PendingPairKey = (b"pub-b".to_vec(), "H1".into(), "B1".into());
        let rec_a = super::super::plist_channel::scripted::pair_record().clone();
        let rec_b = LockdownPairRecord::restore(
            "H2",
            "B2",
            "11:22:33:44:55:66",
            b"pub-b",
            b"dev-b",
            b"hp-b",
            b"hc-b",
            b"rp-b",
            b"rc-b",
        )
        .unwrap();
        cache.insert(key_a.clone(), rec_a);
        cache.insert(key_b.clone(), rec_b);
        assert!(cache.get(&key_a).is_some());
        assert!(cache.get(&key_b).is_some());
        assert_eq!(cache.get(&key_b).unwrap().host_id(), "H2");
        cache.remove(&key_a);
        assert!(cache.get(&key_a).is_none());
        assert!(cache.get(&key_b).is_some());
    }

    #[test]
    fn pending_pair_cache_expires_entries_past_ttl() {
        let cache = PendingPairCacheStore::default();
        let key: PendingPairKey = (b"pub-ttl".to_vec(), "H-TTL".into(), "B-TTL".into());
        let rec = super::super::plist_channel::scripted::pair_record().clone();
        let t0 = 1_000_000_000u64;
        cache.insert_at(key.clone(), rec, t0);
        assert!(cache.get_at(&key, t0 + PENDING_CACHE_TTL_NANOS).is_some());
        assert!(cache.get_at(&key, t0 + PENDING_CACHE_TTL_NANOS + 1).is_none());
    }

    #[test]
    fn cached_pending_record_survives_invalid_host_id_during_passcode_entry() {
        let shared_cache = Arc::new(PendingPairCacheStore::default());
        let seen_certs = Arc::new(Mutex::new(Vec::<Vec<u8>>::new()));
        let seen_ref1 = Arc::clone(&seen_certs);

        // First pairing attempt caches certs and times out while Trust dialog is pending
        let (conn1, _) = pairing_connector(Arc::new(move |_, request| match request_name(request).as_str() {
            "Pair" => {
                if let Some(cert) = request
                    .get("PairRecord")
                    .and_then(LockdownPlistValue::as_dictionary)
                    .and_then(|d| d.get("HostCertificate"))
                    .and_then(LockdownPlistValue::as_data)
                {
                    seen_ref1.lock().push(cert.to_vec());
                }
                error_reply("PairingDialogResponsePending")
            }
            "StartSession" => error_reply("InvalidHostID"),
            _ => standard_reply(request, dict(Vec::new())),
        }));
        let err = LockdownPairingClient::with_cache(conn1, shared_cache.clone(), 120)
            .pair("carplay", "HOST-REUSE", "BUID-REUSE", 1_200, &never)
            .unwrap_err();
        assert!(matches!(err, UsbError::Pairing(LockdownPairingError::TimedOut)));
        assert!(!seen_certs.lock().is_empty());
        let original_cert = seen_certs.lock()[0].clone();

        // Second pairing attempt reuses cached certs; StartSession returns InvalidHostID while user
        // finishes passcode across multiple retries -> certs must NEVER be discarded or regenerated!
        let pair_calls = Arc::new(AtomicUsize::new(0));
        let pair_calls_ref = Arc::clone(&pair_calls);
        let seen_ref2 = Arc::clone(&seen_certs);
        let trusted = Arc::new(AtomicBool::new(false));
        let trusted_ref = Arc::clone(&trusted);
        let (conn2, _) = pairing_connector(Arc::new(move |_, request| match request_name(request).as_str() {
            "StartSession" => {
                if trusted_ref.load(Ordering::SeqCst) {
                    dict(vec![
                        ("Request", text("StartSession")),
                        ("SessionID", text("sid-ok")),
                        ("EnableSessionSSL", LockdownPlistValue::Boolean(true)),
                    ])
                } else {
                    error_reply("InvalidHostID")
                }
            }
            "ValidatePair" => error_reply("InvalidRequest"),
            "Pair" => {
                if let Some(cert) = request
                    .get("PairRecord")
                    .and_then(LockdownPlistValue::as_dictionary)
                    .and_then(|d| d.get("HostCertificate"))
                    .and_then(LockdownPlistValue::as_data)
                {
                    seen_ref2.lock().push(cert.to_vec());
                }
                let n = pair_calls_ref.fetch_add(1, Ordering::SeqCst);
                if n < 2 {
                    error_reply("PairingDialogResponsePending")
                } else {
                    trusted_ref.store(true, Ordering::SeqCst);
                    dict(vec![("Request", text("Pair"))])
                }
            }
            _ => standard_reply(request, dict(Vec::new())),
        }));

        let paired = LockdownPairingClient::with_cache(conn2, shared_cache, 100)
            .pair("carplay", "HOST-REUSE", "BUID-REUSE", 10_000, &never)
            .unwrap();
        assert_eq!(paired.pair_record().host_certificate_pem(), original_cert.as_slice());
        assert!(seen_certs.lock().iter().all(|c| *c == original_cert));
        assert_eq!(pair_calls.load(Ordering::SeqCst), 3);
    }

    #[test]
    fn start_session_with_tls_skips_plaintext_stop_session_and_validate_pair_eof_falls_back() {
        let requests = Arc::new(Mutex::new(Vec::<String>::new()));
        let req_ref = Arc::clone(&requests);
        let connector = ScriptedConnector::new(move |_port, channel| {
            loop {
                let Ok(req) = channel.receive(5_000) else { return };
                let name = request_name(&req);
                req_ref.lock().push(name.clone());
                match name.as_str() {
                    "SetValue" => {
                        let _ = channel.send(&dict(vec![("Request", text("SetValue"))]));
                    }
                    "GetValue" => {
                        let val = match req.get("Key").and_then(LockdownPlistValue::as_text) {
                            Some("DevicePublicKey") => LockdownPlistValue::Data(device_public_key_pem().to_vec()),
                            _ => text("aa:bb:cc:dd:ee:ff"),
                        };
                        let _ = channel.send(&dict(vec![("Request", text("GetValue")), ("Value", val)]));
                    }
                    "Pair" => {
                        let _ = channel.send(&dict(vec![("Request", text("Pair"))]));
                    }
                    // Simulate deprecated ValidatePair dropping connection with EOF
                    "ValidatePair" => return,
                    "StartSession" => {
                        let _ = channel.send(&dict(vec![
                            ("Request", text("StartSession")),
                            ("SessionID", text("sid-tls")),
                            ("EnableSessionSSL", LockdownPlistValue::Boolean(true)),
                        ]));
                    }
                    _ => {
                        let _ = channel.send(&error_reply("InvalidRequest"));
                    }
                }
            }
        });

        let conn_dyn: Arc<dyn DeviceConnector> = connector.clone();
        let paired = LockdownPairingClient::with_isolated_cache(conn_dyn.clone(), 100)
            .pair("carplay", "HOST-TLS", "BUID-TLS", 10_000, &never)
            .unwrap();
        assert_eq!(paired.pair_record().host_id(), "HOST-TLS");
        // Probe directly as well
        assert_eq!(
            probe_pair_record(&conn_dyn, "carplay", paired.pair_record(), 2_000),
            PairProbeOutcome::Valid
        );
        connector.join();
        let seen = requests.lock().clone();
        assert!(seen.contains(&"StartSession".to_owned()));
        assert!(!seen.contains(&"StopSession".to_owned()), "must never send plaintext StopSession over TLS socket: {seen:?}");
    }
}""",
    "pairing.rs new unit tests",
)

# 2g2. Add cancellable USBMUX handshake open to mux/host.rs so preflight aborts promptly on stop/reset_trust
replace_once(
    "crates/cars-usb/src/mux/host.rs",
    """    /// Performs the USBMUX v2 handshake and starts the framed reader.
    pub fn open(pipe: Arc<dyn UsbPipe>, read_timeout_millis: u64, on_diagnostic: Diag) -> Result<Arc<Self>, UsbError> {
        if read_timeout_millis == 0 {
            return Err(UsbError::InvalidArgument("readTimeoutMillis must be positive".into()));
        }
        let host = Self::new(pipe, read_timeout_millis, on_diagnostic);
        match host.begin() {
            Ok(()) => Ok(host),
            Err(error) => {
                host.close();
                Err(error)
            }
        }
    }""",
    """    /// Performs the USBMUX v2 handshake and starts the framed reader.
    pub fn open(pipe: Arc<dyn UsbPipe>, read_timeout_millis: u64, on_diagnostic: Diag) -> Result<Arc<Self>, UsbError> {
        Self::open_cancellable(
            pipe,
            read_timeout_millis,
            HANDSHAKE_TIMEOUT_MILLIS,
            on_diagnostic,
            &|| false,
        )
    }

    /// Performs the USBMUX v2 handshake with a custom timeout and cancellation polling.
    pub fn open_cancellable(
        pipe: Arc<dyn UsbPipe>,
        read_timeout_millis: u64,
        handshake_timeout_millis: u64,
        on_diagnostic: Diag,
        is_cancelled: &dyn Fn() -> bool,
    ) -> Result<Arc<Self>, UsbError> {
        if read_timeout_millis == 0 {
            return Err(UsbError::InvalidArgument("readTimeoutMillis must be positive".into()));
        }
        if is_cancelled() {
            pipe.close();
            return Err(UsbError::Cancelled("USBMUX open was cancelled".into()));
        }
        let host = Self::new(pipe, read_timeout_millis, on_diagnostic);
        match host.begin_cancellable(handshake_timeout_millis.max(1), is_cancelled) {
            Ok(()) => Ok(host),
            Err(error) => {
                host.close();
                Err(error)
            }
        }
    }""",
    "mux/host.rs open_cancellable",
)

replace_once(
    "crates/cars-usb/src/mux/host.rs",
    """    fn begin(self: &Arc<Self>) -> Result<(), UsbError> {
        let mut version = vec![0u8; VERSION_MESSAGE_BYTES];
        put_u32(&mut version, 0, PROTOCOL_VERSION);
        put_u32(&mut version, 4, VERSION_MESSAGE_BYTES as u32);
        put_u32(&mut version, 8, USBMUX_VERSION);
        self.pipe.write(&version, HANDSHAKE_TIMEOUT_MILLIS)?;
        // The phone replies with the same proto=0, length=20, version=2 packet. Protocol 1 is not
        // a distinct "version reply" here; waiting for it discards the valid reply and times out.
        let deadline = deadline_after_millis(HANDSHAKE_TIMEOUT_MILLIS);
        let mut stale_frames = 0u32;
        let reply = loop {
            if remaining_nanos(deadline) == 0 {
                return Err(UsbError::TimedOut(
                    "Timed out waiting for the USBMUX version reply".into(),
                ));
            }
            let reply = self
                .take_frame(remaining_millis(deadline))?
                .ok_or_else(|| UsbError::TimedOut("Timed out waiting for the USBMUX version reply".into()))?;""",
    """    fn begin_cancellable(
        self: &Arc<Self>,
        handshake_timeout_millis: u64,
        is_cancelled: &dyn Fn() -> bool,
    ) -> Result<(), UsbError> {
        if is_cancelled() {
            return Err(UsbError::Cancelled("USBMUX handshake was cancelled".into()));
        }
        let mut version = vec![0u8; VERSION_MESSAGE_BYTES];
        put_u32(&mut version, 0, PROTOCOL_VERSION);
        put_u32(&mut version, 4, VERSION_MESSAGE_BYTES as u32);
        put_u32(&mut version, 8, USBMUX_VERSION);
        self.pipe.write(&version, handshake_timeout_millis.min(WRITE_TIMEOUT_MILLIS))?;
        // The phone replies with the same proto=0, length=20, version=2 packet. Protocol 1 is not
        // a distinct "version reply" here; waiting for it discards the valid reply and times out.
        let deadline = deadline_after_millis(handshake_timeout_millis);
        let mut stale_frames = 0u32;
        let reply = loop {
            if is_cancelled() {
                return Err(UsbError::Cancelled("USBMUX handshake was cancelled".into()));
            }
            let rem_ms = remaining_millis(deadline);
            if remaining_nanos(deadline) == 0 || rem_ms == 0 {
                return Err(UsbError::TimedOut(
                    "Timed out waiting for the USBMUX version reply".into(),
                ));
            }
            let Some(reply) = self.take_frame(rem_ms.min(250))? else {
                continue;
            };""",
    "mux/host.rs begin_cancellable",
)

# 2h. Patch IphoneUsbHost (cars-usb/src/iphone/host.rs):
#     - UsbmuxPreflightHandler + open_carplay_within_preflight
#     - Pre-0x52 USBMUX Config 3/4 preflight when unpaired, and post-rejection/unanswered preflight when paired
#     - Mode 3 fallback (0x52 wIndex=4 -> fallback wIndex=3) when paired / after preflight
#     - Wire IphoneUsbPipe::with_device for bulk stall CLEAR_FEATURE(ENDPOINT_HALT) recovery
replace_once(
    "crates/cars-usb/src/iphone/host.rs",
    """const CARPLAY_CONFIGURATION_REQUEST: u8 = 0x52;
const CARPLAY_CONFIGURATION_INDEX: u16 = 0x0004;
const VENDOR_RESPONSE_LENGTH: usize = 1;
const CONTROL_TRANSFER_TIMEOUT_MILLIS: u64 = 1_000;""",
    """const CARPLAY_CONFIGURATION_REQUEST: u8 = 0x52;
const CARPLAY_CONFIGURATION_INDEX: u16 = 0x0004;
const CARPLAY_MODE3_CONFIGURATION_INDEX: u16 = 0x0003;
const VENDOR_RESPONSE_LENGTH: usize = 1;
const CONTROL_TRANSFER_TIMEOUT_MILLIS: u64 = 1_000;
const PREFLIGHT_SETTLE_MILLIS: u64 = 300;
const PREFLIGHT_SETTLE_SLICE_MILLIS: u64 = 50;

/// Callback allowing `DirectUsb` to perform Lockdown probing/pairing over a USBMUX-only
/// configuration (Config 4 or Config 3) before sending `0x52` or after `0x52` is rejected/unanswered.
pub trait UsbmuxPreflightHandler {
    fn has_saved_pair_record(&self, serial: Option<&str>) -> Result<bool, UsbError>;
    /// Runs USBMUX Lockdown probe/pairing on a pre-transition config.
    /// Returns `Ok(true)` if a new pairing completed during this preflight,
    /// or `Ok(false)` if an existing saved pair record was verified.
    fn run_usbmux_preflight(
        &self,
        serial: Option<&str>,
        pipe: Arc<dyn UsbPipe>,
        after_transition_failed: bool,
        is_cancelled: &dyn Fn() -> bool,
    ) -> Result<bool, UsbError>;
}""",
    "host.rs preflight trait and mode3 const",
)

replace_once(
    "crates/cars-usb/src/iphone/host.rs",
    """    pub fn open_carplay_within(
        &self,
        timeouts: CarPlayOpenTimeouts,
        is_cancelled: &dyn Fn() -> bool,
    ) -> Result<IphoneCarPlayDevice, UsbError> {
        let mut info = self.wait_for_iphone(timeouts.appear_millis, is_cancelled)?;
        let mut reenumeration_attempts: u32 = 0;
        loop {
            check_cancelled(is_cancelled)?;
            let handle = self.host.open(&info)?;
            let configurations = match handle.configurations() {
                Ok(configurations) => configurations,
                Err(error) => {
                    handle.close();
                    return Err(error);
                }
            };
            let configuration = IphoneCarPlayConfiguration::find(&configurations).cloned();
            let car_play_mode = configuration
                .as_ref()
                .is_some_and(IphoneCarPlayConfiguration::is_car_play_mode);
            let session_already_started = self.session_memory.started_on(&info.key);
            let action = WiredConfigurationAction::choose(
                configuration.is_some(),
                car_play_mode,
                reenumeration_attempts,
                MAXIMUM_REENUMERATION_ATTEMPTS,
                session_already_started,
            );
            self.diagnostic(&format!(
                "USB configuration ready={} configurationId={} reenumerationAttempts={} {}action={}",
                configuration.is_some(),
                configuration
                    .as_ref()
                    .map_or("none".to_string(), |it| it.value.to_string()),
                reenumeration_attempts,
                if session_already_started && car_play_mode {
                    "previousSessionOnThisEnumeration=true "
                } else {
                    ""
                },
                action.diagnostic(),
            ));
            if let Err(error) = check_cancelled(is_cancelled) {
                handle.close();
                return Err(error);
            }
            match (action, configuration) {
                (WiredConfigurationAction::Use | WiredConfigurationAction::UseWithoutAppleEthernet, Some(chosen)) => {
                    return self.open_iap2_usb_session(&info, handle, &configurations, chosen);
                }
                (WiredConfigurationAction::RequestTransition, configuration) => {
                    let fallback = WiredConfigurationAction::fallback_after_rejection(
                        configuration.is_some(),
                        car_play_mode,
                        session_already_started,
                    );
                    reenumeration_attempts += 1;
                    self.diagnostic(&format!("USB transition requested count={reenumeration_attempts}"));
                    let requested_at = nano_time();
                    match self.request_car_play_reenumeration(handle.as_ref(), &configurations) {
                        Ok(()) => {
                            handle.close();
                            info = self.wait_for_reenumeration(
                                &info,
                                requested_at,
                                reenumeration_attempts,
                                timeouts.reenumeration_millis,
                                is_cancelled,
                            )?;
                        }
                        Err(error) => match configuration {
                            Some(chosen) if fallback => {
                                self.diagnostic(&format!(
                                    "USB transition rejected; using the configuration the iPhone offers error={error}"
                                ));
                                return self.open_iap2_usb_session(&info, handle, &configurations, chosen);
                            }
                            _ => {
                                handle.close();
                                return Err(error);
                            }
                        },
                    }
                }
                _ => {
                    handle.close();
                    return Err(UsbError::Protocol(
                        "iPhone did not expose a complete CarPlay USB configuration".to_string(),
                    ));
                }
            }
        }
    }""",
    """    pub fn open_carplay_within(
        &self,
        timeouts: CarPlayOpenTimeouts,
        is_cancelled: &dyn Fn() -> bool,
    ) -> Result<IphoneCarPlayDevice, UsbError> {
        self.open_carplay_within_preflight(timeouts, is_cancelled, None)
    }

    /// [`Self::open_carplay_within`] with optional pre-transition USBMUX Lockdown preflight and
    /// mode-3 (`wIndex=3`) fallback for paired / freshly-paired iPhones.
    pub fn open_carplay_within_preflight(
        &self,
        timeouts: CarPlayOpenTimeouts,
        is_cancelled: &dyn Fn() -> bool,
        preflight: Option<&dyn UsbmuxPreflightHandler>,
    ) -> Result<IphoneCarPlayDevice, UsbError> {
        let mut info = self.wait_for_iphone(timeouts.appear_millis, is_cancelled)?;
        let mut reenumeration_attempts: u32 = 0;
        let mut preflight_ran = false;
        let mut preflight_freshly_paired = false;
        let mut allow_mode3_fallback = false;
        loop {
            check_cancelled(is_cancelled)?;
            let handle = self.host.open(&info)?;
            // Sync `info.key` / `info.serial` from the actual opened handle in case the USB host
            // transparently recovered a bounced/re-enumerated Apple device during `open()`.
            let opened_info = handle.info();
            if opened_info.key != info.key {
                self.diagnostic(&format!(
                    "USB open recovered bounced device key {} -> {}",
                    info.key, opened_info.key
                ));
                info.key = opened_info.key;
            }
            if info.serial.is_none() && opened_info.serial.is_some() {
                info.serial = opened_info.serial;
            }
            let configurations = match handle.configurations() {
                Ok(configurations) => configurations,
                Err(error) => {
                    handle.close();
                    return Err(error);
                }
            };
            let configuration = IphoneCarPlayConfiguration::find(&configurations).cloned();
            let usbmux_only = IphoneCarPlayConfiguration::find_usbmux_only(&configurations).cloned();
            let car_play_mode = configuration
                .as_ref()
                .is_some_and(IphoneCarPlayConfiguration::is_car_play_mode);
            let session_already_started = self.session_memory.started_on(&info.key);

            // When true CarPlay mode (with Apple Ethernet ff.fd.01) is not yet exposed — covering
            // both 4-config initial iPhones (no NCM) AND untrusted iOS 17/18 Config 5 (USBMUX+NCM
            // without ff.fd.01) — run USBMUX Lockdown preflight before 0x52 when unpaired, or after
            // an unanswered 0x52 when a saved record exists.
            if !car_play_mode
                && usbmux_only.is_some()
                && !preflight_ran
                && let Some(pf) = preflight
            {
                let has_saved = match pf.has_saved_pair_record(info.serial.as_deref()) {
                    Ok(saved) => saved,
                    Err(error) => {
                        handle.close();
                        return Err(error);
                    }
                };
                if has_saved {
                    allow_mode3_fallback = true;
                }
                if !has_saved || reenumeration_attempts > 0 {
                    let after_failed = reenumeration_attempts > 0;
                    self.diagnostic(if after_failed {
                        "USB transition unanswered without CarPlay mode; entering Lockdown preflight"
                    } else {
                        "USB CarPlay mode absent and no saved pair record; entering USBMUX Lockdown preflight"
                    });
                    let freshly = self.run_preflight_and_settle(
                        &mut info,
                        handle,
                        &configurations,
                        pf,
                        after_failed,
                        timeouts.appear_millis,
                        is_cancelled,
                    )?;
                    preflight_ran = true;
                    preflight_freshly_paired = freshly;
                    allow_mode3_fallback = true;
                    reenumeration_attempts = 0;
                    continue;
                }
            }

            let action = WiredConfigurationAction::choose(
                configuration.is_some(),
                car_play_mode,
                reenumeration_attempts,
                MAXIMUM_REENUMERATION_ATTEMPTS,
                session_already_started,
            );
            self.diagnostic(&format!(
                "USB configuration ready={} configurationId={} reenumerationAttempts={} {}action={}",
                configuration.is_some(),
                configuration
                    .as_ref()
                    .map_or("none".to_string(), |it| it.value.to_string()),
                reenumeration_attempts,
                if session_already_started && car_play_mode {
                    "previousSessionOnThisEnumeration=true "
                } else {
                    ""
                },
                action.diagnostic(),
            ));
            if let Err(error) = check_cancelled(is_cancelled) {
                handle.close();
                return Err(error);
            }
            match (action, configuration) {
                (WiredConfigurationAction::Use | WiredConfigurationAction::UseWithoutAppleEthernet, Some(chosen)) => {
                    return self.open_iap2_usb_session(&info, handle, &configurations, chosen);
                }
                (WiredConfigurationAction::RequestTransition, configuration) => {
                    let fallback = WiredConfigurationAction::fallback_after_rejection(
                        configuration.is_some(),
                        car_play_mode,
                        session_already_started,
                    );
                    reenumeration_attempts += 1;
                    self.diagnostic(&format!("USB transition requested count={reenumeration_attempts}"));
                    let requested_at = nano_time();
                    match self.request_car_play_reenumeration(
                        &info,
                        handle.as_ref(),
                        &configurations,
                        allow_mode3_fallback,
                        preflight_freshly_paired,
                        configuration.is_some(),
                        is_cancelled,
                    ) {
                        Ok(()) => {
                            handle.close();
                            info = self.wait_for_reenumeration(
                                &info,
                                requested_at,
                                reenumeration_attempts,
                                timeouts.reenumeration_millis,
                                is_cancelled,
                            )?;
                        }
                        Err(error) => {
                            if matches!(error, UsbError::Cancelled(_) | UsbError::DeviceUnavailable(_)) {
                                handle.close();
                                return Err(error);
                            }
                            if !car_play_mode && usbmux_only.is_some() && !preflight_ran && preflight.is_some() {
                                let Some(pf) = preflight else {
                                    handle.close();
                                    return Err(error);
                                };
                                self.diagnostic(
                                    "USB transition rejected without CarPlay mode; entering Lockdown preflight before retrying 0x52",
                                );
                                let freshly = self.run_preflight_and_settle(
                                    &mut info,
                                    handle,
                                    &configurations,
                                    pf,
                                    true,
                                    timeouts.appear_millis,
                                    is_cancelled,
                                )?;
                                preflight_ran = true;
                                preflight_freshly_paired = freshly;
                                allow_mode3_fallback = true;
                                reenumeration_attempts = 0;
                                continue;
                            }
                            match configuration {
                                Some(chosen) if fallback => {
                                    self.diagnostic(&format!(
                                        "USB transition rejected; using the configuration the iPhone offers error={error}"
                                    ));
                                    return self.open_iap2_usb_session(&info, handle, &configurations, chosen);
                                }
                                _ => {
                                    handle.close();
                                    return Err(error);
                                }
                            }
                        }
                    }
                }
                _ => {
                    handle.close();
                    return Err(UsbError::Protocol(
                        "iPhone did not expose a complete CarPlay USB configuration".to_string(),
                    ));
                }
            }
        }
    }

    fn run_preflight_and_settle(
        &self,
        info: &mut UsbDeviceInfo,
        handle: Arc<dyn UsbDeviceHandle>,
        configurations: &[UsbConfigurationDesc],
        preflight: &dyn UsbmuxPreflightHandler,
        after_transition_failed: bool,
        appear_millis: u64,
        is_cancelled: &dyn Fn() -> bool,
    ) -> Result<bool, UsbError> {
        let candidates: Vec<UsbConfigurationDesc> = IphoneCarPlayConfiguration::usbmux_only_candidates(configurations)
            .into_iter()
            .cloned()
            .collect();
        if candidates.is_empty() {
            handle.close();
            return Err(UsbError::Protocol(
                "iPhone exposed no USBMUX configuration for Lockdown preflight".to_string(),
            ));
        }
        let mut opened: Option<IphoneCarPlayDevice> = None;
        let mut last_err: Option<UsbError> = None;
        let mut cur_handle = Some(handle);
        for candidate in candidates {
            let h = match cur_handle.take() {
                Some(h) => h,
                None => self.host.open(info)?,
            };
            self.diagnostic(&format!(
                "USB preflight selecting USBMUX config={} detail={}",
                candidate.value,
                IphoneCarPlayConfiguration::describe(&candidate),
            ));
            match self.open_iap2_usb_session(info, h, configurations, candidate) {
                Ok(dev) => {
                    opened = Some(dev);
                    break;
                }
                Err(e) => {
                    last_err = Some(e);
                }
            }
        }
        let preflight_dev = match opened {
            Some(dev) => dev,
            None => {
                return Err(last_err.unwrap_or_else(|| {
                    UsbError::DeviceUnavailable("Could not open USBMUX configuration for preflight".to_string())
                }));
            }
        };

        let outcome = preflight.run_usbmux_preflight(
            info.serial.as_deref(),
            preflight_dev.pipe.clone(),
            after_transition_failed,
            is_cancelled,
        );
        // Cleanly close preflight USBMUX pipe + USB device handle before settling & sending 0x52.
        preflight_dev.pipe.close();
        preflight_dev.device.close();
        let freshly_paired = outcome?;

        // Settle ~300ms while respecting cancellation before sending 0x52.
        let mut remaining = PREFLIGHT_SETTLE_MILLIS;
        while remaining > 0 {
            check_cancelled(is_cancelled)?;
            let slice = PREFLIGHT_SETTLE_SLICE_MILLIS.min(remaining);
            std::thread::sleep(Duration::from_millis(slice));
            remaining -= slice;
        }
        // Re-discover the iPhone in case Trust itself triggered a quick enumeration refresh.
        if let Ok(found) = self.wait_for_iphone(appear_millis.min(5_000), is_cancelled) {
            *info = found;
        }
        Ok(freshly_paired)
    }""",
    "host.rs open_carplay_within_preflight",
)

replace_once(
    "crates/cars-usb/src/iphone/host.rs",
    """    fn request_car_play_reenumeration(
        &self,
        handle: &dyn UsbDeviceHandle,
        configurations: &[UsbConfigurationDesc],
    ) -> Result<(), UsbError> {
        let transferred = transferred_length(handle.control_in(
            USB_VENDOR_DEVICE_IN,
            CARPLAY_CONFIGURATION_REQUEST,
            0,
            CARPLAY_CONFIGURATION_INDEX,
            VENDOR_RESPONSE_LENGTH,
            CONTROL_TRANSFER_TIMEOUT_MILLIS,
        ));
        if transferred != VENDOR_RESPONSE_LENGTH as i32 {
            // iOS 12 and 15 reject this request even while unlocked, and a locked iPhone rejects it
            // too. Record what the iPhone exposes to tell them apart.
            let diagnostic = Self::mode_rejection_diagnostic(handle, configurations);
            self.diagnostic(&diagnostic);
            return Err(UsbError::Protocol(format!(
                "CarPlay configuration request transferred {transferred} of {VENDOR_RESPONSE_LENGTH} bytes"
            )));
        }
        Ok(())
    }""",
    """    fn replacement_present(&self, info: &UsbDeviceInfo) -> bool {
        self.discover().is_ok_and(|devs| {
            devs.iter().any(|d| {
                d.key != info.key
                    && match (&info.serial, &d.serial) {
                        (Some(exp), Some(got)) => got == exp,
                        (Some(_), None) => false,
                        (None, _) => true,
                    }
            })
        })
    }

    /// Waits briefly across cancellable 50ms slices after a `DeviceUnavailable` during `0x52`
    /// so AMD Ryzen xHCI immediate D+/D- disconnect-on-accept re-enumeration (~400-1000ms) is
    /// recognized seamlessly without dropping `preflight_paired`, while genuine unplug still
    /// fails fast (<1.25s) and cancellation aborts within <=50ms.
    fn wait_for_replacement_present(
        &self,
        info: &UsbDeviceInfo,
        max_wait_millis: u64,
        is_cancelled: &dyn Fn() -> bool,
    ) -> Result<bool, UsbError> {
        if self.replacement_present(info) {
            return Ok(true);
        }
        let mut remaining = max_wait_millis;
        while remaining > 0 {
            check_cancelled(is_cancelled)?;
            let slice = PREFLIGHT_SETTLE_SLICE_MILLIS.min(remaining);
            std::thread::sleep(Duration::from_millis(slice));
            remaining -= slice;
            if self.replacement_present(info) {
                return Ok(true);
            }
        }
        Ok(false)
    }

    fn request_car_play_reenumeration(
        &self,
        info: &UsbDeviceInfo,
        handle: &dyn UsbDeviceHandle,
        configurations: &[UsbConfigurationDesc],
        allow_mode3_fallback: bool,
        freshly_paired: bool,
        has_ncm_already: bool,
        is_cancelled: &dyn Fn() -> bool,
    ) -> Result<(), UsbError> {
        const REENUM_ACCEPT_WAIT_MILLIS: u64 = 1_200;
        let first_res = handle.control_in(
            USB_VENDOR_DEVICE_IN,
            CARPLAY_CONFIGURATION_REQUEST,
            0,
            CARPLAY_CONFIGURATION_INDEX,
            VENDOR_RESPONSE_LENGTH,
            CONTROL_TRANSFER_TIMEOUT_MILLIS,
        );
        let transferred = match first_res {
            Ok(ref bytes) if bytes.len() == VENDOR_RESPONSE_LENGTH => return Ok(()),
            Err(UsbError::DeviceUnavailable(msg)) => {
                if self.wait_for_replacement_present(info, REENUM_ACCEPT_WAIT_MILLIS, is_cancelled)? {
                    self.diagnostic("CarPlay 0x52 wIndex=4 saw DeviceUnavailable with re-enumerated replacement present");
                    return Ok(());
                }
                return Err(UsbError::DeviceUnavailable(msg));
            }
            other => transferred_length(other),
        };
        if allow_mode3_fallback || freshly_paired {
            // Right after a fresh Trust/passcode approval, iOS iaptransportd may take 0.5-3.0s
            // to digest the new Lockdown trust before accepting 0x52 wIndex=4. Retry wIndex=4
            // patiently across cancellable backoff windows instead of prematurely downgrading.
            let backoffs: &[u64] = if freshly_paired {
                &[450, 700, 950, 1_200]
            } else {
                &[700]
            };
            for (idx, &wait_ms) in backoffs.iter().enumerate() {
                self.diagnostic(&format!(
                    "CarPlay 0x52 wIndex=4 rejected; retrying wIndex=4 retry={}/{} after {}ms",
                    idx + 1,
                    backoffs.len(),
                    wait_ms
                ));
                let mut wait_rem = wait_ms;
                while wait_rem > 0 {
                    check_cancelled(is_cancelled)?;
                    let slice = PREFLIGHT_SETTLE_SLICE_MILLIS.min(wait_rem);
                    std::thread::sleep(Duration::from_millis(slice));
                    wait_rem -= slice;
                }
                if self.replacement_present(info) {
                    self.diagnostic("CarPlay 0x52 wIndex=4 triggered re-enumeration replacement during settle");
                    return Ok(());
                }
                if let Ok(devs) = self.discover()
                    && !devs.iter().any(|d| d.key == info.key)
                {
                    return Err(UsbError::DeviceUnavailable(format!(
                        "iPhone {} disconnected during 0x52 wIndex=4 settle",
                        info.key
                    )));
                }
                match handle.control_in(
                    USB_VENDOR_DEVICE_IN,
                    CARPLAY_CONFIGURATION_REQUEST,
                    0,
                    CARPLAY_CONFIGURATION_INDEX,
                    VENDOR_RESPONSE_LENGTH,
                    CONTROL_TRANSFER_TIMEOUT_MILLIS,
                ) {
                    Ok(bytes) if bytes.len() == VENDOR_RESPONSE_LENGTH => return Ok(()),
                    Err(UsbError::DeviceUnavailable(msg)) => {
                        if self.wait_for_replacement_present(info, REENUM_ACCEPT_WAIT_MILLIS, is_cancelled)? {
                            return Ok(());
                        }
                        return Err(UsbError::DeviceUnavailable(msg));
                    }
                    _ => {}
                }
            }
            // NEVER send 0x52 wIndex=3 to an iOS 17+ device that already exposes USBMUX+CDC-NCM
            // (Config 5), as wIndex=3 switches into non-CarPlay CoreDevice NCM without ff.fd.01!
            if allow_mode3_fallback && !has_ncm_already {
                self.diagnostic("CarPlay 0x52 wIndex=4 retries exhausted on non-NCM device; trying last-resort wIndex=3");
                match handle.control_in(
                    USB_VENDOR_DEVICE_IN,
                    CARPLAY_CONFIGURATION_REQUEST,
                    0,
                    CARPLAY_MODE3_CONFIGURATION_INDEX,
                    VENDOR_RESPONSE_LENGTH,
                    CONTROL_TRANSFER_TIMEOUT_MILLIS,
                ) {
                    Ok(bytes) if bytes.len() == VENDOR_RESPONSE_LENGTH => return Ok(()),
                    Err(UsbError::DeviceUnavailable(msg)) => {
                        if self.wait_for_replacement_present(info, REENUM_ACCEPT_WAIT_MILLIS, is_cancelled)? {
                            return Ok(());
                        }
                        return Err(UsbError::DeviceUnavailable(msg));
                    }
                    _ => {}
                }
                // Some xHCI controllers drop D+/D- when iOS accepts 0x52 wIndex=3; only treat as
                // accepted if a replacement enumeration actually appears, otherwise fail fast on unplug.
                std::thread::sleep(Duration::from_millis(150));
                if self.replacement_present(info) {
                    self.diagnostic("CarPlay 0x52 wIndex=3 triggered re-enumeration replacement");
                    return Ok(());
                }
                if let Ok(devs) = self.discover()
                    && !devs.iter().any(|d| d.key == info.key)
                {
                    return Err(UsbError::DeviceUnavailable(format!(
                        "iPhone {} disconnected during 0x52 wIndex=3 transition",
                        info.key
                    )));
                }
            }
        }
        // iOS 12 and 15 reject this request even while unlocked, and a locked iPhone rejects it
        // too. Record what the iPhone exposes to tell them apart.
        let diagnostic = Self::mode_rejection_diagnostic(handle, configurations);
        self.diagnostic(&diagnostic);
        Err(UsbError::Protocol(format!(
            "CarPlay configuration request transferred {transferred} of {VENDOR_RESPONSE_LENGTH} bytes"
        )))
    }""",
    "host.rs request_car_play_reenumeration mode-3 fallback",
)

replace_once(
    "crates/cars-usb/src/iphone/host.rs",
    """        Ok(Arc::new(IphoneUsbPipe::new(interface, out_endpoint, in_endpoint)))""",
    """        Ok(Arc::new(IphoneUsbPipe::with_device(interface, device, out_endpoint, in_endpoint)))""",
    "host.rs IphoneUsbPipe::with_device",
)

# 2i. Patch direct.rs (cars-usb/src/direct.rs): DirectPreflight, attach_direct_with_preflight,
#     DirectPreflightRunner (probe saved record / clear stale / pair on Config 3/4 -> settle -> 0x52 -> NCM) + end-to-end tests
replace_once(
    "crates/cars-usb/src/direct.rs",
    """use crate::iphone::host::{CarPlayOpenTimeouts, IphoneCarPlayDevice, IphoneUsbHost, IphoneUsbMatcher};
use crate::mux::host::{DEFAULT_READ_TIMEOUT_MILLIS, Iap2UsbMuxHost};""",
    """use crate::iphone::host::{
    CarPlayOpenTimeouts, IphoneCarPlayDevice, IphoneUsbHost, IphoneUsbMatcher, UsbmuxPreflightHandler,
};
use crate::lockdown::pairing::{LockdownPairingClient, LockdownPairingError, PairProbeOutcome, probe_pair_record};
use crate::mux::host::{DEFAULT_READ_TIMEOUT_MILLIS, Iap2UsbMuxHost};""",
    "direct.rs imports",
)

replace_once(
    "crates/cars-usb/src/direct.rs",
    """/// [`attach_direct_with`] that keeps each iPhone's Lockdown pair record in the source `pair_records` gives for it.
pub fn attach_direct_using(
    host: Arc<dyn UsbHost>,
    pair_records: &dyn Fn(Option<&str>) -> Result<Arc<dyn PairRecordSource>, UsbError>,
    options: DirectAttachOptions,
    diag: Diag,
    is_cancelled: &dyn Fn() -> bool,
) -> Result<WiredAttachment, UsbError> {
    check_cancelled(is_cancelled)?;
    let iphone_host = IphoneUsbHost::new(host, IphoneUsbMatcher::apple_vendor(), diag.clone())
        .with_session_memory(options.session_memory.clone());
    report_discovery(&iphone_host, &diag)?;
    diag("wired opening iPhone USB data paths");
    let device = iphone_host.open_carplay_within(options.timeouts, is_cancelled)?;""",
    """/// Parameters for pre-transition USBMUX Lockdown probing/pairing on Config 3/4 before `0x52`.
#[derive(Clone)]
pub struct DirectPreflight {
    pub label: String,
    pub host_id: String,
    pub system_buid: String,
    pub pair_timeout_millis: u64,
    pub on_pairing: Arc<dyn Fn() + Send + Sync>,
    pub on_paired: Arc<dyn Fn() + Send + Sync>,
}

struct DirectPreflightRunner<'a> {
    pair_records: &'a dyn Fn(Option<&str>) -> Result<Arc<dyn PairRecordSource>, UsbError>,
    preflight: DirectPreflight,
    diag: Diag,
}

struct CloseMuxGuard(Arc<Iap2UsbMuxHost>);
impl Drop for CloseMuxGuard {
    fn drop(&mut self) {
        self.0.close();
    }
}

impl UsbmuxPreflightHandler for DirectPreflightRunner<'_> {
    fn has_saved_pair_record(&self, serial: Option<&str>) -> Result<bool, UsbError> {
        let udid = serial.map(udid_from_serial);
        let records = (self.pair_records)(udid.as_deref())?;
        Ok(records.load()?.is_some())
    }

    fn run_usbmux_preflight(
        &self,
        serial: Option<&str>,
        pipe: Arc<dyn UsbPipe>,
        after_transition_failed: bool,
        is_cancelled: &dyn Fn() -> bool,
    ) -> Result<bool, UsbError> {
        check_cancelled(is_cancelled)?;
        let udid = serial.map(udid_from_serial);
        let records = (self.pair_records)(udid.as_deref())?;
        let saved = records.load()?;
        let mux = Iap2UsbMuxHost::open_cancellable(
            pipe,
            DEFAULT_READ_TIMEOUT_MILLIS,
            5_000,
            self.diag.clone(),
            is_cancelled,
        )?;
        let _guard = CloseMuxGuard(mux.clone());
        let connector: Arc<dyn DeviceConnector> = mux;

        if let Some(saved_record) = saved {
            const MAX_PROBE_TRIES: u32 = 3;
            let mut last_unavailable = String::new();
            for try_idx in 0..MAX_PROBE_TRIES {
                check_cancelled(is_cancelled)?;
                match probe_pair_record(&connector, &self.preflight.label, &saved_record, 5_000) {
                    PairProbeOutcome::Valid => {
                        (self.diag)("wired preflight: saved Lockdown pair record verified over USBMUX config");
                        (self.preflight.on_paired)();
                        return Ok(false);
                    }
                    PairProbeOutcome::PasswordProtected => {
                        (self.diag)("wired preflight: iPhone is locked (PasswordProtected)");
                        return Err(LockdownPairingError::PasswordProtected.into());
                    }
                    PairProbeOutcome::Rejected(code) => {
                        (self.diag)(&format!(
                            "wired preflight: saved pair record rejected ({code}); clearing and pairing over USBMUX"
                        ));
                        if !records.can_pair() {
                            return Err(UsbError::IllegalState(format!(
                                "Lockdown rejected the saved pair record ({code}), and pairing is disabled"
                            )));
                        }
                        check_cancelled(is_cancelled)?;
                        records.clear()?;
                        last_unavailable.clear();
                        break;
                    }
                    PairProbeOutcome::Unavailable(reason) => {
                        last_unavailable = reason;
                        (self.diag)(&format!(
                            "wired preflight: probe unavailable try={}/{} ({last_unavailable}) after_failed={after_transition_failed}",
                            try_idx + 1,
                            MAX_PROBE_TRIES
                        ));
                        if try_idx + 1 < MAX_PROBE_TRIES {
                            let mut rem = 300u64;
                            while rem > 0 {
                                check_cancelled(is_cancelled)?;
                                let slice = rem.min(50);
                                std::thread::sleep(std::time::Duration::from_millis(slice));
                                rem -= slice;
                            }
                            continue;
                        }
                        return Err(UsbError::DeviceUnavailable(format!(
                            "Lockdown preflight probe unavailable after {MAX_PROBE_TRIES} attempts: {last_unavailable}"
                        )));
                    }
                }
            }
        }

        if !records.can_pair() {
            return Err(UsbError::IllegalState(
                "No saved pair record exists for this iPhone and pairing is disabled".to_string(),
            ));
        }
        check_cancelled(is_cancelled)?;
        (self.preflight.on_pairing)();
        (self.diag)("wired preflight: starting Lockdown Pair over pre-transition USBMUX config");
        let paired = LockdownPairingClient::with_diag(connector, self.diag.clone()).pair(
            &self.preflight.label,
            &self.preflight.host_id,
            &self.preflight.system_buid,
            self.preflight.pair_timeout_millis,
            is_cancelled,
        )?;
        // Never overwrite pair records after cancellation (e.g. reset_trust / api_usb_recover race).
        check_cancelled(is_cancelled)?;
        records.save(paired.pair_record())?;
        (self.preflight.on_paired)();
        (self.diag)("wired preflight: Lockdown pairing saved; closing preflight USBMUX before 0x52 transition");
        Ok(true)
    }
}

/// [`attach_direct_with`] that keeps each iPhone's Lockdown pair record in the source `pair_records` gives for it.
pub fn attach_direct_using(
    host: Arc<dyn UsbHost>,
    pair_records: &dyn Fn(Option<&str>) -> Result<Arc<dyn PairRecordSource>, UsbError>,
    options: DirectAttachOptions,
    diag: Diag,
    is_cancelled: &dyn Fn() -> bool,
) -> Result<WiredAttachment, UsbError> {
    attach_direct_with_preflight(host, pair_records, options, None, diag, is_cancelled)
}

/// [`attach_direct_using`] with optional pre-transition USBMUX Lockdown preflight (Config 3/4) and
/// mode-3 (`wIndex=3`) fallback.
pub fn attach_direct_with_preflight(
    host: Arc<dyn UsbHost>,
    pair_records: &dyn Fn(Option<&str>) -> Result<Arc<dyn PairRecordSource>, UsbError>,
    options: DirectAttachOptions,
    preflight: Option<DirectPreflight>,
    diag: Diag,
    is_cancelled: &dyn Fn() -> bool,
) -> Result<WiredAttachment, UsbError> {
    check_cancelled(is_cancelled)?;
    let iphone_host = IphoneUsbHost::new(host, IphoneUsbMatcher::apple_vendor(), diag.clone())
        .with_session_memory(options.session_memory.clone());
    report_discovery(&iphone_host, &diag)?;
    diag("wired opening iPhone USB data paths");
    let runner = preflight.map(|pf| DirectPreflightRunner {
        pair_records,
        preflight: pf,
        diag: diag.clone(),
    });
    let device = iphone_host.open_carplay_within_preflight(
        options.timeouts,
        is_cancelled,
        runner.as_ref().map(|r| r as &dyn UsbmuxPreflightHandler),
    )?;""",
    "direct.rs DirectPreflight and attach_direct_with_preflight",
)

# Add end-to-end unit tests to direct.rs for (a) 4-config untrusted iPhone preflight -> Pair -> 0x52 -> NCM+carkit,
# (c) locked iPhone PasswordProtected -> unlock -> pair -> CarPlay, and mode-3 wIndex=3 fallback.
replace_once(
    "crates/cars-usb/src/direct.rs",
    """        fake.0.lock().open_error = Some(UsbError::PermissionDenied("LIBUSB_ERROR_ACCESS".into()));
        assert!(matches!(
            open_ch341(&Ch341Host(fake.clone())),
            Err(I2cError::PermissionDenied(message)) if message == "USB permission has not been granted"
        ));
    }
}""",
    """        fake.0.lock().open_error = Some(UsbError::PermissionDenied("LIBUSB_ERROR_ACCESS".into()));
        assert!(matches!(
            open_ch341(&Ch341Host(fake.clone())),
            Err(I2cError::PermissionDenied(message)) if message == "USB permission has not been granted"
        ));
    }

    // ---- Preflight & Mode-3 end-to-end USB + Lockdown tests ----
    struct PreflightFakeState {
        trusted: bool,
        locked: bool,
        mode3_only: bool,
        reenumerated: bool,
        active_config: u8,
        selected_configs: Vec<u8>,
        control_52_indices: Vec<u16>,
        mux_in: VecDeque<Vec<u8>>,
        dev_seq: std::collections::HashMap<u16, u32>,
        partial_rx: std::collections::HashMap<u16, Vec<u8>>,
        saved_host_id: Option<String>,
        open_handles: usize,
        claimed_ifaces: usize,
        carkit_opened: bool,
    }

    struct PreflightFakeIphone {
        state: Mutex<PreflightFakeState>,
        changed: Condvar,
    }

    impl PreflightFakeIphone {
        fn new(locked: bool, mode3_only: bool) -> Arc<Self> {
            Arc::new(Self {
                state: Mutex::new(PreflightFakeState {
                    trusted: false,
                    locked,
                    mode3_only,
                    reenumerated: false,
                    active_config: 1,
                    selected_configs: Vec::new(),
                    control_52_indices: Vec::new(),
                    mux_in: VecDeque::new(),
                    dev_seq: std::collections::HashMap::new(),
                    partial_rx: std::collections::HashMap::new(),
                    saved_host_id: None,
                    open_handles: 0,
                    claimed_ifaces: 0,
                    carkit_opened: false,
                }),
                changed: Condvar::new(),
            })
        }

        fn unlock(&self) {
            self.state.lock().locked = false;
        }

        fn initial_four_configs() -> Vec<UsbConfigurationDesc> {
            vec![
                ptp(),
                UsbConfigurationDesc {
                    value: 2,
                    interfaces: vec![interface(0, 0, 0x01, 0x01, 0x00, vec![])],
                    raw: Vec::new(),
                },
                UsbConfigurationDesc {
                    value: 3,
                    interfaces: vec![
                        interface(0, 0, 0x06, 0x01, 0x01, vec![]),
                        interface(
                            1,
                            0,
                            0xff,
                            0xfe,
                            0x02,
                            vec![endpoint(USBMUX_OUT, BULK), endpoint(USBMUX_IN, BULK)],
                        ),
                    ],
                    raw: Vec::new(),
                },
                UsbConfigurationDesc {
                    value: 4,
                    interfaces: vec![
                        interface(0, 0, 0x06, 0x01, 0x01, vec![]),
                        interface(
                            1,
                            0,
                            0xff,
                            0xfe,
                            0x02,
                            vec![endpoint(USBMUX_OUT, BULK), endpoint(USBMUX_IN, BULK)],
                        ),
                        interface(2, 0, 0xff, 0xfd, 0x01, vec![endpoint(0x09, BULK), endpoint(0x8a, BULK)]),
                    ],
                    raw: Vec::new(),
                },
            ]
        }

        fn push_mux(&self, state: &mut PreflightFakeState, frame: Vec<u8>) {
            state.mux_in.push_back(frame);
            self.changed.notify_all();
        }

        fn handle_mux_write(&self, data: &[u8]) {
            if data.len() < MUX_HEADER {
                return;
            }
            let protocol = be_u32(data, 0);
            let mut state = self.state.lock();
            match protocol {
                0 => {
                    let mut reply = vec![0u8; 20];
                    reply[4..8].copy_from_slice(&20u32.to_be_bytes());
                    reply[8..12].copy_from_slice(&2u32.to_be_bytes());
                    self.push_mux(&mut state, reply);
                }
                6 if data.len() >= MUX_HEADER + TCP_HEADER => {
                    let tcp = &data[MUX_HEADER..];
                    let host_port = be_u16(tcp, 0);
                    let device_port = be_u16(tcp, 2);
                    let sequence = be_u32(tcp, 4);
                    let header_len = usize::from(tcp[12] >> 4) * 4;
                    let flags = tcp[13];
                    let payload = &tcp[header_len..];
                    if flags & TCP_SYN != 0 {
                        state.dev_seq.insert(host_port, 1);
                        state.partial_rx.insert(host_port, Vec::new());
                        let reply = device_tcp(device_port, host_port, 0, sequence.wrapping_add(1), TCP_SYN | TCP_ACK, &[]);
                        self.push_mux(&mut state, reply);
                    } else if flags & TCP_FIN != 0 {
                        state.dev_seq.remove(&host_port);
                        state.partial_rx.remove(&host_port);
                    } else if !payload.is_empty() {
                        let ack = sequence.wrapping_add(payload.len() as u32);
                        if device_port == 49_200 {
                            state.carkit_opened = true;
                            let dev_seq = state.dev_seq.get(&host_port).copied().unwrap_or(1);
                            state.dev_seq.insert(host_port, dev_seq.wrapping_add(payload.len() as u32));
                            let reply = device_tcp(device_port, host_port, dev_seq, ack, TCP_ACK, payload);
                            self.push_mux(&mut state, reply);
                            return;
                        }
                        if device_port != LOCKDOWN_PORT {
                            return;
                        }
                        let mut bodies = Vec::new();
                        {
                            let buf = state.partial_rx.entry(host_port).or_default();
                            buf.extend_from_slice(payload);
                            while buf.len() >= 4 {
                                let msg_len = u32::from_be_bytes([buf[0], buf[1], buf[2], buf[3]]) as usize;
                                if buf.len() < 4 + msg_len {
                                    break;
                                }
                                let body: Vec<u8> = buf.drain(..4 + msg_len).skip(4).collect();
                                bodies.push(body);
                            }
                        }
                        for body in bodies {
                            let xml = String::from_utf8_lossy(&body).to_string();
                            let resp_xml = Self::lockdown_reply(&mut state, &xml);
                            let mut framed = (resp_xml.len() as u32).to_be_bytes().to_vec();
                            framed.extend_from_slice(resp_xml.as_bytes());
                            let dev_seq = state.dev_seq.get(&host_port).copied().unwrap_or(1);
                            state.dev_seq.insert(host_port, dev_seq.wrapping_add(framed.len() as u32));
                            let reply = device_tcp(device_port, host_port, dev_seq, ack, TCP_ACK, &framed);
                            self.push_mux(&mut state, reply);
                        }
                    }
                }
                _ => {}
            }
        }

        fn lockdown_reply(state: &mut PreflightFakeState, req_xml: &str) -> String {
            use crate::lockdown::plist_channel::{LockdownPlistDict, LockdownPlistValue, encode_xml};
            use crate::lockdown::plist_channel::scripted::device_public_key_pem;
            let req = crate::lockdown::plist_channel::parse_xml(req_xml.as_bytes()).unwrap();
            let name = req.get("Request").and_then(LockdownPlistValue::as_text).unwrap_or("");
            let reply = match name {
                "SetValue" => LockdownPlistDict::new().with("Request", LockdownPlistValue::text("SetValue")),
                "GetValue" => {
                    let val = match req.get("Key").and_then(LockdownPlistValue::as_text) {
                        Some("DevicePublicKey") => LockdownPlistValue::Data(device_public_key_pem().to_vec()),
                        Some("WiFiAddress") => LockdownPlistValue::text("aa:bb:cc:dd:ee:ff"),
                        _ => LockdownPlistValue::text(""),
                    };
                    LockdownPlistDict::new()
                        .with("Request", LockdownPlistValue::text("GetValue"))
                        .with("Value", val)
                }
                "Pair" => {
                    if state.locked {
                        LockdownPlistDict::new().with("Error", LockdownPlistValue::text("PasswordProtected"))
                    } else {
                        state.trusted = true;
                        let host_id = req
                            .get("PairRecord")
                            .and_then(LockdownPlistValue::as_dictionary)
                            .and_then(|d| d.get("HostID"))
                            .and_then(LockdownPlistValue::as_text)
                            .map(str::to_owned);
                        state.saved_host_id = host_id;
                        LockdownPlistDict::new().with("Request", LockdownPlistValue::text("Pair"))
                    }
                }
                "ValidatePair" => {
                    if state.locked {
                        LockdownPlistDict::new().with("Error", LockdownPlistValue::text("PasswordProtected"))
                    } else if state.trusted {
                        LockdownPlistDict::new().with("Request", LockdownPlistValue::text("ValidatePair"))
                    } else {
                        LockdownPlistDict::new().with("Error", LockdownPlistValue::text("InvalidPairRecord"))
                    }
                }
                "StartSession" => {
                    let host = req.get("HostID").and_then(LockdownPlistValue::as_text);
                    if state.locked {
                        LockdownPlistDict::new().with("Error", LockdownPlistValue::text("PasswordProtected"))
                    } else if state.trusted && state.saved_host_id.as_deref() == host {
                        LockdownPlistDict::new()
                            .with("Request", LockdownPlistValue::text("StartSession"))
                            .with("SessionID", LockdownPlistValue::text("sid-pf"))
                            .with("EnableSessionSSL", LockdownPlistValue::Boolean(true))
                    } else {
                        LockdownPlistDict::new().with("Error", LockdownPlistValue::text("InvalidHostID"))
                    }
                }
                "StopSession" => LockdownPlistDict::new().with("Request", LockdownPlistValue::text("StopSession")),
                "StartService" => {
                    if req.get("Service").and_then(LockdownPlistValue::as_text) == Some("com.apple.carkit.service") {
                        LockdownPlistDict::new()
                            .with("Request", LockdownPlistValue::text("StartService"))
                            .with("Port", LockdownPlistValue::Integer(49_200))
                    } else {
                        LockdownPlistDict::new().with("Error", LockdownPlistValue::text("InvalidService"))
                    }
                }
                _ => LockdownPlistDict::new().with("Error", LockdownPlistValue::text("InvalidRequest")),
            };
            encode_xml(&reply).unwrap()
        }
    }

    struct PreflightFakeHost(Arc<PreflightFakeIphone>);

    impl UsbHost for PreflightFakeHost {
        fn devices(&self) -> Result<Vec<UsbDeviceInfo>, UsbError> {
            let key = if self.0.state.lock().reenumerated { "1-1.5" } else { "1-1.4" };
            Ok(vec![UsbDeviceInfo {
                key: key.to_string(),
                vendor_id: 0x05ac,
                product_id: 0x12a8,
                serial: Some(SERIAL.to_string()),
                device_class: 0,
            }])
        }
        fn open(&self, device: &UsbDeviceInfo) -> Result<Arc<dyn UsbDeviceHandle>, UsbError> {
            self.0.state.lock().open_handles += 1;
            Ok(Arc::new(PreflightFakeDevice {
                phone: self.0.clone(),
                info: device.clone(),
                closed: AtomicBool::new(false),
            }))
        }
    }

    struct PreflightFakeDevice {
        phone: Arc<PreflightFakeIphone>,
        info: UsbDeviceInfo,
        closed: AtomicBool,
    }

    impl UsbDeviceHandle for PreflightFakeDevice {
        fn info(&self) -> UsbDeviceInfo {
            self.info.clone()
        }
        fn configurations(&self) -> Result<Vec<UsbConfigurationDesc>, UsbError> {
            if self.phone.state.lock().reenumerated {
                Ok(vec![ptp(), car_play(5, true)])
            } else {
                Ok(PreflightFakeIphone::initial_four_configs())
            }
        }
        fn active_configuration(&self) -> Result<u8, UsbError> {
            Ok(self.phone.state.lock().active_config)
        }
        fn set_configuration(&self, value: u8) -> Result<(), UsbError> {
            let mut st = self.phone.state.lock();
            st.active_config = value;
            st.selected_configs.push(value);
            Ok(())
        }
        fn control_in(
            &self,
            _rt: u8,
            request: u8,
            value: u16,
            index: u16,
            _len: usize,
            _to: u64,
        ) -> Result<Vec<u8>, UsbError> {
            match request {
                0x52 => {
                    let mut st = self.phone.state.lock();
                    st.control_52_indices.push(index);
                    if !st.trusted || st.locked {
                        return Err(UsbError::Protocol("untrusted or locked".into()));
                    }
                    if st.mode3_only && index == 4 {
                        return Err(UsbError::Protocol("mode3 only".into()));
                    }
                    st.reenumerated = true;
                    st.active_config = 1;
                    Ok(vec![1])
                }
                0x45 => Ok(vec![3, 3, 3, 0]),
                0x06 if value == (0x0300 | u16::from(MAC_STRING_INDEX)) => {
                    let text: String = DESCRIPTOR_MAC.iter().map(|b| format!("{b:02X}")).collect();
                    let mut desc = vec![0u8, 0x03];
                    for unit in text.encode_utf16() {
                        desc.extend_from_slice(&unit.to_le_bytes());
                    }
                    desc[0] = desc.len() as u8;
                    Ok(desc)
                }
                _ => Err(UsbError::Protocol("unsupported".into())),
            }
        }
        fn control_out(&self, _: u8, _: u8, _: u16, _: u16, _: &[u8], _: u64) -> Result<(), UsbError> {
            Ok(())
        }
        fn claim_interface(&self, _number: u8) -> Result<Arc<dyn UsbInterfaceHandle>, UsbError> {
            self.phone.state.lock().claimed_ifaces += 1;
            Ok(Arc::new(PreflightFakeIface {
                phone: self.phone.clone(),
                released: AtomicBool::new(false),
            }))
        }
        fn close(&self) {
            if !self.closed.swap(true, Ordering::SeqCst) {
                self.phone.state.lock().open_handles -= 1;
            }
        }
    }

    struct PreflightFakeIface {
        phone: Arc<PreflightFakeIphone>,
        released: AtomicBool,
    }

    impl UsbInterfaceHandle for PreflightFakeIface {
        fn set_alt_setting(&self, _: u8) -> Result<(), UsbError> {
            Ok(())
        }
        fn bulk_out(&self, endpoint: u8, data: &[u8], _: u64) -> Result<(), UsbError> {
            if endpoint == USBMUX_OUT {
                self.phone.handle_mux_write(data);
            }
            Ok(())
        }
        fn bulk_in(&self, endpoint: u8, _max_len: usize, timeout_millis: u64) -> Result<Option<Vec<u8>>, UsbError> {
            if endpoint != USBMUX_IN {
                std::thread::sleep(Duration::from_millis(timeout_millis.min(10)));
                return Ok(None);
            }
            let deadline = Instant::now() + Duration::from_millis(timeout_millis);
            let mut st = self.phone.state.lock();
            loop {
                if let Some(frame) = st.mux_in.pop_front() {
                    return Ok(Some(frame));
                }
                if self.released.load(Ordering::SeqCst) || Instant::now() >= deadline {
                    return Ok(None);
                }
                let rem = deadline.saturating_duration_since(Instant::now());
                self.phone.changed.wait_for(&mut st, rem.min(Duration::from_millis(20)));
            }
        }
        fn interrupt_in(&self, _: u8, _: usize, timeout_millis: u64) -> Result<Option<Vec<u8>>, UsbError> {
            std::thread::sleep(Duration::from_millis(timeout_millis.min(10)));
            Ok(None)
        }
        fn release(&self) {
            if !self.released.swap(true, Ordering::SeqCst) {
                self.phone.state.lock().claimed_ifaces -= 1;
                self.phone.changed.notify_all();
            }
        }
    }

    #[test]
    fn four_config_untrusted_iphone_preflights_config4_pairs_and_reenumerates_into_ncm_and_carkit() {
        let phone = PreflightFakeIphone::new(false, false);
        let host: Arc<dyn UsbHost> = Arc::new(PreflightFakeHost(phone.clone()));
        let store = TempDir::new();
        let memory = Arc::new(WiredSessionMemory::new());
        let pairing_notified = Arc::new(AtomicBool::new(false));
        let notified_ref = pairing_notified.clone();
        let paired_notified = Arc::new(AtomicBool::new(false));
        let paired_ref = paired_notified.clone();
        let pair_records = |udid: Option<&str>| {
            DirectPairRecords::new(store.path(), udid).map(|r| Arc::new(r) as Arc<dyn PairRecordSource>)
        };
        let preflight = DirectPreflight {
            label: "cars".into(),
            host_id: "HOST-FOUR-CFG".into(),
            system_buid: "BUID-FOUR-CFG".into(),
            pair_timeout_millis: 15_000,
            on_pairing: Arc::new(move || notified_ref.store(true, Ordering::SeqCst)),
            on_paired: Arc::new(move || paired_ref.store(true, Ordering::SeqCst)),
        };

        let attachment = attach_direct_with_preflight(
            host,
            &pair_records,
            options(10_000, &memory),
            Some(preflight),
            no_diag(),
            &|| false,
        )
        .unwrap();

        assert!(pairing_notified.load(Ordering::SeqCst), "LinkStatus::Pairing callback must fire");
        assert!(paired_notified.load(Ordering::SeqCst), "LinkStatus::ConnectingControl on_paired callback must fire");
        assert!(attachment.pair_records.load().unwrap().is_some(), "pair record saved during preflight");
        {
            let st = phone.state.lock();
            // Selected Config 4 for USBMUX preflight, then sent 0x52 wIndex=4, then selected Config 5 CarPlay NCM!
            assert_eq!(st.selected_configs, vec![4, 5]);
            assert_eq!(st.control_52_indices, vec![4]);
        }

        // Open carkit over the resulting CarPlay attachment in the same bring-up
        let saved = attachment.pair_records.load().unwrap().unwrap();
        let pass_tls: crate::lockdown::carkit::TlsConnect = Arc::new(|stream, _, _| Ok(stream));
        let carkit = crate::LockdownCarKitClient::with_tls(attachment.connector.clone(), pass_tls)
            .open(&saved, "cars")
            .unwrap();
        carkit.send(b"ping").unwrap();
        assert_eq!(carkit.recv(16, 1_000).unwrap(), Some(b"ping".to_vec()));
        assert!(phone.state.lock().carkit_opened);

        carkit.close();
        attachment.link.closer.close();
        assert_eq!(phone.state.lock().open_handles, 0);
        assert_eq!(phone.state.lock().claimed_ifaces, 0);
    }

    #[test]
    fn locked_iphone_with_saved_record_surfaces_password_protected_then_unlock_and_mode3_succeeds() {
        let phone = PreflightFakeIphone::new(true, true);
        let host: Arc<dyn UsbHost> = Arc::new(PreflightFakeHost(phone.clone()));
        let store = TempDir::new();
        let memory = Arc::new(WiredSessionMemory::new());

        // Pre-save a stale pair record so 0x52 is tried first, rejected, then Config 4 preflight probes StartSession -> PasswordProtected
        let pre = DirectPairRecords::new(store.path(), Some(UDID)).unwrap();
        pre.save(crate::lockdown::plist_channel::scripted::pair_record())
            .unwrap();
        let pair_records = |udid: Option<&str>| {
            DirectPairRecords::new(store.path(), udid).map(|r| Arc::new(r) as Arc<dyn PairRecordSource>)
        };
        let preflight = DirectPreflight {
            label: "cars".into(),
            host_id: "HOST-LOCKED".into(),
            system_buid: "BUID-LOCKED".into(),
            pair_timeout_millis: 15_000,
            on_pairing: Arc::new(|| {}),
            on_paired: Arc::new(|| {}),
        };

        let err = attach_direct_with_preflight(
            host.clone(),
            &pair_records,
            options(10_000, &memory),
            Some(preflight.clone()),
            no_diag(),
            &|| false,
        )
        .err()
        .unwrap();
        assert!(
            matches!(err, UsbError::Pairing(LockdownPairingError::PasswordProtected)),
            "expected PasswordProtected, got {err:?}"
        );
        assert_eq!(phone.state.lock().open_handles, 0);
        assert_eq!(phone.state.lock().claimed_ifaces, 0);

        // User unlocks the phone: stale record gets InvalidHostID -> cleared -> re-paired -> 0x52 wIndex=4 fails -> wIndex=3 succeeds -> CarPlay NCM!
        phone.unlock();
        let attachment = attach_direct_with_preflight(
            host,
            &pair_records,
            options(10_000, &memory),
            Some(preflight),
            no_diag(),
            &|| false,
        )
        .unwrap();
        {
            let st = phone.state.lock();
            assert!(st.trusted);
            assert!(st.reenumerated);
            // Freshly paired device retries wIndex=4 patiently (5 total tries) before last-resort wIndex=3 on non-NCM!
            let tail = &st.control_52_indices[st.control_52_indices.len().saturating_sub(6)..];
            assert_eq!(tail, &[4, 4, 4, 4, 4, 3], "indices={:?}", st.control_52_indices);
        }
        assert_eq!(attachment.pair_records.load().unwrap().unwrap().host_id(), "HOST-LOCKED");
        attachment.link.closer.close();
        assert_eq!(phone.state.lock().open_handles, 0);
        assert_eq!(phone.state.lock().claimed_ifaces, 0);
    }

    #[test]
    fn untrusted_ios17_config5_without_apple_ethernet_preflights_then_transitions_to_carplay_mode() {
        // Initial configs expose Config 5 (USBMUX + NCM, NO ff.fd.01 Apple Ethernet), like untrusted iOS 17/18.
        let phone = PreflightFakeIphone::new(false, false);
        struct Ios17Host(Arc<PreflightFakeIphone>);
        impl UsbHost for Ios17Host {
            fn devices(&self) -> Result<Vec<UsbDeviceInfo>, UsbError> {
                let key = if self.0.state.lock().reenumerated { "1-1.6" } else { "1-1.5" };
                Ok(vec![UsbDeviceInfo {
                    key: key.into(),
                    vendor_id: 0x05ac,
                    product_id: 0x12a8,
                    serial: Some(SERIAL.into()),
                    device_class: 0,
                }])
            }
            fn open(&self, device: &UsbDeviceInfo) -> Result<Arc<dyn UsbDeviceHandle>, UsbError> {
                self.0.state.lock().open_handles += 1;
                struct Dev {
                    inner: PreflightFakeDevice,
                }
                impl UsbDeviceHandle for Dev {
                    fn info(&self) -> UsbDeviceInfo { self.inner.info() }
                    fn configurations(&self) -> Result<Vec<UsbConfigurationDesc>, UsbError> {
                        if self.inner.phone.state.lock().reenumerated {
                            Ok(vec![ptp(), car_play(6, true)])
                        } else {
                            // Config 5 has USBMUX + NCM without Apple Ethernet (ff.fd.01)
                            let mut cfg5 = car_play(5, true);
                            cfg5.interfaces.retain(|i| !(i.class == 0xff && i.subclass == 0xfd));
                            Ok(vec![ptp(), cfg5])
                        }
                    }
                    fn active_configuration(&self) -> Result<u8, UsbError> { self.inner.active_configuration() }
                    fn set_configuration(&self, v: u8) -> Result<(), UsbError> { self.inner.set_configuration(v) }
                    fn control_in(&self, rt: u8, req: u8, val: u16, idx: u16, len: usize, to: u64) -> Result<Vec<u8>, UsbError> {
                        self.inner.control_in(rt, req, val, idx, len, to)
                    }
                    fn control_out(&self, rt: u8, req: u8, val: u16, idx: u16, d: &[u8], to: u64) -> Result<(), UsbError> {
                        self.inner.control_out(rt, req, val, idx, d, to)
                    }
                    fn claim_interface(&self, n: u8) -> Result<Arc<dyn UsbInterfaceHandle>, UsbError> {
                        self.inner.claim_interface(n)
                    }
                    fn close(&self) { self.inner.close() }
                }
                Ok(Arc::new(Dev {
                    inner: PreflightFakeDevice {
                        phone: self.0.clone(),
                        info: device.clone(),
                        closed: AtomicBool::new(false),
                    },
                }))
            }
        }

        let host: Arc<dyn UsbHost> = Arc::new(Ios17Host(phone.clone()));
        let store = TempDir::new();
        let memory = Arc::new(WiredSessionMemory::new());
        let pairing_fired = Arc::new(AtomicBool::new(false));
        let pf_flag = pairing_fired.clone();
        let pair_records = |udid: Option<&str>| {
            DirectPairRecords::new(store.path(), udid).map(|r| Arc::new(r) as Arc<dyn PairRecordSource>)
        };
        let preflight = DirectPreflight {
            label: "cars".into(),
            host_id: "HOST-IOS17".into(),
            system_buid: "BUID-IOS17".into(),
            pair_timeout_millis: 15_000,
            on_pairing: Arc::new(move || pf_flag.store(true, Ordering::SeqCst)),
            on_paired: Arc::new(|| {}),
        };

        let attachment = attach_direct_with_preflight(
            host,
            &pair_records,
            options(10_000, &memory),
            Some(preflight),
            no_diag(),
            &|| false,
        )
        .unwrap();

        assert!(pairing_fired.load(Ordering::SeqCst));
        {
            let st = phone.state.lock();
            assert!(st.trusted);
            assert!(st.reenumerated);
            // Preflighted on Config 5, then sent 0x52 wIndex=4, then opened true CarPlay Config 6!
            assert_eq!(st.selected_configs, vec![5, 6]);
            assert_eq!(st.control_52_indices, vec![4]);
        }
        attachment.link.closer.close();
        assert_eq!(phone.state.lock().open_handles, 0);
        assert_eq!(phone.state.lock().claimed_ifaces, 0);
    }

    #[test]
    fn cancelling_during_preflight_usbmux_handshake_aborts_promptly() {
        // Silent USBMUX bulk-in pipe never answers USBMUX version packet; cancel must abort in <1s (not 60s).
        struct SilentPreflightHost {
            handles: Arc<AtomicU64>,
            ifaces: Arc<AtomicU64>,
        }
        impl UsbHost for SilentPreflightHost {
            fn devices(&self) -> Result<Vec<UsbDeviceInfo>, UsbError> {
                Ok(vec![UsbDeviceInfo {
                    key: "1-9".into(),
                    vendor_id: 0x05ac,
                    product_id: 0x12a8,
                    serial: Some(SERIAL.into()),
                    device_class: 0,
                }])
            }
            fn open(&self, device: &UsbDeviceInfo) -> Result<Arc<dyn UsbDeviceHandle>, UsbError> {
                self.handles.fetch_add(1, Ordering::SeqCst);
                struct Dev {
                    info: UsbDeviceInfo,
                    handles: Arc<AtomicU64>,
                    ifaces: Arc<AtomicU64>,
                    closed: AtomicBool,
                }
                impl UsbDeviceHandle for Dev {
                    fn info(&self) -> UsbDeviceInfo { self.info.clone() }
                    fn configurations(&self) -> Result<Vec<UsbConfigurationDesc>, UsbError> {
                        Ok(PreflightFakeIphone::initial_four_configs())
                    }
                    fn active_configuration(&self) -> Result<u8, UsbError> { Ok(4) }
                    fn set_configuration(&self, _: u8) -> Result<(), UsbError> { Ok(()) }
                    fn control_in(&self, _: u8, _: u8, _: u16, _: u16, _: usize, _: u64) -> Result<Vec<u8>, UsbError> {
                        Err(UsbError::Protocol("untrusted".into()))
                    }
                    fn control_out(&self, _: u8, _: u8, _: u16, _: u16, _: &[u8], _: u64) -> Result<(), UsbError> {
                        Ok(())
                    }
                    fn claim_interface(&self, _: u8) -> Result<Arc<dyn UsbInterfaceHandle>, UsbError> {
                        self.ifaces.fetch_add(1, Ordering::SeqCst);
                        struct Iface {
                            ifaces: Arc<AtomicU64>,
                            released: AtomicBool,
                        }
                        impl UsbInterfaceHandle for Iface {
                            fn set_alt_setting(&self, _: u8) -> Result<(), UsbError> { Ok(()) }
                            fn bulk_out(&self, _: u8, _: &[u8], _: u64) -> Result<(), UsbError> { Ok(()) }
                            fn bulk_in(&self, _: u8, _: usize, timeout_millis: u64) -> Result<Option<Vec<u8>>, UsbError> {
                                std::thread::sleep(Duration::from_millis(timeout_millis.min(50)));
                                Ok(None)
                            }
                            fn interrupt_in(&self, _: u8, _: usize, _: u64) -> Result<Option<Vec<u8>>, UsbError> { Ok(None) }
                            fn release(&self) {
                                if !self.released.swap(true, Ordering::SeqCst) {
                                    self.ifaces.fetch_sub(1, Ordering::SeqCst);
                                }
                            }
                        }
                        Ok(Arc::new(Iface {
                            ifaces: self.ifaces.clone(),
                            released: AtomicBool::new(false),
                        }))
                    }
                    fn close(&self) {
                        if !self.closed.swap(true, Ordering::SeqCst) {
                            self.handles.fetch_sub(1, Ordering::SeqCst);
                        }
                    }
                }
                Ok(Arc::new(Dev {
                    info: device.clone(),
                    handles: self.handles.clone(),
                    ifaces: self.ifaces.clone(),
                    closed: AtomicBool::new(false),
                }))
            }
        }

        let handles = Arc::new(AtomicU64::new(0));
        let ifaces = Arc::new(AtomicU64::new(0));
        let host: Arc<dyn UsbHost> = Arc::new(SilentPreflightHost {
            handles: handles.clone(),
            ifaces: ifaces.clone(),
        });
        let store = TempDir::new();
        let memory = Arc::new(WiredSessionMemory::new());
        let cancelled = cancel_after(180);
        let pair_records = |udid: Option<&str>| {
            DirectPairRecords::new(store.path(), udid).map(|r| Arc::new(r) as Arc<dyn PairRecordSource>)
        };
        let preflight = DirectPreflight {
            label: "cars".into(),
            host_id: "HOST-CANCEL".into(),
            system_buid: "BUID-CANCEL".into(),
            pair_timeout_millis: 15_000,
            on_pairing: Arc::new(|| {}),
            on_paired: Arc::new(|| {}),
        };
        let started = Instant::now();
        let err = attach_direct_with_preflight(
            host,
            &pair_records,
            options(10_000, &memory),
            Some(preflight),
            no_diag(),
            &|| cancelled.load(Ordering::SeqCst),
        )
        .err()
        .unwrap();
        assert!(matches!(err, UsbError::Cancelled(_)), "expected Cancelled, got {err:?}");
        assert!(started.elapsed() < Duration::from_secs(2), "elapsed={:?}", started.elapsed());
        assert_eq!(handles.load(Ordering::SeqCst), 0);
        assert_eq!(ifaces.load(Ordering::SeqCst), 0);
    }

    #[test]
    fn host_open_bounce_syncs_info_key_and_preflight_probe_retries_unavailable() {
        // Test 1: host.open() returning a recovered device with a newer key syncs `info.key`
        let bounced_phone = PreflightFakeIphone::new(false, false);
        bounced_phone.state.lock().reenumerated = true;
        struct BouncedHost(Arc<PreflightFakeIphone>);
        impl UsbHost for BouncedHost {
            fn devices(&self) -> Result<Vec<UsbDeviceInfo>, UsbError> {
                Ok(vec![UsbDeviceInfo {
                    key: "1-1.old".into(),
                    vendor_id: 0x05ac,
                    product_id: 0x12a8,
                    serial: Some(SERIAL.into()),
                    device_class: 0,
                }])
            }
            fn open(&self, device: &UsbDeviceInfo) -> Result<Arc<dyn UsbDeviceHandle>, UsbError> {
                self.0.state.lock().open_handles += 1;
                let mut bounced = device.clone();
                bounced.key = "1-1.bounced".into();
                Ok(Arc::new(PreflightFakeDevice {
                    phone: self.0.clone(),
                    info: bounced,
                    closed: AtomicBool::new(false),
                }))
            }
        }
        let memory = Arc::new(WiredSessionMemory::new());
        let ih = IphoneUsbHost::new(Arc::new(BouncedHost(bounced_phone.clone())), IphoneUsbMatcher::apple_vendor(), no_diag())
            .with_session_memory(memory);
        let opened = ih.open_carplay_within_preflight(CarPlayOpenTimeouts::uniform(5_000), &|| false, None).unwrap();
        assert_eq!(opened.key, "1-1.bounced");
        opened.pipe.close();
        opened.device.close();

        // Test 2: preflight probe retries transient Unavailable (2x EOF -> 3rd PasswordProtected)
        let probe_phone = PreflightFakeIphone::new(true, false);
        struct FlakyLockdownHost {
            phone: Arc<PreflightFakeIphone>,
            drop_first_n_lockdown: Arc<AtomicU64>,
        }
        impl UsbHost for FlakyLockdownHost {
            fn devices(&self) -> Result<Vec<UsbDeviceInfo>, UsbError> {
                PreflightFakeHost(self.phone.clone()).devices()
            }
            fn open(&self, device: &UsbDeviceInfo) -> Result<Arc<dyn UsbDeviceHandle>, UsbError> {
                let inner = PreflightFakeHost(self.phone.clone()).open(device)?;
                struct Dev {
                    inner: Arc<dyn UsbDeviceHandle>,
                    phone: Arc<PreflightFakeIphone>,
                    drops: Arc<AtomicU64>,
                }
                impl UsbDeviceHandle for Dev {
                    fn info(&self) -> UsbDeviceInfo { self.inner.info() }
                    fn configurations(&self) -> Result<Vec<UsbConfigurationDesc>, UsbError> { self.inner.configurations() }
                    fn active_configuration(&self) -> Result<u8, UsbError> { self.inner.active_configuration() }
                    fn set_configuration(&self, v: u8) -> Result<(), UsbError> { self.inner.set_configuration(v) }
                    fn control_in(&self, rt: u8, req: u8, val: u16, idx: u16, len: usize, to: u64) -> Result<Vec<u8>, UsbError> {
                        self.inner.control_in(rt, req, val, idx, len, to)
                    }
                    fn control_out(&self, rt: u8, req: u8, val: u16, idx: u16, d: &[u8], to: u64) -> Result<(), UsbError> {
                        self.inner.control_out(rt, req, val, idx, d, to)
                    }
                    fn claim_interface(&self, n: u8) -> Result<Arc<dyn UsbInterfaceHandle>, UsbError> {
                        let base = self.inner.claim_interface(n)?;
                        struct Iface {
                            base: Arc<dyn UsbInterfaceHandle>,
                            phone: Arc<PreflightFakeIphone>,
                            drops: Arc<AtomicU64>,
                        }
                        impl UsbInterfaceHandle for Iface {
                            fn set_alt_setting(&self, a: u8) -> Result<(), UsbError> { self.base.set_alt_setting(a) }
                            fn bulk_out(&self, ep: u8, data: &[u8], to: u64) -> Result<(), UsbError> {
                                if ep == USBMUX_OUT && data.len() >= MUX_HEADER + TCP_HEADER && be_u32(data, 0) == 6 {
                                    let tcp = &data[MUX_HEADER..];
                                    let host_port = be_u16(tcp, 0);
                                    let device_port = be_u16(tcp, 2);
                                    let seq = be_u32(tcp, 4);
                                    let flags = tcp[13];
                                    let header_len = usize::from(tcp[12] >> 4) * 4;
                                    let payload = &tcp[header_len..];
                                    if device_port == LOCKDOWN_PORT && (flags & TCP_SYN == 0) && !payload.is_empty() {
                                        let left = self.drops.load(Ordering::SeqCst);
                                        if left > 0 && self.drops.compare_exchange(left, left - 1, Ordering::SeqCst, Ordering::SeqCst).is_ok() {
                                            // Reset the TCP stream to simulate transient Unavailable right after Config 4 switch
                                            let mut st = self.phone.state.lock();
                                            let rst = device_tcp(device_port, host_port, 1, seq.wrapping_add(payload.len() as u32), TCP_RST | TCP_ACK, &[]);
                                            self.phone.push_mux(&mut st, rst);
                                            return Ok(());
                                        }
                                    }
                                }
                                self.base.bulk_out(ep, data, to)
                            }
                            fn bulk_in(&self, ep: u8, max_len: usize, to: u64) -> Result<Option<Vec<u8>>, UsbError> {
                                self.base.bulk_in(ep, max_len, to)
                            }
                            fn interrupt_in(&self, ep: u8, max_len: usize, to: u64) -> Result<Option<Vec<u8>>, UsbError> {
                                self.base.interrupt_in(ep, max_len, to)
                            }
                            fn release(&self) { self.base.release() }
                        }
                        Ok(Arc::new(Iface {
                            base,
                            phone: self.phone.clone(),
                            drops: self.drops.clone(),
                        }))
                    }
                    fn close(&self) { self.inner.close() }
                }
                Ok(Arc::new(Dev {
                    inner,
                    phone: self.phone.clone(),
                    drops: self.drop_first_n_lockdown.clone(),
                }))
            }
        }

        let store = TempDir::new();
        let pre = DirectPairRecords::new(store.path(), Some(UDID)).unwrap();
        pre.save(crate::lockdown::plist_channel::scripted::pair_record()).unwrap();
        let pair_records = |udid: Option<&str>| {
            DirectPairRecords::new(store.path(), udid).map(|r| Arc::new(r) as Arc<dyn PairRecordSource>)
        };
        let drops = Arc::new(AtomicU64::new(2));
        let host: Arc<dyn UsbHost> = Arc::new(FlakyLockdownHost {
            phone: probe_phone.clone(),
            drop_first_n_lockdown: drops.clone(),
        });
        let preflight = DirectPreflight {
            label: "cars".into(),
            host_id: "HOST-FLAKY".into(),
            system_buid: "BUID-FLAKY".into(),
            pair_timeout_millis: 15_000,
            on_pairing: Arc::new(|| {}),
            on_paired: Arc::new(|| {}),
        };
        let err = attach_direct_with_preflight(
            host,
            &pair_records,
            options(10_000, &Arc::new(WiredSessionMemory::new())),
            Some(preflight),
            no_diag(),
            &|| false,
        )
        .err()
        .unwrap();
        assert!(
            matches!(err, UsbError::Pairing(LockdownPairingError::PasswordProtected)),
            "expected PasswordProtected after retrying Unavailable, got {err:?}"
        );
        assert_eq!(drops.load(Ordering::SeqCst), 0);
    }

    #[test]
    fn physical_unplug_during_0x52_fails_fast_with_device_unavailable() {
        // Paired iPhone (saved pair record -> allow_mode3_fallback = true) gets physically unplugged
        // during 0x52 wIndex=4: must fail fast with DeviceUnavailable (not return Ok(()) and stall 30s).
        let unplugged = Arc::new(AtomicBool::new(false));
        struct UnplugOn52Host {
            unplugged: Arc<AtomicBool>,
            control_52_calls: Arc<AtomicU64>,
        }
        impl UsbHost for UnplugOn52Host {
            fn devices(&self) -> Result<Vec<UsbDeviceInfo>, UsbError> {
                if self.unplugged.load(Ordering::SeqCst) {
                    Ok(Vec::new())
                } else {
                    Ok(vec![UsbDeviceInfo {
                        key: "1-7".into(),
                        vendor_id: 0x05ac,
                        product_id: 0x12a8,
                        serial: Some(SERIAL.into()),
                        device_class: 0,
                    }])
                }
            }
            fn open(&self, device: &UsbDeviceInfo) -> Result<Arc<dyn UsbDeviceHandle>, UsbError> {
                struct Dev {
                    info: UsbDeviceInfo,
                    unplugged: Arc<AtomicBool>,
                    control_52_calls: Arc<AtomicU64>,
                }
                impl UsbDeviceHandle for Dev {
                    fn info(&self) -> UsbDeviceInfo { self.info.clone() }
                    fn configurations(&self) -> Result<Vec<UsbConfigurationDesc>, UsbError> {
                        Ok(PreflightFakeIphone::initial_four_configs())
                    }
                    fn active_configuration(&self) -> Result<u8, UsbError> { Ok(1) }
                    fn set_configuration(&self, _: u8) -> Result<(), UsbError> { Ok(()) }
                    fn control_in(&self, _: u8, req: u8, _: u16, _: u16, _: usize, _: u64) -> Result<Vec<u8>, UsbError> {
                        if req == 0x52 {
                            self.control_52_calls.fetch_add(1, Ordering::SeqCst);
                            self.unplugged.store(true, Ordering::SeqCst);
                            return Err(UsbError::DeviceUnavailable("physically unplugged during 0x52".into()));
                        }
                        Err(UsbError::DeviceUnavailable("unplugged".into()))
                    }
                    fn control_out(&self, _: u8, _: u8, _: u16, _: u16, _: &[u8], _: u64) -> Result<(), UsbError> { Ok(()) }
                    fn claim_interface(&self, _: u8) -> Result<Arc<dyn UsbInterfaceHandle>, UsbError> {
                        Err(UsbError::DeviceUnavailable("unplugged".into()))
                    }
                    fn close(&self) {}
                }
                Ok(Arc::new(Dev {
                    info: device.clone(),
                    unplugged: self.unplugged.clone(),
                    control_52_calls: self.control_52_calls.clone(),
                }))
            }
        }

        let store = TempDir::new();
        let pre = DirectPairRecords::new(store.path(), Some(UDID)).unwrap();
        pre.save(crate::lockdown::plist_channel::scripted::pair_record()).unwrap();
        let pair_records = |udid: Option<&str>| {
            DirectPairRecords::new(store.path(), udid).map(|r| Arc::new(r) as Arc<dyn PairRecordSource>)
        };
        let calls = Arc::new(AtomicU64::new(0));
        let host: Arc<dyn UsbHost> = Arc::new(UnplugOn52Host {
            unplugged,
            control_52_calls: calls.clone(),
        });
        let preflight = DirectPreflight {
            label: "cars".into(),
            host_id: "HOST-UNPLUG".into(),
            system_buid: "BUID-UNPLUG".into(),
            pair_timeout_millis: 15_000,
            on_pairing: Arc::new(|| {}),
            on_paired: Arc::new(|| {}),
        };
        let started = Instant::now();
        let err = attach_direct_with_preflight(
            host,
            &pair_records,
            options(30_000, &Arc::new(WiredSessionMemory::new())),
            Some(preflight),
            no_diag(),
            &|| false,
        )
        .err()
        .unwrap();
        assert!(
            matches!(err, UsbError::DeviceUnavailable(_)),
            "expected fast DeviceUnavailable on unplug during 0x52, got {err:?}"
        );
        assert!(started.elapsed() < Duration::from_secs(2), "stalled {:?}", started.elapsed());
        assert_eq!(calls.load(Ordering::SeqCst), 1);
    }

    #[test]
    fn fresh_post_trust_0x52_stalls_while_iaptransportd_settles_then_accepts_windex4_without_mode3_downgrade() {
        // Untrusted iOS 17+ Config 5 (USBMUX+NCM without ff.fd.01) pairs in preflight, then rejects the
        // first 2 0x52 wIndex=4 calls while iaptransportd settles, and accepts the 3rd wIndex=4 call.
        // Must fire on_paired BEFORE 0x52 and NEVER downgrade to wIndex=3!
        let phone = PreflightFakeIphone::new(false, false);
        let events = Arc::new(Mutex::new(Vec::<String>::new()));
        let reject_52_left = Arc::new(AtomicU64::new(2));

        struct SettlingIos17Host {
            phone: Arc<PreflightFakeIphone>,
            reject_52_left: Arc<AtomicU64>,
            events: Arc<Mutex<Vec<String>>>,
        }
        impl UsbHost for SettlingIos17Host {
            fn devices(&self) -> Result<Vec<UsbDeviceInfo>, UsbError> {
                let key = if self.phone.state.lock().reenumerated { "1-1.6" } else { "1-1.5" };
                Ok(vec![UsbDeviceInfo {
                    key: key.into(),
                    vendor_id: 0x05ac,
                    product_id: 0x12a8,
                    serial: Some(SERIAL.into()),
                    device_class: 0,
                }])
            }
            fn open(&self, device: &UsbDeviceInfo) -> Result<Arc<dyn UsbDeviceHandle>, UsbError> {
                self.phone.state.lock().open_handles += 1;
                struct Dev {
                    inner: PreflightFakeDevice,
                    reject_52_left: Arc<AtomicU64>,
                    events: Arc<Mutex<Vec<String>>>,
                }
                impl UsbDeviceHandle for Dev {
                    fn info(&self) -> UsbDeviceInfo { self.inner.info() }
                    fn configurations(&self) -> Result<Vec<UsbConfigurationDesc>, UsbError> {
                        if self.inner.phone.state.lock().reenumerated {
                            Ok(vec![ptp(), car_play(6, true)])
                        } else {
                            let mut cfg5 = car_play(5, true);
                            cfg5.interfaces.retain(|i| !(i.class == 0xff && i.subclass == 0xfd));
                            Ok(vec![ptp(), cfg5])
                        }
                    }
                    fn active_configuration(&self) -> Result<u8, UsbError> { self.inner.active_configuration() }
                    fn set_configuration(&self, v: u8) -> Result<(), UsbError> { self.inner.set_configuration(v) }
                    fn control_in(&self, rt: u8, req: u8, val: u16, idx: u16, len: usize, to: u64) -> Result<Vec<u8>, UsbError> {
                        if req == 0x52 {
                            self.events.lock().push(format!("0x52:{idx}"));
                            let left = self.reject_52_left.load(Ordering::SeqCst);
                            if left > 0 && self.reject_52_left.compare_exchange(left, left - 1, Ordering::SeqCst, Ordering::SeqCst).is_ok() {
                                self.inner.phone.state.lock().control_52_indices.push(idx);
                                return Err(UsbError::Protocol("iaptransportd settling".into()));
                            }
                        }
                        self.inner.control_in(rt, req, val, idx, len, to)
                    }
                    fn control_out(&self, rt: u8, req: u8, val: u16, idx: u16, d: &[u8], to: u64) -> Result<(), UsbError> {
                        self.inner.control_out(rt, req, val, idx, d, to)
                    }
                    fn claim_interface(&self, n: u8) -> Result<Arc<dyn UsbInterfaceHandle>, UsbError> {
                        self.inner.claim_interface(n)
                    }
                    fn close(&self) { self.inner.close() }
                }
                Ok(Arc::new(Dev {
                    inner: PreflightFakeDevice {
                        phone: self.phone.clone(),
                        info: device.clone(),
                        closed: AtomicBool::new(false),
                    },
                    reject_52_left: self.reject_52_left.clone(),
                    events: self.events.clone(),
                }))
            }
        }

        let host: Arc<dyn UsbHost> = Arc::new(SettlingIos17Host {
            phone: phone.clone(),
            reject_52_left,
            events: events.clone(),
        });
        let store = TempDir::new();
        let memory = Arc::new(WiredSessionMemory::new());
        let ev_pairing = events.clone();
        let ev_paired = events.clone();
        let pair_records = |udid: Option<&str>| {
            DirectPairRecords::new(store.path(), udid).map(|r| Arc::new(r) as Arc<dyn PairRecordSource>)
        };
        let preflight = DirectPreflight {
            label: "cars".into(),
            host_id: "HOST-SETTLE".into(),
            system_buid: "BUID-SETTLE".into(),
            pair_timeout_millis: 15_000,
            on_pairing: Arc::new(move || ev_pairing.lock().push("on_pairing".into())),
            on_paired: Arc::new(move || ev_paired.lock().push("on_paired".into())),
        };

        let attachment = attach_direct_with_preflight(
            host,
            &pair_records,
            options(10_000, &memory),
            Some(preflight),
            no_diag(),
            &|| false,
        )
        .unwrap();

        let ev = events.lock().clone();
        assert_eq!(ev, vec!["on_pairing", "on_paired", "0x52:4", "0x52:4", "0x52:4"]);
        {
            let st = phone.state.lock();
            assert_eq!(st.control_52_indices, vec![4, 4, 4]);
            assert_eq!(st.selected_configs, vec![5, 6]);
        }
        attachment.link.closer.close();
        assert_eq!(phone.state.lock().open_handles, 0);
        assert_eq!(phone.state.lock().claimed_ifaces, 0);
    }
}""",
    "direct.rs preflight + mode3 tests",
)

# 2j. Patch cars-session WiredParts (parts.rs): add defaulted attach_with_preflight & wire DirectUsbParts
replace_once(
    "crates/cars-session/src/wired/parts.rs",
    """use cars_usb::direct::{DirectAttachOptions, attach_direct_using};""",
    """use cars_usb::direct::{DirectAttachOptions, DirectPreflight, attach_direct_using, attach_direct_with_preflight};""",
    "parts.rs DirectPreflight import",
)

replace_once(
    "crates/cars-session/src/wired/parts.rs",
    """use crate::SessionError;""",
    """use super::bootstrap::{HostIds, LOCKDOWN_LABEL};
use crate::{LinkStatus, SessionError};""",
    "parts.rs HostIds/LinkStatus import",
)

replace_once(
    "crates/cars-session/src/wired/parts.rs",
    """    /// `attach` that gives up once `is_cancelled` returns true, closing whatever it opened.
    fn attach_until(
        &self,
        on_progress: &Diag,
        is_cancelled: &dyn Fn() -> bool,
    ) -> Result<WiredAttachment, SessionError> {
        let _ = is_cancelled;
        self.attach(on_progress)
    }""",
    """    /// `attach` that gives up once `is_cancelled` returns true, closing whatever it opened.
    fn attach_until(
        &self,
        on_progress: &Diag,
        is_cancelled: &dyn Fn() -> bool,
    ) -> Result<WiredAttachment, SessionError> {
        let _ = is_cancelled;
        self.attach(on_progress)
    }
    /// `attach_until` with pre-transition USBMUX Lockdown preflight context (source-compatible default).
    fn attach_with_preflight(
        &self,
        on_progress: &Diag,
        on_status: &Arc<dyn Fn(LinkStatus) + Send + Sync>,
        host_ids: &HostIds,
        pair_timeout_millis: u64,
        is_cancelled: &dyn Fn() -> bool,
    ) -> Result<WiredAttachment, SessionError> {
        let _ = (on_status, host_ids, pair_timeout_millis);
        self.attach_until(on_progress, is_cancelled)
    }""",
    "parts.rs WiredParts::attach_with_preflight",
)

replace_once(
    "crates/cars-session/src/wired/parts.rs",
    """    fn attach_until(
        &self,
        on_progress: &Diag,
        is_cancelled: &dyn Fn() -> bool,
    ) -> Result<WiredAttachment, SessionError> {
        Ok(attach_direct_using(
            self.host.clone(),
            self.pair_records.as_ref(),
            self.options.clone(),
            on_progress.clone(),
            is_cancelled,
        )?)
    }""",
    """    fn attach_until(
        &self,
        on_progress: &Diag,
        is_cancelled: &dyn Fn() -> bool,
    ) -> Result<WiredAttachment, SessionError> {
        Ok(attach_direct_using(
            self.host.clone(),
            self.pair_records.as_ref(),
            self.options.clone(),
            on_progress.clone(),
            is_cancelled,
        )?)
    }

    fn attach_with_preflight(
        &self,
        on_progress: &Diag,
        on_status: &Arc<dyn Fn(LinkStatus) + Send + Sync>,
        host_ids: &HostIds,
        pair_timeout_millis: u64,
        is_cancelled: &dyn Fn() -> bool,
    ) -> Result<WiredAttachment, SessionError> {
        let status_cb = on_status.clone();
        let status_cb_paired = on_status.clone();
        let preflight = DirectPreflight {
            label: LOCKDOWN_LABEL.to_owned(),
            host_id: host_ids.host_id.clone(),
            system_buid: host_ids.system_buid.clone(),
            pair_timeout_millis,
            on_pairing: Arc::new(move || status_cb(LinkStatus::Pairing)),
            on_paired: Arc::new(move || status_cb_paired(LinkStatus::ConnectingControl)),
        };
        Ok(attach_direct_with_preflight(
            self.host.clone(),
            self.pair_records.as_ref(),
            self.options.clone(),
            Some(preflight),
            on_progress.clone(),
            is_cancelled,
        )?)
    }""",
    "parts.rs DirectUsbParts::attach_with_preflight",
)

# 2k. Patch cars-session WiredBootstrap (bootstrap.rs):
#     - call attach_with_preflight and track preflight_paired
#     - resilient open_carkit post-pair retries (6 tries, 500ms backoff on PasswordProtected/InvalidService/ServiceProhibited/TimedOut/EOF/ended/reset)
#     - mark WiredSessionMemory::started (recorder.session_started()) on 0x4300 wiredAvailable=false and WiredStartWatchdog timeout
replace_once(
    "crates/cars-session/src/wired/bootstrap.rs",
    """use cars_usb::{
    DeviceConnector, EthernetLink, LockdownCarKitClient, LockdownPairRecord, PairRecordSource, UsbError,
    WiredAttachment,
};""",
    """use cars_usb::{
    DeviceConnector, EthernetLink, LockdownCarKitClient, LockdownPairRecord, PairRecordSource, UsbError,
    WiredAttachment, WiredSessionRecorder,
};""",
    "bootstrap.rs WiredSessionRecorder import",
)

replace_once(
    "crates/cars-session/src/wired/bootstrap.rs",
    """        records.save(&record)?;
        Ok(record)""",
    """        if stack.is_closed() {
            return Err(SessionError::Closed("The wired bring-up was stopped".into()));
        }
        records.save(&record)?;
        Ok(record)""",
    "bootstrap.rs cancel-before-save in pair_new_record",
)

replace_once(
    "crates/cars-session/src/wired/bootstrap.rs",
    """    fn open_carkit(
        &self,
        stack: &Arc<WiredStack>,
        connector: &Arc<dyn DeviceConnector>,
        records: &dyn PairRecordSource,
    ) -> Result<Arc<dyn DuplexStream>, SessionError> {
        let saved = records.load()?;
        let mut record = match &saved {
            Some(record) => record.clone(),
            None => self.pair_new_record(stack, connector, records)?,
        };
        self.log(if saved.is_some() {
            "wired using saved Lockdown pair record"
        } else {
            "wired created a new Lockdown pair record"
        });
        self.status_if_open(stack, LinkStatus::ConnectingControl);
        let carkit = LockdownCarKitClient::with_tls(connector.clone(), self.parts.tls());
        match carkit.open(&record, LOCKDOWN_LABEL) {
            Ok(stream) => Ok(stream),
            Err(error) => {
                let rejection = rejected_pair_record_error(&error);
                let Some(rejection) = rejection.filter(|_| saved.is_some()) else {
                    return Err(error.into());
                };
                if !records.can_pair() {
                    return Err(SessionError::IllegalState(format!(
                        "Lockdown rejected the system usbmuxd's pair record ({rejection}), and cars cannot pair \\
                         through it: trust this computer on the iPhone again, then reconnect it"
                    )));
                }
                self.log(&format!(
                    "saved Lockdown pair record rejected by Lockdown error={rejection}; clearing and pairing again"
                ));
                records.clear()?;
                record = self.pair_new_record(stack, connector, records)?;
                Ok(carkit.open(&record, LOCKDOWN_LABEL)?)
            }
        }
    }

    fn run_stack(&self, stack: &Arc<WiredStack>) -> Result<(), SessionError> {
        let attempt = self.attempts.fetch_add(1, Ordering::Relaxed) + 1;
        let diag = self.diag();
        let attaching = stack.clone();
        let attachment = self.parts.attach_until(&diag, &move || attaching.is_closed())?;
        let WiredAttachment {
            connector,
            pair_records,
            link,
            sessions: recorder,
            ..
        } = attachment;
        stack.own(link.closer.clone())?;

        let carkit = self.open_carkit(stack, &connector, pair_records.as_ref())?;""",
    """    fn sleep_cancellable(stack: &WiredStack, millis: u64) {
        let mut remaining = millis;
        while remaining > 0 && !stack.is_closed() {
            let slice = remaining.min(50);
            std::thread::sleep(Duration::from_millis(slice));
            remaining -= slice;
        }
    }

    fn open_carkit(
        &self,
        stack: &Arc<WiredStack>,
        connector: &Arc<dyn DeviceConnector>,
        records: &dyn PairRecordSource,
        preflight_paired: bool,
    ) -> Result<(Arc<dyn DuplexStream>, bool), SessionError> {
        let saved = records.load()?;
        let mut freshly_paired = preflight_paired || saved.is_none();
        let mut record = match &saved {
            Some(record) => record.clone(),
            None => self.pair_new_record(stack, connector, records)?,
        };
        self.log(if saved.is_some() {
            "wired using saved Lockdown pair record"
        } else {
            "wired created a new Lockdown pair record"
        });
        self.status_if_open(stack, LinkStatus::ConnectingControl);
        let carkit = LockdownCarKitClient::with_tls(connector.clone(), self.parts.tls());
        let open_with_settle = |rec: &LockdownPairRecord, is_fresh: bool| -> Result<Arc<dyn DuplexStream>, UsbError> {
            if is_fresh {
                Self::sleep_cancellable(stack, 250);
            }
            let max_tries = if is_fresh { 6 } else { 1 };
            let mut last_err = None;
            for try_idx in 0..max_tries {
                if stack.is_closed() {
                    return Err(UsbError::Cancelled("wired bring-up stopped during carkit open".into()));
                }
                match carkit.open(rec, LOCKDOWN_LABEL) {
                    Ok(stream) => return Ok(stream),
                    Err(e) => {
                        let msg = e.to_string().to_ascii_lowercase();
                        let transient = msg.contains("passwordprotected")
                            || msg.contains("password protected")
                            || msg.contains("invalidservice")
                            || msg.contains("serviceprohibited")
                            || msg.contains("timed out")
                            || msg.contains("timeout")
                            || msg.contains("eof")
                            || msg.contains("ended")
                            || msg.contains("reset");
                        last_err = Some(e);
                        if try_idx + 1 < max_tries && transient && !stack.is_closed() {
                            self.log(&format!(
                                "wired carkit post-pair transient open retry={}/{}",
                                try_idx + 1,
                                max_tries - 1
                            ));
                            Self::sleep_cancellable(stack, 500);
                            continue;
                        }
                        break;
                    }
                }
            }
            Err(last_err.unwrap_or_else(|| UsbError::Protocol("carkit open failed".into())))
        };
        match open_with_settle(&record, freshly_paired) {
            Ok(stream) => Ok((stream, freshly_paired)),
            Err(error) => {
                let rejection = rejected_pair_record_error(&error);
                let Some(rejection) = rejection.filter(|_| saved.is_some()) else {
                    return Err(error.into());
                };
                if !records.can_pair() {
                    return Err(SessionError::IllegalState(format!(
                        "Lockdown rejected the system usbmuxd's pair record ({rejection}), and cars cannot pair \\
                         through it: trust this computer on the iPhone again, then reconnect it"
                    )));
                }
                self.log(&format!(
                    "saved Lockdown pair record rejected by Lockdown error={rejection}; clearing and pairing again"
                ));
                records.clear()?;
                record = self.pair_new_record(stack, connector, records)?;
                freshly_paired = true;
                Ok((open_with_settle(&record, true)?, freshly_paired))
            }
        }
    }

    fn run_stack(&self, stack: &Arc<WiredStack>) -> Result<(), SessionError> {
        let attempt = self.attempts.fetch_add(1, Ordering::Relaxed) + 1;
        let diag = self.diag();
        let attaching = stack.clone();
        let preflight_paired = Arc::new(AtomicBool::new(false));
        let on_attach_status: Arc<dyn Fn(LinkStatus) + Send + Sync> = {
            let bootstrap = self.this.clone();
            let stack = stack.clone();
            let paired_flag = preflight_paired.clone();
            Arc::new(move |status| {
                if matches!(status, LinkStatus::Pairing) {
                    paired_flag.store(true, Ordering::Release);
                }
                if let Some(bootstrap) = bootstrap.upgrade() {
                    bootstrap.status_if_open(&stack, status);
                }
            })
        };
        let attachment = self.parts.attach_with_preflight(
            &diag,
            &on_attach_status,
            &self.host_ids,
            PAIR_TIMEOUT_MILLIS,
            &move || attaching.is_closed(),
        )?;
        let WiredAttachment {
            connector,
            pair_records,
            link,
            sessions: recorder,
            ..
        } = attachment;
        stack.own(link.closer.clone())?;

        let (carkit, freshly_paired) = self.open_carkit(
            stack,
            &connector,
            pair_records.as_ref(),
            preflight_paired.load(Ordering::Acquire),
        )?;""",
    "bootstrap.rs open_carkit and attach_with_preflight",
)

replace_once(
    "crates/cars-session/src/wired/bootstrap.rs",
    """        let watchdog = self.start_watchdog(stack, ethernet, port, start_again.clone());""",
    """        let watchdog = self.start_watchdog(stack, ethernet, port, start_again.clone(), recorder.clone(), freshly_paired);""",
    "bootstrap.rs start_watchdog call",
)

replace_once(
    "crates/cars-session/src/wired/bootstrap.rs",
    """        let on_progress: Diag = {
            let stack = stack.clone();
            let watchdog = watchdog.clone();
            let diag = diag.clone();
            Arc::new(move |message: &str| {
                if message == START_SESSION_AGAIN_PROGRESS {
                    watchdog.start_session_sent_again();
                } else if message.starts_with(START_SESSION_PROGRESS) {
                    stack.start_sent_at_nanos.lock().get_or_insert_with(nano_time);
                    recorder.session_started();
                    watchdog.start_session_sent();
                }
                diag(&format!("wired {message}"));
            })
        };""",
    """        let on_progress: Diag = {
            let stack = stack.clone();
            let watchdog = watchdog.clone();
            let diag = diag.clone();
            let recorder = recorder.clone();
            Arc::new(move |message: &str| {
                if message == START_SESSION_AGAIN_PROGRESS {
                    watchdog.start_session_sent_again();
                } else if message.starts_with(START_SESSION_PROGRESS) {
                    stack.start_sent_at_nanos.lock().get_or_insert_with(nano_time);
                    recorder.session_started();
                    watchdog.start_session_sent();
                } else if message.contains("wiredAvailable=false") {
                    recorder.session_started();
                    diag(&format!(
                        "wired 0x4300 reported wiredAvailable=false (freshlyPaired={freshly_paired}); marking enumeration for fresh 0x52 transition"
                    ));
                }
                diag(&format!("wired {message}"));
            })
        };""",
    "bootstrap.rs 0x4300 wiredAvailable=false triggers session_started",
)

replace_once(
    "crates/cars-session/src/wired/bootstrap.rs",
    """    fn start_watchdog(
        &self,
        stack: &Arc<WiredStack>,
        ethernet: Option<Arc<dyn EthernetLink>>,
        port: u16,
        start_again: Arc<dyn Fn() -> StartAgain + Send + Sync>,
    ) -> Arc<WiredStartWatchdog> {
        let summary = {
            let ethernet = ethernet.clone();
            Arc::new(move || {
                ethernet
                    .as_ref()
                    .map_or_else(|| "unavailable".to_owned(), |link| link.traffic_summary(Some(port)))
            })
        };
        let on_timeout = {
            let bootstrap = self.this.clone();
            let stack = stack.clone();
            let summary = summary.clone();
            Arc::new(move || {
                let Some(bootstrap) = bootstrap.upgrade() else {
                    return;
                };
                if stack.is_closed() {
                    return;
                }
                let waited = stack.start_sent_at().map_or_else(
                    || "null".to_owned(),
                    |at| (nano_time().saturating_sub(at) / NANOS_PER_SECOND).to_string(),
                );""",
    """    fn start_watchdog(
        &self,
        stack: &Arc<WiredStack>,
        ethernet: Option<Arc<dyn EthernetLink>>,
        port: u16,
        start_again: Arc<dyn Fn() -> StartAgain + Send + Sync>,
        recorder: Arc<dyn WiredSessionRecorder>,
        freshly_paired: bool,
    ) -> Arc<WiredStartWatchdog> {
        let summary = {
            let ethernet = ethernet.clone();
            Arc::new(move || {
                ethernet
                    .as_ref()
                    .map_or_else(|| "unavailable".to_owned(), |link| link.traffic_summary(Some(port)))
            })
        };
        let on_timeout = {
            let bootstrap = self.this.clone();
            let stack = stack.clone();
            let summary = summary.clone();
            let recorder = recorder.clone();
            Arc::new(move || {
                let Some(bootstrap) = bootstrap.upgrade() else {
                    return;
                };
                if stack.is_closed() {
                    return;
                }
                if freshly_paired {
                    recorder.session_started();
                }
                let waited = stack.start_sent_at().map_or_else(
                    || "null".to_owned(),
                    |at| (nano_time().saturating_sub(at) / NANOS_PER_SECOND).to_string(),
                );""",
    "bootstrap.rs watchdog timeout triggers session_started after fresh pair",
)

# 2l. Add unit tests in cars-session/src/wired/bootstrap_tests.rs for post-pair transient carkit retries
#     and 0x4300 wiredAvailable=false marking session_started
replace_once(
    "crates/cars-session/src/wired/bootstrap_tests.rs",
    """#[derive(Default)]
struct LockdownScript {
    rejected_hosts: Mutex<HashSet<String>>,
    reject_all: AtomicBool,
    hold_start_session: AtomicBool,
    password_protected: AtomicBool,
    start_sessions: Mutex<Vec<String>>,
}""",
    """#[derive(Default)]
struct LockdownScript {
    rejected_hosts: Mutex<HashSet<String>>,
    reject_all: AtomicBool,
    hold_start_session: AtomicBool,
    password_protected: AtomicBool,
    start_sessions: Mutex<Vec<String>>,
    transient_service_errors: Mutex<std::collections::VecDeque<String>>,
}""",
    "bootstrap_tests.rs LockdownScript transient_service_errors",
)

replace_once(
    "crates/cars-session/src/wired/bootstrap_tests.rs",
    """            "StartService" if script.password_protected.load(Ordering::SeqCst) => {
                dict(vec![("Error", LockdownPlistValue::text("PasswordProtected"))])
            }
            "StartService" => dict(vec![
                ("Request", LockdownPlistValue::text("StartService")),
                ("Port", LockdownPlistValue::Integer(i64::from(SERVICE_PORT))),
            ]),""",
    """            "StartService" => {
                if let Some(code) = script.transient_service_errors.lock().pop_front() {
                    if code == "__EOF__" {
                        return;
                    }
                    dict(vec![("Error", LockdownPlistValue::text(&code))])
                } else if script.password_protected.load(Ordering::SeqCst) {
                    dict(vec![("Error", LockdownPlistValue::text("PasswordProtected"))])
                } else {
                    dict(vec![
                        ("Request", LockdownPlistValue::text("StartService")),
                        ("Port", LockdownPlistValue::Integer(i64::from(SERVICE_PORT))),
                    ])
                }
            }""",
    "bootstrap_tests.rs transient StartService errors",
)

replace_once(
    "crates/cars-session/src/wired/bootstrap_tests.rs",
    """    assert_eq!(
        lines.iter().filter(|line| line.starts_with("wired io final")).count(),
        1
    );
}""",
    """    assert_eq!(
        lines.iter().filter(|line| line.starts_with("wired io final")).count(),
        1
    );
}

#[test]
fn post_pair_transient_carkit_errors_retry_and_continue_into_carplay() {
    let parts = FakeParts::new(None, true);
    {
        let mut errs = parts.script.transient_service_errors.lock();
        errs.push_back("PasswordProtected".into());
        errs.push_back("InvalidService".into());
        errs.push_back("ServiceProhibited".into());
        errs.push_back("__EOF__".into());
    }
    let harness = Harness::new(parts, 60_000);
    harness.bootstrap.start();
    wait_until("carplay-start-session after transient post-pair carkit retries", || {
        harness.parts.reached(Stage::StartSent)
    });
    assert_eq!(harness.parts.pairs.load(Ordering::SeqCst), 1);
    assert_eq!(harness.parts.script.start_sessions.lock().len(), 5);
    assert_eq!(harness.events.failure(), None);
    harness.stop_and_check_released();
}

#[test]
fn wired_available_false_marks_session_memory_for_fresh_transition() {
    struct AvailabilityFalseParts(Arc<FakeParts>);
    impl WiredParts for AvailabilityFalseParts {
        fn mfi(&self) -> Option<Arc<dyn MfiAuthenticator>> {
            self.0.mfi()
        }
        fn attach(&self, on_progress: &Diag) -> Result<WiredAttachment, SessionError> {
            self.0.attach(on_progress)
        }
        fn attach_until(&self, on_progress: &Diag, is_cancelled: &dyn Fn() -> bool) -> Result<WiredAttachment, SessionError> {
            self.0.attach_until(on_progress, is_cancelled)
        }
        fn media(&self, sink: Arc<dyn MediaSink>, mic: bool) -> Arc<dyn AirPlayMediaHandler> {
            self.0.media(sink, mic)
        }
        fn tls(&self) -> TlsConnect {
            self.0.tls()
        }
        fn pair(
            &self,
            connector: Arc<dyn DeviceConnector>,
            label: &str,
            host_id: &str,
            system_buid: &str,
            total_timeout_millis: u64,
            is_cancelled: &dyn Fn() -> bool,
        ) -> Result<LockdownPairRecord, SessionError> {
            self.0.pair(connector, label, host_id, system_buid, total_timeout_millis, is_cancelled)
        }
        fn iap2(&self, carkit: Arc<dyn DuplexStream>, on_trace: Diag, on_artwork: ArtworkSink) -> Arc<dyn CsmSession> {
            self.0.iap2(carkit, on_trace, on_artwork)
        }
        fn control(
            &self,
            session: Arc<dyn CsmSession>,
            _mfi: Arc<dyn MfiAuthenticator>,
            args: WiredControlArgs,
        ) -> Result<Iap2WiredControlResult, SessionError> {
            (args.on_progress)("iap2 rx=0x4300 carplay-availability");
            (args.on_progress)("iap2 4300 wiredAvailable=false usbTransport=none");
            while !session.is_closed() {
                thread::sleep(Duration::from_millis(5));
            }
            Ok(result(Iap2WiredControlStage::Identified))
        }
    }

    let inner = FakeParts::new(None, true);
    let recorder = inner.recorder.clone();
    let wrapped: Arc<dyn WiredParts> = Arc::new(AvailabilityFalseParts(inner));
    let events = Arc::new(Events::default());
    let bootstrap = WiredBootstrap::new(
        session_config(),
        Arc::new(NoSink),
        Arc::new(Listener(events)),
        Arc::new(RecordingTap::default()),
        60_000,
        wrapped,
        host_ids(),
        Arc::new(|_| {}),
    );
    bootstrap.start();
    wait_until("session_started recorded on wiredAvailable=false", || {
        recorder.started.load(Ordering::SeqCst) >= 1
    });
    bootstrap.stop();
    wait_until("threads finished", || bootstrap.threads_finished());
    bootstrap.close();
}

#[test]
fn watchdog_timeout_after_fresh_pairing_marks_session_memory() {
    let parts = FakeParts::new(None, true);
    let recorder = parts.recorder.clone();
    let harness = Harness::new(parts, 60_000);
    harness.bootstrap.start_timeout_millis.store(50, Ordering::Relaxed);
    harness.bootstrap.start();
    wait_until("watchdog timeout after fresh pairing", || {
        harness.events.statuses().iter().any(|s| matches!(s, LinkStatus::Locked { .. }))
    });
    assert!(recorder.started.load(Ordering::SeqCst) >= 2);
    harness.stop_and_check_released();
}

#[test]
fn cancelled_pairing_does_not_save_stale_pair_record() {
    struct CancelOnPairParts {
        inner: Arc<FakeParts>,
        stop_trigger: Mutex<Option<Arc<WiredBootstrap>>>,
    }
    impl WiredParts for CancelOnPairParts {
        fn mfi(&self) -> Option<Arc<dyn MfiAuthenticator>> { self.inner.mfi() }
        fn attach(&self, p: &Diag) -> Result<WiredAttachment, SessionError> { self.inner.attach(p) }
        fn attach_until(&self, p: &Diag, c: &dyn Fn() -> bool) -> Result<WiredAttachment, SessionError> {
            self.inner.attach_until(p, c)
        }
        fn media(&self, s: Arc<dyn MediaSink>, m: bool) -> Arc<dyn AirPlayMediaHandler> { self.inner.media(s, m) }
        fn tls(&self) -> TlsConnect { self.inner.tls() }
        fn pair(
            &self,
            connector: Arc<dyn DeviceConnector>,
            label: &str,
            host_id: &str,
            system_buid: &str,
            total_timeout_millis: u64,
            is_cancelled: &dyn Fn() -> bool,
        ) -> Result<LockdownPairRecord, SessionError> {
            let rec = self.inner.pair(connector, label, host_id, system_buid, total_timeout_millis, is_cancelled)?;
            // Simulate reset_trust / stop() racing right after pair() returns and before save()!
            if let Some(wb) = self.stop_trigger.lock().as_ref() {
                wb.stop();
            }
            Ok(rec)
        }
        fn iap2(&self, c: Arc<dyn DuplexStream>, t: Diag, a: ArtworkSink) -> Arc<dyn CsmSession> {
            self.inner.iap2(c, t, a)
        }
        fn control(
            &self,
            s: Arc<dyn CsmSession>,
            m: Arc<dyn MfiAuthenticator>,
            a: WiredControlArgs,
        ) -> Result<Iap2WiredControlResult, SessionError> {
            self.inner.control(s, m, a)
        }
    }

    let inner = FakeParts::new(None, true);
    let wrapped = Arc::new(CancelOnPairParts {
        inner: inner.clone(),
        stop_trigger: Mutex::new(None),
    });
    let events = Arc::new(Events::default());
    let bootstrap = WiredBootstrap::new(
        session_config(),
        Arc::new(NoSink),
        Arc::new(Listener(events)),
        Arc::new(RecordingTap::default()),
        60_000,
        wrapped.clone(),
        host_ids(),
        Arc::new(|_| {}),
    );
    *wrapped.stop_trigger.lock() = Some(bootstrap.clone());
    bootstrap.start();
    wait_until("pair called", || inner.pairs.load(Ordering::SeqCst) >= 1);
    wait_until("threads finished after stop", || bootstrap.threads_finished());
    assert_eq!(inner.records.saves.load(Ordering::SeqCst), 0, "cancelled pairing must not overwrite pair record");
    bootstrap.close();
}""",
    "bootstrap_tests.rs post-pair retries and wiredAvailable=false tests",
)
PY

    cat > crates/cars-platform/src/bluetooth/linux.rs <<'EOF'
use std::io;
use std::sync::Arc;
use super::Bluetooth;

pub(crate) fn open() -> io::Result<Arc<dyn Bluetooth>> {
    Err(io::Error::new(
        io::ErrorKind::Unsupported,
        "use TeslaBluezBluetooth via DesktopParts::with_platform",
    ))
}
EOF
}

do_build() {
    local WORK_DIR="$1"
    local SRC_DAEMON="$2"
    local DEST_BIN="$3"

    export PATH="/root/.cargo/bin:$HOME/.cargo/bin:$PATH"
    mkdir -p "$WORK_DIR"
    if [ ! -d "$WORK_DIR/cars/.git" ]; then
        echo "[carplay-build] Cloning AdamEXu/cars @ ${CARS_COMMIT}..."
        git clone --depth 1 https://github.com/AdamEXu/cars.git "$WORK_DIR/cars"
        (cd "$WORK_DIR/cars" && git fetch --depth 1 origin "$CARS_COMMIT" || true; git checkout "$CARS_COMMIT" || true)
    fi

    apply_patches "$WORK_DIR/cars"
    cd "$WORK_DIR/cars"

    # Diagnostic: log destination port + payload preview for every USBMUX TCP data frame,
    # and decode protocol-1 AppleUSBDeviceMux diagnostic text frames.
    python3 - "$WORK_DIR/cars/crates/cars-usb/src/mux/host.rs" <<'HOSTPATCH'
import sys
from pathlib import Path
hp = Path(sys.argv[1])
txt = hp.read_text()
old = "        let destination_port = read_u16(frame, 2);\n        if length == tcp_header_bytes"
new = """        let destination_port = read_u16(frame, 2);
        if length > tcp_header_bytes {
            let payload = &frame[tcp_header_bytes..length];
            let preview_len = payload.len().min(1024);
            let preview: String = payload[..preview_len]
                .iter()
                .map(|b| if *b >= 0x20 && *b < 0x7f { *b as char } else { '.' })
                .collect();
            self.log_info(format!(
                "usbmux TCP RX DATA dest={destination_port} bytes={} flags={} preview={preview:?}",
                payload.len(),
                frame[13]
            ));
        }
        if length == tcp_header_bytes"""
assert txt.count(old) == 1, txt.count(old)
txt = txt.replace(old, new)
old2 = """                if frame.protocol == PROTOCOL_TCP {
                    self.dispatch_tcp(&frame.payload)?;
                }"""
new2 = """                if frame.protocol == PROTOCOL_TCP {
                    self.dispatch_tcp(&frame.payload)?;
                } else if frame.protocol == 1 && frame.payload.len() > 1 {
                    let end = frame.payload.len().min(1025);
                    let text: String = frame.payload[1..end]
                        .iter()
                        .map(|b| if *b >= 0x20 && *b < 0x7f { *b as char } else { '.' })
                        .collect();
                    self.log_info(format!(
                        "usbmux DIAG RX len={} text={text:?}",
                        frame.payload.len() - 1
                    ));
                }"""
assert txt.count(old2) == 1, txt.count(old2)
txt = txt.replace(old2, new2)
hp.write_text(txt)
HOSTPATCH

    # 3. Copy carplay-d crate into workspace and wire into root Cargo.toml
    rm -rf carplay-d
    cp -R "$SRC_DAEMON" carplay-d

    python3 - <<'PY'
from pathlib import Path
p = Path("Cargo.toml")
txt = p.read_text()
txt = txt.replace(
    'members = ["crates/*"]',
    'members = [\n    "crates/cars-core",\n    "crates/cars-crypto",\n    "crates/cars-plist",\n    "crates/cars-mfi",\n    "crates/cars-iap2",\n    "crates/cars-usb",\n    "crates/cars-airplay",\n    "crates/cars-platform",\n    "crates/cars-media",\n    "crates/cars-session",\n    "crates/cars-testkit",\n    "carplay-d",\n]'
)
if "[profile.release]" not in txt:
    txt += """
[profile.release]
opt-level = "z"
lto = true
codegen-units = 1
strip = true
panic = "abort"

[profile.release.package.chacha20poly1305]
opt-level = 3

[profile.release.package.p256]
opt-level = 3

[profile.release.package.ed25519-dalek]
opt-level = 3

[profile.release.package.x25519-dalek]
opt-level = 3
"""
p.write_text(txt)
PY

    # 4. Ensure hyper / hyper-util / tower are added to carplay-d Cargo.toml if not already listed
    python3 - <<'PY'
from pathlib import Path
p = Path("carplay-d/Cargo.toml")
txt = p.read_text()
for dep in [
    'hyper = { version = "1", features = ["http1", "server"] }',
    'hyper-util = { version = "0.1", features = ["tokio", "http1", "server-auto"] }',
    'tower = "0.5"',
]:
    key = dep.split()[0]
    if f"\n{key} " not in txt:
        txt += dep + "\n"
p.write_text(txt)
PY

    echo "[carplay-build] Compiling static x86_64-unknown-linux-musl release binary..."
    CARGO_PROFILE_RELEASE_LTO="${CARGO_PROFILE_RELEASE_LTO:-thin}" \
    CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-2}" \
    RUSTFLAGS="-C target-cpu=x86-64 -C target-feature=+crt-static" \
    CC_x86_64_unknown_linux_musl=musl-gcc \
    cargo build --release --target x86_64-unknown-linux-musl -p carplay-d

    cp -f target/x86_64-unknown-linux-musl/release/carplay-d "$DEST_BIN"
    chmod 755 "$DEST_BIN"
    ls -lh "$DEST_BIN"
    "$DEST_BIN" --version
    "$DEST_BIN" --self-test
}

if [ "$BUILD_IN_DOCKER" = "1" ]; then
    echo "[carplay-build] Building inside Docker container 'tesla-builder'..."
    docker exec tesla-builder rm -rf /tmp/pb-carplay-src /tmp/pb-carplay-out
    docker cp "$REPO_ROOT/src/carplay-d" tesla-builder:/tmp/pb-carplay-src
    docker cp "$0" tesla-builder:/tmp/build_carplay_in_docker.sh
    docker exec tesla-builder bash -lc '
        set -euo pipefail
        export CARS_COMMIT="'"$CARS_COMMIT"'"
        export FORCE_REBUILD=1
        mkdir -p /tmp/pb-carplay-out
        bash /tmp/build_carplay_in_docker.sh --internal /tmp/pb-carplay-work /tmp/pb-carplay-src /tmp/pb-carplay-out/carplay-d
    '
    docker cp tesla-builder:/tmp/pb-carplay-out/carplay-d "$OUT_ABS"
    chmod 755 "$OUT_ABS"
    ls -lh "$OUT_ABS"
    echo "BUILT_CARPLAY_OK: $OUT_ABS"
    exit 0
fi

if [ "${1:-}" = "--patch-only" ]; then
    apply_patches "$2"
    exit 0
fi

if [ "${1:-}" = "--internal" ]; then
    do_build "$2" "$3" "$4"
    exit 0
fi

TMP_WORK="${CARPLAY_BUILD_WORK:-/tmp/carplay-build-work}"
do_build "$TMP_WORK" "$REPO_ROOT/src/carplay-d" "$OUT_ABS"
echo "BUILT_CARPLAY_OK: $OUT_ABS"
