//! The path for networks that cut files off at 1 MiB: forced here with `YTM_FORCE_HLS`
//! (its own process, so the setting touches no other test).
mod common;
use common::*;

#[test]
fn cut_off_network_gets_a_playable_hls_playlist() {
    unsafe { std::env::set_var("YTM_FORCE_HLS", "1") };
    init();
    let v = take(ytm_ios::ytm_resolve_stream(c("dQw4w9WgXcQ").as_ptr()));
    let d = data(&v);
    let url = d["url"].as_str().expect("url");
    assert!(d["duration_ms"].as_u64().unwrap() > 60_000, "duration {d}");
    let http = http_client();
    let playlist = http.get(url).send().unwrap().text().unwrap();
    assert!(playlist.starts_with("#EXTM3U"), "AVPlayer needs a playlist, got: {}", &playlist[..playlist.len().min(100)]);
    let seg = playlist.lines().find(|l| !l.is_empty() && !l.starts_with('#')).expect("a segment");
    let status = http.get(seg).send().unwrap().status();
    assert!(status.is_success(), "first segment: {status}");

    // And a download there says so instead of saving a broken file.
    let track = serde_json::json!({"id": "dQw4w9WgXcQ", "title": "t", "artists": [], "album": null, "duration": 213, "thumbs": []}).to_string();
    let dl = take(ytm_ios::ytm_download_song(c(&track).as_ptr()));
    assert_eq!(dl["ok"], false);
    assert!(dl["error"].as_str().unwrap().contains("1 MiB"), "{dl}");
}

#[test]
fn recovery_stream_is_a_playable_audio_playlist() {
    init();
    let v = take(ytm_ios::ytm_resolve_recovery_stream(c("dQw4w9WgXcQ").as_ptr()));
    let d = data(&v);
    assert_eq!(d["is_local"], false);
    assert!(d["duration_ms"].as_u64().unwrap() > 60_000);
    let http = http_client();
    let playlist = http.get(d["url"].as_str().unwrap()).send().unwrap().error_for_status().unwrap().text().unwrap();
    assert!(playlist.starts_with("#EXTM3U"));
    let segment = playlist.lines().find(|line| !line.is_empty() && !line.starts_with('#')).unwrap();
    assert!(http.get(segment).send().unwrap().status().is_success());
}
