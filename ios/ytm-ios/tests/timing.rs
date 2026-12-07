//! Where the time goes, signed out: printed, not asserted (networks differ, and YouTube
//! may bot-check a CI machine's address after a few requests).
mod common;
use common::*;

#[test]
fn timings() {
    time("init", init);
    let songs = ["dQw4w9WgXcQ", "kJQP7kiw5Fk"];
    for id in songs {
        let track = serde_json::json!({"id": id, "title": "Song", "artists": [{"name": "Artist", "id": null}], "album": null, "duration": 213,
            "thumbs": [{"url": format!("https://i.ytimg.com/vi/{id}/hqdefault.jpg"), "width": 480, "height": 360}]}).to_string();
        let v = time(&format!("download {id}"), || take(ytm_ios::ytm_download_song(c(&track).as_ptr())));
        if v["ok"] != true { println!("TIMING download {id} failed: {v}"); }
    }
    for (i, id) in ["dQw4w9WgXcQ", "kJQP7kiw5Fk", "fJ9rUzIMcZQ"].iter().enumerate() {
        let v = time(&format!("resolve #{i} {id}"), || take(ytm_ios::ytm_resolve_stream(c(id).as_ptr())));
        if v["ok"] != true { println!("TIMING resolve {id} failed: {v}"); }
    }
    print_log();
}
