//! "Save all" downloads several songs at once, from several threads.
mod common;
use common::*;

#[test]
fn songs_download_at_the_same_time() {
    init();
    let ids = ["dQw4w9WgXcQ", "kJQP7kiw5Fk"];
    let handles: Vec<_> = ids
        .iter()
        .map(|id| {
            let track = serde_json::json!({"id": id, "title": format!("Song {id}"), "artists": [{"name": "Artist", "id": null}],
                "album": null, "duration": 213, "thumbs": []}).to_string();
            std::thread::spawn(move || take(ytm_ios::ytm_download_song(c(&track).as_ptr())))
        })
        .collect();
    let mut saved = 0;
    for (id, h) in ids.iter().zip(handles) {
        let v = h.join().expect("download thread panicked");
        if v["ok"] == true {
            let path = v["data"].as_str().unwrap();
            assert!(std::fs::metadata(path).unwrap().len() > 500_000, "{id}: file too small");
            saved += 1;
        } else {
            // A CI machine's address gets YouTube's bot check after a few requests; anything
            // else is a real failure.
            let err = v["error"].as_str().unwrap_or_default();
            assert!(err.contains("not a bot"), "{id}: {err}");
            println!("{id}: bot-checked on this network, not counted");
        }
    }
    assert!(saved >= 1, "no song saved");
    let list = take(ytm_ios::ytm_list_downloads());
    assert_eq!(data(&list).as_array().unwrap().len(), saved, "every saved song is listed once");
}
