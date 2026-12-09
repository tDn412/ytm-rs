#![allow(dead_code)]

use std::collections::HashMap;
use std::ffi::{CStr, CString, c_char};
use std::path::PathBuf;
use std::sync::OnceLock;
use std::time::{SystemTime, UNIX_EPOCH};

use serde::Serialize;

// Minimal i18n macro shim for core modules.
#[macro_export]
macro_rules! tr {
    ($id:expr) => {
        $id
    };
    ($id:expr $(, $k:ident = $v:expr)+ $(,)?) => {{
        $(let _ = &$v;)+
        $id.to_owned()
    }};
}

pub fn unix_ms() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_millis() as u64
}

pub fn unix_secs() -> u64 {
    unix_ms() / 1000
}

mod backend;
mod video;

mod i18n {
    pub fn content_language_name(_code: &str) -> String {
        "English".to_owned()
    }
}

mod deeplink {
    pub fn parse(_word: &str) -> Option<String> {
        None
    }
}

mod turnstile {
    pub fn obtain(_profile: std::path::PathBuf) -> anyhow::Result<String> {
        anyhow::bail!("turnstile verification is not supported on iOS")
    }
}

#[path = "../../../src/downloads.rs"]
mod downloads;
#[path = "../../../src/hls.rs"]
mod hls;
#[path = "../../../src/innertube.rs"]
mod innertube;
#[path = "../../../src/jsc.rs"]
mod jsc;
#[path = "../../../src/link.rs"]
mod link;
#[path = "../../../src/locale.rs"]
mod locale;
#[path = "../../../src/lyrics.rs"]
mod lyrics;
#[path = "../../../src/m4a.rs"]
mod m4a;
#[path = "../../../src/model.rs"]
mod model;
#[path = "../../../src/opus.rs"]
mod opus;
#[path = "../../../src/proxy.rs"]
mod proxy;
#[path = "../../../src/stream.rs"]
mod stream;
#[path = "../../../src/vault.rs"]
mod vault;
#[path = "../../../src/webmusic.rs"]
mod webmusic;
#[path = "../../../src/ytm.rs"]
mod ytm;
#[path = "../../../src/ytmapi.rs"]
mod ytmapi;

struct Core {
    rt: tokio::runtime::Runtime,
    data_dir: PathBuf,
    api: ytmapi::Api,
    solver: jsc::Solver,
    lyrics: lyrics::Client,
}

static CORE: OnceLock<Core> = OnceLock::new();

fn core() -> anyhow::Result<&'static Core> {
    CORE.get().ok_or_else(|| anyhow::anyhow!("ytm-ios not initialized"))
}

fn c_str(ptr: *const c_char) -> Option<String> {
    if ptr.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(ptr) }.to_str().ok().map(str::to_owned)
}

fn to_c_json<T: Serialize>(res: anyhow::Result<T>) -> *mut c_char {
    #[derive(Serialize)]
    struct OkResp<T> {
        ok: bool,
        data: T,
    }
    #[derive(Serialize)]
    struct ErrResp {
        ok: bool,
        error: String,
    }
    let json = match res {
        Ok(data) => serde_json::to_string(&OkResp { ok: true, data }).unwrap_or_else(|e| {
            serde_json::to_string(&ErrResp { ok: false, error: e.to_string() }).unwrap()
        }),
        Err(e) => serde_json::to_string(&ErrResp { ok: false, error: format!("{e:#}") }).unwrap(),
    };
    CString::new(json).unwrap_or_default().into_raw()
}

#[derive(Serialize)]
struct CardDto {
    title: String,
    subtitle: String,
    browse_id: Option<String>,
    video_id: Option<String>,
    thumb_url: Option<String>,
}

#[derive(Serialize)]
struct ShelfDto {
    title: String,
    tracks: Vec<model::Track>,
    cards: Vec<CardDto>,
}

#[derive(Serialize)]
struct HomeDto {
    shelves: Vec<ShelfDto>,
    continuation: Option<String>,
}

#[derive(Serialize)]
struct CollectionDto {
    id: String,
    is_album: bool,
    title: String,
    subtitle: String,
    thumb_url: Option<String>,
    tracks: Vec<model::Track>,
}

#[derive(Serialize)]
struct StreamDto {
    url: String,
    is_local: bool,
    duration_ms: u64,
    loudness_db: Option<f32>,
}

#[derive(Serialize)]
struct DownloadItemDto {
    track: model::Track,
    path: String,
}

