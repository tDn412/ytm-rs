#![allow(dead_code)]
use std::ffi::{CStr, CString, c_char};
use std::sync::Once;

use serde_json::Value;

static INIT: Once = Once::new();

/// Starts the core once per test process, in fresh temp directories.
pub fn init() {
    INIT.call_once(|| {
        let base = std::env::temp_dir().join(format!("ytm-ios-test-{}", std::process::id()));
        let (data, dl) = (base.join("data"), base.join("downloads"));
        std::fs::create_dir_all(&data).unwrap();
        std::fs::create_dir_all(&dl).unwrap();
        let (d, l) = (CString::new(data.to_str().unwrap()).unwrap(), CString::new(dl.to_str().unwrap()).unwrap());
        let r = take(ytm_ios::ytm_init(d.as_ptr(), l.as_ptr()));
        assert_eq!(r["ok"], true, "init: {r}");
    });
}

/// The `{ok, data|error}` JSON a Rust call answers, as the Swift side reads it.
pub fn take(ptr: *mut c_char) -> Value {
    assert!(!ptr.is_null(), "null response");
    let s = unsafe { CStr::from_ptr(ptr) }.to_str().unwrap().to_owned();
    ytm_ios::ytm_free_string(ptr);
    serde_json::from_str(&s).unwrap_or_else(|e| panic!("not JSON ({e}): {s}"))
}

pub fn c(s: &str) -> CString {
    CString::new(s).unwrap()
}

pub fn data(v: &Value) -> &Value {
    assert_eq!(v["ok"], true, "call failed: {v}");
    &v["data"]
}

/// A blocking client with the User-Agent the app resolves streams with.
pub fn http_client() -> reqwest::blocking::Client {
    reqwest::blocking::Client::builder()
        .user_agent("Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15")
        .build()
        .unwrap()
}

/// A data directory that outlives the test process, so a second process can find what
/// the first saved: what an app restart or an update installed over the old one sees.
pub fn init_persistent() {
    INIT.call_once(|| {
        let base = std::env::temp_dir().join("ytm-ios-persist");
        let (data, dl) = (base.join("data"), base.join("downloads"));
        std::fs::create_dir_all(&data).unwrap();
        std::fs::create_dir_all(&dl).unwrap();
        let (d, l) = (CString::new(data.to_str().unwrap()).unwrap(), CString::new(dl.to_str().unwrap()).unwrap());
        let r = take(ytm_ios::ytm_init(d.as_ptr(), l.as_ptr()));
        assert_eq!(r["ok"], true, "init: {r}");
    });
}

/// The data directory `init` made for this process.
pub fn data_dir() -> std::path::PathBuf {
    std::env::temp_dir().join(format!("ytm-ios-test-{}", std::process::id())).join("data")
}

/// Runs `f` and prints how long it took.
pub fn time<T>(label: &str, f: impl FnOnce() -> T) -> T {
    let t = std::time::Instant::now();
    let r = f();
    println!("TIMING {label}: {} ms", t.elapsed().as_millis());
    r
}

pub fn print_log() {
    let log = std::fs::read_to_string(data_dir().join("ytm.log")).unwrap_or_default();
    for line in log.lines().filter(|l| l.contains("timing")) {
        println!("LOG {line}");
    }
}
