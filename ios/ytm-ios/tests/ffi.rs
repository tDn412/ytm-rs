//! The FFI the Swift app calls, run against the real YouTube: what the app does when it
//! searches, resolves a stream, plays it and saves it. Needs the network.
mod common;
use common::*;

const SONG: &str = "dQw4w9WgXcQ";

fn track_json() -> String {
    serde_json::json!({
        "id": SONG, "title": "Never Gonna Give You Up",
        "artists": [{"name": "Rick Astley", "id": null}], "album": null, "duration": 213, "thumbs": []
    })
    .to_string()
}

#[test]
fn search_finds_songs() {
    init();
    let v = take(ytm_ios::ytm_search(c("rick astley never gonna give you up").as_ptr()));
    let tracks = data(&v).as_array().expect("array");
    assert!(!tracks.is_empty(), "no results");
    assert!(tracks[0]["id"].as_str().is_some_and(|id| id.len() == 11), "{}", tracks[0]);
}

#[test]
fn home_loads_signed_out() {
    init();
    let v = take(ytm_ios::ytm_home(c("").as_ptr()));
    assert!(!data(&v)["shelves"].as_array().expect("shelves").is_empty());
}

#[test]
fn library_needs_sign_in() {
    init();
    let v = take(ytm_ios::ytm_library());
    assert_eq!(v["ok"], false);
    assert!(v["error"].as_str().unwrap().contains("Sign in"), "{v}");
}

#[test]
fn stream_plays_from_start_and_past_1_mib() {
    init();
    let v = take(ytm_ios::ytm_resolve_stream(c(SONG).as_ptr()));
    let d = data(&v);
    let url = d["url"].as_str().expect("url");
    assert_eq!(d["is_local"], false);
    assert!(d["duration_ms"].as_u64().unwrap() > 60_000, "duration {d}");
    let http = http_client();
    for range in ["bytes=0-1023", "bytes=1048576-1049599"] {
        let status = http.get(url).header("Range", range).send().unwrap().status().as_u16();
        assert_eq!(status, 206, "{range} on {url}");
    }
}

#[test]
fn download_saves_a_real_mp4_then_plays_locally_and_deletes() {
    init();
    let v = take(ytm_ios::ytm_download_song(c(&track_json()).as_ptr()));
    let path = data(&v).as_str().expect("path").to_owned();
    let bytes = std::fs::read(&path).expect("file exists");
    assert!(bytes.len() > 500_000, "too small: {} bytes", bytes.len());
    assert!(ytm_ios::ytm_is_downloaded(c(SONG).as_ptr()));

    let list = take(ytm_ios::ytm_list_downloads());
    assert!(data(&list).as_array().unwrap().iter().any(|i| i["track"]["id"] == SONG));

    // Offline: the stream is the saved file.
    let s = take(ytm_ios::ytm_resolve_stream(c(SONG).as_ptr()));
    assert_eq!(data(&s)["is_local"], true);
    assert!(data(&s)["url"].as_str().unwrap().starts_with("file://"));

    let del = take(ytm_ios::ytm_delete_download(c(SONG).as_ptr()));
    assert_eq!(del["ok"], true, "{del}");
    assert!(!ytm_ios::ytm_is_downloaded(c(SONG).as_ptr()));
}

#[test]
fn lyrics_call_answers() {
    init();
    let v = take(ytm_ios::ytm_lyrics(c(SONG).as_ptr(), c("Never Gonna Give You Up").as_ptr(), c("Rick Astley").as_ptr(), c("").as_ptr(), 213_000));
    // Lyrics come from third-party services; the call must answer, with lines when found.
    assert_eq!(v["ok"], true, "{v}");
    let lines = data(&v)["lines"].as_array().unwrap();
    if data(&v)["synced"] == true {
        assert!(lines.iter().any(|l| l["start_ms"].is_number()), "synced lyrics need times");
    }
}