#[derive(Serialize)]
struct LyricsLineDto {
    start_ms: Option<u64>,
    text: String,
}

#[derive(Serialize)]
struct LyricsDto {
    synced: bool,
    lines: Vec<LyricsLineDto>,
}

fn map_card(c: &model::Card) -> CardDto {
    let (browse_id, video_id) = match &c.target {
        model::Target::Album(id)
        | model::Target::Playlist(id)
        | model::Target::Artist(id) => (Some(id.clone()), None),
        model::Target::Song(t) => (None, Some(t.id.clone())),
    };
    CardDto {
        title: c.title.clone(),
        subtitle: c.subtitle.clone(),
        browse_id,
        video_id,
        thumb_url: model::pick(&c.thumbs, 300).map(str::to_owned),
    }
}

fn map_shelf(s: &model::Shelf) -> ShelfDto {
    match &s.kind {
        model::ShelfKind::Songs { tracks, .. } => ShelfDto {
            title: s.title.clone(),
            tracks: tracks.clone(),
            cards: Vec::new(),
        },
        model::ShelfKind::Cards(cards) => ShelfDto {
            title: s.title.clone(),
            tracks: Vec::new(),
            cards: cards.iter().map(map_card).collect(),
        },
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn ytm_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        unsafe {
            let _ = CString::from_raw(ptr);
        }
    }
}

/// Where a downloaded file is now, when the index has it under another app container.
/// iOS moves an app's container (a new UUID in its path) when the app is reinstalled or
/// updated: the files come along, but the absolute paths in `downloads.json` point at the
/// old one. The part after the downloads folder is the same, so it's looked for under
/// the new folder.
pub fn relocated(old: &std::path::Path, folder: &std::path::Path) -> Option<PathBuf> {
    let name = folder.file_name()?;
    let parts: Vec<_> = old.components().collect();
    // The last place the downloads folder's name appears: what follows it is the file's
    // place inside that folder.
    if let Some(i) = parts.iter().rposition(|c| c.as_os_str() == name) {
        let rel: PathBuf = parts[i + 1..].iter().collect();
        let p = folder.join(rel);
        if p.is_file() {
            return Some(p);
        }
    }
    let p = folder.join(old.file_name()?);
    p.is_file().then_some(p)
}

/// Points the downloads index at the files in this container, before it is loaded.
/// Returns how many entries were moved.
pub fn relocate_downloads(data_dir: &std::path::Path, folder: &std::path::Path) -> usize {
    let file = data_dir.join("downloads.json");
    let Ok(bytes) = std::fs::read(&file) else { return 0 };
    let Ok(mut index) = serde_json::from_slice::<serde_json::Value>(&bytes) else { return 0 };
    let Some(entries) = index.as_object_mut() else { return 0 };
    let mut moved = 0;
    for entry in entries.values_mut() {
        let Some(old) = entry["path"].as_str().map(PathBuf::from) else { continue };
        if old.is_file() {
            continue;
        }
        if let Some(new) = relocated(&old, folder) {
            entry["path"] = serde_json::Value::String(new.to_string_lossy().into_owned());
            moved += 1;
        }
    }
    if moved > 0 {
        // Whole or not at all, as `downloads` writes it.
        let tmp = file.with_extension("json.tmp");
        let ok = serde_json::to_vec(&index).ok().is_some_and(|json| std::fs::write(&tmp, json).and_then(|_| std::fs::rename(&tmp, &file)).is_ok());
        if !ok {
            return 0;
        }
        let _ = std::fs::OpenOptions::new().create(true).append(true).open(data_dir.join("ytm.log")).and_then(|mut f| {
            use std::io::Write;
            writeln!(f, "downloads: {moved} files found again after the app moved")
        });
    }
    moved
}

