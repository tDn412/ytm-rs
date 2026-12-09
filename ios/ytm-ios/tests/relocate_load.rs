//! An update, part two: iOS has moved the container (new UUID); the new app still has
//! the song, offline.
use std::ffi::{CStr, CString};

fn take(p: *mut std::ffi::c_char) -> serde_json::Value {
    let s = unsafe { CStr::from_ptr(p) }.to_str().unwrap().to_owned();
    ytm_ios::ytm_free_string(p);
    serde_json::from_str(&s).unwrap()
}

#[test]
fn updated_app_still_has_the_song() {
    let base = std::env::temp_dir().join("ytm-ios-relocate");
    let new = base.join("NEW-CONTAINER-UUID");
    std::fs::rename(base.join("OLD-CONTAINER-UUID"), &new).expect("the old container from relocate_save");
    let (data, dl) = (new.join("Library/Application Support/ytm-rs"), new.join("Documents/Downloads"));
    let r = take(ytm_ios::ytm_init(CString::new(data.to_str().unwrap()).unwrap().as_ptr(), CString::new(dl.to_str().unwrap()).unwrap().as_ptr()));
    assert_eq!(r["ok"], true, "{r}");

    let id = CString::new("dQw4w9WgXcQ").unwrap();
    assert!(ytm_ios::ytm_is_downloaded(id.as_ptr()), "the song was lost in the move");
    let list = take(ytm_ios::ytm_list_downloads());
    let items = list["data"].as_array().unwrap();
    assert_eq!(items.len(), 1, "{list}");
    assert!(items[0]["path"].as_str().unwrap().contains("NEW-CONTAINER-UUID"), "{list}");
    let s = take(ytm_ios::ytm_resolve_stream(id.as_ptr()));
    assert_eq!(s["data"]["is_local"], true, "plays offline: {s}");
    assert!(std::fs::read_to_string(data.join("ytm.log")).unwrap().contains("found again"));
}
