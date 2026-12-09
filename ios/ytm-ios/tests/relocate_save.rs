//! An update, part one: the old app downloads a song into its container.
use std::ffi::{CStr, CString};

fn take(p: *mut std::ffi::c_char) -> serde_json::Value {
    let s = unsafe { CStr::from_ptr(p) }.to_str().unwrap().to_owned();
    ytm_ios::ytm_free_string(p);
    serde_json::from_str(&s).unwrap()
}

#[test]
fn old_app_downloads_a_song() {
    let base = std::env::temp_dir().join("ytm-ios-relocate");
    let _ = std::fs::remove_dir_all(&base);
    // The old container, as iOS names one: a UUID in the path.
    let old = base.join("OLD-CONTAINER-UUID");
    let (data, dl) = (old.join("Library/Application Support/ytm-rs"), old.join("Documents/Downloads"));
    std::fs::create_dir_all(&data).unwrap();
    std::fs::create_dir_all(&dl).unwrap();
    let r = take(ytm_ios::ytm_init(CString::new(data.to_str().unwrap()).unwrap().as_ptr(), CString::new(dl.to_str().unwrap()).unwrap().as_ptr()));
    assert_eq!(r["ok"], true, "{r}");
    let track = serde_json::json!({"id": "dQw4w9WgXcQ", "title": "Never Gonna Give You Up", "artists": [{"name": "Rick Astley", "id": null}], "album": null, "duration": 213, "thumbs": []}).to_string();
    let v = take(ytm_ios::ytm_download_song(CString::new(track).unwrap().as_ptr()));
    assert_eq!(v["ok"], true, "{v}");
    assert!(v["data"].as_str().unwrap().contains("OLD-CONTAINER-UUID"));
}