#[unsafe(no_mangle)]
pub extern "C" fn ytm_init(data_dir: *const c_char, downloads_dir: *const c_char) -> *mut c_char {
    let res: anyhow::Result<bool> = (|| {
        if CORE.get().is_some() {
            return Ok(true);
        }
        let data = c_str(data_dir).ok_or_else(|| anyhow::anyhow!("missing data_dir"))?;
        let dl = c_str(downloads_dir).ok_or_else(|| anyhow::anyhow!("missing downloads_dir"))?;
        let data_path = PathBuf::from(data);
        let dl_path = PathBuf::from(dl);
        std::fs::create_dir_all(&data_path)?;
        std::fs::create_dir_all(&dl_path)?;

        proxy::init(&data_path);
        relocate_downloads(&data_path, &dl_path);
        downloads::init(
            &data_path,
            dl_path.to_string_lossy().as_ref(),
            false,
            downloads::FileLyrics::Synced,
            downloads::FileFormat::Aac,
            false,
        );
        downloads::set_lyric_choice(
            lyrics::Provider::ALL.into_iter().map(|p| (p, !p.is_netease())).collect(),
            HashMap::new(),
            HashMap::new(),
        );

        let rt = tokio::runtime::Builder::new_multi_thread().enable_all().build()?;
        let api = ytmapi::Api::new(&data_path);
        if let Some(session) = webmusic::Session::load(&data_path) {
            api.sign_in(session);
        }
        let solver = jsc::Solver::new(&data_path);
        let lyrics_client = lyrics::Client::new(proxy::http().clone(), &data_path);

        let _ = CORE.set(Core {
            rt,
            data_dir: data_path,
            api,
            solver,
            lyrics: lyrics_client,
        });
        Ok(true)
    })();
    to_c_json(res)
}

#[unsafe(no_mangle)]
pub extern "C" fn ytm_home(params: *const c_char) -> *mut c_char {
    let p = c_str(params).filter(|s| !s.is_empty());
    let res: anyhow::Result<HomeDto> = (|| {
        let c = core()?;
        let auth = c.api.account().is_some();
        let page = c.rt.block_on(ytm::home(&c.api, p.as_deref(), auth))?;
        Ok(HomeDto {
            shelves: page.shelves.iter().map(map_shelf).collect(),
            continuation: page.continuation,
        })
    })();
    to_c_json(res)
}

#[derive(Serialize)]
struct LibraryDto {
    playlists: Vec<CardDto>,
    albums: Vec<CardDto>,
}

/// The signed-in account's saved playlists and albums.
#[unsafe(no_mangle)]
pub extern "C" fn ytm_library() -> *mut c_char {
    let res: anyhow::Result<LibraryDto> = (|| {
        let c = core()?;
        anyhow::ensure!(c.api.account().is_some(), "Sign in to see your library");
        let playlists = c.rt.block_on(ytm::saved_playlists(&c.api))?;
        let albums = c.rt.block_on(ytm::saved_albums(&c.api)).unwrap_or_default();
        Ok(LibraryDto {
            playlists: playlists.iter().map(map_card).collect(),
            albums: albums.iter().map(map_card).collect(),
        })
    })();
    to_c_json(res)
}

#[unsafe(no_mangle)]
pub extern "C" fn ytm_search(query: *const c_char) -> *mut c_char {
    let q = c_str(query).unwrap_or_default();
    let res: anyhow::Result<Vec<model::Track>> = (|| {
        let c = core()?;
        if q.trim().is_empty() {
            return Ok(Vec::new());
        }
        let auth = c.api.account().is_some();
        c.rt.block_on(ytm::search_songs(&c.api, &q, auth))
    })();
    to_c_json(res)
}

#[unsafe(no_mangle)]
pub extern "C" fn ytm_collection(browse_id: *const c_char) -> *mut c_char {
    let id = c_str(browse_id).unwrap_or_default();
    let res: anyhow::Result<CollectionDto> = (|| {
        let c = core()?;
        let auth = c.api.account().is_some();
        let col = if id.starts_with("MPREb_") || id.starts_with("OLAK5uy_") {
            c.rt.block_on(ytm::album(&c.api, &id))?
        } else {
            c.rt.block_on(ytm::playlist(&c.api, &id, auth, None))?
        };
        Ok(CollectionDto {
            id: col.id,
            is_album: col.is_album,
            title: col.title,
            subtitle: col.subtitle,
            thumb_url: model::pick(&col.thumbs, 400).map(str::to_owned),
            tracks: col.tracks,
        })
    })();
    to_c_json(res)
}

/// Appends a line to `ytm.log` in the data directory, to see which path played a song.
fn dlog(msg: &str) {
    use std::io::Write;
    if let Some(c) = CORE.get()
        && let Ok(mut f) = std::fs::OpenOptions::new().create(true).append(true).open(c.data_dir.join("ytm.log"))
    {
        let _ = writeln!(f, "{msg}");
    }
}

/// Whether the signed-in account has Premium, asked once a sign-in rather than for
/// every song (it cost 150-250 ms each). Cleared when the account changes.
static PREMIUM: std::sync::Mutex<Option<bool>> = std::sync::Mutex::new(None);

async fn is_premium(session: &webmusic::Session, http: &reqwest::Client) -> bool {
    if let Some(p) = *PREMIUM.lock().unwrap() {
        return p;
    }
    match session.is_premium(http).await {
        Ok(p) => {
            *PREMIUM.lock().unwrap() = Some(p);
            p
        }
        // Not kept: asked again next song.
        Err(_) => false,
    }
}

/// Milliseconds since `t`, for the timings in `ytm.log`.
fn ms(t: std::time::Instant) -> u128 {
    t.elapsed().as_millis()
}

/// Whether googlevideo refuses this file past its first MiB (a YouTube experiment on
/// some networks): the file then can't be played or saved whole, but HLS can.
pub async fn cut_off(http: &reqwest::Client, url: &str, ua: &str, size: u64) -> bool {
    // Test hook: pretend this network cuts files off, to exercise the HLS path.
    if std::env::var_os("YTM_FORCE_HLS").is_some() {
        return true;
    }
    if size <= 1 << 20 {
        return false;
    }
    let probe = http
        .get(url)
        .header("User-Agent", ua)
        .header("Range", "bytes=1048576-1048577")
        .timeout(std::time::Duration::from_secs(8))
        .send()
        .await;
    match probe {
        Ok(r) => !r.status().is_success(),
        Err(_) => false,
    }
}

async fn resolve_aac_stream(c: &Core, video_id: &str) -> anyhow::Result<(innertube::Stream, String)> {
    let http = proxy::http();
    // Like desktop: the web player's streams need a PO token (403 / cut off at 1 MiB),
    // so only Premium accounts take that path; everyone else uses visionOS below.
    if let Some(session) = c.api.account() {
        let t = std::time::Instant::now();
        let premium = is_premium(&session, &http).await;
        dlog(&format!("{video_id}: timing premium check {} ms ({premium})", ms(t)));
        if premium {
            match session.audio_stream(&http, &c.solver, video_id, innertube::Want::Aac).await {
                Ok(webmusic::Audio::YouTube(s)) => {
                    dlog(&format!("{video_id}: web music (Premium)"));
                    return Ok((s, webmusic::UA.to_owned()));
                }
                Ok(_) => {}
                Err(e) => dlog(&format!("{video_id}: web music failed: {e:#}")),
            }
        }
    }
    let t = std::time::Instant::now();
    let vd = c.api.visitor_data(false).await.unwrap_or_default();
    dlog(&format!("{video_id}: timing visitor data {} ms", ms(t)));
    let t = std::time::Instant::now();
    match innertube::audio_stream(&http, video_id, &vd, innertube::Want::Aac).await {
        Ok(s) => {
            dlog(&format!("{video_id}: visionOS file, {} bytes; timing player {} ms", s.size, ms(t)));
            Ok((s, innertube::UA.to_owned()))
        }
        Err(e) => {
            dlog(&format!("{video_id}: visionOS failed: {e:#}"));
            let s = innertube::ios_producer_audio_stream(&http, video_id, &vd)
                .await
                .map_err(|ios| anyhow::anyhow!("visionOS: {e:#}; iOS Producer: {ios:#}"))?;
            dlog(&format!("{video_id}: iOS Producer file, {} bytes", s.size));
            Ok((s, innertube::IOS_PRODUCER_UA.to_owned()))
        }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn ytm_resolve_stream(video_id: *const c_char) -> *mut c_char {
    let vid = c_str(video_id).unwrap_or_default();
    let res: anyhow::Result<StreamDto> = (|| {
        if let Some(local) = downloads::path(&vid) {
            let url = url::Url::from_file_path(&local)
                .map(|u| u.to_string())
                .unwrap_or_else(|_| format!("file://{}", local.display()));
            return Ok(StreamDto {
                url,
                is_local: true,
                duration_ms: downloads::duration(&vid).unwrap_or(0) as u64 * 1000,
                loudness_db: None,
            });
        }
        let c = core()?;
        let (s, ua) = c.rt.block_on(resolve_aac_stream(c, &vid))?;
        let http = proxy::http();
        let t = std::time::Instant::now();
        let cut = c.rt.block_on(cut_off(&http, &s.url, &ua, s.size));
        dlog(&format!("{vid}: timing cut-off probe {} ms", ms(t)));
        if cut {
            // AVPlayer plays the HLS audio playlist as it is.
            let vd = c.rt.block_on(c.api.visitor_data(false)).unwrap_or_default();
            let h = c.rt.block_on(innertube::hls_audio(&http, &vid, &vd))
                .map_err(|e| anyhow::anyhow!("the file stream is cut off at 1 MiB and HLS failed: {e:#}"))?;
            dlog(&format!("{vid}: file cut off at 1 MiB, playing HLS"));
            return Ok(StreamDto { url: h.playlist_url, is_local: false, duration_ms: h.duration_ms, loudness_db: h.loudness_db });
        }
        Ok(StreamDto {
            url: s.url,
            is_local: false,
            duration_ms: s.duration_ms,
            loudness_db: s.loudness_db,
        })
    })();
    to_c_json(res)
}

/// Lower-bandwidth audio is opt-in after normal playback recovery fails.
#[unsafe(no_mangle)]
pub extern "C" fn ytm_resolve_recovery_stream(video_id: *const c_char) -> *mut c_char {
    let vid = c_str(video_id).unwrap_or_default();
    if downloads::path(&vid).is_some() {
        return ytm_resolve_stream(video_id);
    }
    let res: anyhow::Result<StreamDto> = (|| {
        let c = core()?;
        let http = proxy::http();
        let vd = c.rt.block_on(c.api.visitor_data(false)).unwrap_or_default();
        let h = c.rt.block_on(innertube::hls_audio_recovery(&http, &vid, &vd))?;
        Ok(StreamDto { url: h.playlist_url, is_local: false, duration_ms: h.duration_ms, loudness_db: h.loudness_db })
    })();
    // Some tracks/accounts only work through the normal client fallbacks.
    // A missing recovery rendition must not make them unplayable.
    match res {
        Ok(stream) => to_c_json(Ok(stream)),
        Err(e) => {
            dlog(&format!("{vid}: recovery HLS unavailable: {e:#}; retrying normal source"));
            ytm_resolve_stream(video_id)
        }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn ytm_download_song(track_json: *const c_char) -> *mut c_char {
    let raw = c_str(track_json).unwrap_or_default();
    let res: anyhow::Result<String> = (|| {
        let track: model::Track = serde_json::from_str(&raw)?;
        if let Some(existing) = downloads::file_for(&track) {
            return Ok(existing.to_string_lossy().into_owned());
        }
        let c = core()?;
        let (s, ua) = c.rt.block_on(resolve_aac_stream(c, &track.id))?;
        let http = proxy::http().clone();
        if c.rt.block_on(cut_off(&http, &s.url, &ua, s.size)) {
            dlog(&format!("{}: download blocked, file cut off at 1 MiB", track.id));
            anyhow::bail!("YouTube cuts this network's file downloads off at 1 MiB; playing works, saving doesn't yet");
        }
        let artist = track.artist_line();
        let album = track.album.as_ref().map(|a| a.name.as_str()).filter(|s| !s.is_empty());
        let main_artist = artist.split(',').next().unwrap_or(&artist).trim();
        let q = lyrics::Query {
            video_id: &track.id,
            song: &track.title,
            artist: &artist,
            album,
            duration: (s.duration_ms > 0).then_some((s.duration_ms / 1000) as u32),
            bare_song: &track.title,
            main_artist,
        };
        let shared = stream::Shared::new(s.size, s.duration_ms, s.loudness_db, false, false);
        let t = std::time::Instant::now();
        // The audio, the cover and the lyrics at the same time: one after another they
        // took the sum of the three.
        let ((), cover, lyr) = c.rt.block_on(async {
            let audio = stream::download(http.clone(), stream::Media::File(s.url.clone()), ua.clone(), shared.clone(), None);
            let cover = async {
                let url = model::pick(&track.thumbs, 500)?;
                http.get(url).send().await.ok()?.bytes().await.ok().map(|b| b.to_vec())
            };
            let lyr = c.lyrics.fetch(&q, ytm::lyrics(&c.api, &track.id));
            tokio::join!(audio, cover, lyr)
        });
        dlog(&format!("{}: timing audio+cover+lyrics {} ms for {} bytes", track.id, ms(t), s.size));
        if let Some(err) = shared.error() {
            anyhow::bail!("download failed: {err}");
        }
        let audio = shared.bytes().ok_or_else(|| anyhow::anyhow!("incomplete download"))?;
        if let Ok(lyr) = lyr {
            downloads::save_lyrics(&track.id, &lyr);
        }

        let saved_path = downloads::save(
            &track,
            &audio,
            s.duration_ms,
            s.loudness_db,
            cover,
            None,
            None,
        )?;
        Ok(saved_path.to_string_lossy().into_owned())
    })();
    to_c_json(res)
}

#[unsafe(no_mangle)]
pub extern "C" fn ytm_list_downloads() -> *mut c_char {
    let items: Vec<DownloadItemDto> = downloads::all()
        .into_iter()
        .filter_map(|t| {
            let p = downloads::file_for(&t)?;
            Some(DownloadItemDto {
                track: t,
                path: p.to_string_lossy().into_owned(),
            })
        })
        .collect();
    to_c_json(Ok(items))
}

#[unsafe(no_mangle)]
pub extern "C" fn ytm_delete_download(video_id: *const c_char) -> *mut c_char {
    let vid = c_str(video_id).unwrap_or_default();
    let res: anyhow::Result<bool> = (|| {
        if let Some(p) = downloads::path(&vid) {
            if p.exists() {
                std::fs::remove_file(&p)?;
            }
            // Refresh index by reading downloads::all()
            let _ = downloads::all();
            return Ok(true);
        }
        Ok(false)
    })();
    to_c_json(res)
}

#[unsafe(no_mangle)]
pub extern "C" fn ytm_is_downloaded(video_id: *const c_char) -> bool {
    let Some(vid) = c_str(video_id) else {
        return false;
    };
    downloads::path(&vid).is_some()
}

#[unsafe(no_mangle)]
pub extern "C" fn ytm_lyrics(
    video_id: *const c_char,
    title: *const c_char,
    artist: *const c_char,
    album: *const c_char,
    duration_ms: u64,
) -> *mut c_char {
    let vid = c_str(video_id).unwrap_or_default();
    let title = c_str(title).unwrap_or_default();
    let artist = c_str(artist).unwrap_or_default();
    let album = c_str(album).unwrap_or_default();

    let res: anyhow::Result<LyricsDto> = (|| {
        let set = if let Some(saved) = downloads::saved_lyrics(&vid) {
            saved
        } else {
            let c = core()?;
            let main_artist = artist.split(',').next().unwrap_or(&artist).trim();
            let q = lyrics::Query {
                video_id: &vid,
                song: &title,
                artist: &artist,
                album: (!album.is_empty()).then_some(album.as_str()),
                duration: (duration_ms > 0).then_some((duration_ms / 1000) as u32),
                bare_song: &title,
                main_artist,
            };
            c.rt.block_on(c.lyrics.fetch(&q, ytm::lyrics(&c.api, &vid)))?
        };
        let order: Vec<_> = lyrics::Provider::ALL.into_iter().map(|p| (p, !p.is_netease())).collect();
        let Some(provider) = lyrics::choose(&order, &HashMap::new(), &vid, &set) else {
            return Ok(LyricsDto { synced: false, lines: Vec::new() });
        };
        let lyr = set.get(provider).ok_or_else(|| anyhow::anyhow!("no lyrics"))?;
        let lines = lyr
            .lines
            .iter()
            .map(|l| LyricsLineDto {
                start_ms: (l.start >= 0).then_some(l.start as u64),
                text: l.text.clone(),
            })
            .collect();
        Ok(LyricsDto {
            synced: lyr.sync != lyrics::Sync::None,
            lines,
        })
    })();
    to_c_json(res)
}

#[unsafe(no_mangle)]
pub extern "C" fn ytm_set_cookies(cookie_header: *const c_char) -> *mut c_char {
    let cookie = c_str(cookie_header).unwrap_or_default();
    let res: anyhow::Result<bool> = (|| {
        let c = core()?;
        let session = webmusic::Session::new(cookie, 0, None);
        c.api.sign_in(session);
        *PREMIUM.lock().unwrap() = None;
        Ok(true)
    })();
    to_c_json(res)
}

#[unsafe(no_mangle)]
pub extern "C" fn ytm_is_signed_in() -> bool {
    core().is_ok_and(|c| c.api.account().is_some())
}

#[unsafe(no_mangle)]
pub extern "C" fn ytm_sign_out() -> *mut c_char {
    let res: anyhow::Result<bool> = (|| {
        let c = core()?;
        c.api.sign_out();
        *PREMIUM.lock().unwrap() = None;
        Ok(true)
    })();
    to_c_json(res)
}
